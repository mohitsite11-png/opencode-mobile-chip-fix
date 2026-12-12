import Foundation
import Testing
@testable import OpenCode

struct PrivacyManifestTests {
  @Test
  func allTargetsAndScrawlKitEmbedValidPrivacyManifests() throws {
    let appBundle = Bundle.main
    let appManifest = try loadManifest(in: appBundle.bundleURL, label: "OpenCode.app")
    #expect(appManifest["NSPrivacyTracking"] as? Bool == false)
    #expect((appManifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)
    // Send Feedback's, only when the person sends one: for app functionality, never tracking.
    let collected = appManifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]] ?? []
    #expect(Set(collected.compactMap { $0["NSPrivacyCollectedDataType"] as? String }) == [
      "NSPrivacyCollectedDataTypeEmailAddress", "NSPrivacyCollectedDataTypeCustomerSupport",
      "NSPrivacyCollectedDataTypePhotosorVideos", "NSPrivacyCollectedDataTypeUserID",
      "NSPrivacyCollectedDataTypeOtherDiagnosticData",
    ])
    for type in collected {
      #expect(type["NSPrivacyCollectedDataTypeTracking"] as? Bool == false)
      #expect(type["NSPrivacyCollectedDataTypePurposes"] as? [String] == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
    }

    #expect(
      reasonsByCategory(in: appManifest) == [
        "NSPrivacyAccessedAPICategoryUserDefaults": Set(["CA92.1", "1C8F.1"]),
        "NSPrivacyAccessedAPICategorySystemBootTime": Set(["35F9.1"]),
        "NSPrivacyAccessedAPICategoryFileTimestamp": Set(["C617.1", "3B52.1"]),
      ]
    )

#if APP_STORE
    // The App Store build doesn't link ScrawlKit.
    #expect(appBundle.url(forResource: "ScrawlKit_ScrawlKit", withExtension: "bundle") == nil)
#else
    let scrawlBundleURL = try #require(
      appBundle.url(forResource: "ScrawlKit_ScrawlKit", withExtension: "bundle"),
      "Missing ScrawlKit_ScrawlKit.bundle in OpenCode.app"
    )
    let scrawlManifest = try loadManifest(in: scrawlBundleURL, label: "ScrawlKit_ScrawlKit.bundle")
    #expect(scrawlManifest["NSPrivacyTracking"] as? Bool == false)
    #expect((scrawlManifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])?.isEmpty == true)
    #expect(
      reasonsByCategory(in: scrawlManifest) == [
        "NSPrivacyAccessedAPICategorySystemBootTime": Set(["35F9.1"]),
      ]
    )
#endif

    guard let plugInsURL = appBundle.builtInPlugInsURL else {
      Issue.record("Missing PlugIns directory in OpenCode.app")
      return
    }

    let shareManifest = try loadManifest(
      in: plugInsURL.appending(path: "OpenCodeShare.appex"),
      label: "OpenCodeShare.appex"
    )
    #expect(shareManifest["NSPrivacyTracking"] as? Bool == false)
    #expect((shareManifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])?.isEmpty == true)
    #expect(
      reasonsByCategory(in: shareManifest) == [
        "NSPrivacyAccessedAPICategoryFileTimestamp": Set(["C617.1", "3B52.1"]),
      ]
    )

    let notificationsManifest = try loadManifest(
      in: plugInsURL.appending(path: "OpenCodeNotifications.appex"),
      label: "OpenCodeNotifications.appex"
    )
    #expect(notificationsManifest["NSPrivacyTracking"] as? Bool == false)
    #expect((notificationsManifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])?.isEmpty == true)
    #expect(
      reasonsByCategory(in: notificationsManifest) == [
        "NSPrivacyAccessedAPICategoryUserDefaults": Set(["1C8F.1"]),
      ]
    )

    let widgetsManifest = try loadManifest(
      in: plugInsURL.appending(path: "OpenCodeWidgets.appex"),
      label: "OpenCodeWidgets.appex"
    )
    #expect(widgetsManifest["NSPrivacyTracking"] as? Bool == false)
    #expect((widgetsManifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])?.isEmpty == true)
    #expect(reasonsByCategory(in: widgetsManifest).isEmpty)
  }

  @Test
  func diagnosticsRecorderExportsElapsedTimeRelativeToAppLaunchInsteadOfRawUptime() throws {
    let recorder = DiagnosticsRecorder(enabled: true, defaults: nil)
    recorder.recordMark("app_active", sessionID: nil)
    let event = try #require(recorder.snapshot().first)
    #expect(event.monotonicSeconds >= 0)
    #expect(
      event.monotonicSeconds < DiagnosticsRecorder.launchUptime,
      "monotonicSeconds must be elapsed time since app launch, not raw system boot time"
    )

    let run1 = DiagnosticsEvent(
      id: UUID(), kind: .lifecycle, monotonicSeconds: 45.0,
      wallDate: Date(timeIntervalSince1970: 1_000), name: "app_background"
    )
    let run2 = DiagnosticsEvent(
      id: UUID(), kind: .lifecycle, monotonicSeconds: 0.25,
      wallDate: Date(timeIntervalSince1970: 1_010), name: "app_active"
    )
    let text = DiagnosticsRecorder.exportText([run1, run2], wallClock: true)
    #expect(!text.contains("+-"), "Resetting monotonicSeconds on a new launch must not produce negative relative times")
    #expect(text.contains("+0.000s"))
  }

  private func loadManifest(in bundleURL: URL, label: String) throws -> [String: Any] {
    let manifestURL = bundleURL.appending(path: "PrivacyInfo.xcprivacy")
    let data = try Data(contentsOf: manifestURL)
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
    return try #require(plist as? [String: Any], "Invalid plist in \(label)")
  }

  private func reasonsByCategory(in manifest: [String: Any]) -> [String: Set<String>] {
    let entries = manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []
    var result: [String: Set<String>] = [:]
    for entry in entries {
      guard let category = entry["NSPrivacyAccessedAPIType"] as? String else { continue }
      let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
      result[category, default: []].formUnion(reasons)
    }
    return result
  }
}
