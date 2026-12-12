import ComposableArchitecture
import Foundation

/// Whether a file a session named is there, so Session Media lists only
/// files that exist instead of tiles that open "File Not Found".
nonisolated enum AgentFileCheck: Equatable, Sendable {
  /// There, at `reference`: a bare name found in a subfolder resolves to its path.
  case found(AgentFileReference)
  case missing
}

nonisolated struct AgentFileCheckClient: Sendable {
  /// One read of the file's first two bytes in the session folder. A bare
  /// name that isn't at the root is looked up by its exact name and
  /// resolves only when one file has it (none or several: missing). Any
  /// other failure, the find's included, counts as found, so a slow or offline server never hides a card.
  var check: @Sendable (_ server: OpenCodeServer, _ directory: String, _ reference: AgentFileReference) async -> AgentFileCheck

  /// Checks a file in the session's own folder only: reading one outside
  /// starts a server location for its folder.
  static func checks(_ reference: AgentFileReference, directory: String?) -> Bool {
    guard reference.kind.showsCard, let target = reference.target(in: directory) else { return false }
    return AgentImagePlan.isInside(target, directory: directory)
  }

  /// A name with no folder: if it isn't at the folder's root it may be in a subfolder.
  static func isBareName(_ path: String) -> Bool {
    !path.contains("/") && !path.contains("\\") && !path.hasPrefix("~")
  }

  /// A bare name the folder's root doesn't have: the one file with that
  /// exact name, or missing for none or several. Only a 404 hides a file,
  /// so a find that fails keeps it.
  static func found(afterRootMiss reference: AgentFileReference, server: OpenCodeServer, directory: String) async -> AgentFileCheck {
    @Dependency(\.openCodeClient) var client
    guard let files = try? await client.findFiles(server, directory, reference.name, findLimit) else { return .found(reference) }
    let matches = files.filter { $0.name == reference.name }
    guard matches.count == 1, let match = matches.first else { return .missing }
    return .found(AgentFileReference(path: match.relativePath))
  }

  static let concurrentChecks = 4
  static let findLimit = 50
}

nonisolated extension AgentFileCheckClient: DependencyKey {
  static let liveValue = Self { server, directory, reference in
    guard let target = reference.target(in: directory), let request = server.fileReadRequest(target) else {
      return .found(reference)
    }
    do {
      _ = try await AgentFileLoader.probe(request, server: server)
      return .found(reference)
    } catch AgentFileError.notFound {
      guard isBareName(reference.path) else { return .missing }
    } catch {
      return .found(reference)
    }
    return await found(afterRootMiss: reference, server: server, directory: directory)
  }

  /// Inert: every file is there.
  static let testValue = Self { _, _, reference in .found(reference) }
}

nonisolated extension DependencyValues {
  var agentFileCheck: AgentFileCheckClient {
    get { self[AgentFileCheckClient.self] }
    set { self[AgentFileCheckClient.self] = newValue }
  }
}
