import ComposableArchitecture
#if !APP_STORE
import ScrawlKit
#endif
import SwiftUI
import UIKit

extension UIWindow {
  var firstResponder: UIResponder? { Self.firstResponder(in: self) }

  private static func firstResponder(in view: UIView) -> UIResponder? {
    if view.isFirstResponder { return view }
    for subview in view.subviews {
      if let found = firstResponder(in: subview) { return found }
    }
    return nil
  }

  /// Whether a password field is anywhere in this window, sheets included,
  /// typed in or not: secure entry, or a password or one-time-code content
  /// type (the server form's password keeps `.oneTimeCode` while revealed).
  /// Problem reports refuse on this.
  var containsCredentialField: Bool { subviews.contains { containsCredentialField(in: $0, onScreenOnly: false) } }

  /// The same, counting only a field on screen: one that's hidden,
  /// transparent, zero-sized or off the window shows nothing. It reads both
  /// the model and the presentation layer, and a field with an animation in
  /// flight (its own or an ancestor's) counts as shown, so one fading or
  /// sliding out is still caught mid-animation. Voice screenshots refuse on
  /// this.
  var showsCredentialField: Bool { subviews.contains { containsCredentialField(in: $0, onScreenOnly: true) } }

  private func containsCredentialField(in view: UIView, onScreenOnly: Bool, animating: Bool = false) -> Bool {
    let animating = animating || !(view.layer.animationKeys() ?? []).isEmpty
    guard !view.isHidden || (onScreenOnly && animating) else { return false }
    if onScreenOnly, !animating, Self.isTransparent(view) { return false }
    if let field = view as? UITextField, Self.isCredential(secure: field.isSecureTextEntry, type: field.textContentType) {
      return !onScreenOnly || animating || isOnScreen(field)
    }
    if let text = view as? UITextView, Self.isCredential(secure: text.isSecureTextEntry, type: text.textContentType) {
      return !onScreenOnly || animating || isOnScreen(text)
    }
    return view.subviews.contains { containsCredentialField(in: $0, onScreenOnly: onScreenOnly, animating: animating) }
  }

  /// Transparent in both the model and the presentation layer.
  private static func isTransparent(_ view: UIView) -> Bool {
    view.alpha <= 0.01 && (view.layer.presentation()?.opacity ?? 0) <= 0.01
  }

  /// On the window in the model or the presentation layer.
  private func isOnScreen(_ view: UIView) -> Bool {
    if view.bounds.width > 0, view.bounds.height > 0, view.convert(view.bounds, to: self).intersects(bounds) { return true }
    guard let presented = view.layer.presentation(), presented.bounds.width > 0, presented.bounds.height > 0 else { return false }
    let window = layer.presentation() ?? layer
    return presented.convert(presented.bounds, to: window).intersects(window.bounds)
  }

  private static func isCredential(secure: Bool, type: UITextContentType?) -> Bool {
    secure || type.map { [.password, .newPassword, .oneTimeCode].contains($0) } == true
  }
}

/// Counts what's on screen that screenshots must skip. `sheets` show
/// credentials (the server and pairing sheets, the pairing camera) and skip
/// every screenshot; `screens` (Settings, What’s New) show server addresses
/// and account details and skip only problem reports, which leave the phone.
enum CredentialSurface {
  struct Marks: Equatable {
    var sheets = 0
    var screens = 0
  }

  private(set) static var marks = Marks()

  static func appeared(_ kind: WritableKeyPath<Marks, Int>) { marks[keyPath: kind] += 1 }
  static func disappeared(_ kind: WritableKeyPath<Marks, Int>) { marks[keyPath: kind] = max(0, marks[keyPath: kind] - 1) }
}

/// Who a screenshot is for. Problem reports leave Kit's machines, so they
/// skip every marked screen and any password field in the window. The
/// Developer Mode voice tool sends to the user's own session, so it skips
/// only the credential sheets and a password field on screen.
enum ScreenshotPolicy {
  case problemReport, voice

