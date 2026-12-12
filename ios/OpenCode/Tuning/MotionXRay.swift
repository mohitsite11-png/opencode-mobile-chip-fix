#if DEBUG
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// Wire payload sent from the app to `scripts/tune-server.ts` when a Motion X-Ray
/// capture finishes (and written as JSONL to `NSTemporaryDirectory()/motion-xray-latest.jsonl`).
nonisolated struct MotionXRayCaptureWire: Codable, Equatable, Sendable {
  var id: String
  var title: String
  var action: String
  var playground: String
  var appBuild: String
  var device: String
  var screenWidth: Double
  var screenHeight: Double
  var displayScale: Double
  var timeScale: Double
  var startedAtWallMs: Double
  var durationWallMs: Double
  var durationVirtualMs: Double
  var avgCaptureCostMs: Double
  var maxCaptureCostMs: Double
  var jsonlPath: String
  var jsonl: String
  var findingsCount: Int
}

@MainActor
final class MotionXRay {
  static let shared = MotionXRay()

  struct SpringSpec: Codable, Equatable, Sendable {
    var key: String
    var label: String
    var duration: Double
    var bounce: Double
  }

  struct EventRecord: Codable, Equatable, Sendable {
    var kind: String
    var name: String
    var detail: String?
    var tunables: [String]
  }

  struct CAAnimationRecord: Codable, Equatable, Sendable {
    var key: String
    var keyPath: String?
    var kind: String
    var duration: Double
    var mass: Double? = nil
    var stiffness: Double? = nil
    var damping: Double? = nil
    var initialVelocity: Double? = nil
  }

  struct MorphSurfaceTelemetry: Codable, Equatable, Sendable {
    var name: String
    var phase: String
    var progress: Double
    var bottomProgress: Double
    var drag: Double
    var reveal: Double
    var fade: Double
    var isOpening: Bool
    var continuousGlass: Bool
    var outgoingShown: Bool
    var outgoingAlignedToBottom: Bool
    var outgoingFade: Double
    var outgoingGrowth: Double
    var outgoingBlur: Double
    var contentBlur: Double
    var stretchedRect: [Double]
    var stretchedTarget: [Double]
    var sourceRect: [Double]
    var contentClipHeight: Double? = nil
    var topRadius: Double
    var bottomRadius: Double
    var marks: [String]
  }

  struct AttachmentMenuTelemetry: Codable, Equatable, Sendable {
    var phase: String
    var handedOff: Bool
    var menuRect: [Double]
    var buttonRect: [Double]
  }

  struct ComposerHandoffTelemetry: Codable, Equatable, Sendable {
    var handsGlassOverOpen = false
    var closeDelay = 0.174
    var composerRect: [Double] = [20, 826, 400, 56]
    var reservedAttachmentCount = 0
    var presentAttachmentCount = 0
    var foldsToComposer = false
  }

  struct FlightTelemetry: Codable, Equatable, Sendable {
    var id: String
    var photoID: String
    var state: String
    var rect: [Double]
    var targetRect: [Double]?
    var sourceRect: [Double]
    var radius: Double
    var opacity: Double
    var closeBadgeOpacity: Double
    var closeBadgeScale: Double
    var retargets: Int
  }

  struct MorphStateSnapshot: Codable, Equatable, Sendable {
    var morphs: [String: MorphSurfaceTelemetry]
    var attachmentMenu: AttachmentMenuTelemetry?
    var composerHandoff: ComposerHandoffTelemetry?
    var flights: [FlightTelemetry]
  }

  struct LayerRecord: Codable, Equatable, Sendable {
    var id: String
    var label: String
    var group: String
    var viewClass: String
    var layerClass: String
    var swiftUIName: String? = nil
    var accessibilityID: String? = nil
    var textSnippet: String? = nil
    var parentID: String? = nil
    var lineage: [String]
    var depth: Int
    var zOrder: Int
    var windowLevel: Double = 0
    var frame: [Double]
    var opacity: Double
    var effectiveOpacity: Double
    var scaleX: Double = 1
    var scaleY: Double = 1
    var tx: Double = 0
    var ty: Double = 0
    var rotationZ: Double = 0
    var cornerRadius: Double = 0
    var maskedCorners: UInt = 15
    var clipsToBounds: Bool = true
    var maskFrame: [Double]? = nil
    var maskCornerRadius: Double? = nil
    var blurRadius: Double = 0
    var isGlass: Bool = false
    var glassMaterial: String? = nil
    var filters: [String] = []
    var bgColor: String? = nil
    var animations: [CAAnimationRecord] = []
    var tunableAttribution: [String]
    var solverAttribution: String? = nil
    var sourceLocation: String? = nil
    var isSyntheticSurface: Bool = false
  }

  struct HeaderLine: Codable, Sendable {
    var type = "header"
    var captureID: String
    var title: String
    var action: String
    var playground: String
    var device: String
    var appBuild: String
    var screenWidth: Double
    var screenHeight: Double
    var displayScale: Double
    var timeScale: Double
    var startedAtWallMs: Double
    var tunables: [String: TuneValue]
    var springCatalog: [SpringSpec]
  }

