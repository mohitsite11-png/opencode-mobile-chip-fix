import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization

// MARK: - Feature Integration

extension SessionFeature {
  struct PersistedComposerWatch: Equatable {
    enum FilePhase: Equatable {
      case uploading
      case uploaded(String)
      case failed(String)
    }

    struct FileItem: Equatable {
      var id: UUID
      var phase: FilePhase

      init(_ file: ComposerFileAttachment) {
        id = file.id
        phase = switch file.status {
        case .uploading: .uploading
        case let .uploaded(path): .uploaded(path)
        case let .failed(reason): .failed(reason)
        }
      }
    }

    var serverID: String
    var sessionID: String?
    var readsOnView: Bool
    var project: OpenCodeProject?
    var text: String
    var attachments: [OpenCodeOutgoingAttachment]
    var files: [FileItem]
    var location: SharedLocation?
    var chips: [ComposerAutocompleteChip]
    var undoSnapshot: State.UndoSnapshot?
  }

  func reconcilePersistedComposer(from old: PersistedComposerWatch, in state: inout State) -> Effect<Action> {
    guard state.readsOnView else { return .none }
    let current = state.persistedComposerWatch
    let composer = state.sessionComposer
    if old.serverID == current.serverID, old.sessionID == nil, let createdID = current.sessionID {
      composerPersistence.clearDraft(current.serverID, nil, false)
      if !composer.isEmpty {
        composerPersistence.scheduleDraft(current.serverID, createdID, nil, composer)
      }
      return .none
    }
    guard old.serverID == current.serverID, old.sessionID == current.sessionID else {
      return .none
    }
    if composer.isEmpty {
      composerPersistence.clearDraft(current.serverID, current.sessionID, false)
    } else {
      composerPersistence.scheduleDraft(current.serverID, current.sessionID, current.project, composer)
    }
    return .none
  }

  func persistedDraftDirectory(for messageID: String, isRetry: Bool, in state: State) -> String? {
    guard isRetry else { return nil }
    if let dir = promptOutbox.directory(for: messageID), !dir.isEmpty {
      return dir
    }
    if let dir = composerPersistence.loadOutbox(state.server.persistenceID, nil)
      .first(where: { $0.pending.messageID == messageID })?.directory,
       !dir.isEmpty {
      return dir
    }
    return nil
  }

  func restorePersistedComposer(_ state: inout State) {
    promptOutbox.bind(composerPersistence)
    undeliveredPrompts.bind(composerPersistence)
    let serverID = state.server.persistenceID
    if state.readsOnView,
       state.sessionComposer.isEmpty,
       composerPersistence.sharedDraft(serverID, state.session?.id) == nil,
       let restored = composerPersistence.loadDraft(serverID, state.session?.id) {
      state.applyPersistedDraft(restored)
    }
    let entries = composerPersistence.loadOutbox(serverID, state.session?.id)
    guard !entries.isEmpty else { return }
    let existingMessageIDs = Self.promptIDs(in: state.items).subtracting(state.optimisticPromptIDs)
    var settledIDs = Set<String>()
    for entry in entries {
      let id = entry.pending.messageID
      if existingMessageIDs.contains(id) {
        settledIDs.insert(id)
        continue
      }
      let alreadyInOutbox = promptOutbox.contains(id)
      if state.session == nil {
        if !alreadyInOutbox,
           let created = entry.createdSession ?? entry.sessionID.map({
             OpenCodeSession(
               id: $0,
               title: "New Session",
               projectID: state.draftProject?.id ?? "",
               directory: entry.directory ?? state.draftProject?.directory ?? "",
               updatedAt: entry.updatedAt
             )
           }) {
          state.draftBecameSessionID = created.id
          state.session = created
          state.familySessions = [created]
          state.familyRootID = created.id
          state.outboxDraftID = nil
          state.pendingModel = state.currentModel
          composerPersistence.promoteDraftOutboxToSession(serverID, entry.draftID, created.id)
          if let nilDraft = composerPersistence.loadDraft(serverID, nil) {
            composerPersistence.clearDraft(serverID, nil, false)
            if composerPersistence.loadDraft(serverID, created.id) == nil {
              composerPersistence.scheduleDraft(serverID, created.id, nil, nilDraft.draft)
            }
          } else if !state.sessionComposer.isEmpty {
            composerPersistence.clearDraft(serverID, nil, false)
            composerPersistence.scheduleDraft(serverID, created.id, nil, state.sessionComposer)
          }
        } else {
          guard entry.createdSession == nil, entry.sessionID == nil else { continue }
          let draftID = entry.draftID ?? id
          if state.outboxDraftID == nil {
            state.outboxDraftID = draftID
          }
          guard state.outboxDraftID == draftID else { continue }
          if let directory = entry.directory, !directory.isEmpty {
            state.draftProject = OpenCodeProject.folder(directory, among: state.projects)
          }
        }
      } else if let currentSessionID = state.session?.id, entry.draftID != nil {
        composerPersistence.promoteDraftOutboxToSession(serverID, entry.draftID, currentSessionID)
      }
      let effectiveSessionID = state.session?.id
      if entry.isHeld {
        let existingUndelivered = undeliveredPrompts.entries(serverKey: serverID, sessionID: effectiveSessionID)
        if !existingUndelivered.contains(where: { $0.pending.messageID == id }) {
          undeliveredPrompts.keep(entry.pending, reason: "Couldn’t send message", serverKey: serverID, sessionID: effectiveSessionID)
        }
      }
      if !alreadyInOutbox {
        let job = restoredDeliveryJob(for: entry, in: state)
        promptOutbox.seedPersisted(entry, job: job)
      }
    }
    if !settledIDs.isEmpty {
      composerPersistence.settlePrompts(settledIDs)
      undeliveredPrompts.resolve(messageIDs: settledIDs)
      promptOutbox.settle(settledIDs)
    }
  }

