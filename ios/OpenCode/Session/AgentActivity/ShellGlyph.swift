import ComposableArchitecture
import Foundation
import Synchronization
import SwiftUI

/// Where a running shell's output is read from: its session's server and directory.
struct ShellGlyphProbe: Equatable {
  var server: OpenCodeServer
  var directory: String
}

/// The shell glyph: a `>` prompt on the subagent orb's LED disc whose chevron
/// laps with momentum driven by the shell's output rate (`ShellPromptGlyph`,
/// R1 Glide). Steady output laps about once every 1.5 s; a burst whips it
/// round and it coasts down over a couple of laps. Reduce Motion shows the
/// still prompt. It's
/// decorative: the row beside it names the shell.
///
/// At rest on the prompt with no output coming (an idle dev server) its
/// timeline stops; the probe, or its reader moving `outputEnd` on, wakes it
/// the moment the capture grows. Hidden or paused, the probe stops too.
struct ShellGlyph: View {
  /// The shells whose output drives it (the capsule sums several).
  var shellIDs: [String]
  /// Keeps the motion across remounts; defaults to the shells.
  var key: String? = nil
  /// Reads the capture's size while visible (`ShellGlyphPoll`). Without one,
  /// the glyph follows whatever else reads the shell (its output sheet).
  var probe: ShellGlyphProbe? = nil
  /// Where that other reader has read the capture to: moving on wakes a
  /// glyph at rest.
  var outputEnd: Int? = nil
  var size: CGFloat = 18
  /// Hidden behind something that stands in for it: hold the pose, draw nothing new.
  var isPaused = false
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale
  @State private var isVisible = false
  /// Bumped when the glyph comes to rest and when output starts again, so
  /// the timeline pauses and resumes.
  @State private var restChecks = 0
  #if DEBUG
  @Environment(\.glyphStepTrace) private var glyphStepTrace
  #endif
  @Dependency(\.openCodeClient) private var openCodeClient

  private struct Polling: Equatable {
    var shellIDs: [String]
    var probe: ShellGlyphProbe?
    var isActive: Bool
  }

  var body: some View {
    let model = ShellGlyphModels.shared.model(for: key ?? "shell|" + shellIDs.joined(separator: ","))
    let active = !isPaused && isVisible && scenePhase == .active && !reducedMotion
    let _ = (restChecks, outputEnd)
    let paused = !active || model.isResting(at: Date.timeIntervalSinceReferenceDate, shellIDs: shellIDs)
    // 60 Hz by Kit's choice, Oct 17: looks better than 30; Apple would allow lower
    TimelineView(.animation(minimumInterval: AmbientRate.foreground.minimumInterval, paused: paused)) { context in
      let now = context.date.timeIntervalSinceReferenceDate
      let field = model.advance(to: now, shellIDs: shellIDs, reduceMotion: reducedMotion)
      #if DEBUG
      let _ = model.stepped && !paused ? glyphStepTrace.map(GlyphAdvanceProbe.stepped) : nil
      #endif
      AgentActivityOrb.view(
        field: field,
        cells: GyroCell.seven,
        size: size,
        dark: colorScheme == .dark,
        scale: displayScale
      )
      .onChange(of: model.isResting(at: now, shellIDs: shellIDs)) { _, resting in
        if resting { restChecks += 1 }
      }
    }
    .frame(width: size, height: size)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
    .task(id: Polling(shellIDs: shellIDs, probe: probe, isActive: active)) {
      guard active, let probe else { return }
      let client = openCodeClient
      await ShellGlyphPoll.run(
        shellIDs: shellIDs, meter: ShellOutputMeter.shared,
        size: { id in
          // The next tick is the retry: a decoration never retries into a dead route.
          let page = try await NetworkRetry.$policy.withValue(.once) {
            try await client.shellOutput(probe.server, probe.directory, id, ShellOutputFeature.endOfCapture, 1)
          }
          return page.size
        },
        onOutput: { restChecks += 1 }
      )
    }
  }
}