  struct FrameLine: Codable, Sendable {
    var type = "frame"
    var index: Int
    var wallMs: Double
    var virtualMs: Double
    var dtMs: Double
    var timeScale: Double
    var syncFlash: Bool
    var heartbeat: Int
    var captureCostMs: Double
    var visitedLayerCount: Int
    var emittedLayerCount: Int
    var activeAction: String?
    var events: [EventRecord]
    var morphState: MorphStateSnapshot
    var layers: [LayerRecord]
  }

  struct FindingRecord: Codable, Equatable, Sendable {
    var id: String
    var kind: String
    var severity: String
    var frameIndex: Int
    var endFrameIndex: Int? = nil
    var wallMs: Double
    var virtualMs: Double
    var layerIDs: [String]
    var layerLabels: [String]
    var title: String
    var detail: String
    var codeLocation: String? = nil
    var magnitude: Double? = nil
  }

  struct SummaryLine: Codable, Sendable {
    var type = "summary"
    var captureID: String
    var totalFrames: Int
    var durationWallMs: Double
    var durationVirtualMs: Double
    var avgCaptureCostMs: Double
    var maxCaptureCostMs: Double
    var findings: [FindingRecord]
  }

  private struct CachedLayerMeta {
    var id: String
    var viewClass: String
    var layerClass: String
    var swiftUIName: String?
    var axID: String?
  }

  static let maxCapturedFrames = 3_600
  private(set) var isRecording = false
  private var captureID = ""
  private var captureTitle = ""
  private var captureAction = ""
  private var capturePlayground = "composer"
  private var displayLink: CADisplayLink?
  private var syncOverlay: SyncFlashOverlay?
  private var startedMonotonic: CFTimeInterval = 0
  private var lastTickMonotonic: CFTimeInterval = 0
  private var virtualElapsedMs: Double = 0
  private var frameIndex = 0
  private var headerLine: HeaderLine?
  private var capturedFrames: [FrameLine] = []
  private var pendingEvents: [EventRecord] = []
  private var currentStepLabel: String?
  private var isApplyingStateReset = false
  private var layerIDTable: [ObjectIdentifier: String] = [:]
  private var layerMetaCache: [ObjectIdentifier: CachedLayerMeta] = [:]
  private var nextLayerNumber = 1
  private var previousLayerFrames: [String: [Double]] = [:]
  private var previousLayerOpacity: [String: Double] = [:]
  private var previousLayerBlur: [String: Double] = [:]

  // Per-frame telemetry updated by SwiftUI / solver hooks (`MotionXRay+Surfaces.swift`)
  var morphTelemetry: [String: MorphSurfaceTelemetry] = [:]
  private var morphPhases: [String: String] = [:]
  private var morphMarks: [String: [String]] = [:]
  var attachmentMenuTelemetry: AttachmentMenuTelemetry?
  var composerHandoffTelemetry = ComposerHandoffTelemetry()
  var flightTelemetry: [FlightTelemetry] = []
  /// Composer Autocomplete's latest frame (`MotionXRay+Autocomplete.swift`).
  var autocompleteFrame: AutocompleteSimulation.Frame?

  private let encoder: JSONEncoder = {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    return enc
  }()

  private init() {}

  private func resetTelemetryAndCaches(keepingCapacity: Bool) {
    capturedFrames.removeAll(keepingCapacity: keepingCapacity)
    pendingEvents.removeAll(keepingCapacity: keepingCapacity)
    layerIDTable.removeAll(keepingCapacity: keepingCapacity)
    layerMetaCache.removeAll(keepingCapacity: keepingCapacity)
    nextLayerNumber = 1
    previousLayerFrames.removeAll(keepingCapacity: keepingCapacity)
    previousLayerOpacity.removeAll(keepingCapacity: keepingCapacity)
    previousLayerBlur.removeAll(keepingCapacity: keepingCapacity)
    morphTelemetry.removeAll(keepingCapacity: keepingCapacity)
    morphPhases.removeAll(keepingCapacity: keepingCapacity)
    morphMarks.removeAll(keepingCapacity: keepingCapacity)
    attachmentMenuTelemetry = nil
    composerHandoffTelemetry = ComposerHandoffTelemetry()
    flightTelemetry.removeAll(keepingCapacity: keepingCapacity)
    autocompleteFrame = nil
    headerLine = nil
  }

  // MARK: - Recording Lifecycle

