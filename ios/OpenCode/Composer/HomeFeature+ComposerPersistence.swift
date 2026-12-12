import ComposableArchitecture
import Dependencies
import Foundation
import Synchronization

extension HomeFeature {
  func flushPersistedComposer(_ state: State) -> Effect<Action> {
    if let detail = state.sessionDetail, state.catchUp == nil, detail.readsOnView {
      let current = detail.persistedComposerWatch
      let composer = detail.sessionComposer
      if !composer.isEmpty {
        composerPersistence.scheduleDraft(current.serverID, current.sessionID, current.project, composer)
      }
    }
    for child in state.subagentStack where child.readsOnView {
      let current = child.persistedComposerWatch
      let composer = child.sessionComposer
      if !composer.isEmpty {
        composerPersistence.scheduleDraft(current.serverID, current.sessionID, current.project, composer)
      }
    }
    let persistence = composerPersistence
    return .run { _ in await persistence.flush() }
  }
}

extension HomeFeature.State {
  struct SharedDrafts: Sendable {
    var serverID: String
    var projects: [OpenCodeProject]
    var liveTargets: Set<SharedDraftTarget>

    var isEmpty: Bool {
      @Dependency(\.composerPersistence) var composerPersistence
      return composerPersistence.sharedDrafts(serverID).isEmpty
    }

    var keys: Dictionary<SharedDraftTarget, SharedComposerDraft>.Keys {
      @Dependency(\.composerPersistence) var composerPersistence
      return composerPersistence.sharedDrafts(serverID).keys
    }

    subscript(target: SharedDraftTarget) -> SharedComposerDraft? {
      get {
        @Dependency(\.composerPersistence) var composerPersistence
        return composerPersistence.sharedDraft(serverID, target.sessionID)
          ?? (liveTargets.contains(target)
            ? nil
            : composerPersistence.loadDraft(serverID, target.sessionID).map(SharedComposerDraft.init(restored:)))
      }
      set {
        @Dependency(\.composerPersistence) var composerPersistence
        let project = target == .newSession
          ? newValue?.projectID.flatMap { id in projects.first(where: { $0.id == id }) }
          : nil
        composerPersistence.setSharedDraft(serverID, target.sessionID, project, newValue)
      }
    }

    subscript(
      target: SharedDraftTarget,
      default defaultValue: @autoclosure () -> SharedComposerDraft
    ) -> SharedComposerDraft {
      get {
        @Dependency(\.composerPersistence) var composerPersistence
        let existing = composerPersistence.sharedDraftForAppend(
          serverID,
          target.sessionID,
          liveTargets.contains(target)
        )
        return existing.isEmpty ? defaultValue() : existing
      }
      set {
        self[target] = newValue
      }
    }

    mutating func removeValue(forKey target: SharedDraftTarget) -> SharedComposerDraft? {
      @Dependency(\.composerPersistence) var composerPersistence
      return composerPersistence.takeSharedDraft(serverID, target.sessionID)
    }
  }

  private var liveComposerTargets: Set<SharedDraftTarget> {
    var targets = Set<SharedDraftTarget>()
    if catchUp == nil, let detail = sessionDetail, detail.readsOnView, !detail.sessionComposer.isEmpty {
      targets.insert(SharedDraftTarget(sessionID: detail.session?.id))
    }
    for child in subagentStack where child.readsOnView && !child.sessionComposer.isEmpty {
      targets.insert(SharedDraftTarget(sessionID: child.session?.id))
    }
    if let catchUp, !catchUp.returnComposer.isEmpty {
      targets.insert(SharedDraftTarget(sessionID: catchUp.composerTargetSessionID))
    }
    return targets
  }

  var sharedDrafts: SharedDrafts {
    get {
      SharedDrafts(
        serverID: server.persistenceID,
        projects: projects,
        liveTargets: liveComposerTargets
      )
    }
    set {}
  }

  mutating func parkPersistedDraft(_ composer: SessionFeature.State.DraftState, for sessionID: String?) {
    @Dependency(\.composerPersistence) var composerPersistence
    let project = sessionID == nil ? sessionDetail?.draftProject : nil
    composerPersistence.parkDraft(server.persistenceID, sessionID, project, composer)
  }

  mutating func syncAbsorbedDraft(for detail: SessionFeature.State) {
    guard catchUp == nil, detail.readsOnView else { return }
    @Dependency(\.composerPersistence) var composerPersistence
    let composer = detail.sessionComposer
    if composer.isEmpty {
      composerPersistence.clearDraft(server.persistenceID, detail.session?.id, false)
    } else {
      composerPersistence.scheduleDraft(
        server.persistenceID,
        detail.session?.id,
        detail.session == nil ? detail.draftProject : nil,
        composer
      )
    }
  }

