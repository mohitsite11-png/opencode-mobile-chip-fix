import Foundation

/// What the camera seam reports about the active capture device, in the
/// device's own zoom space (a virtual device's 1.0 is its widest lens).
nonisolated struct CameraDeviceDescription: Equatable, Sendable {
  enum Position: Sendable { case back, front }
  enum Lens: Int, Comparable, Sendable {
    case ultraWide, wide, telephoto
    static func < (lhs: Lens, rhs: Lens) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  var position: Position
  /// Physical lenses behind the device, any order.
  var lenses: [Lens]
  /// `virtualDeviceSwitchOverVideoZoomFactors`: where each narrower lens takes over.
  var switchOverFactors: [Double] = []
  var minZoom: Double = 1
  var maxZoom: Double = 1
  /// `secondaryNativeResolutionZoomFactors`: full-quality sensor crops, like Camera's 2×.
  var nativeCropFactors: [Double] = []
}

/// Lens buttons and zoom limits for one device. Displayed factors are relative
/// to the wide lens, so 1× is the wide lens even when the device's 1.0 is the
/// ultra wide.
nonisolated struct CameraZoomModel: Equatable, Sendable {
  struct Preset: Equatable, Identifiable, Sendable {
    var lens: CameraDeviceDescription.Lens
    var deviceFactor: Double
    var displayFactor: Double
    var id: Double { displayFactor }

    var accessibilityLabel: String {
      switch lens {
      case .ultraWide: "Ultra Wide"
      case .wide: displayFactor > 1.01 ? "Wide \(CameraZoomModel.number(displayFactor))×" : "Wide"
      case .telephoto: "Telephoto \(CameraZoomModel.number(displayFactor))×"
      }
    }
  }

  /// Device factor shown as 1×.
  let wideFactor: Double
  let presets: [Preset]
  /// Usable device zoom range.
  let range: ClosedRange<Double>

  static let maxDisplayZoom = (back: 10.0, front: 2.0)

  init(_ device: CameraDeviceDescription) {
    let lenses = Array(Set(device.lenses)).sorted()
    // The widest lens starts at 1.0; each narrower one at its switch-over factor.
    var factors: [(lens: CameraDeviceDescription.Lens, factor: Double)] = []
    for (index, lens) in lenses.enumerated() {
      if index == 0 {
        factors.append((lens, 1))
      } else if index - 1 < device.switchOverFactors.count {
        factors.append((lens, device.switchOverFactors[index - 1]))
      }
    }
    if factors.isEmpty { factors = [(.wide, 1)] }
    let wideFactor = factors.first { $0.lens == .wide }?.factor ?? factors[0].factor
    self.wideFactor = wideFactor

    let lower = max(1, device.minZoom)
    let cap = device.position == .front ? Self.maxDisplayZoom.front : Self.maxDisplayZoom.back
    let longestLens = factors.map(\.factor).max() ?? wideFactor
    let upper = max(lower, min(max(device.maxZoom, lower), max(wideFactor * cap, longestLens)))
    let range = lower...upper
    self.range = range

    var presets = factors
      .filter { range.contains($0.factor) }
      .map { Preset(lens: $0.lens, deviceFactor: $0.factor, displayFactor: $0.factor / wideFactor) }
    // Native crops of the wide lens (Camera's 2×), short of the next lens.
    let nextLens = factors.first { $0.factor > wideFactor }?.factor ?? .infinity
    for crop in device.nativeCropFactors.sorted()
    where crop > wideFactor && crop < nextLens && range.contains(crop) {
      let display = crop / wideFactor
      guard !presets.contains(where: { abs($0.displayFactor - display) < 0.1 }) else { continue }
      presets.append(Preset(lens: .wide, deviceFactor: crop, displayFactor: display))
    }
    self.presets = presets.sorted { $0.displayFactor < $1.displayFactor }
  }

  var canZoom: Bool { range.upperBound - range.lowerBound > 0.01 }
  var defaultFactor: Double { clamp(wideFactor) }

  func clamp(_ factor: Double) -> Double {
    min(max(factor, range.lowerBound), range.upperBound)
  }

  func displayed(_ factor: Double) -> Double { factor / wideFactor }

  /// Direct manipulation: the pinch's scale multiplies the zoom it began at.
  func pinched(from start: Double, scale: Double) -> Double {
    clamp(start * max(scale, 0.01))
  }

  /// The lens button standing for `factor`: the narrowest preset at or below it.
  func activePreset(at factor: Double) -> Preset? {
    let display = displayed(factor) + 0.005
    return presets.last { $0.displayFactor <= display } ?? presets.first
  }

  /// VoiceOver's adjustable stops: every lens plus each whole displayed zoom.
  func step(from factor: Double, up: Bool) -> Double {
    var stops = Set(presets.map(\.deviceFactor))
    var whole = 1.0
    while whole * wideFactor <= range.upperBound + 0.001 {
      stops.insert(whole * wideFactor)
      whole += 1
    }
    stops.insert(range.lowerBound)
    stops.insert(range.upperBound)
    let sorted = stops.filter(range.contains).sorted()
    let target = up
      ? sorted.first { $0 > factor + 0.01 }
      : sorted.last { $0 < factor - 0.01 }
    return target ?? factor
  }

  /// "1.6×" for the live value, ".5" or "3" for an inactive lens button.
  static func label(_ display: Double, active: Bool) -> String {
    let text = number(display)
    if active { return text + "×" }
    return text.hasPrefix("0.") ? String(text.dropFirst()) : text
  }

  static func number(_ display: Double) -> String {
    let tenths = (display * 10).rounded() / 10
    if display >= 10 || abs(tenths - tenths.rounded()) < 0.001 {
      return String(Int(display.rounded()))
    }
    return String(format: "%.1f", tenths)
  }
}

/// The zoom the controls show, reconciling direct manipulation with the
/// device's reports. Pinch and VoiceOver set the zoom directly; only a lens
/// button's ramp takes the device's progress, matched by the ramp's ID so late
/// reports from an earlier ramp never pull the zoom back.
nonisolated struct CameraZoomState: Equatable, Sendable {
  struct Ramp: Equatable, Sendable {
    var id: UUID
    var target: Double
  }

  /// The device's zoom as last set or reported.
  private(set) var factor = 1.0
  private(set) var isPinching = false
  /// A lens button's ramp still under way.
  private(set) var ramp: Ramp?
  private var pinchStart = 1.0

  /// A tapped lens shows as chosen from the tap, not as the ramp passes the lenses between.
  var shownFactor: Double { ramp?.target ?? factor }

  mutating func reset(to factor: Double) {
    self.factor = factor
    isPinching = false
    ramp = nil
  }

  mutating func beginPinch() {
    isPinching = true
    ramp = nil
    pinchStart = factor
  }

  /// The zoom to set, or nil when no pinch began.
  mutating func pinch(scale: Double, in model: CameraZoomModel) -> Double? {
    guard isPinching else { return nil }
    factor = model.pinched(from: pinchStart, scale: scale)
    return factor
  }

  mutating func endPinch() { isPinching = false }

  /// The zoom to set and, when it animates, the ramp whose progress to accept.
  mutating func select(
    _ preset: CameraZoomModel.Preset, in model: CameraZoomModel, animated: Bool, id: UUID = UUID()
  ) -> (target: Double, ramp: UUID?) {
    let target = model.clamp(preset.deviceFactor)
    isPinching = false
    guard animated, abs(target - factor) > 0.001 else {
      ramp = nil
      factor = target
      return (target, nil)
    }
    ramp = Ramp(id: id, target: target)
    return (target, id)
  }

  mutating func step(up: Bool, in model: CameraZoomModel) -> Double {
    factor = model.step(from: shownFactor, up: up)
    ramp = nil
    return factor
  }

  mutating func rampProgressed(_ id: UUID, to value: Double) {
    guard let ramp, ramp.id == id else { return }
    factor = value
    if abs(value - ramp.target) < 0.001 { self.ramp = nil }
  }
}

nonisolated enum AttachmentCameraFlash: CaseIterable, Sendable {
  case off, auto, on

  var next: Self {
    switch self {
    case .off: .auto
    case .auto: .on
    case .on: .off
    }
  }

  var systemImage: String {
    switch self {
    case .off: "bolt.slash.fill"
    case .auto: "bolt.badge.automatic.fill"
    case .on: "bolt.fill"
    }
  }

  var accessibilityValue: String {
    switch self {
    case .off: "Off"
    case .auto: "Auto"
    case .on: "On"
    }
  }
}
