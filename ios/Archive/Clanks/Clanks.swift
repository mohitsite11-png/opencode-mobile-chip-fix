import Dependencies
import Observation
import SwiftUI
import Synchronization

/// Clanks: a toy robot for a pinned session, with a little terminal for a face.
/// A hidden setting (five taps on the server card in Settings) turns them on;
/// then press and hold a pinned session, pick "???", and meet one.
struct Clank: Hashable, Codable {
  var name: String
  var head = 0, antenna = 1, ears = 1, rivets = true, paint = 0, screen = 0

  static let heads = ["Box", "Tall", "CRT", "Dome", "Can"]
  static let antennas = ["None", "Bulb", "Spring", "Dish", "Rabbit", "Prop"]
  static let earsKinds = ["None", "Bolts", "Dials", "Grills"]
  static let paints: [Color] = [
    Color(red: 0.90, green: 0.33, blue: 0.25), Color(red: 0.96, green: 0.72, blue: 0.22), Color(red: 0.38, green: 0.70, blue: 0.52),
    Color(red: 0.30, green: 0.52, blue: 0.86), Color(red: 0.62, green: 0.50, blue: 0.86), Color(red: 0.90, green: 0.86, blue: 0.78),
    Color(red: 0.30, green: 0.32, blue: 0.36), Color(red: 0.95, green: 0.52, blue: 0.66),
  ]
  static let screens: [Color] = [
    Color(red: 0.45, green: 1.00, blue: 0.55), Color(red: 1.00, green: 0.70, blue: 0.25), Color(red: 0.45, green: 0.85, blue: 1.00),
    Color(red: 0.95, green: 0.95, blue: 0.92), Color(red: 1.00, green: 0.45, blue: 0.75),
  ]
  static let names = ["Sprocket", "Bolt", "Gizmo", "Rivet", "Dynamo", "Servo", "Tinker", "Ratchet", "Widget", "Cog", "Sparky", "Doohickey"]

  static func random(seed: UInt64) -> Self {
    var h = seed &* 0x9E3779B97F4A7C15 | 1
    func pick(_ n: Int) -> Int { h ^= h << 13; h ^= h >> 7; h ^= h << 17; return Int(h % UInt64(n)) }
    return Self(name: names[pick(names.count)], head: pick(heads.count), antenna: pick(antennas.count), ears: pick(earsKinds.count),
                rivets: pick(2) == 0, paint: pick(paints.count), screen: pick(screens.count))
  }
}

enum ClankMood: String, CaseIterable {
  case idle = "idle", thinking = "thinking…", working = "running tools", talking = "talking", done = "done", failed = "failed"
}

/// The face, as an 11 × 7 grid of pixels, for a mood at a moment.
enum ClankFace {
  static let cols = 11, rows = 7

  static func pixels(_ mood: ClankMood, t: Double, since: Double, seed: Double) -> [Float] {
    var g = [Float](repeating: 0, count: cols * rows)
    func set(_ x: Int, _ y: Int, _ v: Float = 1) {
      guard x >= 0, y >= 0, x < cols, y < rows else { return }
      g[y * cols + x] = v
    }
    func eyes(dx: Int = 0, dy: Int = 0, blink: Bool = false) {
      for x0 in [2, 7] {
        for x in x0..<(x0 + 2) {
          if blink { set(x + dx, 3 + dy) } else { for y in 2...4 { set(x + dx, y + dy) } }
        }
      }
    }
    let period = 3.3 + seed
    let blink = (t + seed * 2).truncatingRemainder(dividingBy: period) < 0.14
    switch mood {
    case .idle:
      // Glances around every so often; mostly looks at you.
      let glance = Int((t + seed * 3) / 1.6)
      let r = (sin(Double(glance) * 12.9898 + seed) * 43758.5453).truncatingRemainder(dividingBy: 1)
      eyes(dx: r > 0.55 ? 1 : r < -0.55 ? -1 : 0, blink: blink)
    case .thinking:
      eyes(dx: 1, dy: -1, blink: blink)
      let n = Int(since * 3) % 4
      for i in 0..<n { set(3 + i * 2, 6) }
    case .working:
      // A prompt, a few characters being typed, and a blinking cursor.
      for (x, y) in [(0, 1), (1, 2), (2, 3), (1, 4), (0, 5)] { set(x, y) }
      let typed = Int(since * 5) % 6
      for i in 0..<typed {
        let h = 1 + Int(abs(sin(Double(i) * 7.1 + floor(since / 1.2)) * 3))
        for y in (6 - h)...5 { set(4 + i, y, 0.8) }
      }
      if Int(t * 2.5) % 2 == 0, typed < 6 { set(4 + typed, 5); set(4 + typed, 4) }
    case .talking:
      eyes(dy: -1, blink: blink)
      let level = abs(sin(t * 9) * sin(t * 5.3 + 1))
      let w = Int(level * 3.5)
      for x in (5 - w)...(5 + w) { set(x, 5) }
      if w > 1 { for x in (5 - w + 1)...(5 + w - 1) { set(x, 6) } }
    case .done:
      for (x, y) in [(0, 4), (1, 3), (2, 2), (3, 3), (4, 4)] { set(x, y); set(x + 6, y) }
    case .failed:
      for x0 in [1, 7] {
        for i in 0..<3 { set(x0 + i, 2 + i); set(x0 + 2 - i, 2 + i) }
      }
      for x in 4...6 { set(x, 6) }
    }
    return g
  }
}