  func markedSurfaces(_ marks: CredentialSurface.Marks) -> Int {
    switch self {
    case .problemReport: marks.sheets + marks.screens
    case .voice: marks.sheets
    }
  }

  func refusesFields(in window: UIWindow) -> Bool {
    switch self {
    case .problemReport: window.containsCredentialField
    case .voice: window.showsCredentialField
    }
  }
}

extension View {
  /// Keeps this view out of problem report screenshots.
  func hidesFromProblemReports() -> some View {
    onAppear { CredentialSurface.appeared(\.screens) }
      .onDisappear { CredentialSurface.disappeared(\.screens) }
  }

  /// Keeps this credential view out of every screenshot, voice ones included.
  func hidesFromScreenshots() -> some View {
    onAppear { CredentialSurface.appeared(\.sheets) }
      .onDisappear { CredentialSurface.disappeared(\.sheets) }
  }

  /// Keeps every screenshot out while `shown`: for an alert, whose content
  /// has no lifecycle of its own.
  func hidesFromScreenshots(while shown: Bool) -> some View {
    background {
      if shown { Color.clear.hidesFromScreenshots() }
    }
  }
}

/// The key window as it looks now, as a JPEG within the report's budget.
enum WindowSnapshot {
  /// The window in use: with several iPad windows, the one last touched
  /// (`ActiveScene`); otherwise the app's key window.
  static var keyWindow: UIWindow? {
    ActiveScene.window(
      UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)
    )
  }

  /// Never in the background, where drawing would touch the GPU and get the
  /// app killed (a call drops while the phone is locked), and never while a
  /// credential is on screen or being typed.
  static func isAllowed(applicationState: UIApplication.State, credentialSurfaces: Int, firstResponder: UIResponder?) -> Bool {
    guard applicationState == .active, credentialSurfaces == 0 else { return false }
    let secure = (firstResponder as? UITextField)?.isSecureTextEntry == true
      || (firstResponder as? UITextView)?.isSecureTextEntry == true
    return !secure
  }

  static func jpeg(maxBytes: Int = ProblemReportBuilder.screenshotLimit) -> Data? {
    guard let window = keyWindow, window.bounds.width > 0, window.bounds.height > 0,
          isAllowed(
            applicationState: UIApplication.shared.applicationState,
            credentialSurfaces: ScreenshotPolicy.problemReport.markedSurfaces(CredentialSurface.marks),
            firstResponder: window.firstResponder
          ),
          !ScreenshotPolicy.problemReport.refusesFields(in: window)
    else { return nil }
    let target = window.rootViewController?.view ?? window
    let bounds = target.bounds.width > 0 && target.bounds.height > 0 ? target.bounds : window.bounds
    let format = UIGraphicsImageRendererFormat(for: window.traitCollection)
    format.scale = min(2, window.traitCollection.displayScale)
    let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
      target.drawHierarchy(in: bounds, afterScreenUpdates: false)
    }
    for quality in [0.7, 0.5, 0.3] {
      if let data = image.jpegData(compressionQuality: quality), data.count <= maxBytes { return data }
    }
    return nil
  }
}

#if !APP_STORE
// MARK: Sheet