/// The glyph's probe: reads each shell's capture size when no one else has
/// lately, every second while any of them grew in the last half minute and
/// every 3 s once all have sat unchanged (an idle dev server). Output
/// starting again, whoever read it, calls `onOutput`.
@MainActor
enum ShellGlyphPoll {
  static func run(
    shellIDs: [String],
    meter: ShellOutputMeter,
    now: () -> TimeInterval = { Date.timeIntervalSinceReferenceDate },
    sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) },
    size: (String) async throws -> Int,
    onOutput: () -> Void
  ) async {
    var gone: Set<String> = []
    var wasQuiet = meter.reading(shellIDs, at: now()).isQuiet
    while !Task.isCancelled {
      for id in shellIDs where !gone.contains(id) && meter.needsProbe(id, at: now()) {
        do {
          meter.record(id, size: try await size(id), at: now())
        } catch {
          if (error as? OpenCodeClientError)?.statusCode == 404 { gone.insert(id) }
        }
      }
      let isQuiet = meter.reading(shellIDs, at: now()).isQuiet
      if wasQuiet && !isQuiet { onOutput() }
      wasQuiet = isQuiet
      await sleep(meter.probeInterval(shellIDs.filter { !gone.contains($0) }, at: now()))
    }
  }
}

/// How fast each shell's capture is growing, from its size read now and
/// then: by the glyph's probe, or by the output sheet as it tails. Kept
/// outside the reducers; glyphs read it while they draw.
nonisolated final class ShellOutputMeter: Sendable {
  fileprivate static let shared = ShellOutputMeter()
  static let probeInterval: Duration = .seconds(1)
  /// The probe's pace once every shell has sat unchanged for `idleAfter`:
  /// output that starts again shows within this, then it's back to 1 s.
  static let idleProbeInterval: Duration = .seconds(3)
  static let idleAfter: TimeInterval = 30
  /// A rate this old no longer describes the shell.
  static let staleAfter: TimeInterval = 2.5
  /// The prototype's rule: output while the capture grew in the last 3 s.
  static let outputWindow: TimeInterval = 3

  struct Sample: Sendable {
    var size: Int
    var at: TimeInterval
    var bytesPerSecond = 0.0
    var grewAt: TimeInterval?
    /// When it last grew, or was first read.
    var changedAt: TimeInterval
  }

  struct Reading: Equatable, Sendable {
    var bytesPerSecond = 0.0
    var isOutput = false

    /// Nothing for the glyph to show: no rate, no recent growth.
    var isQuiet: Bool { bytesPerSecond == 0 && !isOutput }
  }

  private let samples = Mutex<[String: Sample]>([:])

  func record(_ id: String, size: Int, at now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
    samples.withLock { samples in
      guard let previous = samples[id] else {
        samples[id] = Sample(size: size, at: now, changedAt: now)
        prune(&samples, now: now)
        return
      }
      // Two readers a moment apart: the earlier read stands.
      guard now - previous.at >= 0.25 else { return }
      let grown = max(0, size - previous.size)
      samples[id] = Sample(
        size: size, at: now,
        bytesPerSecond: Double(grown) / (now - previous.at),
        grewAt: grown > 0 ? now : previous.grewAt,
        changedAt: grown > 0 ? now : previous.changedAt
      )
    }
  }

  /// How long the probe waits before reading `ids` again.
  func probeInterval(_ ids: [String], at now: TimeInterval) -> Duration {
    samples.withLock { samples in
      let idle = ids.allSatisfy { id in samples[id].map { now - $0.changedAt >= Self.idleAfter } ?? false }
      return idle ? Self.idleProbeInterval : Self.probeInterval
    }
  }

  /// No one has read the shell's size this past interval.
  func needsProbe(_ id: String, at now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Bool {
    samples.withLock { samples in
      guard let sample = samples[id] else { return true }
      return now - sample.at >= 0.8
    }
  }

  /// The shells' combined output now.
  func reading(_ ids: [String], at now: TimeInterval) -> Reading {
    samples.withLock { samples in
      var reading = Reading()
      for id in ids {
        guard let sample = samples[id] else { continue }
        if now - sample.at <= Self.staleAfter { reading.bytesPerSecond += sample.bytesPerSecond }
        if let grewAt = sample.grewAt, now - grewAt < Self.outputWindow { reading.isOutput = true }
      }
      return reading
    }
  }

  func reset() { samples.withLock { $0.removeAll() } }

  private func prune(_ samples: inout [String: Sample], now: TimeInterval) {
    guard samples.count > 64 else { return }
    samples = samples.filter { now - $0.value.at < 60 }
  }
}

nonisolated struct ShellOutputMeterClient: Sendable {
  var record: @Sendable (_ id: String, _ size: Int) -> Void
}

nonisolated extension ShellOutputMeterClient: DependencyKey {
  static let liveValue = Self(
    record: { id, size in ShellOutputMeter.shared.record(id, size: size) }
  )
  static let testValue = Self(
    record: { _, _ in }
  )
}

nonisolated extension DependencyValues {
  var shellOutputMeter: ShellOutputMeterClient {
    get { self[ShellOutputMeterClient.self] }
    set { self[ShellOutputMeterClient.self] = newValue }
  }
}

/// The glyph's motion outlives a mounted view: a transcript cell reused, or
/// the capsule swapped for the panel, picks up where it was.
@MainActor
enum ShellGlyphModels {
  fileprivate static let shared = GlyphModelCache(ShellGlyphModel.init)
}

/// One glyph's simulation, stepped at a fixed rate from the meter's reading:
/// the measured byte rate becomes Poisson chunks, each an impulse.
@MainActor
final class ShellGlyphModel {
  nonisolated static let step = 1.0 / 120
  private var glyph: ShellPromptGlyph?
  private var feed = ShellOutputFeed()
  private var reduceMotion = false
  private var last: TimeInterval?
  private var pending = 0.0
  private var field: GyroField?
  var meter = ShellOutputMeter.shared

  var isLapping: Bool { glyph?.isLapping == true }

  /// Still, with nothing coming to move it: stepping on would draw the same
  /// field until the shells' output grows.
  func isResting(at now: TimeInterval, shellIDs: [String]) -> Bool {
    guard let glyph, glyph.state == .idle, glyph.isResting else { return false }
    return meter.reading(shellIDs, at: now).isQuiet
  }
  /// Time moved on in the last `advance`.
  private(set) var stepped = false

  func advance(to now: TimeInterval, shellIDs: [String], reduceMotion: Bool) -> GyroField {
    let reading = meter.reading(shellIDs, at: now)
    let state: ShellPromptGlyph.State = reading.isOutput ? .output : .idle
    if glyph == nil || reduceMotion != self.reduceMotion {
      // First sight: the state as it stands, settled, never an entrance.
      glyph = ShellPromptGlyph(state, reduceMotion: reduceMotion)
      self.reduceMotion = reduceMotion
      last = now
      field = nil
    }
    guard let glyph else { return GyroField(dots: [], glow: 0, weights: [:]) }
    if glyph.state != state { glyph.set(state) }
    // Resuming from a pause steps on from the held pose, at most 1/30 s.
    let rawStep = min(1.0 / 30, max(0, now - (last ?? now)))
    pending += AnimationTimeScale.shared.scaledDelta(rawStep)
    stepped = rawStep > 0
    last = now
    let rate = ShellOutputFeed.chunkRate(bytesPerSecond: reading.bytesPerSecond)
    var stepped = 0.0
    while pending >= Self.step {
      pending -= Self.step
      stepped += Self.step
      if !reduceMotion {
        for w in feed.chunks(rate: rate, dt: Self.step) { glyph.event(w) }
      }
      glyph.step(Self.step)
    }
    if stepped > 0 || field == nil {
      field = glyph.fill(GyroCell.seven, dt: max(stepped, 1.0 / 120))
    }
    return field ?? GyroField(dots: [], glow: 0, weights: [:])
  }
}

extension SessionFeature.State {
  /// The session's shells are read in its own directory, while the server
  /// answers: otherwise the glyph keeps moving on what it last measured.
  var shellGlyphProbe: ShellGlyphProbe? {
    guard requestsConnectionIsAvailable else { return nil }
    return session.map { ShellGlyphProbe(server: server, directory: $0.directory) }
  }
}