struct ClankAvatar: View {
  var clank: Clank
  var mood: ClankMood
  var since: Double
  var time: Double
  var seed: Double = 0
  var power: Double = 1
  /// 1 is a solid black silhouette ("Who's that Clank?"); 0 is revealed.
  var silhouette: Double = 0
  /// Upright and in place, for portraits: no jolt, droop, hop or rattle.
  var still = false
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let (c, px, screen) = inputs()
    GeometryReader { proxy in
      Rectangle().fill(.white)
        .colorEffect(ShaderLibrary.clank(.float2(proxy.size), .color(Clank.paints[clank.paint]), .color(screen),
                                         .floatArray(c), .floatArray(px)))
    }
    .aspectRatio(1, contentMode: .fit)
  }

  private func inputs() -> ([Float], [Float], Color) {
    // The clank's jolt when its mood changes: a quick, stiff wobble that
    // settles, like tin. Working rattles; done hops; failed droops.
    let jolt = exp(-since * 7) * cos(since * 32)
    var tilt = 0.10 * jolt
    var dx = 0.0, dy = -0.05 * max(0, jolt)
    switch mood {
    case .working: dx += 0.01 * sin(time * 80); tilt += 0.008 * sin(time * 53)
    case .thinking: tilt += 0.06 * sin(time * 1.8)
    case .done: dy += since < 0.5 ? sin(since / 0.5 * .pi) * 0.18 : 0
    case .failed: tilt = -0.12 * (1 - exp(-since * 6)) + 0.08 * jolt; dy -= 0.04 * (1 - exp(-since * 6))
    default: break
    }
    if still { tilt = 0; dx = 0; dy = 0 }
    let light: Double = switch mood {
    case .idle: 0.35 + 0.2 * sin(time * 1.5 + seed)
    case .thinking: Int(time * 3) % 2 == 0 ? 1 : 0.25
    case .working: Int(time * 7) % 2 == 0 ? 1 : 0.35
    case .talking: 0.6 + 0.4 * abs(sin(time * 9))
    case .done: 1
    case .failed: 0.05
    }
    let c: [Float] = [time + seed * 7, Double(clank.head), Double(clank.antenna), Double(clank.ears), clank.rivets ? 1 : 0,
                      colorScheme == .dark ? 1 : 0, tilt, dx, dy, light * power, Double(ClankFace.cols), Double(ClankFace.rows),
                      power, silhouette].map(Float.init)
    let px = ClankFace.pixels(mood, t: time, since: since, seed: seed)
    let screen = mood == .failed ? Color(red: 1, green: 0.32, blue: 0.3) : Clank.screens[clank.screen]
    return (c, px, screen)
  }
}

// MARK: - Editor