struct ProblemReportSheet: View {
  @Bindable var store: StoreOf<TraceUploadsFeature>
  @State private var contentHeight: CGFloat = 320

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        header
        if let report = store.report {
          noteField(report)
          screenshotToggle(report)
          Text(TraceUploadsFeature.State.summaryLine)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("problem-report-summary")
          footer(report)
        }
      }
      .padding(.horizontal, 18)
      .padding(.top, 24)
      .padding(.bottom, 24)
      .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { contentHeight = max(260, $0) }
    }
    .scrollBounceBehavior(.basedOnSize)
    .modifier(SheetGlassBackground())
    .accessibilityIdentifier("problem-report-sheet")
    .screenName("Report a Problem")
    .presentationDetents([.height(contentHeight), .medium, .large])
    .presentationDragIndicator(.visible)
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline) {
      Text("Report a Problem")
        .font(.title3.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Spacer()
      Button("Cancel") {
        store.send(.cancelTapped)
      }
      .font(.body)
      .accessibilityIdentifier("problem-report-cancel")
    }
  }

  private func noteField(_ report: TraceUploadsFeature.State.Report) -> some View {
    TextField(
      "Note (optional)",
      text: Binding(
        get: { store.report?.note ?? "" },
        set: { store.send(.noteChanged($0)) }
      ),
      axis: .vertical
    )
    .lineLimit(3...6)
    .padding(14)
    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
    .disabled(report.phase == .sending || report.phase == .sent)
    .accessibilityIdentifier("problem-report-note")
  }

  private func screenshotToggle(_ report: TraceUploadsFeature.State.Report) -> some View {
    Toggle(
      "Include Screenshot",
      isOn: Binding(
        get: { store.report?.includesScreenshot ?? false },
        set: { store.send(.includeScreenshotChanged($0)) }
      )
    )
    .padding(.horizontal, 14)
    .frame(minHeight: 48)
    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
    .disabled(report.phase == .sending || report.phase == .sent)
    .accessibilityIdentifier("problem-report-include-screenshot")
  }

  @ViewBuilder
  private func footer(_ report: TraceUploadsFeature.State.Report) -> some View {
    switch report.phase {
    case .composing:
      Button {
        store.send(.sendTapped)
      } label: {
        Text("Send")
          .font(.headline)
          .frame(maxWidth: .infinity)
      }
      .openCodePrimaryButton()
      .accessibilityIdentifier("problem-report-send")

    case .sending:
      HStack(spacing: 10) {
        ProgressView()
        Text("Sending…")
          .font(.subheadline.weight(.medium))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: 44)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("problem-report-sending")

    case .sent:
      HStack(spacing: 12) {
        Label {
          Text("Sent")
            .font(.subheadline.weight(.semibold))
        } icon: {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
        }
        Spacer()
        Button {
          store.send(.copyReportIDTapped)
        } label: {
          HStack(spacing: 6) {
            Text(report.shortID)
              .font(.subheadline.monospaced())
            Image(systemName: report.copiedReportID ? "checkmark" : "doc.on.doc")
              .font(.caption.weight(.semibold))
          }
          .padding(.horizontal, 12)
          .frame(minHeight: 44)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy Report ID")
        .accessibilityValue(report.shortID)
        .accessibilityIdentifier("problem-report-copy-id")
      }
      .padding(.horizontal, 14)
      .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 14))
      .accessibilityIdentifier("problem-report-sent")

    case .failed:
      VStack(alignment: .leading, spacing: 12) {
        Label {
          Text("Couldn’t send report")
            .font(.subheadline.weight(.medium))
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("problem-report-error")

        Button {
          store.send(.tryAgainTapped)
        } label: {
          Text("Try Again")
            .font(.headline)
            .frame(maxWidth: .infinity)
        }
        .openCodePrimaryButton()
        .accessibilityIdentifier("problem-report-try-again")
      }
    }
  }
}

// MARK: Home

extension View {
  /// Launches crash-marker detection and presents the Report a Problem sheet.
  func traceUploads(_ store: StoreOf<TraceUploadsFeature>) -> some View {
    modifier(TraceUploadsModifier(store: store))
  }
}

private struct TraceUploadsModifier: ViewModifier {
  @Bindable var store: StoreOf<TraceUploadsFeature>

