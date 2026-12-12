import ComposableArchitecture
import Foundation
import Observation
import Sharing
import Synchronization
import SwiftUI
import UIKit

@MainActor
extension PlaygroundFixtureEngine {
  // MARK: - OpenCodeClient Adapter

  var client: OpenCodeClient {
    OpenCodeClient(
      health: { _ in },
      redeemPairing: { _ in Self.server },
      homeSnapshot: { [weak self] _ in
        await MainActor.run {
          guard let self else {
            return OpenCodeHomeSnapshot(projects: Self.projects, sessions: [], activeSessionIDs: [])
          }
          return OpenCodeHomeSnapshot(
            projects: Self.projects,
            sessions: self.sessions,
            activeSessionIDs: self.activeSessionIDs,
            activeSessionParents: self.activeSessionParents
          )
        }
      },
      homeAttention: { [weak self] _, _, _ in
        await MainActor.run {
          guard let self else { return [] }
          let activeReqs = Set(self.pendingRequestsBySession.compactMap { key, reqs in
            (reqs.permissions.isEmpty && reqs.forms.isEmpty) ? nil : key
          })
          return self.seededAttentionIDs.union(activeReqs)
        }
      },
      searchSessions: { [weak self] _, query, limit in
        await MainActor.run {
          guard let self else { return [] }
          let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          guard !q.isEmpty else { return Array(self.sessions.prefix(limit)) }
          return Array(self.sessions.filter { $0.title.lowercased().contains(q) }.prefix(limit))
        }
      },
      transcript: { [weak self] _, sessionID, _ in
        await MainActor.run {
          self?.itemsBySession[sessionID] ?? []
        }
      },
      message: { [weak self] _, sessionID, messageID in
        await MainActor.run {
          guard let items = self?.itemsBySession[sessionID] else { return [] }
          return items.filter { $0.id == messageID || $0.id.hasPrefix(messageID + "-") }
        }
      },
      sendPrompt: { [weak self] _, sessionID, text, attachments, files, messageID, delivery in
        await MainActor.run {
          guard let self else { return }
          let isBusy = self.activeSessionIDs.contains(sessionID)
          if isBusy {
            let input = OpenCodePendingInput(
              id: messageID,
              text: text,
              delivery: delivery,
              files: files
            )
            self.pendingInputsBySession[sessionID, default: []].append(input)
            self.emit(.inputEnqueued(sessionID: sessionID, input: input))
          } else {
            let imageAttachments = attachments.filter(\.isImage).enumerated().map { idx, att in
              OpenCodeImageAttachment(id: "\(messageID)-img-\(idx)", data: att.data)
            }
            if !imageAttachments.isEmpty {
              self.itemsBySession[sessionID, default: []].append(
                .userImages(id: "\(messageID)-images", images: imageAttachments)
              )
            }
            self.itemsBySession[sessionID, default: []].append(
              .userText(id: messageID, text: text)
            )
            self.emit(.messageInvalidated(sessionID: sessionID))
          }
        }
      },
      sendDeliveredPrompt: { _, _, _, _ in "msg_pg_delivered" },
      assistantReply: { _, _, _ in "Done." },
      runReply: { _, _, _ in "Done." },
      uploadFile: { _, _, _, name in
        AsyncThrowingStream { continuation in
          continuation.yield(.finished(path: "/tmp/\(name)"))
          continuation.finish()
        }
      },
      waitForIdle: { _, _ in },
      isSessionActive: { [weak self] _, sessionID in
        await MainActor.run { self?.activeSessionIDs.contains(sessionID) ?? false }
      },
      interrupt: { [weak self] _, sessionID in
        await MainActor.run {
          guard let self else { return false }
          let wasActive = self.activeSessionIDs.remove(sessionID) != nil
          self.cancelTasks()
          if wasActive {
            self.emit(.executionEnded(sessionID: sessionID))
          }
          return wasActive
        }
      },
      createSession: { [weak self] _, directory, id in
        await MainActor.run {
          let newSession = OpenCodeSession(
            id: id ?? ServerID.newSessionID(),
            title: "New Session",
            projectID: Self.projects.first { $0.directory == directory }?.id ?? "prj_ios",
            directory: directory,
            updatedAt: .now,
            model: Self.defaultModelRef
          )
          self?.sessions.insert(newSession, at: 0)
          self?.itemsBySession[newSession.id] = []
          return newSession
        }
      },
      deleteSession: { [weak self] _, sessionID in
        await MainActor.run {
          self?.sessions.removeAll { $0.id == sessionID }
          self?.emit(.sessionDeleted(sessionID: sessionID))
        }
      },
      sessionFamily: { [weak self] _, root in
        await MainActor.run {
          let child = OpenCodeSession(
            id: Self.childSessionID,
            title: "Explore: Audit transcript row spacing",
            projectID: root.projectID,
            directory: root.directory,
            updatedAt: .now,
            parentID: root.id,
            agent: "explore"
          )
          let active = (self?.activeSessionIDs ?? []).intersection([root.id, Self.childSessionID])
          return OpenCodeSessionFamily(sessions: [root, child], activeSessionIDs: active)
        }
      },
      modelCatalog: { _, _ in Self.modelCatalog(extraProviders: Int(PickerTunables.catalogProviders.value.rounded())) },
      listDirectory: { _, path in
        OpenCodeDirectoryListing(
          directory: path ?? "/Users/me/code/open-source",
          folders: Self.projects.map(\.directory)
        )
      },
      switchModel: { [weak self] _, sessionID, model in
        await MainActor.run {
          guard let self else { return }
          if let index = self.sessions.firstIndex(where: { $0.id == sessionID }) {
            let previous = self.sessions[index].model
            self.sessions[index].model = model
            self.itemsBySession[sessionID, default: []].append(
              .modelSwitch(
                id: "msg_pg_switch_\(UUID().uuidString.prefix(6))",
                model: model,
                previous: previous,
                name: Self.modelCatalog.models.model(for: model)?.name
              )
            )
          }
        }
      },
      familyPendingRequests: { [weak self] _, sessionIDs, _ in
        await MainActor.run {
          guard let self else { return OpenCodePendingRequests(permissions: [], forms: []) }
          var permissions: [OpenCodePermissionRequest] = []
          var forms: [OpenCodeFormRequest] = []
          for id in sessionIDs {
            if let reqs = self.pendingRequestsBySession[id] {
              permissions.append(contentsOf: reqs.permissions)
              forms.append(contentsOf: reqs.forms)
            }
          }
          return OpenCodePendingRequests(permissions: permissions, forms: forms)
        }
      },
      pendingInputs: { [weak self] _, sessionID in
        await MainActor.run { self?.pendingInputsBySession[sessionID] ?? [] }
      },
      setPendingInputDelivery: { [weak self] _, sessionID, inputID, delivery in
        await MainActor.run {
          guard let self, let index = self.pendingInputsBySession[sessionID]?.firstIndex(where: { $0.id == inputID }) else { return }
          self.pendingInputsBySession[sessionID]?[index].delivery = delivery
        }
      },
      cancelPendingInput: { [weak self] _, sessionID, inputID in
        await MainActor.run {
          self?.pendingInputsBySession[sessionID]?.removeAll { $0.id == inputID }
          self?.emit(.inputCancelled(sessionID: sessionID, inputID: inputID))
        }
      },
      replyPermission: { [weak self] _, sessionID, requestID, _, _ in
        await MainActor.run {
          self?.pendingRequestsBySession[sessionID]?.permissions.removeAll { $0.id == requestID }
          self?.emit(.attentionChanged(askedSessionID: nil))
        }
      },
      replyForm: { [weak self] _, sessionID, formID, _ in
        await MainActor.run {
          self?.pendingRequestsBySession[sessionID]?.forms.removeAll { $0.id == formID }
          self?.emit(.attentionChanged(askedSessionID: nil))
        }
      },
      cancelForm: { [weak self] _, sessionID, formID, _ in
        await MainActor.run {
          self?.pendingRequestsBySession[sessionID]?.forms.removeAll { $0.id == formID }
          self?.emit(.attentionChanged(askedSessionID: nil))
        }
      },
      getSession: { [weak self] _, sessionID in
        await MainActor.run {
          if let found = self?.sessions.first(where: { $0.id == sessionID }) { return found }
          return OpenCodeSession(id: sessionID, title: "Playground Session", projectID: "prj_ios", directory: Self.directory, updatedAt: .now)
        }
      },
      notifyPluginStatus: { _ in .active },
      runningShells: { [weak self] _, _ in
        await MainActor.run { self?.shells ?? [] }
      },
      shell: { [weak self] _, _, shellID in
        await MainActor.run {
          self?.shells.first { $0.id == shellID }
            ?? OpenCodeShell(id: shellID, command: "bun test --watch", sessionID: Self.rootSessionID, status: .running)
        }
      },
      shellOutput: { [weak self] _, _, shellID, cursor, _ in
        await MainActor.run {
          let elapsed = Date.now.timeIntervalSince(self?.shellStartTime ?? .now)
          let bytes = max(512, Int(elapsed * 800) + 1024)
          let line = "$ \(shellID): streaming fixture output at 800 B/s\n"
          let repeated = String(repeating: line, count: max(1, bytes / max(1, line.count)))
          let slice = cursor < repeated.utf8.count ? String(repeated.dropFirst(cursor)) : ""
          return OpenCodeShellOutputPage(output: slice, cursor: repeated.utf8.count, size: repeated.utf8.count)
        }
      },
      stopShell: { [weak self] _, _, shellID in
        await MainActor.run {
          self?.shells.removeAll { $0.id == shellID }
          self?.emit(.shellEnded(shellID: shellID))
        }
      },
      runningJobs: { _, _ in [] },
      cancelJob: { _, _ in },
      moveToBackground: { _, _ in },
      viewSession: { _, _, _ in },
      contextUsage: { [weak self] _, _ in
        await MainActor.run { self?.contextReading ?? .empty }
      },
      renameSession: { [weak self] _, sessionID, title in
        await MainActor.run {
          let resolved = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Tuned Session Title" : title
          if let idx = self?.sessions.firstIndex(where: { $0.id == sessionID }) {
            self?.sessions[idx].title = resolved
          }
          self?.emit(.sessionRenamed(sessionID: sessionID, title: resolved))
        }
      },
      moveSession: { _, _, _ in },
      setAlwaysNotify: { _, _, _ in },
      compactSession: { [weak self] _, sessionID in
        await MainActor.run {
          self?.itemsBySession[sessionID, default: []].append(
            .compaction(id: "msg_pg_compact_\(UUID().uuidString.prefix(6))", info: OpenCodeCompaction(status: .completed, inputTokens: 120_000, outputTokens: 1_500))
          )
          self?.emit(.messageInvalidated(sessionID: sessionID))
        }
      },
      stageRevert: { [weak self] _, sessionID, messageID in
        await MainActor.run {
          if let idx = self?.sessions.firstIndex(where: { $0.id == sessionID }) {
            self?.sessions[idx].revertMessageID = messageID
          }
          self?.emit(.revertChanged(sessionID: sessionID, messageID: messageID, committed: false))
        }
      },
      clearRevert: { [weak self] _, sessionID in
        await MainActor.run {
          if let idx = self?.sessions.firstIndex(where: { $0.id == sessionID }) {
            self?.sessions[idx].revertMessageID = nil
          }
          self?.emit(.revertChanged(sessionID: sessionID, messageID: nil, committed: false))
        }
      },
      forkSession: { [weak self] _, sessionID in
        await MainActor.run {
          let fork = OpenCodeSession(
            id: "ses_pg_fork",
            title: "Transcript & Composer Tuning (fork)",
            projectID: "prj_ios",
            directory: Self.directory,
            updatedAt: .now,
            model: Self.defaultModelRef
          )
          self?.sessions.insert(fork, at: 0)
          self?.itemsBySession[fork.id] = self?.itemsBySession[sessionID] ?? []
          return fork
        }
      },
      exportSession: { _, _ in Data("{\"data\":{}}".utf8) },
      historyPage: { [weak self] _, sessionID, cursor in
        await MainActor.run {
          guard let self else { return OpenCodeTranscriptPage(items: [], next: nil) }
          let earlier = self.earlierItemsBySession[sessionID] ?? []
          let current = self.itemsBySession[sessionID] ?? []
          if cursor == nil {
            return OpenCodeTranscriptPage(items: current, next: earlier.isEmpty ? nil : "cursor_earlier_1")
          }
          return OpenCodeTranscriptPage(items: earlier, next: nil)
        }
      },
      events: { [subscribers = self.eventSubscribers, offline = self.isOfflineFlag] _ in
        AsyncThrowingStream { continuation in
          if offline.value {
            continuation.finish(throwing: URLError(.notConnectedToInternet))
            return
          }
          let id = UUID()
          subscribers.withValue { $0[id] = continuation }
          continuation.yield(.connected)
          continuation.onTermination = { _ in
            _ = subscribers.withValue { $0.removeValue(forKey: id) }
          }
        }
      }
    )
  }
}