  /// `showsSyncFlash: false` skips the magenta frame-0 marker, for lab runs that
  /// align their video with `scripts/lab-compare.sh`'s own sync marker instead.
  func start(
    title: String = "Motion X-Ray Capture",
    action: String = "plusPhotos",
    playground: String = "composer",
    showsSyncFlash: Bool = true
  ) {
    if isRecording { _ = stop(emitToServer: false) }
    resetTelemetryAndCaches(keepingCapacity: true)
    isRecording = true
    captureID = "xray_\(Int(Date().timeIntervalSince1970 * 1000))"
    captureTitle = title
    captureAction = action
    capturePlayground = playground
    startedMonotonic = CACurrentMediaTime()
    lastTickMonotonic = startedMonotonic
    virtualElapsedMs = 0
    frameIndex = 0
    currentStepLabel = "0. Initial State"
    isApplyingStateReset = false

    let screen = UIScreen.main.bounds
    headerLine = HeaderLine(
      captureID: captureID, title: title, action: action, playground: playground,
      device: UIDevice.current.name, appBuild: TuningStore.shared.appBuild,
      screenWidth: Double(screen.width), screenHeight: Double(screen.height),
      displayScale: Double(UIScreen.main.scale), timeScale: AnimationTimeScale.shared.scale,
      startedAtWallMs: Date().timeIntervalSince1970 * 1000,
      tunables: currentTunablesSnapshot(), springCatalog: currentSpringCatalog()
    )

    if showsSyncFlash {
      let overlay = SyncFlashOverlay()
      overlay.show()
      syncOverlay = overlay
    }

    displayLink = DisplayLinkTarget.link(
      preferredFrameRateRange: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    ) { [weak self] link in
      guard let self else { return link.invalidate() }
      self.tick(link)
    }
  }

  @discardableResult
  func stop(emitToServer: Bool = true) -> MotionXRayCaptureWire? {
    guard isRecording else { return nil }
    isRecording = false
    displayLink?.invalidate()
    displayLink = nil
    syncOverlay?.hide()
    syncOverlay = nil
    defer { resetTelemetryAndCaches(keepingCapacity: false) }

    let durationWallMs = capturedFrames.last?.wallMs ?? 0
    let durationVirtualMs = capturedFrames.last?.virtualMs ?? 0
    let costs = capturedFrames.map(\.captureCostMs)
    let avgCost = costs.isEmpty ? 0 : costs.reduce(0, +) / Double(costs.count)
    let maxCost = costs.max() ?? 0
    let findings = analyzeFindings(frames: capturedFrames)

    let summary = SummaryLine(
      captureID: captureID, totalFrames: capturedFrames.count,
      durationWallMs: round2(durationWallMs), durationVirtualMs: round2(durationVirtualMs),
      avgCaptureCostMs: round2(avgCost), maxCaptureCostMs: round2(maxCost), findings: findings
    )

    var lines: [String] = []
    lines.reserveCapacity(capturedFrames.count + 2)
    func encodeLine(_ value: some Encodable) {
      if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        lines.append(str)
      }
    }
    if let headerLine { encodeLine(headerLine) }
    for frame in capturedFrames { encodeLine(frame) }
    encodeLine(summary)

    let jsonlText = lines.joined(separator: "\n") + "\n"
    let latestURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("motion-xray-latest.jsonl")
    let namedURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(captureID).jsonl")
    try? jsonlText.write(to: latestURL, atomically: true, encoding: .utf8)
    try? jsonlText.write(to: namedURL, atomically: true, encoding: .utf8)