  mutating func syncOutgoingDetailDraft(targetIsDraft: Bool = false) {
    guard catchUp == nil,
          let old = sessionDetail,
          old.readsOnView,
          old.carriedDictation == nil else {
      return
    }
    @Dependency(\.composerPersistence) var composerPersistence
    if targetIsDraft, old.isDraft {
      composerPersistence.clearDraft(server.persistenceID, nil, false)
      return
    }
    guard !old.sessionComposer.isEmpty else { return }
    if composerPersistence.sharedDraft(server.persistenceID, old.session?.id) != nil {
      parkPersistedDraft(old.sessionComposer, for: old.session?.id)
    } else {
      syncAbsorbedDraft(for: old)
    }
  }

  mutating func promoteCatchUpDetail() {
    guard var detail = sessionDetail else { return }
    let wasCatchUpCard = !detail.readsOnView
    detail.readsOnView = true
    guard wasCatchUpCard else {
      sessionDetail = detail
      return
    }
    let cardComposer = detail.sessionComposer
    let key = SharedDraftTarget(sessionID: detail.session?.id)
    @Dependency(\.composerPersistence) var composerPersistence
    for (memberID, draft) in detail.catchUpFamilyDrafts where !draft.isEmpty && memberID != detail.session?.id {
      let memberKey = SharedDraftTarget(sessionID: memberID)
      let waiting = sharedDrafts.removeValue(forKey: memberKey)
      let persisted = waiting == nil ? composerPersistence.loadDraft(server.persistenceID, memberID) : nil
      if let waiting {
        var merged = SessionFeature.State(server: server, draftProject: nil, projects: projects)
        merged.absorb(waiting)
        merged.absorb(SharedComposerDraft(composer: draft))
        composerPersistence.scheduleDraft(server.persistenceID, memberID, nil, merged.sessionComposer)
      } else if let persisted {
        var merged = SessionFeature.State(server: server, draftProject: nil, projects: projects)
        merged.applyPersistedDraft(persisted)
        merged.absorb(SharedComposerDraft(composer: draft))
        composerPersistence.scheduleDraft(server.persistenceID, memberID, nil, merged.sessionComposer)
      } else {
        composerPersistence.scheduleDraft(server.persistenceID, memberID, nil, draft)
      }
    }
    detail.catchUpFamilyDrafts.removeAll()
    let waiting = sharedDrafts.removeValue(forKey: key)
    let persisted = waiting == nil ? composerPersistence.loadDraft(server.persistenceID, detail.session?.id) : nil
    if let waiting {
      detail.setSessionComposer(.init())
      detail.absorb(waiting)
      if !cardComposer.isEmpty {
        detail.absorb(SharedComposerDraft(composer: cardComposer))
      }
    } else if let persisted {
      detail.setSessionComposer(.init())
      detail.applyPersistedDraft(persisted)
      if !cardComposer.isEmpty {
        detail.absorb(SharedComposerDraft(composer: cardComposer))
      }
    }
    sessionDetail = detail
    syncAbsorbedDraft(for: detail)
  }

  mutating func restorePersistedDraft(into detail: inout SessionFeature.State, preservesExplicitProject: Bool = false) {
    guard catchUp == nil, detail.readsOnView else { return }
    restorePersistedPick(into: &detail)
    @Dependency(\.composerPersistence) var composerPersistence
    @Dependency(\.promptOutbox) var promptOutbox
    if detail.session == nil {
      let outboxEntries = composerPersistence.loadOutbox(server.persistenceID, nil)
      if let entry = outboxEntries.first {
        let alreadyInOutbox = promptOutbox.contains(entry.pending.messageID)
        if !alreadyInOutbox,
           let created = entry.createdSession {
          if !sessions.contains(where: { $0.id == created.id }) {
            sessions.insert(created, at: 0)
          }
          $lastViewedSessionIDs.withLock { $0[server.persistenceID] = created.id }
          detail.draftBecameSessionID = created.id
          detail.session = created
          detail.familySessions = [created]
          detail.familyRootID = created.id
          detail.outboxDraftID = nil
          composerPersistence.promoteDraftOutboxToSession(server.persistenceID, entry.draftID, created.id)
          if let nilDraft = composerPersistence.loadDraft(server.persistenceID, nil) {
            composerPersistence.clearDraft(server.persistenceID, nil, false)
            if composerPersistence.loadDraft(server.persistenceID, created.id) == nil {
              composerPersistence.scheduleDraft(server.persistenceID, created.id, nil, nilDraft.draft)
            }
          }
        } else if !preservesExplicitProject, let directory = entry.directory, !directory.isEmpty {
          detail.draftProject = OpenCodeProject.folder(directory, among: detail.projects)
        }
      }
    }
    guard detail.sessionComposer.isEmpty else { return }
    guard composerPersistence.sharedDraft(server.persistenceID, detail.session?.id) == nil else { return }
    guard let restored = composerPersistence.loadDraft(server.persistenceID, detail.session?.id) else { return }
    let explicitProject = detail.draftProject
    detail.applyPersistedDraft(restored)
    if preservesExplicitProject, let explicitProject {
      detail.draftProject = explicitProject
    }
  }

  mutating func purgePersistedComposer(sessionID: String) {
    @Dependency(\.composerPersistence) var composerPersistence
    composerPersistence.removeSession(server.persistenceID, sessionID)
  }
}