/// Build or edit a pinned session's clank. Hosted in a NavigationStack.
struct ClankEditor: View {
  var title: String
  @State var clank: Clank
  var save: (Clank) -> Void
  var cancel: () -> Void
  @Environment(\.scenePhase) private var scenePhase
  @State private var start = Date()
  @State private var rolls: UInt64 = 0

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: scenePhase != .active)) { context in
      let t = context.date.timeIntervalSince(start)
      // The preview runs through every mood, so you see it work.
      let hold = 2.4
      let i = Int(t / hold)
      let mood = ClankMood.allCases[i % ClankMood.allCases.count]
      let since = t - Double(i) * hold
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          VStack(spacing: 4) {
            ClankAvatar(clank: clank, mood: mood, since: since, time: t)
              .frame(width: 180)
            TextField("Name", text: $clank.name)
              .font(.custom("BerkeleyMonoVariable-Regular", size: 20, relativeTo: .title3).weight(.semibold))
              .multilineTextAlignment(.center)
            Text(mood.rawValue).font(.custom("BerkeleyMonoVariable-Regular", size: 13, relativeTo: .caption))
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity)

          swatches("Paint", Clank.paints, \.paint)
          swatches("Screen", Clank.screens, \.screen)
          HStack {
            Toggle("Rivets", isOn: $clank.rivets).fixedSize()
            Spacer()
            Button("Surprise Me", systemImage: "dice") {
              rolls &+= 1
              let name = clank.name
              clank = .random(seed: UInt64(Date().timeIntervalSince1970 * 1000) &+ rolls)
              clank.name = name
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("clank-rebuild")
          }
          picker("Head", Clank.heads, \.head, t: t)
          picker("Antenna", Clank.antennas, \.antenna, t: t)
          picker("Ears", Clank.earsKinds, \.ears, t: t)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
      }
    }
    .navigationTitle(title)
    .screenName("Settings › Clanks › Clank")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
      ToolbarItem(placement: .confirmationAction) {
        Button("Save") { save(clank) }.accessibilityIdentifier("clank-save")
      }
    }
  }

  private func picker(_ title: String, _ options: [String], _ key: WritableKeyPath<Clank, Int>, t: Double) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(options.indices, id: \.self) { i in
            var option = clank
            let _ = option[keyPath: key] = i
            Button {
              withAnimation(.snappy) { clank[keyPath: key] = i }
            } label: {
              VStack(spacing: 0) {
                ClankAvatar(clank: option, mood: .idle, since: 9, time: t, seed: Double(i) * 0.3).frame(width: 64)
                Text(options[i]).font(.caption2).foregroundStyle(.secondary)
              }
              .padding(4)
              .background(clank[keyPath: key] == i ? Color.primary.opacity(0.12) : .clear, in: .rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("clank-\(title.lowercased())-\(i)")
          }
        }
      }
    }
  }

  private func swatches(_ title: String, _ colors: [Color], _ key: WritableKeyPath<Clank, Int>) -> some View {
    HStack(spacing: 10) {
      Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
      ForEach(colors.indices, id: \.self) { i in
        Button { clank[keyPath: key] = i } label: {
          Circle().fill(colors[i]).frame(width: 26, height: 26)
            .overlay { Circle().strokeBorder(Color.primary, lineWidth: clank[keyPath: key] == i ? 2.5 : 0).padding(-4) }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("clank-\(title.lowercased())-\(i)")
      }
    }
  }
}

// MARK: - Store

