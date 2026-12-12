import Foundation

extension HomeFeature.State {
  mutating func pushPendingSubagent(reason: String? = nil, now: @autoclosure () -> Date = Date()) {
    guard let child = pendingSubagentPush, child.parentID == sessionDetail?.session?.id else { return }
    pendingSubagentPush = nil
    pushSubagent(child, reason: reason, now: now())
  }

  /// The call follows the screen on top, as it follows a drawer switch.
  mutating func retargetCallToTop(reason: String, now: @autoclosure () -> Date = Date()) {
    guard let voice = sessionDetail?.voice, !voice.phase.isTerminal,
          let topScreen = topDetail, let top = topScreen.session,
          voice.target.sessionID != top.id else { return }
    sessionDetail?.voice?.retarget(to: top, reason: reason, endedAt: now())
    sessionDetail?.voice?.viewing = topScreen.browser.viewing
    sessionDetail?.reconcileInvariants(targetScreen: topScreen)
  }

  /// A sheet presented by any mounted ancestor can cover the destination.
  mutating func clearSessionCovers(_ sessionID: String) {
    sessionDetail?.clearVoiceNavigationCovers()
    for id in subagentStack.ids {
      subagentStack[id: id]?.clearVoiceNavigationCovers()
    }
    syncTranscriptCover()
  }
}

private extension SessionFeature.State {
  mutating func clearVoiceNavigationCovers() {
    browser.close()
    activePicker = nil
    folderBrowser = nil
    shellOutput = nil
  }
}
