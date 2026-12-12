import Foundation

/// One message from the share sheet: its text, images and files, to a
/// session, or to a new one in a project. Compiled into the app (for tests)
/// and the share extension, which sends it while the sheet waits.
nonisolated struct ShareSendRequest: Equatable, Sendable {
  enum Target: Equatable, Sendable {
    case session(id: String, directory: String?)
    /// Created with a client-made ID first (`ServerID.newSessionID`'s
    /// shape), so a retried create finds the session it already made.
    case newSession(id: String, directory: String)

    var sessionID: String {
      switch self {
      case let .session(id, _), let .newSession(id, _): id
      }
    }

    var directory: String? {
      switch self {
      case let .session(_, directory): directory
      case let .newSession(_, directory): directory
      }
    }
  }

  struct Image: Equatable, Sendable {
    var data: Data
    var mime: String
  }

  var target: Target
  /// Made once per message: every try sends the same ID, so the server
  /// admits it at most once.
  var messageID: String
  var text: String
  var images: [Image] = []
  var files: [ComposerStagedFile] = []
  var callbackURL: URL?

  /// A message ID in the server's ascending shape (`ServerID`).
  static func newMessageID() -> String {
    ServerID.Generator.live.next("msg_")
  }
}

/// Why a send from the share sheet didn't go.
nonisolated enum ShareSendFailure: Error, Equatable, Sendable {
  /// No answer, or only answers worth trying again, within the sheet's budget.
  case unreachable
  /// More file bytes than the sheet uploads (`ShareSender.maximumFileBytes`).
  case tooLarge
  /// The server has no upload route.
  case uploadsUnsupported
  /// The server refused (401, or another status not worth repeating).
  case rejected(status: Int)
}

