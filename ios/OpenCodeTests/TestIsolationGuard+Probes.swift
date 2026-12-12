import ComposableArchitecture
import Foundation
import Sharing
import UIKit
@testable import OpenCode

/// Every shared value, window, and responder the guard checks between tests,
/// with how to read and reset each.
extension TestIsolationGuard {
  // MARK: - Probes

  static let probes: [Probe] = [
    Probe(
      name: "UIKit.firstResponder",
      expected: "none",
      isDirty: {
        for window in currentSceneWindows() where !window.isHidden {
          if firstResponder(in: window) != nil {
            return true
          }
        }
        return false
      },
      snapshot: {
        for window in currentSceneWindows() where !window.isHidden {
          if let responder = firstResponder(in: window) {
            return String(describing: type(of: responder))
          }
        }
        return "none"
      },
      reset: {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
      }
    ),
    Probe(
      name: "UIKit.visibleTestWindows",
      expected: "none",
      isDirty: {
        let baselineIDs = baselineWindowIDs
        return !currentTestWindows(excluding: baselineIDs).isEmpty
      },
      snapshot: {
        let baselineIDs = baselineWindowIDs
        let leaked = currentTestWindows(excluding: baselineIDs)
        guard !leaked.isEmpty else { return "none" }
        let summary = leaked.map { "\(type(of: $0))(\(NSCoder.string(for: $0.frame)))" }.joined(separator: ", ")
        return "count=\(leaked.count) [\(summary)]"
      },
      reset: {
        let baselineIDs = baselineWindowIDs
        for window in currentTestWindows(excluding: baselineIDs) {
          window.endEditing(true)
          window.isHidden = true
          window.rootViewController = nil
        }
      }
    ),
    Probe(
      name: "DrawerKeyboardHold.excludesKeyboard",
      expected: "false",
      isDirty: { DrawerKeyboardHold.excludesKeyboard },
      snapshot: { String(DrawerKeyboardHold.excludesKeyboard) },
      reset: {
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: nil)
      }
    ),
    Probe(
      name: "DrawerKeyboardMonitor.shared.isHoldingKeyboard",
      expected: "false",
      isDirty: { DrawerKeyboardMonitor.shared.isHoldingKeyboard },
      snapshot: { String(DrawerKeyboardMonitor.shared.isHoldingKeyboard) },
      reset: {
        DrawerKeyboardMonitor.shared.isHoldingKeyboard = false
      }
    ),
    Probe(
      name: "DockedKeyboard.frameInScreen",
      expected: "nil",
      isDirty: {
        guard let frame = DockedKeyboard.frameInScreen else { return false }
        return !frame.isEmpty
      },
      snapshot: {
        guard let frame = DockedKeyboard.frameInScreen, !frame.isEmpty else {
          return "nil"
        }
        return NSCoder.string(for: frame)
      },
      reset: {
        NotificationCenter.default.post(
          name: UIResponder.keyboardWillChangeFrameNotification,
          object: nil,
          userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero,
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            UIResponder.keyboardAnimationCurveUserInfoKey: UIView.AnimationCurve.easeInOut.rawValue,
          ]
        )
      }
    ),
    Probe(
      name: "UIView.areAnimationsEnabled",
      expected: "true",
      isDirty: { !UIView.areAnimationsEnabled },
      snapshot: { String(UIView.areAnimationsEnabled) },
      reset: {
        UIView.setAnimationsEnabled(true)
      }
    ),
    Probe(
      name: "AnimationTimeScale.shared.scale",
      expected: "1.0",
      isDirty: { AnimationTimeScale.shared.scale != 1.0 },
      snapshot: { String(AnimationTimeScale.shared.scale) },
      reset: {
        AnimationTimeScale.shared.reset()
      }
    ),
    Probe(
      name: "TuningStore.shared",
      expected: "enabled=false,header=nil,overrides=0",
      isDirty: {
        TuningStore.shared.isEnabled
          || TuningStore.shared.labHeaderStyle != nil
          || !TuningStore.shared.overrides.isEmpty
      },
      snapshot: {
        let enabled = TuningStore.shared.isEnabled
        let header = TuningStore.shared.labHeaderStyle.map { String(describing: $0) } ?? "nil"
        let overrides = TuningStore.shared.overrides.count
        return "enabled=\(enabled),header=\(header),overrides=\(overrides)"
      },
      reset: {
        TuningStore.shared.setEnabled(false)
        TuningStore.shared.setLabHeaderStyle(nil)
        TuningStore.shared.resetAll()
      }
    ),
    Probe(
      name: "DiagnosticsRecorder.shared.isEnabled",
      expected: "false",
      isDirty: { DiagnosticsRecorder.shared.isEnabled },
      snapshot: { String(DiagnosticsRecorder.shared.isEnabled) },
      reset: {
        DiagnosticsRecorder.shared.setEnabled(false)
        DiagnosticsRecorder.shared.clear()
      }
    ),
    Probe(
      name: "VoiceAudioLevels.shared",
      expected: "muted=false,user=0.0,assistant=0.0",
      isDirty: {
        guard !VoiceAudioLevels.shared.isMuted else { return true }
        let levels = VoiceAudioLevels.shared.snapshot()
        return levels.user != 0 || levels.assistant != 0
      },
      snapshot: {
        let levels = VoiceAudioLevels.shared.snapshot()
        return "muted=\(VoiceAudioLevels.shared.isMuted),user=\(levels.user),assistant=\(levels.assistant)"
      },
      reset: {
        VoiceAudioLevels.shared.reset()
      }
    ),
    Probe(
      name: "VoiceCallSounds.shared.activeClock",
      expected: "connecting=false,live=false",
      isDirty: {
        VoiceCallSounds.shared.stageElapsed(for: .connecting) != nil
          || VoiceCallSounds.shared.stageElapsed(for: .live) != nil
      },
      snapshot: {
        let connecting = VoiceCallSounds.shared.stageElapsed(for: .connecting) != nil
        let live = VoiceCallSounds.shared.stageElapsed(for: .live) != nil
        return "connecting=\(connecting),live=\(live)"
      },
      reset: {
        let id = UUID()
        VoiceCallSounds.shared.startCallClock(id: id) { _ in }
        _ = VoiceCallSounds.shared.endCallClock(id: id, playEndCue: false)
        VoiceCallSounds.shared.cancelPendingStart(began: ContinuousClock.now + .seconds(60))
      }
    ),
    Probe(
      name: "TestNetworkBlock.activeMockHosts",
      expected: "none",
      isDirty: { !TestNetworkBlock.registeredMockHosts().isEmpty },
      snapshot: {
        let hosts = TestNetworkBlock.registeredMockHosts()
        return hosts.isEmpty ? "none" : hosts.sorted().joined(separator: ",")
      },
      reset: {
        TestNetworkBlock.clearMockHosts()
      }
    ),
    sharedSetProbe(
      "Shared.uploadUnsupportedServerIDs",
      key: .uploadUnsupportedServerIDs,
      storageKind: .inMemoryStorage
    ),
    sharedSetProbe("Shared.pinnedSessionKeys", key: .pinnedSessionKeys),
    sharedSetProbe("Shared.mutedSessionKeys", key: .mutedSessionKeys),
    sharedSetProbe("Shared.hiddenSessionKeys", key: .hiddenSessionKeys),
    sharedSetProbe("Shared.manuallyUnreadSessionKeys", key: .manuallyUnreadSessionKeys),
    sharedSetProbe("Shared.favoriteModelIDs", key: .favoriteModelIDs),
    sharedProbe(
      "Shared.modelVisibilityByServer",
      key: .modelVisibilityByServer,
      storageKind: .fileStorage,
      expected: "[:]",
      initial: [:]
    ) { value in
      value.isEmpty ? "[:]" : value.keys.sorted().joined(separator: ",")
    },
    sharedProbe(
      "Shared.appTheme",
      key: .appTheme,
      storageKind: .userDefaults,
      expected: "system",
      initial: .system,
      snapshot: \.rawValue
    ),
    sharedProbe(
      "Shared.appearanceColorScheme",
      key: .appearanceColorScheme,
      storageKind: .userDefaults,
      expected: "system",
      initial: .system,
      snapshot: \.rawValue
    ),
    sharedBoolProbe("Shared.touchProbe", key: .touchProbe),
    sharedBoolProbe("Shared.returnKeySends", key: .returnKeySends),
    sharedProbe(
      "Shared.newSessionStart",
      key: .newSessionStart,
      storageKind: .userDefaults,
      expected: "default-directory",
      initial: .defaultDirectory,
      snapshot: \.rawValue
    ),
    sharedBoolProbe("Shared.developerMode", key: .developerMode),
    sharedBoolProbe("Shared.motionWatch", key: .motionWatch),
    sharedBoolProbe("Shared.voiceDemoMode", key: .voiceDemoMode),
    sharedBoolProbe("Shared.voiceModeEnabled", key: .voiceModeEnabled),
    sharedBoolProbe("Shared.raiseToTalk", key: .raiseToTalk),
    sharedProbe(
      "Shared.voiceDelegatorChoice",
      key: .voiceDelegatorChoice,
      storageKind: .userDefaults,
      expected: "",
      initial: .builtIn,
      snapshot: \.rawValue
    ),
    sharedProbe(
      "Shared.voiceDelegatorSessionIDs",
      key: .voiceDelegatorSessionIDs,
      storageKind: .fileStorage,
      expected: "[:]",
      initial: [:]
    ) { value in
      value.isEmpty ? "[:]" : value.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    },
  ] + agentSelectionProbes

  nonisolated static func sharedProbe<K: SharedKey>(
    _ name: String,
    key: @autoclosure @escaping @MainActor @Sendable () -> K.Default,
    storageKind: StorageKind,
    expected: String,
    initial: K.Value,
    snapshot: @escaping @MainActor @Sendable (K.Value) -> String
  ) -> Probe where K.Value: Equatable & Sendable {
    Probe(
      name: name,
      expected: expected,
      storageKind: storageKind,
      isDirty: { loadSharedValue(key()) != initial },
      snapshot: { snapshot(loadSharedValue(key())) },
      reset: {
        @Shared(key()) var value
        if value != initial { $value.withLock { $0 = initial } }
      }
    )
  }

  nonisolated static func sharedSetProbe<K: SharedKey>(
    _ name: String,
    key: @autoclosure @escaping @MainActor @Sendable () -> K.Default,
    storageKind: StorageKind = .fileStorage
  ) -> Probe where K.Value: Collection & ExpressibleByArrayLiteral & Equatable & Sendable, K.Value.Element == String {
    sharedProbe(name, key: key(), storageKind: storageKind, expected: "[]", initial: []) {
      $0.isEmpty ? "[]" : $0.sorted().joined(separator: ",")
    }
  }

  nonisolated static func sharedBoolProbe<K: SharedKey>(
    _ name: String,
    key: @autoclosure @escaping @MainActor @Sendable () -> K.Default,
    storageKind: StorageKind = .userDefaults
  ) -> Probe where K.Value == Bool {
    sharedProbe(name, key: key(), storageKind: storageKind, expected: "false", initial: false) { String($0) }
  }
}