  func restoredDeliveryJob(for entry: RestoredOutboxEntry, in state: State) -> PromptOutbox.Job {
    let target: SendTarget = if let sessionID = entry.sessionID ?? entry.createdSession?.id ?? state.session?.id {
      .existing(sessionID: sessionID)
    } else {
      .newSession(directory: entry.directory ?? state.draftProject?.directory ?? "")
    }
    return Self.deliveryJob(
      to: target,
      server: state.server,
      reconcileFirst: true,
      client: openCodeClient,
      clock: clock,
      networkPath: networkPath,
      undeliveredPrompts: undeliveredPrompts,
      sessionNotifications: sessionNotifications,
      pageReader: pageReader
    )
  }

  func syncAndFlushPersistedComposer(_ state: State) -> Effect<Action> {
    if state.readsOnView {
      let current = state.persistedComposerWatch
      let composer = state.sessionComposer
      if !composer.isEmpty {
        composerPersistence.scheduleDraft(current.serverID, current.sessionID, current.project, composer)
      }
    }
    let persistence = composerPersistence
    return .run { _ in await persistence.flush() }
  }
}

extension SessionFeature.State {
  struct FamilyDrafts: Sendable {
    var serverID: String
    var readsOnView: Bool
    var catchUpDrafts: [String: DraftState]

    subscript(sessionID: String) -> DraftState? {
      get {
        guard readsOnView else { return catchUpDrafts[sessionID] }
        @Dependency(\.composerPersistence) var composerPersistence
        guard composerPersistence.sharedDraft(serverID, sessionID) == nil else { return nil }
        return composerPersistence.loadDraft(serverID, sessionID)?.draft
      }
      set {
        guard readsOnView else {
          if let newValue, !newValue.isEmpty {
            catchUpDrafts[sessionID] = newValue
          } else {
            catchUpDrafts[sessionID] = nil
          }
          return
        }
        @Dependency(\.composerPersistence) var composerPersistence
        if let newValue, !newValue.isEmpty {
          composerPersistence.scheduleDraft(serverID, sessionID, nil, newValue)
        } else {
          composerPersistence.clearDraft(serverID, sessionID, false)
        }
      }
    }

    subscript(sessionID: String, default defaultValue: @autoclosure () -> DraftState) -> DraftState {
      get { self[sessionID] ?? defaultValue() }
      set { self[sessionID] = newValue }
    }

    var keys: [String] {
      guard readsOnView else { return Array(catchUpDrafts.keys) }
      @Dependency(\.composerPersistence) var composerPersistence
      return composerPersistence.draftSessionIDs(serverID)
    }
  }

  var familyDrafts: FamilyDrafts {
    get {
      FamilyDrafts(
        serverID: server.persistenceID,
        readsOnView: readsOnView,
        catchUpDrafts: catchUpFamilyDrafts
      )
    }
    set {
      catchUpFamilyDrafts = newValue.catchUpDrafts
    }
  }

  var persistedComposerWatch: SessionFeature.PersistedComposerWatch {
    let composer = sessionComposer
    return SessionFeature.PersistedComposerWatch(
      serverID: server.persistenceID,
      sessionID: session?.id,
      readsOnView: readsOnView,
      project: session == nil ? draftProject : nil,
      text: composer.text,
      attachments: composer.attachments,
      files: composer.files.map(SessionFeature.PersistedComposerWatch.FileItem.init),
      location: composer.location,
      chips: composer.chips,
      undoSnapshot: composer.undoSnapshot
    )
  }

  mutating func applyPersistedDraft(_ restored: RestoredComposerDraft) {
    restoreDraft(restored.draft)
    if session == nil, let project = restored.project {
      draftProject = projects.first(where: { $0.directory == project.directory }) ?? project
    }
  }
}
