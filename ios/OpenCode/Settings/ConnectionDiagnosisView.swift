import SwiftUI

/// Clean monochrome diagnosis card matching OpenCode's native iOS surface language.
/// Shows instant passive diagnosis with zero extra network traffic, plus an opt-in
/// "Run Connection Test" button for active DNS/TCP/HTTP probing.
struct ConnectionDiagnosisCard: View {
  let title: String
  let fallbackMessage: String
  let errorContext: AppFeature.FailureContext?
  let diagnosis: ConnectionDiagnosis?
  let isDiagnosing: Bool
  let appVersion: String
  let appBuild: String
  let didCopyReport: Bool
  let onPrimaryFix: (ConnectionDiagnosis.Action) -> Void
  let onCopyCommand: (String) -> Void
  let onCopyErrorReport: () -> Void
  let onRunActiveTest: () -> Void

  @State private var copiedCommand = false
  @State private var showDetails = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      header
      Text(formatted(diagnosis?.explanation ?? fallbackMessage))
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)

      if let diagnosis, !diagnosis.checks.isEmpty {
        checksList(diagnosis.checks)
      }

      if let diagnosis, !diagnosis.steps.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(diagnosis.steps.enumerated()), id: \.offset) { _, step in
            Text(formatted(step))
              .font(.footnote)
              .foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let command = diagnosis.suggestedCommand {
            commandChip(command)
          }
        }
      }

      if let fix = diagnosis?.primaryAction {
        primaryButton(for: fix)
      }

      detailsSection
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(18)
    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 22, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
    }
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: diagnosis?.cause == .serverReachableNow ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(diagnosis?.cause == .serverReachableNow ? .green : .orange)
        .accessibilityHidden(true)
      Text(diagnosis?.headline ?? title)
        .font(.headline)
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isHeader)
  }

  private func checksList(_ checks: [ConnectionDiagnosis.Check]) -> some View {
    VStack(spacing: 0) {
      ForEach(Array(checks.enumerated()), id: \.element.id) { idx, check in
        if idx > 0 { Divider().opacity(0.5) }
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Image(systemName: checkSymbol(check.status))
            .font(.caption.weight(.semibold))
            .foregroundStyle(checkColor(check.status))
            .frame(width: 14)
            .accessibilityHidden(true)
          Text(check.title)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
          Spacer(minLength: 8)
          Text(check.detail)
            .font(.footnote)
            .foregroundStyle(check.status == .fail ? .primary : .secondary)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(check.title)
        .accessibilityValue("\(check.status.spokenLabel), \(check.detail)")
      }
    }
  }

  private func commandChip(_ command: String) -> some View {
    Button {
      onCopyCommand(command)
      copiedCommand = true
    } label: {
      HStack(spacing: 8) {
        Text(command)
          .font(.footnote.monospaced())
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 4)
        Image(systemName: copiedCommand ? "checkmark" : "square.on.square")
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .frame(minHeight: 44)
      .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Copy \(command)")
  }

  private func primaryButton(for action: ConnectionDiagnosis.Action) -> some View {
    Button {
      if action == .runActiveTest {
        onRunActiveTest()
      } else {
        onPrimaryFix(action)
      }
    } label: {
      HStack(spacing: 8) {
        if isDiagnosing && action == .runActiveTest {
          ProgressView()
            .tint(Color(.systemBackground))
          Text("Testing Connection…")
        } else {
          Image(systemName: actionSymbol(action))
          Text(actionLabel(action))
        }
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Color(.systemBackground))
      .frame(maxWidth: .infinity)
    }
    .openCodePrimaryButton()
    .tint(Color(.label))
    .disabled(isDiagnosing && action == .runActiveTest)
    .accessibilityIdentifier("connection-diagnosis-primary-fix")
  }

  private var detailsSection: some View {
    DisclosureGroup(isExpanded: $showDetails) {
      VStack(alignment: .leading, spacing: 10) {
        if let context = errorContext {
          if !context.details.isEmpty {
            Text(context.detailText)
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
          Text("Phase: \(context.phase.rawValue) · \(context.serverLabel) · OpenCode \(appVersion) (\(appBuild))")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .textSelection(.enabled)
        }

        HStack(spacing: 10) {
          if diagnosis?.primaryAction != .runActiveTest {
            Button {
              onRunActiveTest()
            } label: {
              HStack(spacing: 6) {
                if isDiagnosing { ProgressView().controlSize(.mini) }
                Text(isDiagnosing ? "Testing…" : (diagnosis?.isActiveTestResult == true ? "Re-run Test" : "Run Connection Test"))
              }
              .font(.footnote.weight(.medium))
              .foregroundStyle(.primary)
            }
            .openCodeSecondaryButton()
            .controlSize(.small)
            .disabled(isDiagnosing)
          }

          Button {
            onCopyErrorReport()
          } label: {
            Label(didCopyReport ? "Copied" : "Copy Report", systemImage: didCopyReport ? "checkmark" : "square.on.square")
              .font(.footnote.weight(.medium))
              .foregroundStyle(.primary)
          }
          .openCodeSecondaryButton()
          .controlSize(.small)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.top, 8)
    } label: {
      Text("Technical Details")
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
    }
    .tint(.secondary)
  }

  private func checkSymbol(_ status: ConnectionDiagnosis.CheckStatus) -> String {
    switch status {
    case .pass: "checkmark"
    case .warn: "exclamationmark.triangle.fill"
    case .fail: "xmark"
    }
  }

  private func checkColor(_ status: ConnectionDiagnosis.CheckStatus) -> Color {
    switch status {
    case .pass: .secondary
    case .warn: .orange
    case .fail: .red
    }
  }

  private func actionLabel(_ action: ConnectionDiagnosis.Action) -> String {
    switch action {
    case .runActiveTest: "Run Connection Test"
    case .openIOSSettings: "Open iOS Settings"
    case .scanNewQR: "Scan Fresh QR Code"
    case .retry: "Retry Connection"
    case .editServer: "Edit Server…"
    }
  }

  private func actionSymbol(_ action: ConnectionDiagnosis.Action) -> String {
    switch action {
    case .runActiveTest: "waveform.path.ecg"
    case .openIOSSettings: "gear"
    case .scanNewQR: "qrcode.viewfinder"
    case .retry: "arrow.clockwise"
    case .editServer: "slider.horizontal.3"
    }
  }

  private func formatted(_ message: String) -> AttributedString {
    (try? AttributedString(
      markdown: message,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )) ?? AttributedString(message)
  }
}

/// Native Apple Settings section for `ServerPage`: shows zero-packet passive
/// diagnosis if already available, and runs active DNS/TCP/HTTP probes only
/// when the person taps "Test Connection".
struct ServerDiagnosticsSection: View {
  let monitor: ConnectionMonitor
  let error: String?
  let onOpenSettings: () -> Void
  let onEditServer: () -> Void

  var body: some View {
    Section {
      if let diagnosis = monitor.diagnosis {
        VStack(alignment: .leading, spacing: 4) {
          Text(diagnosis.headline)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
          Text(diagnosis.explanation)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)

        ForEach(diagnosis.checks) { check in
          LabeledContent(check.title) {
            Text(check.detail)
              .foregroundStyle(check.status == .fail ? .red : .secondary)
              .multilineTextAlignment(.trailing)
          }
          .font(.footnote)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(check.title)
          .accessibilityValue("\(check.status.spokenLabel), \(check.detail)")
        }

        if diagnosis.primaryAction == .openIOSSettings {
          Button { onOpenSettings() } label: {
            HStack(spacing: 10) {
              Image(systemName: "gear").foregroundStyle(.secondary)
              Text("Open iOS Settings")
            }
          }
          .foregroundStyle(.primary)
        } else if diagnosis.primaryAction == .editServer {
          Button { onEditServer() } label: {
            HStack(spacing: 10) {
              Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary)
              Text("Edit Server…")
            }
          }
          .foregroundStyle(.primary)
        }
      }

      Button {
        monitor.startDiagnosis(error: error)
      } label: {
        HStack(spacing: 10) {
          Image(systemName: "waveform.path.ecg").foregroundStyle(.secondary)
          Text(
            monitor.isDiagnosing
              ? "Testing Connection…"
              : (monitor.diagnosis == nil ? "Test Connection" : "Run Test Again")
          )
          if monitor.isDiagnosing {
            Spacer()
            ProgressView().controlSize(.small)
          }
        }
      }
      .foregroundStyle(.primary)
      .disabled(monitor.isDiagnosing)
      .accessibilityIdentifier("server-page-diagnose")
    } header: {
      Text("Connection Diagnostics")
    } footer: {
      if monitor.diagnosis == nil {
        Text("Checks this \(ThisDevice.name)’s network, DNS, and port reachability to pinpoint connection issues.")
      }
    }
  }
}