/// Which pinned sessions have a clank. Kept on this phone, by session ID.
nonisolated final class ClankStore: Observable, Sendable {
  fileprivate static let live = ClankStore(defaults: .standard, filesPortraits: true)
  private static let key = "clanks"

  private struct State {
    var clanks: [String: Clank] = [:]
    var madeAt: [String: Date] = [:]
  }

  private let state: Mutex<State>
  private let registrar = ObservationRegistrar()
  private nonisolated(unsafe) let defaults: UserDefaults?
  private let filesPortraits: Bool

  init(defaults: UserDefaults?, filesPortraits: Bool = false) {
    self.defaults = defaults
    self.filesPortraits = filesPortraits
    let data = defaults?.data(forKey: Self.key)
    let loaded = data.flatMap { try? JSONDecoder().decode([String: Clank].self, from: $0) } ?? [:]
    state = Mutex(State(clanks: loaded))
    guard filesPortraits else { return }
    // Clanks made before notifications used them have no portraits yet, and
    // older portraits are drawn again when the portrait changes.
    let current = defaults?.integer(forKey: "clank-portrait-version") == ClankPortrait.version
    let missing = loaded.filter { !current || !ClankShelf.hasPortraits(for: $0.key) }
    defaults?.set(ClankPortrait.version, forKey: "clank-portrait-version")
    if !missing.isEmpty {
      Task { @MainActor in
        for (sessionID, clank) in missing { ClankPortrait.file(clank, for: sessionID) }
      }
    }
  }

  var clanks: [String: Clank] {
    registrar.access(self, keyPath: \.clanks)
    return state.withLock { $0.clanks }
  }

  /// When each clank was made, so its screen can switch on in the drawer.
  var madeAt: [String: Date] {
    registrar.access(self, keyPath: \.madeAt)
    return state.withLock { $0.madeAt }
  }

  @MainActor
  func set(_ clank: Clank?, for sessionID: String) {
    let encoded: Data? = registrar.withMutation(of: self, keyPath: \.clanks) {
      registrar.withMutation(of: self, keyPath: \.madeAt) {
        state.withLock {
          if $0.clanks[sessionID] == nil, clank != nil { $0.madeAt[sessionID] = .now }
          $0.clanks[sessionID] = clank
          return try? JSONEncoder().encode($0.clanks)
        }
      }
    }
    defaults?.set(encoded, forKey: Self.key)
    guard filesPortraits else { return }
    // Its portraits, for the session's notifications.
    if let clank { ClankPortrait.file(clank, for: sessionID) } else { ClankShelf.remove(for: sessionID) }
  }

  func replaceAll(_ clanks: [String: Clank]) {
    registrar.withMutation(of: self, keyPath: \.clanks) {
      registrar.withMutation(of: self, keyPath: \.madeAt) {
        state.withLock {
          $0.clanks = clanks
          $0.madeAt = [:]
        }
      }
    }
  }
}

nonisolated extension ClankStore: DependencyKey {
  static let liveValue = ClankStore.live
  static var testValue: ClankStore { ClankStore(defaults: nil, filesPortraits: false) }
}

nonisolated extension DependencyValues {
  var clanks: ClankStore {
    get { self[ClankStore.self] }
    set { self[ClankStore.self] = newValue }
  }
}

extension EnvironmentValues {
  @Entry var clankStore: ClankStore?
}

/// A clank rendered as a notification avatar: the clank, upright and still,
/// on a dark tile lit by its screen. iOS crops avatars to a circle; the
/// clank's centre of mass sits at the circle's centre, so its head (where its
/// weight is) reads as centred and the antenna rises above it.
struct ClankPortrait: View {
  var cutout: Cutout
  var glow: Color

  static let side: CGFloat = 240
  /// The clank's outline fits a box this share of the circle's diameter,
  /// leaving the antenna headroom once the head is centred.
  static let fit: CGFloat = 0.68
  /// Bumped when portraits change, so saved ones are drawn again.
  static let version = 2

  /// The clank alone, cropped to what it draws, and where its mass is centred
  /// (0…1 across and down the crop).
  struct Cutout {
    var image: UIImage
    var center: CGPoint
  }

  var body: some View {
    let size = cutout.image.size
    let scale = Self.side * Self.fit / max(size.width, size.height, 1)
    // Just the clank, on transparent: the notification's avatar is the clank itself.
    ZStack {
      Image(uiImage: cutout.image)
        .resizable()
        .frame(width: size.width * scale, height: size.height * scale)
        .offset(x: (0.5 - cutout.center.x) * size.width * scale, y: (0.5 - cutout.center.y) * size.height * scale)
    }
    .frame(width: Self.side, height: Self.side)
  }

  private static func mood(_ face: ClankShelf.Face) -> ClankMood {
    switch face {
    case .done: .done
    case .failed: .failed
    case .idle: .idle
    }
  }

  /// Where a clank's mass sits in its avatar's frame (0…1 across and down),
  /// so a live avatar can be centred on it like the notification portraits.
  /// Measured once per look.
  static func massCenter(of clank: Clank) -> CGPoint {
    if let known = massCenters[clank] { return known }
    let renderer = ImageRenderer(content:
      ClankAvatar(clank: clank, mood: .idle, since: 9, time: 1.2, still: true)
        .frame(width: side, height: side)
        .environment(\.colorScheme, .dark)
    )
    renderer.scale = 1
    var center = CGPoint(x: 0.5, y: 0.5)
    if let image = renderer.cgImage, let solid = solidPixels(of: image) {
      center = CGPoint(x: solid.centroid.x / CGFloat(image.width), y: solid.centroid.y / CGFloat(image.height))
    }
    massCenters[clank] = center
    return center
  }
  private static var massCenters: [Clank: CGPoint] = [:]

