import ActivityKit
import SwiftUI
import WidgetKit

/// A run a send from this phone started, while the app is away: the
/// session, what the agent is on and for how long, then Done with the
/// reply's opening line or Needs your input. Tapping it opens the session,
/// where a pending request docks. No message text while it works.
struct SessionRunLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: SessionActivityAttributes.self) { context in
      SessionRunRow(run: SessionRunDisplay(context.state, isStale: context.isStale), glyphSize: 20)
        .padding(.vertical, 14)
        .padding(.horizontal, 20)
        .frame(minHeight: 76)
        .widgetURL(context.attributes.url)
    } dynamicIsland: { context in
      let run = SessionRunDisplay(context.state, isStale: context.isStale)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) {
          SessionRunRow(run: run, glyphSize: 18)
            .padding(.horizontal, 4)
        }
      } compactLeading: {
        SessionRunGlyph(run: run, size: 13)
          .padding(.leading, 3)
      } compactTrailing: {
        Group {
          if run.isCounting {
            Text(timerInterval: run.startedAt...Date.distantFuture, countsDown: false)
              .monospacedDigit()
              .multilineTextAlignment(.trailing)
              .frame(maxWidth: 52, alignment: .trailing)
          } else {
            Text(run.shortStatus)
              .foregroundStyle(run.tint)
          }
        }
        .font(.system(size: 15, weight: .semibold))
        .lineLimit(1)
        .padding(.trailing, 3)
      } minimal: {
        SessionRunGlyph(run: run, size: 13)
      }
      .widgetURL(context.attributes.url)
      .keylineTint(run.tint)
    }
  }
}

/// What the row shows. An activity the app stopped refreshing while it
/// worked reads as its last known state, without a timer that would claim
/// it's still going.
struct SessionRunDisplay {
  typealias Phase = SessionActivityAttributes.ContentState.Phase

  var title: String
  var phase: Phase
  var step: String?
  var preview: String?
  var startedAt: Date
  var isStale: Bool

  init(_ content: SessionActivityAttributes.ContentState, isStale: Bool) {
    title = content.title
    phase = content.phase
    step = content.step
    preview = content.preview
    startedAt = content.startedAt
    self.isStale = isStale
  }

  var isCounting: Bool { phase == .working && !isStale }

  var status: String {
    switch phase {
    case .working:
      let working = isStale ? "Last seen working" : "Working"
      return step.map { "\(working) · \($0)" } ?? working
    case .needsInput: return "Needs your input"
    case .done: return "Done"
    case .failed: return "Failed"
    }
  }

  var shortStatus: String {
    switch phase {
    case .working: "Working"
    case .needsInput: "Input"
    case .done: "Done"
    case .failed: "Failed"
    }
  }

  var symbol: String {
    switch phase {
    case .working: "ellipsis.circle.fill"
    case .needsInput: "exclamationmark.bubble.fill"
    case .done: "checkmark.circle.fill"
    case .failed: "xmark.circle.fill"
    }
  }

  var tint: Color {
    switch phase {
    case .working: isStale ? .secondary : .blue
    case .needsInput: .orange
    case .done: .green
    case .failed: .red
    }
  }
}

private struct SessionRunRow: View {
  var run: SessionRunDisplay
  var glyphSize: CGFloat

  var body: some View {
    HStack(spacing: 12) {
      SessionRunGlyph(run: run, size: glyphSize)
        .frame(width: 44, height: 44)
        .background(.fill.tertiary, in: .circle)
      VStack(alignment: .leading, spacing: 2) {
        Text(run.title)
          .font(.system(size: 17, weight: .semibold))
          .lineLimit(1)
        Text(run.status)
          .font(.system(size: 15))
          .foregroundStyle(run.phase == .needsInput ? AnyShapeStyle(run.tint) : AnyShapeStyle(.secondary))
          .lineLimit(1)
        if run.phase == .done, let preview = run.preview {
          // Like a notification preview: redacted while locked and when
          // the Lock Screen hides content; the title and Done stay.
          Text(preview)
            .font(.system(size: 15))
            .lineLimit(2)
            .privacySensitive()
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if run.isCounting {
        Text(timerInterval: run.startedAt...Date.distantFuture, countsDown: false)
          .font(.system(size: 15, weight: .semibold))
          .monospacedDigit()
          .multilineTextAlignment(.trailing)
          .frame(maxWidth: 64, alignment: .trailing)
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct SessionRunGlyph: View {
  var run: SessionRunDisplay
  var size: CGFloat

  var body: some View {
    Image(systemName: run.symbol)
      .font(.system(size: size, weight: .semibold))
      .foregroundStyle(run.tint)
      .accessibilityHidden(true)
  }
}

private let previewAttributes = SessionActivityAttributes(serverKey: "preview", sessionID: "ses_preview")

#Preview("Lock Screen", as: .content, using: previewAttributes) {
  SessionRunLiveActivity()
} contentStates: {
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .working, step: "Read", startedAt: .now.addingTimeInterval(-42))
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .needsInput, startedAt: .now.addingTimeInterval(-90))
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .done, preview: "The upload test was racing the retry timer; it now waits for the first attempt.", startedAt: .now.addingTimeInterval(-180))
}

#Preview("Expanded", as: .dynamicIsland(.expanded), using: previewAttributes) {
  SessionRunLiveActivity()
} contentStates: {
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .working, step: "Thinking", startedAt: .now.addingTimeInterval(-42))
}

#Preview("Compact", as: .dynamicIsland(.compact), using: previewAttributes) {
  SessionRunLiveActivity()
} contentStates: {
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .working, startedAt: .now.addingTimeInterval(-42))
  SessionActivityAttributes.ContentState(title: "Fix flaky upload test", phase: .done, startedAt: .now.addingTimeInterval(-180))
}