    let screen = UIScreen.main.bounds
    let wire = MotionXRayCaptureWire(
      id: captureID, title: captureTitle, action: captureAction, playground: capturePlayground,
      appBuild: TuningStore.shared.appBuild, device: UIDevice.current.name,
      screenWidth: Double(screen.width), screenHeight: Double(screen.height),
      displayScale: Double(UIScreen.main.scale), timeScale: AnimationTimeScale.shared.scale,
      startedAtWallMs: Date().timeIntervalSince1970 * 1000 - durationWallMs,
      durationWallMs: round2(durationWallMs), durationVirtualMs: round2(durationVirtualMs),
      avgCaptureCostMs: round2(avgCost), maxCaptureCostMs: round2(maxCost),
      jsonlPath: latestURL.path, jsonl: "", findingsCount: findings.count
    )
    if emitToServer {
      TuningStore.shared.emitXRayCapture(wire)
    }
    return wire
  }

  // MARK: - App-Side Telemetry Hooks

  func noteEvent(kind: String, name: String, detail: String? = nil, tunables: [String] = []) {
    guard isRecording else { return }
    pendingEvents.append(EventRecord(kind: kind, name: name, detail: detail, tunables: tunables))
  }

  func beginApplyingComposerState(_ state: ComposerPlaygroundState) {
    isApplyingStateReset = true
    guard isRecording else { return }
    switch state {
    case .dictationHold:
      currentStepLabel = "1. Hold to Talk (Dictation)"
      noteEvent(
        kind: "state", name: "composerState(.dictationHold)",
        detail: "Enters Hold-to-Talk dictation mode with live audio meter",
        tunables: ["composer.size.barHeight", "composer.size.cornerRadius"]
      )
    case .dictationLocked:
      currentStepLabel = "2. Locked Dictation (Streaming Words)"
      noteEvent(
        kind: "state", name: "composerState(.dictationLocked)",
        detail: "Locks hands-free dictation and streams recognized words into the draft",
        tunables: ["composer.size.barHeight"]
      )
    case .dictationFinishing:
      currentStepLabel = "3. Dictation Finishing"
      noteEvent(
        kind: "state", name: "composerState(.dictationFinishing)",
        detail: "Settles dictation transcript back into the composer text field",
        tunables: ["composer.size.barHeight"]
      )
    case .keyboardUp:
      currentStepLabel = "1. Keyboard Up (Focus Composer)"
      noteEvent(
        kind: "state", name: "composerState(.keyboardUp)",
        detail: "Raises software keyboard under the composer bar",
        tunables: ["composer.morph.leastLift"]
      )
    case .typingOneLine:
      if currentStepLabel == "0. Initial State" || currentStepLabel?.contains("Dictation") == true {
        currentStepLabel = currentStepLabel == "0. Initial State" ? "0. Ready (1-Line Draft)" : "4. Return to 1-Line Draft"
      }
      noteEvent(kind: "state", name: "composerState(.typingOneLine)", detail: "Populates 1-line draft in composer")
    default:
      break
    }
  }

  func endApplyingComposerState(_ state: ComposerPlaygroundState) {
    isApplyingStateReset = false
  }

  func noteDrawerRequest(open: Bool) {
    guard isRecording else { return }
    currentStepLabel = open ? "1. Open Session Drawer" : "2. Close Session Drawer"
    noteEvent(
      kind: "command", name: open ? "setDrawer(true)" : "setDrawer(false)",
      detail: open
        ? "Slides session card to the trailing edge on DrawerSpring to reveal the drawer"
        : "Slides session card back to x=0 on DrawerSpring",
      tunables: ["drawer.card.omega", "drawer.card.zeta", "drawer.edge.fade"]
    )
  }

  func noteCommand(_ command: ComposerPlaygroundBridge.Command) {
    guard isRecording else { return }
    switch command {
    case let .setAttachmentMenu(phase):
      switch phase {
      case .closed:
        let wasOpen = (attachmentMenuTelemetry?.phase != nil && attachmentMenuTelemetry?.phase != "closed")
          || (morphTelemetry["photo-sheet"]?.progress ?? 0) > 0.01
        guard wasOpen && !isApplyingStateReset else { return }
        currentStepLabel = "Close Menu / Sheet"
        noteEvent(
          kind: "command", name: "setAttachmentMenu(.closed)",
          detail: "Closes attachment menu or folds photo sheet back into composer",
          tunables: ["composer.morph.photoReturn.duration", "composer.morph.close.duration", "composer.plus.close.duration"]
        )
      case .menu:
        currentStepLabel = "1. Open + Menu"
        noteEvent(
          kind: "command", name: "setAttachmentMenu(.menu)",
          detail: "Opens AttachmentMenuOverlay from + button",
          tunables: ["composer.plus.open.duration", "composer.plus.open.bounce", "composer.plus.menuBlur", "composer.plus.menuScale"]
        )
      case .photos:
        currentStepLabel = "2. Tap Photos → Open Sheet"
        noteEvent(
          kind: "command", name: "setAttachmentMenu(.photos)",
          detail: "Hands off AttachmentMenuOverlay to ComposerMorphSurface(photo-sheet) and fades out Bottom Composer via HandsGlassOver",
          tunables: [
            "composer.morph.photoOpen.duration", "composer.morph.photoOpen.bounce",
            "composer.morph.photoContentDelay", "composer.morph.contentIn.duration",
            "composer.morph.outgoingGrowth", "composer.morph.outgoingBlur",
          ]
        )
      }
    case let .pickPhoto(index):
      currentStepLabel = "3. Pick Photo #\(index + 1)"
      noteEvent(
        kind: "command", name: "pickPhoto(\(index))",
        detail: "Toggles selection on lab-photo-\(index) in PlusPhotoLibrary",
        tunables: ["composer.plus.tilePressScale"]
      )
    case .commitPickedPhotos:
      currentStepLabel = "4. Tap Add → Fold to Composer + Fly Photos"
      noteEvent(
        kind: "command", name: "commitPickedPhotos",
        detail: "Reserves 76×76 composer slots, sets photoSheetFoldsToComposer=true (swapping outgoing to fake stand-in composer), folds sheet, and launches PhotoFlights",
        tunables: [
          "composer.morph.photoReturn.duration", "composer.morph.photoReturn.bounce",
          "composer.morph.close.duration", "composer.flight.duration", "composer.flight.bounce",
          "composer.flight.stagger", "composer.flight.arc", "composer.flight.row.duration",
        ]
      )
    case let .setModelList(open):
      if !open && isApplyingStateReset && (morphTelemetry["model-sheet"]?.progress ?? 0) < 0.01 { return }
      currentStepLabel = open ? "2. Open Model Picker Sheet" : "5. Fold Model Picker Sheet"
      noteEvent(
        kind: "command", name: open ? "setModelList(true)" : "setModelList(false)",
        detail: open
          ? "Morphs ComposerMorphSurface(model-sheet) out of the composer while dismissing the keyboard"
          : "Folds ComposerMorphSurface(model-sheet) back onto the composer and restores keyboard focus",
        tunables: ["composer.morph.open.duration", "composer.morph.open.bounce", "composer.morph.close.duration", "composer.morph.close.bounce"]
      )
    case let .setModelListDetent(detent):
      currentStepLabel = detent == .large ? "3. Expand Model Picker (.large)" : "4. Collapse Model Picker (.medium)"
      noteEvent(
        kind: "command", name: "setModelListDetent(.\(detent))",
        detail: "Animates ModelListPanel detent to .\(detent)",
        tunables: ["composer.morph.open.duration"]
      )
    case let .setLevelPanel(open):
      if !open && isApplyingStateReset { return }
      currentStepLabel = open ? "1. Open Effort Level Scrubber" : "3. Fold Effort Level Scrubber"
      noteEvent(
        kind: "command", name: open ? "setLevelPanel(true)" : "setLevelPanel(false)",
        detail: open
          ? "Grows ModelLevelOverlay out of the composer's effort pill"
          : "Folds ModelLevelOverlay back into the composer's effort pill",
        tunables: ["composer.level.style", "composer.level.blurRadius", "composer.level.washOpacity"]
      )
    case let .stepLevel(steps):
      currentStepLabel = "2. Step Effort Level (\(steps > 0 ? "+\(steps)" : "\(steps)"))"
      noteEvent(
        kind: "command", name: "stepLevel(\(steps))",
        detail: "Steps thinking effort stop by \(steps) while scrubber is open",
        tunables: ["composer.level.style"]
      )
    case let .sendSample(text):
      currentStepLabel = "1. Send Draft → Transcript Flight"
      noteEvent(
        kind: "command", name: "sendSample",
        detail: "Sends draft (\(text.prefix(28))…) and flies bubble into transcript",
        tunables: ["transcript.send.flightOmega", "motion.fades.swapIn"]
      )
    case let .setDrawer(open):
      noteDrawerRequest(open: open)
    default:
      if !isApplyingStateReset {
        noteEvent(kind: "command", name: String(describing: command))
      }
    }
  }

  func recordMorphBegin(_ name: String, phase: String) {
    guard isRecording else { return }
    morphPhases[name] = phase
    morphMarks[name] = []
    noteEvent(
      kind: "morph", name: "\(name).\(phase)", detail: "ComposerMorph(\(name)) began \(phase)",
      tunables: phase == "open"
        ? ["composer.morph.photoOpen.duration", "composer.morph.photoOpen.bounce", "composer.morph.open.duration"]
        : ["composer.morph.photoReturn.duration", "composer.morph.photoReturn.bounce", "composer.morph.close.duration"]
    )
  }

  func recordMorphMark(_ name: String, label: String) {
    guard isRecording else { return }
    morphMarks[name, default: []].append(label)
    noteEvent(kind: "morph-mark", name: "\(name):\(label)")
  }

  func recordMorphClosed(_ name: String) {
    guard isRecording else { return }
    morphTelemetry.removeValue(forKey: name)
    morphPhases.removeValue(forKey: name)
    morphMarks.removeValue(forKey: name)
  }

  func recordMorphBody(
    name: String, shown: Bool = true, progress: CGFloat, bottomProgress: CGFloat,
    drag: CGFloat, reveal: CGFloat, fade: Double, isOpening: Bool, continuousGlass: Bool,
    outgoingShown: Bool, outgoingAlignedToBottom: Bool, outgoingFade: Double,
    outgoingGrowth: CGFloat, outgoingBlur: CGFloat, contentBlur: CGFloat,
    stretchedRect: CGRect, stretchedTarget: CGRect, sourceRect: CGRect,
    contentClipHeight: CGFloat? = nil,
    topRadius: CGFloat, bottomRadius: CGFloat
  ) {
    guard isRecording else { return }
    if !shown && progress <= 0.001 {
      recordMorphClosed(name)
      return
    }
    let phase = morphPhases[name] ?? (isOpening ? "open" : "close")
    morphTelemetry[name] = MorphSurfaceTelemetry(
      name: name, phase: phase,
      progress: round3(Double(progress)), bottomProgress: round3(Double(bottomProgress)),
      drag: round2(Double(drag)), reveal: round3(Double(reveal)), fade: round3(fade),
      isOpening: isOpening, continuousGlass: continuousGlass,
      outgoingShown: outgoingShown, outgoingAlignedToBottom: outgoingAlignedToBottom,
      outgoingFade: round3(outgoingFade), outgoingGrowth: round3(Double(outgoingGrowth)),
      outgoingBlur: round2(Double(outgoingBlur)), contentBlur: round2(Double(contentBlur)),
      stretchedRect: rectArray(stretchedRect), stretchedTarget: rectArray(stretchedTarget),
      sourceRect: rectArray(sourceRect),
      contentClipHeight: contentClipHeight.map { round2(Double($0)) },
      topRadius: round2(Double(topRadius)), bottomRadius: round2(Double(bottomRadius)),
      marks: morphMarks[name] ?? []
    )
  }

  func recordAttachmentMenu(phase: String, handedOff: Bool, menuRect: CGRect, buttonRect: CGRect) {
    guard isRecording else { return }
    let previous = attachmentMenuTelemetry
    attachmentMenuTelemetry = AttachmentMenuTelemetry(
      phase: phase, handedOff: handedOff, menuRect: rectArray(menuRect), buttonRect: rectArray(buttonRect)
    )
    if let previous, previous.handedOff != handedOff {
      noteEvent(
        kind: "handoff",
        name: handedOff ? "photoSheetHandedOff = true" : "photoSheetHandedOff = false",
        detail: handedOff
          ? "AttachmentMenuOverlay fades to 0 over 0.14s while remaining mounted (.menu) underneath ComposerMorphSurface"
          : "AttachmentMenuOverlay restores opacity",
        tunables: ["composer.morph.photoOpen.duration"]
      )
    }
  }

  func recordComposerState(
    handsGlassOverOpen: Bool, closeDelay: Double, composerRect: CGRect,
    reservedAttachmentCount: Int, presentAttachmentCount: Int, foldsToComposer: Bool
  ) {
    guard isRecording else { return }
    let prev = composerHandoffTelemetry
    composerHandoffTelemetry = ComposerHandoffTelemetry(
      handsGlassOverOpen: handsGlassOverOpen, closeDelay: round3(closeDelay),
      composerRect: rectArray(composerRect),
      reservedAttachmentCount: reservedAttachmentCount,
      presentAttachmentCount: presentAttachmentCount,
      foldsToComposer: foldsToComposer
    )
    if prev.handsGlassOverOpen != handsGlassOverOpen {
      noteEvent(
        kind: "handoff",
        name: handsGlassOverOpen ? "HandsGlassOver(hide composer)" : "HandsGlassOver(restore composer)",
        detail: handsGlassOverOpen
          ? "Bottom composer fades to opacity 0 over 0.12s (delay 0s) as sheet opens"
          : "Bottom composer fades back to opacity 1 over 0.12s after \(String(format: "%.3fs", closeDelay)) delay",
        tunables: ["composer.morph.close.duration"]
      )
    }
    if prev.reservedAttachmentCount != reservedAttachmentCount && reservedAttachmentCount > 0 {
      noteEvent(
        kind: "layout",
        name: "photoFlights.reserve(\(reservedAttachmentCount))",
        detail: "Reserves \(reservedAttachmentCount) × 76pt attachment slots on Frame 0; real composer grows taller while folding sheet's stand-in stays 1-line!",
        tunables: ["composer.flight.row.duration", "composer.flight.rowSettle"]
      )
    }
  }

  func recordFlights(_ flights: [FlightTelemetry]) {
    guard isRecording else { return }
    flightTelemetry = flights
  }

  // MARK: - DisplayLink Tick & Presentation Tree Walk

  private func tick(_ link: CADisplayLink) {
    guard isRecording else { return }
    if capturedFrames.count >= Self.maxCapturedFrames {
      _ = stop(emitToServer: true)
      return
    }
    let tickStart = CACurrentMediaTime()
    let dtSec = frameIndex == 0 ? (1.0 / 60.0) : max(1.0 / 240.0, tickStart - lastTickMonotonic)
    lastTickMonotonic = tickStart
    let scale = AnimationTimeScale.shared.scale
    if frameIndex > 0 {
      virtualElapsedMs += dtSec * 1000.0 * scale
    }
    let wallMs = (tickStart - startedMonotonic) * 1000.0

    let isSyncFlash = frameIndex < 3
    syncOverlay?.update(frame: frameIndex, isSyncFlash: isSyncFlash)

    var visitedCount = 0
    var emittedLayers: [LayerRecord] = []
    emittedLayers.reserveCapacity(48)
    var zCounter = 0

    for window in activeSceneWindows() {
      let winLevel = Double(window.windowLevel.rawValue)
      walkLayer(
        layer: window.layer, in: window, windowLevel: winLevel, parentID: nil,
        lineage: ["UIWindow(\(Int(winLevel)))"], inheritedOpacity: 1.0, depth: 0,
        zCounter: &zCounter, visitedCount: &visitedCount, emitted: &emittedLayers
      )
    }

    // Append explicit SwiftUI Animatable surface nodes so even display-listed
    // SwiftUI modifiers (MorphDissolve, MorphReveal, HandsGlassOver) are
    // first-class inspectable cards in the 3D isometric stack.
    appendSyntheticMorphSurfaces(into: &emittedLayers, zCounter: &zCounter)

    // Update previous-frame caches
    for item in emittedLayers {
      previousLayerFrames[item.id] = item.frame
      previousLayerOpacity[item.id] = item.effectiveOpacity
      previousLayerBlur[item.id] = item.blurRadius
    }

    let costMs = (CACurrentMediaTime() - tickStart) * 1000.0
    let morphSnapshot = MorphStateSnapshot(
      morphs: morphTelemetry, attachmentMenu: attachmentMenuTelemetry,
      composerHandoff: composerHandoffTelemetry, flights: flightTelemetry
    )

    let frame = FrameLine(
      index: frameIndex, wallMs: round2(wallMs), virtualMs: round2(virtualElapsedMs),
      dtMs: round2(dtSec * 1000.0), timeScale: scale, syncFlash: isSyncFlash,
      heartbeat: frameIndex % 2, captureCostMs: round2(costMs),
      visitedLayerCount: visitedCount, emittedLayerCount: emittedLayers.count,
      activeAction: currentStepLabel, events: pendingEvents,
      morphState: morphSnapshot, layers: emittedLayers
    )
    pendingEvents.removeAll(keepingCapacity: true)
    capturedFrames.append(frame)
    frameIndex += 1
  }

  static func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
  }

  private func activeSceneWindows() -> [UIWindow] {
    guard let scene = Self.activeWindowScene() else { return [] }
    return scene.windows
      .filter { !$0.isHidden && $0.alpha > 0.001 && $0.windowLevel.rawValue < 10_000_050 }
      .sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
  }

  private func cachedMeta(for layer: CALayer) -> CachedLayerMeta {
    let key = ObjectIdentifier(layer)
    if let hit = layerMetaCache[key] { return hit }
    let assignedID: String
    if let existingID = layerIDTable[key] {
      assignedID = existingID
    } else {
      assignedID = "L\(nextLayerNumber)"
      nextLayerNumber += 1
      layerIDTable[key] = assignedID
    }
    let view = layer.delegate as? UIView
    let meta = CachedLayerMeta(
      id: assignedID,
      viewClass: view.map { Self.shortTypeName(of: $0) } ?? Self.shortTypeName(of: layer),
      layerClass: Self.shortTypeName(of: layer),
      swiftUIName: Self.extractSwiftUIName(view: view, layer: layer),
      axID: Self.resolveAccessibilityID(for: view)
    )
    layerMetaCache[key] = meta
    return meta
  }

  private func walkLayer(
    layer: CALayer, in window: UIWindow, windowLevel: Double, parentID: String?,
    lineage: [String], inheritedOpacity: Double, depth: Int,
    zCounter: inout Int, visitedCount: inout Int, emitted: inout [LayerRecord]
  ) {
    guard depth <= 28 else { return }
    let pres = layer.presentation() ?? layer
    guard !pres.isHidden else { return }

    visitedCount += 1
    let localOpacity = Double(pres.opacity)
    let effectiveOpacity = inheritedOpacity * localOpacity

    // Convert presentation frame to window coordinates early so tiny/offscreen subtrees bail fast
    let winRect = Self.windowFrame(of: pres, modelLayer: layer, in: window.layer)
    guard winRect.width >= 1 && winRect.height >= 1 else { return }
    guard window.bounds.insetBy(dx: -200, dy: -400).intersects(winRect) else { return }

    let meta = cachedMeta(for: layer)
    let stableID = meta.id
    let rawViewClass = meta.viewClass
    let rawLayerClass = meta.layerClass
    let view = layer.delegate as? UIView
    let axID = meta.axID ?? view?.accessibilityIdentifier
    let swiftUIName = meta.swiftUIName
    let textSnippet = Self.extractTextSnippet(view: view)

    let decomp = Self.decomposeTransform(pres.transform)
    let hasFilters = !(pres.filters?.isEmpty ?? true) || !(layer.filters?.isEmpty ?? true)
    let blurRadius = hasFilters ? Self.extractGaussianBlur(from: pres, fallback: layer) : 0
    let filterNames = hasFilters ? Self.extractFilterNames(from: pres, fallback: layer) : []
    let (isGlass, glassMaterial) = Self.detectGlass(layer: layer, pres: pres, viewClass: rawViewClass, layerClass: rawLayerClass, filters: filterNames)
    let anims = Self.extractAnimations(from: layer)
    let cornerRadius = Double(pres.cornerRadius)
    let bgColor = Self.hexColor(pres.backgroundColor)

    var maskFrame: [Double]?
    var maskCornerRadius: Double?
    if let maskLayer = layer.mask {
      let maskPres = maskLayer.presentation() ?? maskLayer
      maskFrame = rectArray(Self.windowFrame(of: maskPres, modelLayer: maskLayer, in: window.layer))
      maskCornerRadius = round2(Double(maskPres.cornerRadius))
    }

    let frameArr = rectArray(winRect)
    let movedSincePrev = previousLayerFrames[stableID].map { prev in
      zip(prev, frameArr).contains { abs($0 - $1) > 0.25 }
    } ?? false
    let opacityChanged = previousLayerOpacity[stableID].map { abs($0 - effectiveOpacity) > 0.01 } ?? false
    let blurChanged = previousLayerBlur[stableID].map { abs($0 - blurRadius) > 0.05 } ?? false

    let isInteresting = depth <= 2 || axID != nil || isGlass || blurRadius > 0.05 || !anims.isEmpty
      || !decomp.isIdentity || localOpacity < 0.995 || cornerRadius > 1.0 || maskFrame != nil
      || bgColor != nil || textSnippet != nil || movedSincePrev || opacityChanged || blurChanged
      || rawViewClass.contains("PhotoFlight") || rawViewClass.contains("ScrollView")
      || rawViewClass.contains("ImageView") || rawViewClass.contains("Drawer")

    var nextParentID = parentID
    var nextLineage = lineage
    let nodeCrumb = axID ?? swiftUIName ?? rawViewClass
    if nextLineage.last != nodeCrumb {
      nextLineage.append(nodeCrumb)
    }

    if isInteresting && (effectiveOpacity > 0.002 || localOpacity < 0.995 || !anims.isEmpty || opacityChanged || axID != nil) {
      let (group, label, tunables, solver, sourceLoc) = classifyLayer(
        id: stableID, viewClass: rawViewClass, layerClass: rawLayerClass,
        swiftUIName: swiftUIName, axID: axID, textSnippet: textSnippet,
        winRect: winRect, windowLevel: windowLevel, isGlass: isGlass,
        blurRadius: blurRadius, lineage: nextLineage
      )

      zCounter += 1
      emitted.append(LayerRecord(
        id: stableID, label: label, group: group,
        viewClass: rawViewClass, layerClass: rawLayerClass,
        swiftUIName: swiftUIName, accessibilityID: axID, textSnippet: textSnippet,
        parentID: parentID, lineage: Array(nextLineage.suffix(8)),
        depth: depth, zOrder: zCounter, windowLevel: windowLevel, frame: frameArr,
        opacity: round3(localOpacity), effectiveOpacity: round3(effectiveOpacity),
        scaleX: round3(decomp.scaleX), scaleY: round3(decomp.scaleY),
        tx: round2(decomp.tx), ty: round2(decomp.ty), rotationZ: round2(decomp.rotationZ),
        cornerRadius: round2(cornerRadius), maskedCorners: layer.maskedCorners.rawValue,
        clipsToBounds: layer.masksToBounds, maskFrame: maskFrame, maskCornerRadius: maskCornerRadius,
        blurRadius: round2(blurRadius), isGlass: isGlass, glassMaterial: glassMaterial,
        filters: filterNames, bgColor: bgColor, animations: anims,
        tunableAttribution: tunables, solverAttribution: solver, sourceLocation: sourceLoc,
        isSyntheticSurface: false
      ))
      nextParentID = stableID
    }

    guard let sublayers = layer.sublayers, !sublayers.isEmpty else { return }
    for sub in sublayers {
      walkLayer(
        layer: sub, in: window, windowLevel: windowLevel, parentID: nextParentID,
        lineage: nextLineage, inheritedOpacity: effectiveOpacity, depth: depth + 1,
        zCounter: &zCounter, visitedCount: &visitedCount, emitted: &emitted
      )
    }
  }

  // MARK: - Helpers

  private func currentTunablesSnapshot() -> [String: TuneValue] {
    let store = TuningStore.shared
    return Dictionary(uniqueKeysWithValues: store.descriptors.compactMap { desc in
      store.currentValue(for: desc.key).map { (desc.key, $0) }
    })
  }

  private func currentSpringCatalog() -> [SpringSpec] {
    let springs: [(String, String, TunableSpring)] = [
      // The + menu, photo sheet and their content grow on `panelOpen` and fold on `panelClose`.
      ("motion.springs.panelOpen", "Plus menu & photo sheet open", Motion.panelOpenSpring),
      ("motion.springs.panelClose", "Plus menu & photo sheet close", Motion.panelCloseSpring),
      ("composer.flight", "Photo flight", PhotoFlightTunables.spring),
      ("motion.springs.layout", "Attachment row expand", Motion.layoutSpring),
      ("motion.springs.microOut", "Photo flight exit", Motion.microOutSpring),
    ]
    return springs.map { key, label, s in
      SpringSpec(key: key, label: label, duration: s.duration.value, bounce: s.bounce.value)
    }
  }

  func rectArray(_ r: CGRect) -> [Double] {
    guard !r.isNull, !r.isInfinite else { return [0, 0, 0, 0] }
    return [Self.round2(Double(r.minX)), Self.round2(Double(r.minY)), Self.round2(Double(r.width)), Self.round2(Double(r.height))]
  }

  func round2(_ v: Double) -> Double { Self.round2(v) }
  func round3(_ v: Double) -> Double { Self.round3(v) }

  static func round2(_ v: Double) -> Double {
    guard v.isFinite, abs(v) < 1e9 else { return 0 }
    return (v * 100).rounded() / 100
  }

  static func round3(_ v: Double) -> Double {
    guard v.isFinite, abs(v) < 1e9 else { return 0 }
    return (v * 1000).rounded() / 1000
  }
}