/// The share extension's whole conversation with the server, in the app's
/// wire format: `POST /api/session` for New Session (client-made ID),
/// uploads through `/api/experimental/fs/write`, then
/// `POST /api/session/{id}/prompt` with a client-made message ID.
///
/// Every request it makes is safe to repeat (a GET, writes to one path,
/// creates and prompts the server dedupes by ID), so it retries connection
/// failures and 408/429/502–504/520–530 on its own short budget: the sheet is
/// in front of the person, who gets Try Again and Send Later once it runs out.
/// The app's `NetworkRetry` (Dependencies, `ServerContact`) isn't available in
/// the extension's process; Send Later hands the message to the app, whose
/// outbox sends it under the full policy.
nonisolated struct ShareSender: Sendable {
  enum Body: Sendable {
    case none
    case data(Data)
    case file(URL)
  }

  typealias Transport = @Sendable (URLRequest, Body) async throws -> (Data, HTTPURLResponse)

  /// What the sheet uploads itself; past it, Send Later hands the files to
  /// the app, whose uploads ride out a long drop.
  static let maximumFileBytes: Int64 = 25 * 1024 * 1024
  static let uploadAllowance: Duration = .seconds(90)
  /// One try's timeout: short enough that a dead address leaves time to
  /// retry or reach another within the budget.
  static let attemptTimeout: TimeInterval = 8

  var server: OpenCodeServer
  var transport: Transport
  /// Total time for one send's retries.
  var budget: Duration = .seconds(20)
  var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }

  init(server: OpenCodeServer, transport: @escaping Transport = ShareSender.liveTransport) {
    self.server = server
    self.transport = transport
  }

  /// Sends `request`; returns the session it went to.
  func send(_ request: ShareSendRequest) async throws(ShareSendFailure) -> String {
    let total = request.files.reduce(Int64(0)) { $0 + $1.size }
    if total > Self.maximumFileBytes { throw .tooLarge }
    // Files get time to upload on top of the retry budget.
    let deadline = now() + budget + (request.files.isEmpty ? .zero : Self.uploadAllowance)
    var sender = self
    if case let .newSession(id, directory) = request.target {
      try await sender.createSession(id: id, directory: directory, deadline: deadline)
    }
    var references: [ShareFileReference] = []
    if !request.files.isEmpty {
      let tmp = try await sender.temporaryDirectory(deadline: deadline)
      for file in request.files {
        references.append(try await sender.upload(file, tmp: tmp, directory: request.target.directory, deadline: deadline))
      }
    }
    // Encoded in one expression so the images' base64 copies are freed
    // before the upload, under the share extension's memory limit.
    guard let data = try? JSONEncoder().encode(Self.promptBody(
      messageID: request.messageID, text: request.text, images: request.images,
      files: references, callbackURL: request.callbackURL
    )) else { throw .rejected(status: 0) }
    _ = try await sender.perform(
      path: "/api/session/\(request.target.sessionID)/prompt", method: "POST", body: .data(data), deadline: deadline
    )
    return request.target.sessionID
  }

  // MARK: Steps

  private mutating func createSession(id: String, directory: String, deadline: ContinuousClock.Instant) async throws(ShareSendFailure) {
    struct CreateBody: Encodable {
      struct Location: Encodable { var directory: String }
      var id: String
      var location: Location
    }
    guard let data = try? JSONEncoder().encode(CreateBody(id: id, location: .init(directory: directory))) else {
      throw .rejected(status: 0)
    }
    _ = try await perform(path: "/api/session", method: "POST", body: .data(data), deadline: deadline)
  }

  private mutating func temporaryDirectory(deadline: ContinuousClock.Instant) async throws(ShareSendFailure) -> String {
    struct Info: Decodable {
      struct Paths: Decodable { var tmp: String }
      var paths: Paths?
    }
    let data: Data
    do throws(ShareSendFailure) {
      data = try await perform(path: "/api/info", method: "GET", body: .none, deadline: deadline)
    } catch {
      if error == .rejected(status: 404) { throw .uploadsUnsupported }
      throw error
    }
    // `paths.tmp` arrived just before the write route; without it, uploads have nowhere to go.
    guard let tmp = (try? JSONDecoder().decode(Info.self, from: data))?.paths?.tmp, !tmp.isEmpty else {
      throw .uploadsUnsupported
    }
    return tmp
  }

  private mutating func upload(
    _ file: ComposerStagedFile,
    tmp: String,
    directory: String?,
    deadline: ContinuousClock.Instant
  ) async throws(ShareSendFailure) -> ShareFileReference {
    struct Written: Decodable {
      struct Payload: Decodable { var path: String }
      var data: Payload
    }
    // One path for every try: a retry overwrites, never duplicates.
    let base = tmp.hasSuffix("/") ? String(tmp.dropLast()) : tmp
    let path = "\(base)/uploads/\(file.id.uuidString.lowercased())/\(AttachmentFileType.sanitizedName(file.name))"
    let query = (directory.map { [URLQueryItem(name: "location[directory]", value: $0)] } ?? [])
      + [URLQueryItem(name: "path", value: path)]
    let data: Data
    do throws(ShareSendFailure) {
      data = try await perform(
        path: "/api/experimental/fs/write", query: query, method: "POST", body: .file(file.url),
        contentType: "application/octet-stream", timeout: 120, deadline: deadline
      )
    } catch {
      if error == .rejected(status: 404) { throw .uploadsUnsupported }
      throw error
    }
    let written = (try? JSONDecoder().decode(Written.self, from: data))?.data.path ?? path
    return ShareFileReference(name: file.name, mime: file.mime, path: written)
  }

  // MARK: Requests

  /// One request, retried while it's worth it and the budget lasts. After
  /// a connection failure the server's other addresses are tried once, and
  /// the one that answers is used from then on.
  private mutating func perform(
    path: String,
    query: [URLQueryItem] = [],
    method: String,
    body: Body,
    contentType: String = "application/json",
    timeout: TimeInterval = ShareSender.attemptTimeout,
    deadline: ContinuousClock.Instant
  ) async throws(ShareSendFailure) -> Data {
    var attempt = 0
    var triedAlternates = false
    while true {
      attempt += 1
      let left = Self.seconds(deadline - now())
      guard left > 0.5 else { throw .unreachable }
      guard let url = server.endpoint(path: path, query: query) else { throw .rejected(status: 0) }
      var request = URLRequest(url: url)
      request.httpMethod = method
      // Never past the budget: a hung try leaves the sheet with Try Again.
      request.timeoutInterval = min(timeout, left)
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      if case .none = body {} else { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
      server.authorize(&request)

      var wait: Duration
      do {
        let (data, response) = try await transport(request, body)
        let status = response.statusCode
        if (200..<300).contains(status) { return data }
        guard Self.retryableStatuses.contains(status) else { throw ShareSendFailure.rejected(status: status) }
        wait = Self.retryAfter(response) ?? Self.backoff(attempt)
      } catch let failure as ShareSendFailure {
        throw failure
      } catch {
        if Task.isCancelled { throw .unreachable }
        guard Self.isConnectionFailure(error) else { throw .unreachable }
        if !triedAlternates, server.candidateURLs.count > 1 {
          triedAlternates = true
          if let answering = await answeringAddress() {
            server = server.at(url: answering)
            continue
          }
        }
        wait = Self.backoff(attempt)
      }
      let remaining = deadline - now()
      guard remaining > wait else { throw .unreachable }
      do { try await sleep(wait) } catch { throw .unreachable }
    }
  }

  /// The first of the server's other addresses to answer `/api/info`.
  private func answeringAddress() async -> String? {
    let candidates = server.candidateURLs.filter { $0 != server.url }
    let transport = transport
    let server = server
    return await withTaskGroup(of: String?.self) { group in
      for candidate in candidates {
        group.addTask {
          guard let url = server.at(url: candidate).endpoint(path: "/api/info") else { return nil }
          var request = URLRequest(url: url)
          request.timeoutInterval = 4
          server.authorize(&request)
          guard let (_, response) = try? await transport(request, .none),
                (200..<300).contains(response.statusCode) else { return nil }
          return candidate
        }
      }
      for await answer in group {
        if let answer {
          group.cancelAll()
          return answer
        }
      }
      return nil
    }
  }

  static func seconds(_ duration: Duration) -> TimeInterval {
    let (seconds, attoseconds) = duration.components
    return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
  }

  static let retryableStatuses: Set<Int> = [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]

  static func backoff(_ attempt: Int) -> Duration {
    .milliseconds(min(4000, 500 * (1 << min(attempt - 1, 3))))
  }

  static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
    guard let value = response.value(forHTTPHeaderField: "Retry-After"),
          let seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
    return .milliseconds(Int(seconds * 1000))
  }

  /// A failure to reach the server at all, worth another try or address.
  static func isConnectionFailure(_ error: any Error) -> Bool {
    if let error = error as? URLError {
      switch error.code {
      case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
           .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
           .dataNotAllowed, .secureConnectionFailed, .resourceUnavailable:
        return true
      default:
        return false
      }
    }
    let nsError = error as NSError
    // The bare socket errors URL loading hands back after a suspension.
    return nsError.domain == NSPOSIXErrorDomain
  }

  // MARK: Wire format

  /// `OpenCodeClient.promptBody` for what the share sheet sends: the typed
  /// text with one reference line per uploaded file, images inline, and the
  /// steering delivery the composer sends by default.
  /// `ShareSenderTests` checks it encodes the same JSON.
  struct PromptBody: Encodable, Sendable {
    struct File: Encodable, Sendable {
      var uri: String
      var name: String?
    }
    struct Metadata: Encodable, Sendable {
      struct Notification: Encodable, Sendable { var callbackURL: String }
      var displayText: String?
      var comments: [String]?
      var attachments: [ShareFileReference]?
      var notification: Notification?
    }
    var id: String
    var text: String
    var files: [File]?
    var delivery: String?
    var metadata: Metadata?
  }

  static func promptBody(
    messageID: String,
    text: String,
    images: [ShareSendRequest.Image],
    files: [ShareFileReference],
    callbackURL: URL?
  ) -> PromptBody {
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [text]
    let modelText = (typed + files.map { "Attached file: `\($0.path)`" }).joined(separator: "\n")
    var metadata: PromptBody.Metadata?
    if !files.isEmpty || callbackURL != nil {
      metadata = PromptBody.Metadata(
        displayText: files.isEmpty ? nil : text,
        comments: files.isEmpty ? nil : [],
        attachments: files.isEmpty ? nil : files,
        notification: callbackURL.map { .init(callbackURL: $0.absoluteString) }
      )
    }
    return PromptBody(
      id: messageID,
      text: modelText,
      files: images.isEmpty ? nil : images.map { .init(uri: "data:\($0.mime);base64,\($0.data.base64EncodedString())", name: nil) },
      delivery: "steer",
      metadata: metadata
    )
  }

  // MARK: Live

  static let liveTransport: Transport = { request, body in
    let session = URLSession.shared
    let (data, response): (Data, URLResponse)
    switch body {
    case .none: (data, response) = try await session.data(for: request)
    case let .data(bytes): (data, response) = try await session.upload(for: request, from: bytes)
    case let .file(url): (data, response) = try await session.upload(for: request, fromFile: url)
    }
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (data, http)
  }
}

/// `OpenCodeFileReference`'s shape, for the extension (which doesn't compile
/// the app's composer types).
nonisolated struct ShareFileReference: Equatable, Codable, Sendable {
  var name: String
  var mime: String
  var path: String
}
