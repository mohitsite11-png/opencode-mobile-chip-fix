import ComposableArchitecture
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// Settings › Developer stays in the navigation stack under its sub-pages
/// while the recorder changes up to four times a second. Only Troubleshooting
/// reads the timeline, and the keychain's Team Feedback enrollment is read
/// on appear and on Team Feedback's own changes.
@MainActor
struct DiagnosticsViewTests {
  @Test func developerPageReadsNeitherTheTimelineNorTheKeychainOnRecorderChanges() async throws {
    let timelines = LockIsolated(0)
    let toggles = LockIsolated(0)
    let enrollments = LockIsolated(0)
    let page = withDependencies {
      $0.diagnostics.timeline = {
        timelines.withValue { $0 += 1 }
        return []
      }
      $0.diagnostics.isEnabled = {
        toggles.withValue { $0 += 1 }
        return true
      }
      $0.teamFeedback.loadEnrollment = {
        enrollments.withValue { $0 += 1 }
        return nil
      }
    } operation: {
      DiagnosticsView()
    }
    let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
    window.rootViewController = UIHostingController(rootView: NavigationStack { page })
    window.isHidden = false
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    #expect(await eventually { toggles.value > 0 && enrollments.value > 0 })
    let appeared = (toggles: toggles.value, enrollments: enrollments.value)

    for _ in 0..<20 { NotificationCenter.default.post(name: DiagnosticsRecorder.didChange, object: nil) }
    #expect(await eventually { toggles.value >= appeared.toggles + 20 })
    #expect(timelines.value == 0)
    #expect(enrollments.value == appeared.enrollments)
  }

  /// Troubleshooting's sections are the same, newest first; their rows
  /// leave out what never draws (request starts, network metrics).
  @Test func troubleshootingSectionsKeepTheirTitlesAndDropRowsThatNeverDraw() {
    func event(_ name: String, _ kind: DiagnosticsEvent.Kind, epoch: Int?, session: String? = nil) -> DiagnosticsEvent {
      DiagnosticsEvent(id: UUID(), kind: kind, monotonicSeconds: 0, wallDate: .distantPast, name: name,
                       sessionID: session, navigationEpoch: epoch)
    }
    let epochs = DiagnosticsTroubleshootingView.epochs([
      event("app_launch", .lifecycle, epoch: nil),
      event("request_start", .requestStart, epoch: 1, session: "ses_1"),
      event("network_metrics", .networkMetrics, epoch: 1),
      event("request_end", .requestEnd, epoch: 1, session: "ses_1"),
      event("request_start", .requestStart, epoch: 2, session: "ses_2"),
    ])
    #expect(epochs.map(\.title) == ["Navigation 2 · ses_2", "Navigation 1 · ses_1", "App"])
    #expect(epochs.map { $0.events.map(\.name) } == [[], ["request_end"], ["app_launch"]])
  }
}