// MARK: - Sync Flash + VSync Heartbeat Overlay

@MainActor
private final class SyncFlashOverlay {
  private var window: UIWindow?
  private let flashLayer = CALayer()
  private let heartbeatLayer = CALayer()

  func show() {
    guard let scene = MotionXRay.activeWindowScene() else { return }
    let win = UIWindow(windowScene: scene)
    win.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
    win.windowLevel = UIWindow.Level(rawValue: 10_000_100)
    win.isUserInteractionEnabled = false
    win.backgroundColor = .clear
    win.accessibilityElementsHidden = true

    flashLayer.frame = CGRect(x: 4, y: 4, width: 16, height: 16)
    flashLayer.cornerRadius = 2
    flashLayer.backgroundColor = UIColor(red: 1, green: 0, blue: 1, alpha: 1).cgColor

    heartbeatLayer.frame = CGRect(x: 22, y: 4, width: 4, height: 4)
    heartbeatLayer.backgroundColor = UIColor.cyan.cgColor

    win.layer.addSublayer(flashLayer)
    win.layer.addSublayer(heartbeatLayer)
    win.isHidden = false
    window = win
  }

  func update(frame: Int, isSyncFlash: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    flashLayer.opacity = isSyncFlash ? 1.0 : 0.0
    heartbeatLayer.backgroundColor = (frame % 2 == 0 ? UIColor.cyan : UIColor.yellow).cgColor
    CATransaction.commit()
  }

  func hide() {
    window?.isHidden = true
    window = nil
  }
}
#endif