  /// The clank alone, on transparent, cropped to what it actually draws.
  static func cutout(_ clank: Clank, face: ClankShelf.Face) -> Cutout? {
    let renderer = ImageRenderer(content:
      ClankAvatar(clank: clank, mood: mood(face), since: 9, time: 1.2, still: true)
        .frame(width: side, height: side)
        .environment(\.colorScheme, .dark)
    )
    renderer.scale = 3
    guard let image = renderer.cgImage, let solid = solidPixels(of: image),
          let cropped = image.cropping(to: solid.bounds) else { return nil }
    return Cutout(
      image: UIImage(cgImage: cropped, scale: 3, orientation: .up),
      center: CGPoint(x: (solid.centroid.x - solid.bounds.minX) / solid.bounds.width,
                      y: (solid.centroid.y - solid.bounds.minY) / solid.bounds.height)
    )
  }

  /// The pixels that are clearly drawn (the soft ground shadow and the bulb's
  /// faint halo don't count): their bounding box and their centre of mass.
  private static func solidPixels(of image: CGImage) -> (bounds: CGRect, centroid: CGPoint)? {
    let width = image.width, height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var minX = width, minY = height, maxX = -1, maxY = -1
    var sumX = 0, sumY = 0, count = 0
    for y in 0..<height {
      for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 140 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        sumX += x; sumY += y; count += 1
      }
    }
    guard count > 0 else { return nil }
    let bounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1).insetBy(dx: -2, dy: -2)
    return (bounds, CGPoint(x: Double(sumX) / Double(count) + 0.5, y: Double(sumY) / Double(count) + 0.5))
  }

  /// Renders every face and files them, with the clank's name, for `sessionID`.
  static func file(_ clank: Clank, for sessionID: String) {
    var portraits: [ClankShelf.Face: Data] = [:]
    for face in ClankShelf.Face.allCases {
      guard let cutout = cutout(clank, face: face) else { continue }
      let glow = face == .failed ? Color(red: 1, green: 0.32, blue: 0.3) : Clank.screens[clank.screen]
      let renderer = ImageRenderer(content: ClankPortrait(cutout: cutout, glow: glow))
      renderer.scale = 2
      renderer.isOpaque = false
      if let data = renderer.uiImage?.pngData() { portraits[face] = data }
    }
    ClankShelf.store(name: clank.name, portraits: portraits, for: sessionID)
  }
}

/// What a pinned row's long-press opened: meeting a new clank, or editing one.
struct ClankSheet: Identifiable {
  enum Kind { case meet, edit }
  var sessionID: String
  var kind: Kind
  var id: String { sessionID }
}

/// The sheet's root: "Who's that Clank?" for a new one, the editor for an old one.
struct ClankSheetView: View {
  var sheet: ClankSheet
  var clankStore: ClankStore = DependencyValues._current.clanks
  var close: () -> Void
  @State private var path: [Clank] = []

  var body: some View {
    NavigationStack(path: $path) {
      Group {
        if sheet.kind == .edit, let clank = clankStore.clanks[sheet.sessionID] {
          ClankEditor(title: "Edit Clank", clank: clank, save: { save($0) }, cancel: close)
        } else {
          ClankReveal(makeItYours: { path.append($0) }, cancel: close)
        }
      }
      .navigationDestination(for: Clank.self) { clank in
        ClankEditor(title: "Make It Yours", clank: clank, save: { save($0) }, cancel: close)
          .navigationBarBackButtonHidden()
      }
    }
  }

  private func save(_ clank: Clank) {
    clankStore.set(clank, for: sheet.sessionID)
    close()
  }
}

// MARK: - Who's that Clank?

/// A clank waking up in the dark. It waits as a backlit silhouette under one
/// soft spotlight, haze and dust drifting through the beam. Tap it: the light
/// warms and comes up, the clank is lit, its screen switches on like a CRT
/// and tints the haze, and its name types out. Then make it yours, or roll
/// another.
struct ClankReveal: View {
  var makeItYours: (Clank) -> Void
  var cancel: () -> Void
  @State private var clank = Clank.random(seed: UInt64(Date().timeIntervalSince1970 * 1000))
  @State private var start = Date()
  @State private var arrived = Date()
  @State private var wokeAt: Date?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  // The wake-up, in seconds after the tap.
  private static let lightUp = 0.9        // lamp warms and brightens; the clank is lit
  private static let powerOn = (0.45, 1.25) // screen switches on
  private static let typeFrom = 1.2       // name starts typing
  private static let buttonsAt = 1.9

