import ComposableArchitecture
import Foundation
import Intents

/// The app's side of the share extension handoff (see ShareHandoff.swift).
nonisolated struct ShareInboxClient: Sendable {
  /// Removes and returns every pending share, oldest first.
  var consume: @Sendable () async -> [ReceivedShare]
  /// Publishes the sessions the share sheet offers: builds them off the
  /// main actor and writes only what changed.
  var publishTargets: @Sendable (ShareTargetsPublication) -> Void
  /// Shares the current server's credentials with the share sheet, so it
  /// can send. `keepsCallback` keeps the server's last callback when this
  /// one has none (it isn't known yet); otherwise a nil callback clears it
  /// (notifications are off).
  var publishCredentials: @Sendable (_ credentials: ShareCredentials, _ keepsCallback: Bool) -> Void
  /// Forgets published sessions and credentials for a server that is no
  /// longer saved.
  var removeTargets: @Sendable (_ serverID: String) -> Void
  /// Offers a session in the Share Sheet's suggestions (`ShareSuggestion`).
  var donateSuggestion: @Sendable (_ serverID: String, _ sessionID: String, _ title: String) -> Void = { _, _, _ in }
  /// Takes deleted sessions out of the suggestions.
  var removeSuggestions: @Sendable (_ serverID: String, _ sessionIDs: [String]) -> Void = { _, _ in }
}

nonisolated private let targetsQueue = DispatchQueue(label: "ai.opencode.share-targets", qos: .utility)

nonisolated extension ShareInboxClient: DependencyKey {
  static let liveValue = Self.live(credentials: .live)

  /// One serial `queue` for every write and removal, so they land in order,
  /// and keychain reads stay off the main thread.
  static func live(credentials store: ShareCredentialStore, queue: DispatchQueue? = nil, targetsURL: URL? = nil) -> Self {
    let queue = queue ?? targetsQueue
    // Only this client writes the file: leaving the app republishes
    // targets that are usually the ones already there.
    let written = LockIsolated<ShareTargets?>(nil)
    return Self(
      consume: {
        ShareHandoffStore.live?.consumeAll(now: Date(), filesDirectory: ComposerFileStaging.directory) ?? []
      },
      publishTargets: { publication in
        queue.async {
          // A run's activity that moves nothing in the drawer builds the same targets.
          let targets = publication.targets()
          guard written.value != targets else { return }
          guard targets.write(to: targetsURL ?? ShareTargets.fileURL) else { return AppLog.app.error("Couldn’t write share targets") }
          written.setValue(targets)
        }
      },
      publishCredentials: { credentials, keepsCallback in
        queue.async { ShareCredentials.publish(credentials, to: store, keepsCallback: keepsCallback) }
      },
      removeTargets: { serverID in
        queue.async {
          if store.load()?.serverID == serverID { store.remove() }
          let url = targetsURL ?? ShareTargets.fileURL
          guard ShareTargets.load(from: url)?.serverID == serverID else { return }
          ShareTargets.remove(at: url)
          written.setValue(nil)
        }
        // Suggestions can't be found by server; they come back as sessions open.
        Task.detached(priority: .utility) { try? await INInteraction.deleteAll() }
      },
      donateSuggestion: { serverID, sessionID, title in
        Task.detached(priority: .utility) {
          await ShareSuggestion.donate(serverKey: ShareConversation.serverKey(for: serverID), sessionID: sessionID, title: title)
        }
      },
      removeSuggestions: { serverID, sessionIDs in
        Task.detached(priority: .utility) {
          await ShareSuggestion.remove(serverKey: ShareConversation.serverKey(for: serverID), sessionIDs: sessionIDs)
        }
      }
    )
  }

  static let testValue = Self(
    consume: { [] },
    publishTargets: { _ in },
    publishCredentials: { _, _ in },
    removeTargets: { _ in }
  )
}

nonisolated extension ShareCredentials {
  /// Writes `credentials` unless the item already holds them. With
  /// `keepsCallback` and no callback, the server's last one stays.
  static func publish(_ credentials: ShareCredentials, to store: ShareCredentialStore, keepsCallback: Bool = true) {
    let stored = store.load()
    var credentials = credentials
    if keepsCallback, credentials.callbackURL == nil, let stored, stored.serverID == credentials.serverID {
      credentials.callbackURL = stored.callbackURL
    }
    guard stored != credentials else { return }
    store.save(credentials)
  }
}

nonisolated extension DependencyValues {
  var shareInbox: ShareInboxClient {
    get { self[ShareInboxClient.self] }
    set { self[ShareInboxClient.self] = newValue }
  }
}

