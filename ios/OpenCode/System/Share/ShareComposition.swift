import Foundation

/// The share sheet's decisions, kept apart from its views so the app's tests
/// cover them: which session it opens on, what a send asks the server for,
/// what a failure offers, and what it leaves for the app.
nonisolated enum ShareComposition {
  /// Send → Sent → close, so it reads as one motion and never flashes.
  enum SendMotion {
    /// The spinner shows at least this long, so a fast send never flashes
    /// it for a frame.
    static let minimumSending: Duration = .milliseconds(180)
    /// From the checkmark to `completeRequest`: long enough to see it land.
    static let closeDelay: Duration = .milliseconds(280)
    /// The checkmark's pop.
    static let popScale: CGFloat = 1.12

    /// How much longer the spinner stays after a send took `elapsed`.
    static func remainingSending(after elapsed: Duration) -> Duration {
      max(.zero, minimumSending - elapsed)
    }
  }

  /// The app's motion roles (`Motion`, `docs/motion.md`) at their default
  /// values, for the share sheet. The extension can't compile `Motion`: its
  /// values are tunables read through `TuningStore`, which it doesn't link.
  /// `ShareCompositionTests` holds every value here to the role's default,
  /// so retuning a role's default without this copy fails the tests.
  enum Roles {
    struct RoleSpring: Equatable, Sendable {
      var duration: Double
      var bounce: Double
    }

    /// `Motion.press` going down: an ease out.
    static let pressDuration = 0.10
    static let pressScale: CGFloat = 0.97
    /// What a pressed control dims to under Reduce Motion (`MotionPress.reducedOpacity`).
    static let pressReducedOpacity: CGFloat = 0.72
    static let microIn = RoleSpring(duration: 0.26, bounce: 0.15)
    static let microOut = RoleSpring(duration: 0.18, bounce: 0)
    static let layout = RoleSpring(duration: 0.34, bounce: 0)
    /// `Motion.swap`: eases in and out.
    static let swapInDuration = 0.22
    static let swapOutDuration = 0.14
    static let swapScale: CGFloat = 0.96
    static let blurSubtle: CGFloat = 3
    /// `Motion.reduced`: every role under Reduce Motion, an ease in and out.
    static let reducedDuration = 0.20
    /// `Motion.sweepPeriod`; a small spinner turns in half of it.
    static let sweepPeriod = 1.60
  }

  enum Destination: Equatable, Sendable {
    case session(ShareTargets.Session)
    case newSession(ShareTargets.Project)

    var title: String {
      switch self {
      case let .session(session): session.title
      case .newSession: "New Session"
      }
    }

    var projectName: String {
      switch self {
      case let .session(session): session.projectName
      case let .newSession(project): project.name
      }
    }
  }

  /// A suggestion's session when it names one this server offers, else the
  /// session last viewed, else a New Session in the latest project.
  static func initialDestination(_ targets: ShareTargets, conversation: String?) -> Destination? {
    if let conversation, let named = ShareConversation.parse(conversation),
       named.serverKey == nil || named.serverKey == ShareConversation.serverKey(for: targets.serverID),
       let session = targets.sessions.first(where: { $0.id == named.sessionID }) {
      return .session(session)
    }
    if let session = targets.sessions.first(where: { $0.id == targets.lastViewedSessionID }) {
      return .session(session)
    }
    return targets.newSessionProjects.first.map(Destination.newSession)
  }

  /// The message: what was typed, then shared text and links.
  static func text(message: String, shared: [String]) -> String {
    let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
    return ([message] + shared).filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  /// What a send asks for, or nil when the sheet can't send there itself (a
  /// New Session in a project whose folder the app hasn't published).
  static func request(
    to destination: Destination,
    messageID: String,
    newSessionID: String,
    text: String,
    images: [ShareSendRequest.Image],
    files: [ComposerStagedFile],
    callbackURL: URL?
  ) -> ShareSendRequest? {
    let target: ShareSendRequest.Target
    switch destination {
    case let .session(session):
      target = .session(id: session.id, directory: session.directory)
    case let .newSession(project):
      guard let directory = project.directory else { return nil }
      target = .newSession(id: newSessionID, directory: directory)
    }
    return ShareSendRequest(
      target: target, messageID: messageID, text: text, images: images, files: files, callbackURL: callbackURL
    )
  }

  /// What the sheet says when a send didn't go, and what it offers.
  struct Problem: Equatable, Sendable {
    var message: String
    /// Worth sending again from the sheet.
    var canRetry: Bool
  }

  static func problem(_ failure: ShareSendFailure?, serverName: String) -> Problem {
    switch failure {
    case .unreachable: Problem(message: "Couldn’t reach \(serverName)", canRetry: true)
    case .tooLarge: Problem(message: "Couldn’t send files this large from here", canRetry: false)
    case .uploadsUnsupported: Problem(message: "Couldn’t upload files to \(serverName)", canRetry: false)
    case .rejected(401): Problem(message: "Couldn’t sign in to \(serverName)", canRetry: false)
    case .rejected: Problem(message: "Couldn’t send to \(serverName)", canRetry: true)
    // No credentials yet: the app shares them the next time it's opened.
    case nil: Problem(message: "Open OpenCode once to send from here", canRetry: false)
    }
  }

  /// The share as the app takes it: `.send` (Send Later, under the IDs the
  /// sheet tried when it may have reached the server) or `.openInComposer`.
  static func handoff(
    id: UUID = UUID(),
    createdAt: Date = Date(),
    targets: ShareTargets,
    destination: Destination,
    text: String,
    imageIDs: [UUID],
    files: [ComposerStagedFile],
    delivery: ShareHandoff.Delivery,
    messageID: String? = nil,
    newSessionID: String? = nil
  ) -> ShareHandoff {
    let target: ShareHandoff.Target = switch destination {
    case let .session(session): .session(id: session.id, projectID: session.projectID)
    case let .newSession(project): .newSession(projectID: project.id)
    }
    let startsSession = if case .newSession = destination { true } else { false }
    return ShareHandoff(
      id: id,
      createdAt: createdAt,
      serverID: targets.serverID,
      target: target,
      text: text,
      images: imageIDs.enumerated().map { index, id in
        .init(id: id, fileName: "image-\(index).jpg", mime: SharedImageEncoder.mime)
      },
      files: files.isEmpty ? nil : files.enumerated().map { index, file in
        .init(id: file.id, fileName: "file-\(index)", name: file.name, mime: file.mime)
      },
      delivery: delivery,
      messageID: messageID,
      newSessionID: startsSession ? newSessionID : nil
    )
  }

  /// The "sent" notification's body: the message (or what went), then a
  /// count of what came with it.
  static func notificationBody(text: String, images: Int, files: Int) -> String {
    var parts: [String] = []
    if images > 0 { parts.append(images == 1 ? "1 image" : "\(images) images") }
    if files > 0 { parts.append(files == 1 ? "1 file" : "\(files) files") }
    let first = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
    let line = first.count > 120 ? String(first.prefix(119)) + "…" : first
    return ([line].filter { !$0.isEmpty } + parts).joined(separator: " · ")
  }
}
