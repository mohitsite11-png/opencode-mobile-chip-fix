import SwiftUI

/// Lives with the transcript, not a hosting cell. Reloading or recycling a cell
/// must neither replay an arrival nor lose the height from before metadata landed.
@MainActor
final class LinkPreviewRowPresentation {
  struct Layer {
    let preview: LinkPreview
    let opacity: Double
  }

  struct Change {
    let preview: LinkPreview
    let previous: [Layer]
    let started: TimeInterval
    let duration: TimeInterval

    var progress: Double { progress(at: AnimationTimeScale.shared.referenceNow()) }

    /// Eased out, as `Motion.swap` fades.
    func progress(at now: TimeInterval) -> Double {
      let t = min(1, max(0, (now - started) / max(0.01, duration)))
      return 1 - (1 - t) * (1 - t)
    }

    func layers(at now: TimeInterval) -> [Layer] {
      let p = progress(at: now)
      return previous.map { Layer(preview: $0.preview, opacity: $0.opacity * (1 - p)) }
        .filter { $0.opacity > 0 } + (p > 0 ? [Layer(preview: preview, opacity: p)] : [])
    }
  }

  var arrives = false
  private var changes: [String: Change] = [:]
  private var heights: [String: CGFloat] = [:]

  func change(to preview: LinkPreview, at now: TimeInterval = AnimationTimeScale.shared.referenceNow(), duration: TimeInterval) -> Change {
    let old = changes[preview.id]
    if let old, old.preview == preview { return old }
    let change = Change(
      preview: preview, previous: old?.layers(at: now) ?? [],
      started: old != nil || arrives ? now : -.infinity, duration: duration
    )
    changes[preview.id] = change
    return change
  }

  func measure(_ height: CGFloat, preview: LinkPreview) -> CGFloat {
    // A departing cell can deliver a final geometry callback after its reload.
    guard changes[preview.id]?.preview == preview else { return 0 }
    let previous = heights.updateValue(height, forKey: preview.id)
    return previous.map { height - $0 } ?? (arrives ? height : 0)
  }
}

/// One clock for the pixels only. Layout takes its final size immediately;
/// AgentImageRowGrowth owns every point of travel, including the Copy row.
struct ArrivingLinkPreview: View {
  let preview: LinkPreview
  let block: Int
  let presentation: LinkPreviewRowPresentation
  @Environment(\.agentImageRowGrowth) private var growth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // A preview materialises on `Motion.swap`, out of a subtle blur.
    let change = presentation.change(to: preview, duration: Motion.swapInDuration.value)
    LinkPreviewButton(preview: preview) {
      LinkPreviewMaterialisation(change: change)
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
      let delta = presentation.measure(height, preview: preview)
      if !reduceMotion, abs(delta) > 0.5 { growth?.add(block: block, delta: delta) }
    }
    .modifier(AgentImageGrowthHoldModifier(
      lift: reduceMotion ? 0 : growth?.lift(before: block) ?? 0,
      cut: reduceMotion ? 0 : growth?.cut(in: [block]) ?? 0,
      applies: true, clips: true
    ))
  }
}

private struct LinkPreviewMaterialisation: View {
  let change: LinkPreviewRowPresentation.Change
  @State private var finished = false

  var body: some View {
    TimelineView(.animation(paused: finished)) { _ in
      let p = change.progress
      LinkPreviewEntry(preview: change.preview, change: change, progress: p)
        .onChange(of: p >= 1, initial: true) { _, done in finished = done }
    }
    // A new change wakes the timeline; idle cells retain their resting pixels.
    .id(change.started)
  }
}

/// Only replaced text fades. A favicon-only update must leave its title and
/// host fully opaque and sharp, including when updates interrupt each other.
struct LinkPreviewTextTransition: View {
  let current: Text?
  let previous: [(text: Text?, opacity: Double)]
  let progress: Double
  var alignment: Alignment = .topLeading

  var body: some View {
    let shared = previous.filter { $0.text == current }.reduce(0) { $0 + $1.opacity }
    let opacity = progress + shared * (1 - progress)
    // The current label alone owns layout. Overlays never negotiate a second
    // width or scale the text; their leading/trailing anchor belongs to the slot.
    (current ?? Text(verbatim: ""))
      .modifier(MotionBlurReveal(progress: CGFloat(opacity), maxBlur: Motion.blurSubtle.value, rise: 0))
      .overlay(alignment: alignment) {
        if progress < 1 {
          ForEach(Array(previous.enumerated()), id: \.offset) { _, layer in
            if layer.text != current, let text = layer.text {
              text
                .fixedSize(horizontal: false, vertical: true)
                .opacity(layer.opacity)
                .modifier(MotionBlurReveal(progress: CGFloat(1 - progress), maxBlur: Motion.blurSubtle.value, rise: 0))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
          }
        }
      }
  }
}
