import Sharing
import SwiftUI

/// A run that ended early, in the Working line's place and type (D-41 2,
/// Quiet Line): the Working orb settled on Failed, what happened in plain
/// words, and one way forward trailing it like Move to Background. Holding
/// the line shows the raw error and every action. Once the reader prompts
/// again only the quiet line stays.
struct RunErrorRow: View {
  var id: String
  var error: OpenCodeRunError
  /// What it offers now, its own action first; empty in history.
  var actions: [OpenCodeRunError.Action] = []
  var perform: (OpenCodeRunError.Action) -> Void = { _ in }
  var copy: (String) -> Void = { _ in }
  @ScaledMetric(relativeTo: .body) private var orbSize: CGFloat = 18
  @ScaledMetric(relativeTo: .body) private var capHeight: CGFloat = 12
  @ScaledMetric(relativeTo: .body) private var spacing: CGFloat = 8
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    let primary = actions.first
    Group {
      if dynamicTypeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: 0) {
          line
          if let primary { action(primary).padding(.leading, orbSize + spacing) }
        }
      } else {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          line
          Spacer(minLength: 0)
          if let primary { action(primary) }
        }
      }
    }
    .font(.body)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(.rect)
    .contextMenu { menu }
  }

  private var line: some View {
    HStack(alignment: .firstTextBaseline, spacing: spacing) {
      glyph
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHeight / 2 }
        .accessibilityHidden(true)
      Text(error.line)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(error.line)
    .accessibilityActions {
      ForEach(actions.dropFirst(), id: \.self) { action in Button(menuTitle(action)) { perform(action) } }
      Button("Copy Error") { copy(error.details) }
    }
    .accessibilityIdentifier("transcript-run-error")
  }

  @ViewBuilder
  private var glyph: some View {
    if error.isStop {
      Image(systemName: "hand.raised.fill")
        .imageScale(.small)
        .foregroundStyle(.secondary)
        .offset(x: -0.5)
        .frame(width: orbSize, height: orbSize)
    } else {
      AgentActivityGlyph(source: .subagent(SubagentActivity(sessionID: "run-error|\(id)", phase: .failed)), size: orbSize)
    }
  }

  private func action(_ action: OpenCodeRunError.Action) -> some View {
    Button { perform(action) } label: {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Image(systemName: action.symbol).imageScale(.small)
        Text(action.title).lineLimit(1)
      }
      .foregroundStyle(.secondary)
      .fixedSize()
      .rowHitTarget()
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("run-error-action")
  }

  @ViewBuilder
  private var menu: some View {
    Section(error.details) {
      Button("Copy Error", systemImage: "square.on.square") { copy(error.details) }
    }
    if !actions.isEmpty {
      Section {
        ForEach(actions, id: \.self) { action in
          Button(menuTitle(action), systemImage: action.symbol) { perform(action) }
        }
      }
    }
  }

  private func menuTitle(_ action: OpenCodeRunError.Action) -> String {
    action == .edit ? "Edit Last Message" : action.title
  }
}

/// Where an undo or Revert to Here hid messages: “Reverted from here” in
/// one quiet line with Undo trailing, as the TUI's “1 message reverted”.
struct UndoneRow: View {
  var redo: () -> Void
  @ScaledMetric(relativeTo: .body) private var spacing: CGFloat = 8
  @ScaledMetric(relativeTo: .body) private var glyphSize: CGFloat = 18

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      HStack(alignment: .firstTextBaseline, spacing: spacing) {
        Image(systemName: "arrow.uturn.backward")
          .imageScale(.small)
          .frame(width: glyphSize)
          .accessibilityHidden(true)
        Text("Reverted from here")
      }
      .foregroundStyle(.secondary)
      .accessibilityElement(children: .combine)
      .accessibilityHint("Undo is available until you send a new message")
      .accessibilityIdentifier("transcript-undone")
      Spacer(minLength: 0)
      Button(action: redo) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Image(systemName: "arrow.uturn.forward").imageScale(.small)
          Text("Undo")
        }
        .foregroundStyle(.secondary)
        .fixedSize()
        .rowHitTarget()
      }
      .buttonStyle(.plain)
      .accessibilityHint("Restores the reverted messages and files until you send a new message")
      .accessibilityIdentifier("undone-redo")
    }
    .font(.body)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