/// What a share adds to one composer.
nonisolated struct SharedComposerDraft: Equatable, Sendable {
  var text = ""
  var attachments: [OpenCodeOutgoingAttachment] = []
  /// Staged non-image files; they upload once the composer absorbs them.
  var files: [ComposerStagedFile] = []
  /// Composer files parked when leaving a session in-process.
  var parkedFiles: [ComposerFileAttachment] = []
  var location: SharedLocation?
  var chips: [ComposerAutocompleteChip] = []
  /// Where a New Session draft should start.
  var projectID: String?
  /// Continue in OpenCode: the composer takes the keyboard when it opens.
  var focusesComposer = false
  /// Send Later: sent as soon as the composer has it (unless something was
  /// already typed there), under the share sheet's message ID when it tried.
  var send: Send?

  struct Send: Equatable, Sendable {
    var messageID: String?
    /// A New Session the share sheet may already have created.
    var sessionID: String?
  }

  init(
    text: String = "",
    attachments: [OpenCodeOutgoingAttachment] = [],
    files: [ComposerStagedFile] = [],
    parkedFiles: [ComposerFileAttachment] = [],
    location: SharedLocation? = nil,
    chips: [ComposerAutocompleteChip] = [],
    projectID: String? = nil
  ) {
    self.text = text
    self.attachments = attachments
    self.files = files
    self.parkedFiles = parkedFiles
    self.location = location
    self.chips = chips
    self.projectID = projectID
  }

  init(_ share: ReceivedShare, projectID: String?) {
    text = share.handoff.text.trimmingCharacters(in: .whitespacesAndNewlines)
    attachments = share.images.map { OpenCodeOutgoingAttachment(id: $0.id, data: $0.data, mime: $0.mime) }
    files = share.files
    self.projectID = projectID
    switch share.handoff.resolvedDelivery {
    case .draft: break
    case .openInComposer: focusesComposer = true
    case .send: send = Send(messageID: share.handoff.messageID, sessionID: share.handoff.newSessionID)
    }
  }

  mutating func append(_ other: Self) {
    // Shares for one composer join into one message. Send Later shares
    // still send (without the IDs either tried: they're one message now),
    // but never with a draft that waited beside them, which stays a draft
    // with the keyboard up.
    let wasEmpty = isEmpty
    let sending = send != nil || other.send != nil
    let allSend = (wasEmpty || send != nil) && (other.isEmpty || other.send != nil)
    text = Self.joined(text, other.text)
    attachments.append(contentsOf: other.attachments)
    files.append(contentsOf: other.files)
    parkedFiles.append(contentsOf: other.parkedFiles)
    location = other.location ?? location
    chips.appendUnique(other.chips)
    projectID = other.projectID ?? projectID
    focusesComposer = focusesComposer || other.focusesComposer
    send = !sending || !allSend ? nil : wasEmpty ? other.send : Send()
    if sending, send == nil { focusesComposer = true }
  }

  var isEmpty: Bool {
    text.isEmpty && attachments.isEmpty && files.isEmpty && parkedFiles.isEmpty && location == nil
  }

  static func joined(_ first: String, _ second: String) -> String {
    if first.isEmpty { return second }
    if second.isEmpty { return first }
    return first + "\n\n" + second
  }
}

nonisolated private extension [ComposerAutocompleteChip] {
  mutating func appendUnique(_ other: [ComposerAutocompleteChip]) {
    for chip in other where !contains(where: { $0.id == chip.id }) {
      append(chip)
    }
  }
}

nonisolated enum SharedDraftTarget: Hashable, Sendable {
  case session(String)
  case newSession

  init(sessionID: String?) {
    self = sessionID.map(Self.session) ?? .newSession
  }

  var sessionID: String? {
    switch self {
    case let .session(id): id
    case .newSession: nil
    }
  }
}

extension SessionFeature.State {
  /// Shared text follows whatever is already typed; images join the tray.
  /// Files join as uploads that `queuedUploadsStarted` sets going.
  mutating func absorb(_ shared: SharedComposerDraft) {
    // Send Later sends only what it brought: a composer already holding
    // words, files or a recording keeps the share as a draft beside them.
    let composerWasEmpty = !hasPromptContent && !hasLiveDictation && parkedComposer == nil
    let newFiles = shared.parkedFiles.map { file -> ComposerFileAttachment in
      guard file.isUploading else { return file }
      var interrupted = file
      interrupted.status = .failed("Couldn’t upload")
      return interrupted
    } + shared.files.map { ComposerFileAttachment($0) }
    if var parked = parkedComposer {
      // The bar answers a request: what was shared waits with the message.
      parked.text = SharedComposerDraft.joined(parked.text, shared.text)
      parked.attachments.append(contentsOf: shared.attachments)
      parked.files.append(contentsOf: newFiles)
      parked.location = shared.location ?? parked.location
      parked.chips.appendUnique(shared.chips)
      parkedComposer = parked
    } else {
      if hasLiveDictation {
        rebaseDictation(onto: SharedComposerDraft.joined(composerWithoutDictation.text, shared.text))
      } else {
        draft = SharedComposerDraft.joined(draft, shared.text)
      }
      pendingAttachments.append(contentsOf: shared.attachments)
      pendingFiles.append(contentsOf: newFiles)
      pendingLocation = shared.location ?? pendingLocation
      autocomplete.chips.appendUnique(shared.chips)
    }
    clearEditedUndoDraft()
    unstartedUploadIDs.append(contentsOf: shared.files.map(\.id))
    if shared.focusesComposer || (shared.send != nil && !composerWasEmpty) { composerFocusRequest += 1 }
    if let send = shared.send, composerWasEmpty { sharedSend = send }
  }
}

