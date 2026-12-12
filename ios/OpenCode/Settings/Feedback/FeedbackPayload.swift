import Foundation

/// Send Feedback's wire types (docs/drawer-and-settings.md#send-feedback): one
/// POST to Bellhop, the team's feedback inbox. The server rejects unknown
/// fields, so only what's listed here is ever sent.
nonisolated enum FeedbackConfiguration {
  static let endpoint = URL(string: "https://api.blhp.app/v1/feedback")!
  static let maxImages = 5

  /// The publishable report key, from the build configuration
  /// (`BELLHOP_REPORT_KEY` in Project.swift): it can only send feedback to this
  /// app. Nil when the build has none, and then the app offers no form.
  static let reportKey: String? = {
    let value = (Bundle.main.object(forInfoDictionaryKey: "BellhopReportKey") as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return value.hasPrefix("bh_pub_") ? value : nil
  }()

  static var isAvailable: Bool { reportKey != nil }
}

nonisolated enum FeedbackCategory: String, CaseIterable, Identifiable, Sendable {
  case bug, idea, question

  var id: Self { self }

  var title: String {
    switch self {
    case .bug: "Bug"
    case .idea: "Idea"
    case .question: "Question"
    }
  }
}

/// Where the person was when they opened the form. `instance` is the server
/// as the app names it, which can name its owner: it's left out of anonymous
/// feedback.
nonisolated struct FeedbackContext: Equatable, Sendable {
  var screen: String
  var instance: String?
  var model: String?
  var agent: String?
}

/// What the form holds while the person writes.
nonisolated struct FeedbackDraft: Equatable, Sendable {
  var category = FeedbackCategory.bug
  var subject = ""
  var message = ""
  var email = ""

  /// Feedback without an email is anonymous: nobody could be answered.
  var isAnonymous: Bool { trimmedEmail.isEmpty }

  var trimmedMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
  var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// An address worth sending: the server decides the rest.
  var hasValidEmail: Bool {
    let email = trimmedEmail
    guard !email.isEmpty else { return true }
    let parts = email.split(separator: "@", omittingEmptySubsequences: false)
    return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !email.contains(" ")
  }
}

/// The app and phone a report came from.
nonisolated struct FeedbackEnvironment: Equatable, Sendable {
  var version: String
  var build: String
  var commit: String?
  var os: String
  var model: String
  var locale: String

  static var current: Self {
    let app = AppVersion.current
    let device = ProblemReportDevice.current
    return Self(
      version: app.version, build: app.build, commit: app.commit,
      os: device.system, model: device.model, locale: Locale.current.identifier(.bcp47)
    )
  }
}

/// The `payload` part. Nil fields are left out.
nonisolated struct FeedbackPayload: Encodable, Equatable, Sendable {
  struct App: Encodable, Equatable, Sendable {
    var name = "OpenCode iOS"
    var version: String
    var build: String
  }

  struct Device: Encodable, Equatable, Sendable {
    var platform = "ios"
    var os: String
    var model: String
    var locale: String
  }

  var category: String
  var subject: String?
  var message: String
  var email: String?
  var anonymous: Bool
  var app: App
  var device: Device
  var installID: String?
  var metadata: [String: String]

  enum CodingKeys: String, CodingKey {
    case category, subject, message, email, anonymous, app, device, metadata
    case installID = "install_id"
  }

  /// Feedback without an email goes as anonymous, with no install ID or
  /// instance name either.
  init(draft: FeedbackDraft, context: FeedbackContext, environment: FeedbackEnvironment, installID: String?) {
    let subject = draft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
    category = draft.category.rawValue
    self.subject = subject.isEmpty ? nil : String(subject.prefix(200))
    message = String(draft.trimmedMessage.prefix(20_000))
    anonymous = draft.isAnonymous
    email = draft.isAnonymous ? nil : draft.trimmedEmail
    self.installID = draft.isAnonymous ? nil : installID
    app = App(version: Self.short(environment.version), build: Self.short(environment.build))
    device = Device(os: Self.short(environment.os), model: Self.short(environment.model), locale: Self.short(environment.locale))
    var metadata = ["screen": context.screen]
    if !draft.isAnonymous { metadata["instance"] = context.instance }
    metadata["model"] = context.model
    metadata["agent"] = context.agent
    metadata["commit"] = environment.commit
    self.metadata = metadata.filter { !$0.value.isEmpty }.mapValues { String($0.prefix(2000)) }
  }

  private static func short(_ value: String) -> String { String(value.prefix(200)) }
}

/// One send, built when the person taps Send: every retry repeats these bytes
/// under the same key, so the server never makes a second issue.
nonisolated struct FeedbackRequest: Equatable, Sendable {
  var idempotencyKey: String
  var boundary: String
  var body: Data

  init(payload: FeedbackPayload, images: [Data], id: UUID) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let json = try encoder.encode(payload)
    let key = id.uuidString.lowercased()
    let boundary = "opencode-feedback-\(key)"
    idempotencyKey = key
    self.boundary = boundary
    var body = Data()
    func part(_ headers: String, _ content: Data) {
      body.append(Data("--\(boundary)\r\n\(headers)\r\n\r\n".utf8))
      body.append(content)
      body.append(Data("\r\n".utf8))
    }
    part("Content-Disposition: form-data; name=\"payload\"\r\nContent-Type: application/json", json)
    for (index, image) in images.prefix(FeedbackConfiguration.maxImages).enumerated() {
      part(
        "Content-Disposition: form-data; name=\"screenshot\"; filename=\"screenshot-\(index + 1).jpg\"\r\nContent-Type: image/jpeg",
        image
      )
    }
    body.append(Data("--\(boundary)--\r\n".utf8))
    self.body = body
  }

  func urlRequest(key: String) -> URLRequest {
    var request = URLRequest(url: FeedbackConfiguration.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    request.httpMethod = "POST"
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
    request.httpBody = body
    return request
  }
}

nonisolated struct FeedbackReceipt: Decodable, Equatable, Sendable {
  var number: Int
  var email: String

  /// The team's first reply sends one email asking to confirm the address.
  var emailPending: Bool { email == "pending" }
}

/// Why a send ended without a receipt, in words for the person.
nonisolated enum FeedbackFailure: Error, Equatable, Sendable {
  case offline, tooLarge, badImage, rateLimited, unavailable, rejected, server

  var message: String {
    switch self {
    case .offline: "Couldn’t reach the feedback service. Check your connection and try again."
    case .tooLarge: "An image is too large to send. Remove one and try again."
    case .badImage: "One of the images couldn’t be read. Remove it and try again."
    case .rateLimited: "Too much feedback was sent in a short time. Try again later."
    case .unavailable: "Feedback is unavailable right now."
    case .rejected: "The feedback service didn’t accept this. Check the email address and try again."
    case .server: "The feedback service had a problem. Try again in a moment."
    }
  }
}