  func body(content: Content) -> some View {
    content
      .sheet(
        isPresented: Binding(
          get: { store.report != nil },
          set: { if !$0 { store.send(.dismissed) } }
        )
      ) {
        ProblemReportSheet(store: store)
      }
      .sheet(
        isPresented: Binding(
          get: { store.teamSheet != nil },
          set: { if !$0 { store.send(.teamSheetDismissed) } }
        )
      ) {
        TeamFeedbackSheet(store: store)
      }
      // Over Home, above the sheet's top edge while it's up.
      .overlay(alignment: .top) { ProblemReportToastView(toast: store.toast) }
      .onOpenURL { url in
        if let invite = TeamFeedbackInvite(url: url) {
          store.send(.teamInviteOpened(invite))
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: TeamFeedbackRuntime.replayTutorialNotification)) { _ in
        store.send(.teamReplayTutorialTapped)
      }
      .onReceive(NotificationCenter.default.publisher(for: TeamFeedbackRuntime.leaveRequestedNotification)) { _ in
        store.send(.teamLeaveTapped)
      }
      .task {
        store.send(.task)
      }
  }
}

/// “Sent to session”, for a moment.
struct ProblemReportToastView: View {
  var toast: TraceUploadsFeature.State.Toast?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      if let toast {
        Label {
          Text(toast.message)
            .font(.subheadline.weight(.semibold))
        } icon: {
          Image(systemName: toast == .sentToSession ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(toast == .sentToSession ? .green : .orange)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .openCodeGlass(in: Capsule())
        .padding(.top, 8)
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("problem-report-toast")
      }
    }
    // Drops in from the top on `microIn`, leaves on `microOut`.
    .animation(Motion.microIn.animation(toast == nil ? .exit : .enter, reduceMotion: reduceMotion), value: toast)
    .onChange(of: toast, initial: true) { _, toast in
      if let toast { AccessibilityNotification.Announcement(toast.message).post() }
    }
    .allowsHitTesting(false)
  }
}

// MARK: Team Feedback Sheet