extension HomeFeature.State {
  /// A deleted session's items start a new session in the same project.
  func resolvedShareTarget(_ target: ShareHandoff.Target) -> (target: SharedDraftTarget, projectID: String?) {
    switch target {
    case let .session(id, projectID):
      sessions.contains(where: { $0.id == id }) ? (.session(id), nil) : (.newSession, projectID)
    case let .newSession(projectID):
      (.newSession, projectID)
    }
  }

  /// What the share sheet offers (`targets()`), and its cheap change-detection
  /// key: arrays compare by COW buffer identity first so routine actions
  /// short-circuit in O(1), and ignore `viewedMilliseconds` /
  /// `idleMilliseconds` mutations during Catch Up.
  var shareTargetsPublication: ShareTargetsPublication {
    ShareTargetsPublication(
      hasConnected: hasConnected,
      server: server,
      sessions: sessions,
      projects: projects,
      pinnedSessionKeys: pinnedSessionKeys,
      lastViewedSessionID: catchUp == nil ? sessionDetail?.session?.id : (catchUp?.returnSessionID ?? lastViewedSessionIDs[server.persistenceID]),
      draftProject: catchUp == nil && sessionDetail?.isDraft == true ? sessionDetail?.draftProject : nil
    )
  }
}

nonisolated struct ShareTargetsPublication: Equatable, Sendable {
  var hasConnected: Bool
  /// The server itself, not its derived ID and name: both are built from
  /// its addresses, which costs more than comparing it.
  var server: OpenCodeServer
  var sessions: [OpenCodeSession]
  var projects: [OpenCodeProject]
  var pinnedSessionKeys: [String]
  var lastViewedSessionID: String?
  var draftProject: OpenCodeProject?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hasConnected == rhs.hasConnected
      && (lhs.server == rhs.server
        || (lhs.server.persistenceID == rhs.server.persistenceID && lhs.server.displayName == rhs.server.displayName))
      && lhs.lastViewedSessionID == rhs.lastViewedSessionID
      && lhs.draftProject == rhs.draftProject
      && lhs.pinnedSessionKeys == rhs.pinnedSessionKeys
      && lhs.projects == rhs.projects
      && lhs.sessions.hasSameDirectoryMetadata(as: rhs.sessions)
  }

  /// Pinned and recent sessions in drawer order, without the drawer's search.
  func targets() -> ShareTargets {
    let projectsByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    func target(_ session: OpenCodeSession) -> ShareTargets.Session {
      .init(
        id: session.id,
        title: session.title,
        projectID: session.projectID,
        projectName: projectsByID[session.projectID]?.name ?? URL(filePath: session.directory).lastPathComponent,
        directory: session.directory
      )
    }
    let serverID = server.persistenceID
    func sessionKey(_ id: String) -> String { "\(serverID)|\(id)" }
    let sessions = sessions.filter { !$0.isArchived }
    let keys = pinnedSessionKeys
    let pinnedSet = keys.isEmpty ? Set<String>() : Set(keys)
    let indexed = pinnedSet.isEmpty ? [:] : Dictionary(sessions.map { (sessionKey($0.id), $0) }, uniquingKeysWith: { first, _ in first })
    let pinned = keys.compactMap { indexed[$0] }
    let recents = (pinnedSet.isEmpty ? sessions : sessions.filter { !pinnedSet.contains(sessionKey($0.id)) })
      .sorted { $0.updatedAt > $1.updatedAt }
      .prefix(ShareTargets.maximumRecents)
    let sortedProjects = projects.byRecency(of: sessions)
    var offered: [ShareTargets.Project] = []
    for project in [draftProject].compactMap({ $0 }) + sortedProjects
    where !offered.contains(where: { $0.id == project.id }) && offered.count < ShareTargets.maximumProjects {
      offered.append(.init(id: project.id, name: project.name, directory: project.directory))
    }
    return ShareTargets(
      serverID: serverID,
      serverName: server.displayName,
      lastViewedSessionID: lastViewedSessionID,
      newSessionProject: offered.first,
      pinned: pinned.map(target),
      recents: recents.map(target),
      projects: offered
    )
  }
}
