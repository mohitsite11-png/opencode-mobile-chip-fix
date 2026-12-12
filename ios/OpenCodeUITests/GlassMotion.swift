import CoreGraphics
import Foundation

/// A `-lab-glass-trace` morph read as motion: per moving edge, its velocity
/// in points per 60 Hz frame and how that changes from one display callback
/// to the next. A spring from rest accelerates once, then only slows: any
/// later rise in speed is a stall caught up, a retargeted end, or a snap.
struct GlassMotion {
  struct Frame {
    let rect: CGRect
    /// Milliseconds since the phase began; older traces carry none.
    let time: Double?
  }

  /// One phase of a trace value: `x,y,w,h[@ms] …`.
  static func frames(_ phase: String, in value: String) -> [Frame]? {
    guard let entry = value.split(separator: "|").first(where: { $0.hasPrefix(phase + ":") }) else { return nil }
    return entry.dropFirst(phase.count + 1).split(separator: " ").compactMap { item in
      let parts = item.split(separator: "@")
      let numbers = parts[0].split(separator: ",").compactMap { Double($0) }
      guard numbers.count == 4 else { return nil }
      return Frame(
        rect: CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]),
        time: parts.count > 1 ? Double(parts[1]) : nil
      )
    }
  }

  /// A share traced each draw (`open-content: 0.00@12 …`), with its ms.
  static func shares(_ phase: String, in value: String) -> [(share: Double, time: Double)] {
    guard let entry = value.split(separator: "|").first(where: { $0.hasPrefix(phase + ":") }) else { return [] }
    return entry.dropFirst(phase.count + 1).split(separator: " ").compactMap { item in
      let parts = item.split(separator: "@")
      guard parts.count == 2, let share = Double(parts[0]), let time = Double(parts[1]) else { return nil }
      return (share, time)
    }
  }

  /// Every phase of a `-trace-history` value, oldest first.
  static func history(in value: String) -> [(name: String, start: Double, frames: [Frame])] {
    value.split(separator: "|").compactMap { entry in
      guard let colon = entry.firstIndex(of: ":") else { return nil }
      let head = entry[..<colon].split(separator: "@")
      guard head.count == 2, let start = Double(head[1]) else { return nil }
      return frames(String(entry[..<colon]), in: String(entry)).map { (String(head[0]), start, $0) }
    }
  }

  /// The largest step any edge takes in one 60 Hz frame (a step over a
  /// stall counts per frame it spans), within each phase and from one
  /// phase's last frame to the next one's first, where a reversal has to
  /// carry on from where it was: a jump or a snap shows as a step far past
  /// what a spring moves in a frame.
  static func largestStep(_ phases: [(name: String, start: Double, frames: [Frame])]) -> (step: CGFloat, at: String) {
    var worst: (step: CGFloat, at: String) = (0, "")
    func step(_ a: Frame, _ b: Frame, frames: CGFloat, at: String) {
      let edges: [(CGRect) -> CGFloat] = [\.minX, \.minY, \.maxX, \.maxY]
      let move = edges.map { abs($0(b.rect) - $0(a.rect)) }.max() ?? 0
      let perFrame = move / max(frames, 1)
      if perFrame > worst.step { worst = (perFrame, at) }
    }
    var previous: (frame: Frame, at: Double)?
    for (index, phase) in phases.enumerated() {
      // Only where it interrupted the one before mid-flight: once a phase
      // has come to rest (or closed), what it grows from may have moved.
      if let previous, let first = phase.frames.first, phase.start + (first.time ?? 0) - previous.at < 100 {
        step(previous.frame, first, frames: 1, at: "into \(phase.name) #\(index)")
      }
      for (a, b) in zip(phase.frames, phase.frames.dropFirst()) {
        let frames = a.time.flatMap { t0 in b.time.map { CGFloat(($0 - t0) / (1000 / 60)).rounded() } } ?? 1
        step(a, b, frames: frames, at: "\(phase.name) #\(index) @\(Int(b.time ?? 0)) ms")
      }
      if let last = phase.frames.last { previous = (last, phase.start + (last.time ?? 0)) }
    }
    return worst
  }

  /// The largest out-and-back: a frame where an edge leaves its path by more
  /// than `threshold` and the next frame puts it back (a frame drawn from
  /// the wrong source or rest, the pop a person sees as a flash), across
  /// phases joined where one interrupted the next.
  static func largestExcursion(_ phases: [(name: String, start: Double, frames: [Frame])], threshold: CGFloat = 24) -> (size: CGFloat, at: String) {
    var worst: (size: CGFloat, at: String) = (0, "")
    var run: [(Frame, String)] = []
    var previousEnd: Double?
    for (index, phase) in phases.enumerated() {
      if let previousEnd, let first = phase.frames.first, phase.start + (first.time ?? 0) - previousEnd >= 100 { run = [] }
      run += phase.frames.map { ($0, "\(phase.name) #\(index) @\(Int($0.time ?? 0)) ms") }
      if let last = phase.frames.last { previousEnd = phase.start + (last.time ?? 0) }
      guard run.count >= 3 else { continue }
    }
    let edges: [(CGRect) -> CGFloat] = [\.minX, \.minY, \.maxX, \.maxY]
    for i in run.indices.dropFirst().dropLast() {
      let (a, b, c) = (run[i - 1].0.rect, run[i].0.rect, run[i + 1].0.rect)
      for edge in edges {
        let out = edge(b) - edge(a), back = edge(c) - edge(b)
        // Out one way, then most of the way back.
        if abs(out) > threshold, out * back < 0, abs(back) > abs(out) * 0.66, abs(out) > worst.size {
          worst = (abs(out), run[i].1)
        }
      }
    }
    return worst
  }

  /// `<phase>-coverage: min,frames,found`: the least glass (pt², weighted by
  /// opacity) of the followed shape in any one frame from the one it was
  /// found on, how many frames that was, and which callback found it (-1:
  /// never).
  static func coverage(_ phase: String, in value: String) -> (min: CGFloat, frames: Int, foundAt: Int)? {
    guard let entry = value.split(separator: "|").first(where: { $0.hasPrefix(phase + "-coverage:") }) else { return nil }
    let numbers = entry.dropFirst(phase.count + "-coverage:".count).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard numbers.count == 3 else { return nil }
    return (CGFloat(numbers[0]), Int(numbers[1]), Int(numbers[2]))
  }

  /// `<phase>-glyphs: moved,callbacks,still,group`: for the group of the
  /// glass's orbs and shell glyphs (the capsule's, the panel's rows) that
  /// held still longest, how many display callbacks found it had stepped,
  /// out of how many, and that longest stretch (ms).
  static func glyphs(_ phase: String, in value: String) -> (moved: Int, callbacks: Int, stillMs: Double)? {
    guard let entry = value.split(separator: "|").first(where: { $0.hasPrefix(phase + "-glyphs:") }) else { return nil }
    let numbers = entry.dropFirst(phase.count + "-glyphs:".count).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard numbers.count == 3 else { return nil }
    return (Int(numbers[0]), Int(numbers[1]), numbers[2])
  }

  struct Edge: CustomStringConvertible {
    let name: String
    let travel: CGFloat
    /// The fastest step, points per 60 Hz frame.
    let peak: CGFloat
    /// The largest change of speed between neighbouring steps (each over two
    /// frames), from rest to rest, as a share of the travel. A spring's
    /// first frames set it.
    let jump: CGFloat
    /// After the fastest step, the largest gain in speed (points per frame,
    /// over two frames): zero for a spring that only slows.
    let rise: CGFloat
    let riseFrame: Int
    /// Past the end, toward where it was heading.
    let overshoot: CGFloat
    /// The last step into rest.
    let landing: CGFloat
    /// How much faster that last step was than the one before: a glass
    /// handed back before it settled jumps the rest of the way.
    let snap: CGFloat
    /// Mid-flight frames that showed nothing new.
    let held: Int
    /// From the phase's start to the first and last moving frames.
    let startMs: Double?
    let settleMs: Double?
    /// Display callbacks more than 1.5 frames apart while it moved.
    let hitches: Int

    var description: String {
      func ms(_ value: Double?) -> String { value.map { String(format: "%.0f ms", $0) } ?? "–" }
      return String(
        format: "%@: travel %.0f, peak %.1f pt/f, jump %.3f×travel, rise %.1f pt/f @%d, overshoot %.1f, landing %.1f, snap %.1f, held %d, ",
        name, travel, peak, jump, rise, riseFrame, overshoot, landing, snap, held
      ) + "start \(ms(startMs)), settled \(ms(settleMs)), hitches \(hitches)"
    }
  }

  let frames: [Frame]
  /// Whole-point traces round each edge by up to half a point.
  var precision: CGFloat {
    frames.contains { $0.time != nil } ? 0.05 : 0.5
  }

  /// One edge's motion, from its first position to its last.
  func edge(_ name: String, _ position: (CGRect) -> CGFloat) -> Edge {
    let x = frames.map { position($0.rect) }
    let times = frames.map(\.time)
    guard let first = x.first, let last = x.last, x.count > 2 else {
      return Edge(name: name, travel: 0, peak: 0, jump: 0, rise: 0, riseFrame: 0, overshoot: 0, landing: 0, snap: 0, held: 0, startMs: nil, settleMs: nil, hitches: 0)
    }
    let travel = last - first
    let direction: CGFloat = travel >= 0 ? 1 : -1
    let begin = max(1, x.indices.first { abs(x[$0] - first) > 0.5 } ?? 1)
    let end = max(begin, min(x.count - 1, x.indices.last { abs(x[$0] - last) > 0.5 }.map { $0 + 1 } ?? begin))
    func frameCount(_ i: Int) -> CGFloat {
      guard let a = times[i - 1], let b = times[i] else { return 1 }
      return max(0.5, CGFloat((b - a) / (1000 / 60)))
    }
    // Steps from rest to rest, in points and 60 Hz frames. A frame that
    // shows nothing new mid-flight joins the step before it: the trace's
    // callback and the app's commit can fall either side of each other,
    // so a step can land a frame early and then hold, and a 30 Hz stretch
    // shows every value twice. Neither bends the curve; a kink, a
    // retargeted end, or a snap does.
    var steps: [(dx: CGFloat, frames: CGFloat, index: Int)] = []
    var held = 0
    for i in begin...end {
      let dx = x[i] - x[i - 1]
      if i > begin, i < end, abs(dx) <= precision / 5, let previous = steps.last {
        steps[steps.count - 1] = (previous.dx, previous.frames + frameCount(i), previous.index)
        held += 1
      } else {
        steps.append((dx, frameCount(i), i))
      }
    }
    let speeds = steps.map { $0.dx / $0.frames * direction }
    // The trace's callback and the app's commit also trade places from one
    // frame to the next, so a step can read a little long and the next a
    // little short. Speeds are judged over two steps at a time; the last
    // step into rest is judged alone, so a snap still shows.
    let paired = steps.count < 2 ? speeds : (0..<(steps.count - 1)).map { k in
      (steps[k].dx + steps[k + 1].dx) / (steps[k].frames + steps[k + 1].frames) * direction
    }
    // From rest, through every step, back to rest.
    let changes = zip([0] + paired, paired + [0]).map { abs($1 - $0) }
    let jump = changes.max() ?? 0
    let peak = paired.indices.max { paired[$0] < paired[$1] } ?? 0
    var rise: CGFloat = 0
    var riseFrame = 0
    for k in paired.indices where k > peak && abs(paired[k]) - abs(paired[k - 1]) > rise {
      rise = abs(paired[k]) - abs(paired[k - 1])
      riseFrame = steps[k].index
    }
    let snap = speeds.count > 1 ? abs(speeds[speeds.count - 1]) - abs(speeds[speeds.count - 2]) : 0
    let overshoot = x.map { ($0 - last) * direction }.max() ?? 0
    let hitches = (begin...end).filter { frameCount($0) > 1.5 }.count
    return Edge(
      name: name, travel: abs(travel), peak: paired.isEmpty ? 0 : paired[peak], jump: abs(travel) > 0 ? jump / abs(travel) : 0,
      rise: rise, riseFrame: riseFrame, overshoot: max(0, overshoot), landing: abs(speeds.last ?? 0), snap: max(0, snap), held: held,
      startMs: times[begin], settleMs: times[end], hitches: hitches
    )
  }

  /// The two edges that move: the glass grows upward and across.
  var edges: [Edge] {
    [edge("top", \.minY), edge("trailing", \.maxX)]
  }
}