struct TeamFeedbackSheet: View {
  @Bindable var store: StoreOf<TraceUploadsFeature>
  private let scrawl = Scrawl.shared
  @State private var contentHeight: CGFloat = 520
  @State private var practiceTapCount = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        switch store.teamSheet {
        case let .invite(invite):
          inviteContent(invite)
        case let .tutorial(tutorial):
          tutorialContent(tutorial)
        case nil:
          EmptyView()
        }
      }
      .padding(.horizontal, 18)
      .padding(.top, 24)
      .padding(.bottom, 24)
      .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { contentHeight = max(380, $0) }
    }
    .scrollBounceBehavior(.basedOnSize)
    .modifier(SheetGlassBackground())
    .accessibilityIdentifier("team-feedback-sheet")
    .screenName(isTutorial ? "Team Feedback Tutorial" : "Join Team Feedback")
    .screenContext("lane", isTutorial ? "test" : nil)
    .presentationDetents([.height(contentHeight), .large])
    .presentationDragIndicator(.visible)
    .animation(Motion.layout.animation(reduceMotion: reduceMotion), value: store.teamSheet)
    .onChange(of: scrawl.isRecording || scrawl.isStarting) { _, isRecording in
      store.send(.teamPracticeRecordingChanged(isRecording))
    }
    .onReceive(NotificationCenter.default.publisher(for: TeamFeedbackRuntime.practiceSubmittedNotification)) { _ in
      store.send(.teamPracticeSubmitted)
    }
  }

  private var isTutorial: Bool {
    if case .tutorial = store.teamSheet { return true }
    return false
  }

  @ViewBuilder
  private func inviteContent(_ invite: TeamFeedbackInvite) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 10) {
        Image(systemName: "hand.draw.fill")
          .font(.title3.weight(.semibold))
          .foregroundStyle(.tint)
          .frame(width: 36, height: 36)
          .background(Color.accentColor.opacity(0.14), in: .rect(cornerRadius: 10))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text("Join Team Feedback")
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
          Text("Hold three fingers anywhere to record a bug")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
    }

    VStack(alignment: .leading, spacing: 12) {
      infoRow(
        symbol: "person.crop.circle.badge.checkmark",
        color: .blue,
        title: "Joining as \(invite.displayName)",
        detail: invite.memberName != nil
          ? "Member ID: \(invite.memberID) · Personal board token stored in Keychain"
          : "Personal board token stored in Keychain",
        identifier: "team-feedback-invite-member"
      )
      infoRow(
        symbol: "waveform.and.magnifyingglass",
        color: .teal,
        title: "What gets collected when you record",
        detail: "Screen frames, your voice, taps, drawings, and the last \(DiagnosticsRecorder.retentionMinutes) minutes of redacted app diagnostics — never message text, server addresses, passwords, or pairing codes.",
        identifier: "team-feedback-invite-collected"
      )
      infoRow(
        symbol: "tray.full.fill",
        color: .indigo,
        title: "Where it goes · \(invite.destinationHost)",
        detail: "The shared Team Feedback queue on \(invite.destinationHost), never into a personal session. Accepting turns on Developer Mode.",
        identifier: "team-feedback-invite-destination"
      )
    }
    .padding(14)
    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 16))

    VStack(spacing: 10) {
      Button {
        store.send(.teamAcceptTapped)
      } label: {
        Text("Accept")
          .font(.headline)
          .frame(maxWidth: .infinity)
      }
      .openCodePrimaryButton()
      .accessibilityIdentifier("team-feedback-accept")

      Button {
        store.send(.teamNotNowTapped)
      } label: {
        Text("Not Now")
          .font(.headline)
          .frame(maxWidth: .infinity)
      }
      .openCodeSecondaryButton()
      .accessibilityIdentifier("team-feedback-not-now")
    }
  }

  @ViewBuilder
  private func tutorialContent(_ tutorial: TraceUploadsFeature.State.Tutorial) -> some View {
    HStack(alignment: .firstTextBaseline) {
      VStack(alignment: .leading, spacing: 2) {
        Text("How Team Scrawl Works")
          .font(.title3.weight(.semibold))
          .accessibilityAddTraits(.isHeader)
        Text("Enrolled as \(tutorial.enrollment.displayName) · Practice clips use the test lane")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("team-feedback-tutorial-subtitle")
      }
      Spacer()
      Text(tutorial.practiceSubmitted ? "Complete" : "Step \(tutorial.step.rawValue) of 3")
        .font(.caption.weight(.semibold))
        .foregroundStyle(tutorial.practiceSubmitted ? .green : .secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityIdentifier("team-feedback-tutorial-step-badge")
    }

    VStack(spacing: 10) {
      tutorialStepRow(
        step: .holdThreeFingers,
        current: tutorial.step,
        completed: tutorial.step > .holdThreeFingers || tutorial.practiceSubmitted,
        symbol: "hand.tap.fill",
        title: "1. Hold three fingers",
        detail: "Press and hold three fingers anywhere on the screen for half a second to start recording."
      )
      tutorialStepRow(
        step: .talkTapAndDraw,
        current: tutorial.step,
        completed: tutorial.step > .talkTapAndDraw || tutorial.practiceSubmitted,
        symbol: "pencil.and.scribble",
        title: "2. Talk and tap around, or draw",
        detail: "Say what happened while you reproduce it, or tap the marker on the Scrawl strip to circle what looks wrong."
      )
      tutorialStepRow(
        step: .sendToTeamQueue,
        current: tutorial.step,
        completed: tutorial.practiceSubmitted,
        symbol: "arrow.up.circle.fill",
        title: "3. Tap Send to the team queue",
        detail: "Tap the orange send arrow on the Scrawl strip to upload the clip and redacted diagnostics to the board."
      )
    }

    practiceSandbox(tutorial)

    Button {
      store.send(.teamGotItTapped)
    } label: {
      Text("Got It")
        .font(.headline)
        .frame(maxWidth: .infinity)
    }
    .openCodePrimaryButton()
    .accessibilityIdentifier("team-feedback-got-it")
  }

  private func infoRow(
    symbol: String,
    color: Color,
    title: String,
    detail: String,
    identifier: String
  ) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol)
        .font(.body.weight(.semibold))
        .foregroundStyle(color)
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.subheadline.weight(.semibold))
        Text(detail)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier(identifier)
  }

  private func tutorialStepRow(
    step: TraceUploadsFeature.State.Tutorial.Step,
    current: TraceUploadsFeature.State.Tutorial.Step,
    completed: Bool,
    symbol: String,
    title: String,
    detail: String
  ) -> some View {
    let isCurrent = current == step && !completed
    return Button {
      store.send(.teamTutorialStepSelected(step))
    } label: {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: completed ? "checkmark.circle.fill" : symbol)
          .font(.body.weight(.semibold))
          .foregroundStyle(completed ? .green : (isCurrent ? Color.accentColor : .secondary))
          .frame(width: 26, height: 26)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
          Text(detail)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 14)
          .fill(Color(.tertiarySystemFill))
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .strokeBorder(isCurrent ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1.5)
          )
      )
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityValue(completed ? "Completed" : (isCurrent ? "Current step" : "Step \(step.rawValue)"))
    .accessibilityIdentifier("team-feedback-step-\(step.rawValue)")
  }

  @ViewBuilder
  private func practiceSandbox(_ tutorial: TraceUploadsFeature.State.Tutorial) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if tutorial.practiceSubmitted {
        HStack(spacing: 10) {
          Image(systemName: "checkmark.circle.fill")
            .font(.title3)
            .foregroundStyle(.green)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text("Sent to the test lane")
              .font(.subheadline.weight(.semibold))
            Text("Your practice clip and redacted diagnostics were queued for the test lane, so they won’t page the team.")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("team-feedback-practice-sent")
      } else {
        switch tutorial.step {
        case .holdThreeFingers:
          HStack(spacing: 12) {
            HStack(spacing: 6) {
              ForEach(0..<3, id: \.self) { _ in
                Circle()
                  .fill(Color.accentColor.opacity(0.22))
                  .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                  .frame(width: 18, height: 18)
              }
            }
            .accessibilityHidden(true)
            Text("Hold three fingers here to try it live, or start a practice clip below.")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Button {
            store.send(.teamPracticeStartTapped)
          } label: {
            Label("Start Practice Recording", systemImage: "record.circle")
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .openCodeSecondaryButton()
          .accessibilityIdentifier("team-feedback-practice-start")

        case .talkTapAndDraw:
          HStack(spacing: 10) {
            Button {
              practiceTapCount += 1
            } label: {
              HStack(spacing: 8) {
                Image(systemName: "hand.point.up.left.fill")
                  .foregroundStyle(.tint)
                Text(practiceTapCount == 0 ? "Tap Here to Test Touch Marks" : "Recorded \(practiceTapCount == 1 ? "1 tap" : "\(practiceTapCount) taps")")
                  .font(.subheadline.weight(.medium))
              }
              .frame(maxWidth: .infinity, minHeight: 44)
              .background(Color(.quaternarySystemFill), in: .rect(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("team-feedback-practice-tap-target")

            Button {
              store.send(.teamTutorialStepSelected(.sendToTeamQueue))
            } label: {
              Text("Next")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .openCodeSecondaryButton()
            .accessibilityIdentifier("team-feedback-step-next")
          }

        case .sendToTeamQueue:
          Text("Tap the orange send arrow on the Scrawl strip, or send the practice clip below.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Button {
            store.send(.teamPracticeSendTapped)
          } label: {
            Label("Send Practice Clip", systemImage: "arrow.up.circle.fill")
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .openCodeSecondaryButton()
          .accessibilityIdentifier("team-feedback-practice-send")
        }
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 16))
  }
}
#endif
