import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// The welcome's Paste: ordinary mistakes stay beside Paste, never the error report card.
@MainActor
struct PairingPasteTests {
  @Test
  func failedPasteSaysWhyBesidePasteWithoutTheErrorCard() async {
    let clipboard = LockIsolated<String?>(nil)
    let store = TestStore(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
      $0.pasteboard.string = { clipboard.value }
    }
    await store.send(.pastePairingCodeTapped) {
      $0.pasteError = "Your clipboard is empty"
      $0.connection = .picking
    }
    #expect(store.state.errorMessage == nil)
    clipboard.setValue("hello")
    await store.send(.pastePairingCodeTapped) {
      $0.pasteError = "That isn’t a pairing link"
    }
    clipboard.setValue("http://127.0.0.1:4096/auth/connect/abc")
    await store.send(.pastePairingCodeTapped) {
      $0.pasteError = loopbackPairingMessage
    }
    #expect(store.state.errorMessage == nil)
    await store.send(.scanPairingCodeTapped) {
      $0.pasteError = nil
      $0.isScanningPairingCode = true
    }
    await store.finish()
  }
}
