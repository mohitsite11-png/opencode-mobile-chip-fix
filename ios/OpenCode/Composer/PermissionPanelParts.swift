import SwiftUI

/// A permission in a line or two: its command flattened onto one line, the
/// file it edits, or what it reaches.
struct PermissionSummary: Equatable {
  var text: String
  var isCode: Bool

  init(permission: OpenCodePermissionRequest, command: String?) {
    if let preview = permission.filePreview {
      let lines = preview.patch.split(separator: "\n", omittingEmptySubsequences: false)
      let added = lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count
      let removed = lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count
      text = "\((preview.file as NSString).lastPathComponent)  +\(added) −\(removed)"
      isCode = false
    } else if let command {
      text = Self.flattened(command)
      isCode = true
    } else {
      text = Self.flattened(permission.resources.joined(separator: " "))
      isCode = !permission.resources.isEmpty
    }
  }

  static func flattened(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}

/// Always Allow's scope, shown in full before it's given (R-177, D-130):
/// every pattern wraps, selectable, and a long list scrolls above the
/// confirm, which stays in view.
struct PermissionScopeConfirm: View {
  let save: [String]
  let confirm: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Won’t ask again for")
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(save, id: \.self) { pattern in
            Text(verbatim: pattern)
              .font(TranscriptMetrics.toolFont)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
              .textSelection(.enabled)
          }
        }
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxHeight: RequestTunables.scopeMaxHeight.value)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityIdentifier("request-scope-list")
      Button(action: confirm) {
        Text("Always Allow").font(.subheadline.weight(.semibold))
          .frame(maxWidth: .infinity, minHeight: RequestTunables.labelHeight.value)
      }
      .requestPermissionButtonShape()
      .openCodePrimaryButton()
      .accessibilityIdentifier("request-always-confirm")
    }
    .padding(16)
    .frame(width: 280, alignment: .leading)
  }
}

nonisolated enum RequestTunables {
  static let scopeMaxHeight = Tunable<CGFloat>("requests.permission.scopeMaxHeight", "Scope list max height", default: 220, in: 120...400, step: 10)
  static let labelHeight = Tunable<CGFloat>("requests.permission.labelHeight", "Action label height", default: 30, in: 20...44, step: 1)
  static let buttonRadius = Tunable<CGFloat>("requests.permission.buttonRadius", "Action corner radius", default: 14, in: 6...24, step: 1)
}

extension View {
  /// A permission action: normal height, its corners the card's family
  /// rather than a capsule.
  /// Applied inside the shared button style, so its size wins.
  func requestPermissionButtonShape() -> some View {
    controlSize(.regular)
      .buttonBorderShape(.roundedRectangle(radius: RequestTunables.buttonRadius.value))
  }
}

/// What a permission would do: the command as a full-width band, or the
/// file and its diff.
struct PermissionPreview: View {
  let permission: OpenCodePermissionRequest
  let command: String?
  let colorScheme: ColorScheme

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let preview = permission.filePreview {
        Text(preview.file)
          .font(TranscriptMetrics.codeFont)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, RequestDockView.edge)
        DiffPreview(patch: preview.patch)
          .padding(.horizontal, RequestDockView.edge)
      } else if let command {
        band(command)
      } else if !permission.resources.isEmpty {
        band(permission.resources.joined(separator: "\n"))
      }
    }
    .padding(.vertical, 4)
  }

  private func band(_ text: String) -> some View {
    Text("\(Text(verbatim: "$ ").foregroundStyle(.tertiary))\(Text(verbatim: text))")
      .font(TranscriptMetrics.codeFont)
      .foregroundStyle(.primary)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, TranscriptBandStyle.verticalPadding)
      .padding(.horizontal, RequestDockView.edge)
      .background(Color.primary.opacity(colorScheme == .dark ? 0.035 : 0.025))
      .overlay(alignment: .top) { HairlineRule() }
      .overlay(alignment: .bottom) { HairlineRule() }
  }
}

/// A unified diff's changed lines, tinted, without the file headers.
private struct DiffPreview: View {
  let patch: String

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(Self.lines(patch).enumerated()), id: \.offset) { _, line in
        Text(line.text.isEmpty ? " " : line.text)
          .font(TranscriptMetrics.toolFont)
          .foregroundStyle(line.kind.foreground)
          .lineLimit(1)
          .truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 6)
          .background(line.kind.fill)
          .accessibilityLabel(Text(verbatim: line.kind.spoken + String(line.text.dropFirst())))
      }
    }
    .clipShape(.rect(cornerRadius: TranscriptMetrics.controlCornerRadius))
  }

  struct Line: Equatable {
    enum Kind: Equatable {
      case added, removed, context, hunk
      var foreground: AnyShapeStyle {
        switch self {
        case .added: AnyShapeStyle(ThemePalette.diffAddedText)
        case .removed: AnyShapeStyle(ThemePalette.diffRemovedText)
        case .context: AnyShapeStyle(ThemePalette.text)
        case .hunk: AnyShapeStyle(ThemePalette.secondaryText)
        }
      }
      var fill: Color {
        switch self {
        case .added: ThemePalette.diffAddedFill
        case .removed: ThemePalette.diffRemovedFill
        case .context, .hunk: .clear
        }
      }
      var spoken: String {
        switch self {
        case .added: "Added: "
        case .removed: "Removed: "
        case .context, .hunk: ""
        }
      }
    }
    var kind: Kind
    var text: String
  }

  static func lines(_ patch: String, limit: Int = 60) -> [Line] {
    var result: [Line] = []
    for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
      let line = String(raw)
      if line.hasPrefix("Index:") || line.hasPrefix("===") || line.hasPrefix("---") || line.hasPrefix("+++") || line.hasPrefix("\\") { continue }
      let kind: Line.Kind = line.hasPrefix("@@") ? .hunk : line.hasPrefix("+") ? .added : line.hasPrefix("-") ? .removed : .context
      if kind == .context, line.isEmpty, result.isEmpty { continue }
      result.append(Line(kind: kind, text: line))
      if result.count == limit { break }
    }
    while result.last?.kind == .context && result.last?.text.isEmpty == true { result.removeLast() }
    return result
  }
}