  private static let mono = "BerkeleyMonoVariable-Regular"

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: scenePhase != .active)) { context in
      let t = context.date.timeIntervalSince(start)
      let arrive = Self.ease(min(1, context.date.timeIntervalSince(arrived) / 0.9))
      let since = wokeAt.map { context.date.timeIntervalSince($0) }
      let light = since.map { Self.ease(min(1, $0 / Self.lightUp)) } ?? 0
      let power = since.map { min(1, max(0, ($0 - Self.powerOn.0) / (Self.powerOn.1 - Self.powerOn.0))) } ?? 0
      let awake = (since ?? 0) >= Self.powerOn.1
      let glow = Clank.screens[clank.screen]
      GeometryReader { proxy in
        let size = proxy.size
        let center = CGPoint(x: size.width / 2, y: size.height * 0.47)
        let clankSide: CGFloat = 340
        // Where the clank stands: just under its head (the shader's ground line).
        let floorY = center.y + clankSide * 0.5 * 0.6 * 0.98
        let drift = reduceMotion || since != nil ? 0 : sin(t * 1.3) * 3
        ZStack {
          Rectangle()
            .colorEffect(ShaderLibrary.clankStage(
              .float2(size), .float2(center), .float(floorY), .float(reduceMotion ? 0 : t),
              .float(light), .color(glow), .float(power)
            ))

          // Its reflection on the floor, faint and fading away.
          clankView(since: since, t: t, light: light, power: power, awake: awake)
            .frame(width: clankSide, height: clankSide)
            .scaleEffect(x: 1, y: -1)
            .mask(LinearGradient(colors: [.black.opacity(0.22), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.45)))
            .blur(radius: 1.5)
            .position(x: center.x, y: center.y + 2 * (floorY - center.y) - 4)
            .opacity(arrive * (0.35 + 0.65 * light))
            .allowsHitTesting(false)

          Button {
            guard wokeAt == nil else { return }
            wokeAt = .now
          } label: {
            clankView(since: since, t: t, light: light, power: power, awake: awake)
              .frame(width: clankSide, height: clankSide)
          }
          .buttonStyle(.plain)
          .position(x: center.x, y: center.y + drift)
          .opacity(arrive)
          .accessibilityLabel(since == nil ? "Wake the clank" : clank.name)
          .accessibilityIdentifier("clank-silhouette")

          // Words: quiet before, the name typed out after.
          VStack(spacing: 10) {
            Text(since == nil ? "WHO’S THAT CLANK?" : "SAY HELLO TO")
              .font(.custom(Self.mono, size: 13, relativeTo: .footnote).weight(.medium))
              .tracking(3)
              .foregroundStyle(.white.opacity(0.55))
              .contentTransition(.opacity)
            nameLine(since: since, t: t, glow: glow)
          }
          .position(x: center.x, y: size.height * 0.2)
          .opacity(arrive)

          if since == nil {
            Text("Tap to wake it")
              .font(.custom(Self.mono, size: 13, relativeTo: .footnote))
              .tracking(1)
              .foregroundStyle(.white.opacity(0.35 + 0.15 * sin(t * 2)))
              .position(x: center.x, y: floorY + 92)
              .opacity(arrive)
          }

          if let since, since > Self.buttonsAt {
            let k = Self.ease(min(1, (since - Self.buttonsAt) / 0.45))
            VStack(spacing: 6) {
              Button { makeItYours(clank) } label: {
                Text("Make It Yours")
                  .font(.body.weight(.semibold))
                  .foregroundStyle(.black)
                  .frame(maxWidth: .infinity)
                  .padding(.vertical, 15)
                  .background(.white, in: .capsule)
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("clank-make-it-yours")
              Button("Roll Another") {
                clank = .random(seed: UInt64(Date().timeIntervalSince1970 * 1000))
                wokeAt = nil
                arrived = .now
              }
              .font(.body)
              .foregroundStyle(.white.opacity(0.7))
              .padding(.vertical, 10)
            }
            .padding(.horizontal, 32)
            .frame(width: size.width)
            .position(x: center.x, y: size.height - 110)
            .opacity(k)
            .offset(y: 14 * (1 - k))
          }
        }
      }
      .ignoresSafeArea()
    }
    .haptic(.confirm, trigger: wokeAt) { _, new in new != nil }
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
    }
    .toolbarBackground(.hidden, for: .navigationBar)
    .preferredColorScheme(.dark)
  }

  private func clankView(since: Double?, t: Double, light: Double, power: Double, awake: Bool) -> some View {
    ClankAvatar(
      clank: clank,
      mood: awake ? .done : .idle,
      since: awake ? (since ?? 0) - Self.powerOn.1 : 9,
      time: t,
      power: since == nil ? 0 : power,
      silhouette: 1 - light,
      still: !awake
    )
  }

  /// The name, typed a letter at a time behind a block cursor in the screen's colour.
  private func nameLine(since: Double?, t: Double, glow: Color) -> some View {
    let name = clank.name
    let typed = since.map { min(name.count, max(0, Int(($0 - Self.typeFrom) * 16))) } ?? 0
    let blinkOn = Int(t * 2.4) % 2 == 0 || (since.map { $0 - Self.typeFrom < Double(name.count) / 16 } ?? false)
    return HStack(spacing: 2) {
      Text(String(name.prefix(typed)))
        .font(.custom(Self.mono, size: 40, relativeTo: .largeTitle).weight(.semibold))
        .foregroundStyle(.white)
      RoundedRectangle(cornerRadius: 2)
        .fill(glow)
        .frame(width: 18, height: 36)
        .opacity(since != nil && blinkOn ? 1 : 0)
        .shadow(color: glow.opacity(0.7), radius: 8)
    }
    .frame(height: 48)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(since == nil ? "" : name)
  }

  private static func ease(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
}

