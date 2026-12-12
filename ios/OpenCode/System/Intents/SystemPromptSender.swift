import Dependencies
import Foundation
import Sharing

/// Ask OpenCode's work, done in the background without the app's store: it
/// resolves the target from the published `SessionDirectory` and the saved
/// server's credentials, then sends like a voice delegation does.
nonisolated enum SystemPromptSender {
  struct Sent: Equatable, Sendable {
    var sessionTitle: String
    var delivery: OpenCodeDelivery
    /// Created for this message, in the project named by `sessionTitle`.
    var isNewSession = false

    /// What Siri says once it's sent.
    var confirmation: String {
      if isNewSession { return "Started a new session in \(sessionTitle)" }
      return delivery == .queue ? "Queued for “\(sessionTitle)”" : "Sent to “\(sessionTitle)”"
    }
  }

  struct Failure: Error, Equatable, LocalizedError {
    var message: String
    var errorDescription: String? { message }

    static let noServer = Self(message: "Open OpenCode and connect to a server first.")
    static let noProject = Self(message: "Open OpenCode and start a session first.")
    static let emptyMessage = Self(message: "There’s nothing to send.")
  }

  /// `target` is a `SessionEntity` ID; nil means Last Viewed Session.
  static func send(
    _ text: String,
    to target: String?,
    delivery: OpenCodeDelivery,
    directory: SessionDirectory?,
    servers: [OpenCodeServer],
    client: OpenCodeClient
  ) async throws -> Sent {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw Failure.emptyMessage }
    let scoped = target.flatMap(ScopedID.init)
    guard let key = scoped?.serverKey ?? directory?.currentServerKey,
          let server = servers.first(where: { SessionDirectory.serverKey(for: $0.persistenceID) == key })
    else { throw Failure.noServer }
    let entry = directory?.servers[key]

    var session: (id: String, title: String)?
    if let scoped {
      session = (scoped.id, entry?.session(scoped.id)?.title ?? "your session")
    } else if target != SessionEntity.newSessionID, let last = entry?.lastViewed {
      session = (last.id, last.title)
    }
    // New Session, or Last Viewed with nothing viewed yet.
    let project = session == nil ? entry?.projects.first : nil
    if session == nil, project == nil { throw Failure.noProject }
    let title = project?.name ?? session?.title ?? ""
    do throws(OpenCodeClientError) {
      // Creating and sending share one budget, like a voice tool's steps.
      try await RetryBudget(VoiceDelegatorWorkspace.Latency.standard.total).scope { () throws(OpenCodeClientError) in
        var sessionID = session?.id ?? ""
        if let project {
          sessionID = try await client.createSession(server, project.directory, ServerID.newSessionID()).id
        }
        _ = try await client.sendPromptConfirming(server, sessionID, text, delivery)
      }
    } catch {
      throw Failure(message: "Couldn’t send to OpenCode. \(error.message)")
    }
    return Sent(sessionTitle: title, delivery: delivery, isNewSession: project != nil)
  }

  /// The live directory, saved servers and client.
  @MainActor
  static func send(_ text: String, to target: String?, delivery: OpenCodeDelivery) async throws -> Sent {
    @Dependency(\.openCodeClient) var client
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    return try await send(
      text, to: target, delivery: delivery,
      directory: SessionDirectory.load(),
      servers: savedServers + [savedServer].compactMap { $0 },
      client: client
    )
  }
}