// MARK: - Drawer

/// A pinned row's clank, following its session: working while it runs,
/// thinking while it waits for you, pleased when there's something new.
struct ClankRowAvatar: View {
  var clank: Clank
  var sessionID: String
  var mood: ClankMood
  var madeAt: Date? = nil
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var changedAt = Date()

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || scenePhase != .active)) { context in
      let now = context.date
      let age = madeAt.map { now.timeIntervalSince($0) } ?? 99
      ClankAvatar(
        clank: clank,
        mood: reduceMotion || age >= 1.2 ? mood : .idle,
        since: reduceMotion ? 99 : min(now.timeIntervalSince(changedAt), age),
        time: now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 10_000),
        seed: Double(abs(sessionID.hashValue % 97)) / 97,
        power: reduceMotion ? 1 : min(1, max(0, (age - 0.25) / 0.9)),
        still: reduceMotion
      )
    }
    .onChange(of: mood) { changedAt = .now }
    .accessibilityHidden(true)
  }
}

// MARK: - Settings & Playground Fixtures

/// Settings → Clanks, found by tapping the server card five times.
struct ClankSettingsView: View {
  @Binding var clanksEnabled: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var start = Date()

  var body: some View {
    List {
      Section {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion || scenePhase != .active)) { context in
          let t = context.date.timeIntervalSince(start)
          let moods = ClankMood.allCases
          let i = Int(t / 2.4)
          ClankAvatar(
            clank: Clank(name: "Sprocket"),
            mood: clanksEnabled ? moods[i % moods.count] : .idle,
            since: reduceMotion ? 99 : t - Double(i) * 2.4,
            time: t,
            power: clanksEnabled ? 1 : 0,
            still: reduceMotion
          )
          .frame(width: 140)
          .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)
        .accessibilityHidden(true)
      }
      Section {
        Toggle("Clanks", isOn: $clanksEnabled)
          .accessibilityIdentifier("settings-clanks-toggle")
      } footer: {
        Text("Press and hold a pinned session and choose ??? to meet its clank. It works along with the session.")
      }
    }
    .listSectionSpacing(.compact)
    .navigationTitle("Clanks")
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// Deterministic Clank seeding previously used by the Session List Playground.
enum ClankPlaygroundFixtures {
  static func seededClanks(for pinnedSessionIDs: [String]) -> [String: Clank] {
    var clanks: [String: Clank] = [:]
    for (index, id) in pinnedSessionIDs.enumerated() {
      clanks[id] = Clank.random(seed: UInt64(index + 1))
    }
    return clanks
  }
}
