import CoreGraphics
import Foundation
import Observation
import QuartzCore
import UIKit

#if DEBUG
// MARK: - Frame-by-Frame Glass & Label Integrity Monitor (`-lab-glass-trace`)

/// Samples every live display frame while One Picker (and any presented `UIMenu`
/// level menu) is open or morphing, catching:
/// 1. `emptyGlassSurface`: glass visible without its interior content
/// 2. `contentOutsideOrWithoutGlass`: content visible without backing glass or protruding outside it
/// 3. `overlappingLabelCrossfade`: snapshot cross-dissolves (`_UIReplicantView`) or overlapping labels
@MainActor
@Observable
final class OnePickerIntegrityMonitor {
  nonisolated deinit {}

  private(set) var violations: [String] = []
  private(set) var sampledFrames: Int = 0
  private(set) var menuFramesObserved: Int = 0
  private(set) var maxSimultaneousPickerGlassCount: Int = 0

  @ObservationIgnored private var seenViolations: Set<String> = []
  @ObservationIgnored private var emptyPlatterStreak: Int = 0
  @ObservationIgnored private var recentPoseRects: [CGRect] = []
  @ObservationIgnored private var lastSampledBottom: (y: CGFloat, time: CFTimeInterval)?
  @ObservationIgnored private weak var controller: OnePickerController?
  @ObservationIgnored private lazy var link = MotionDisplayLink(surface: "onePicker.integrity") { [weak self] _ in
    guard let self else { return .stop }
    return self.sampleTick()
  }

  var summaryValue: String {
    if violations.isEmpty {
      return "ok(frames=\(sampledFrames),menuFrames=\(menuFramesObserved),maxGlass=\(maxSimultaneousPickerGlassCount))"
    }
    return violations.joined(separator: "; ")
  }

  func startWatching(controller: OnePickerController) {
    self.controller = controller
    link.start()
  }

  func stopWatching() {
    link.stop()
    emptyPlatterStreak = 0
    recentPoseRects.removeAll()
    lastSampledBottom = nil
  }

  func reset() {
    violations.removeAll()
    seenViolations.removeAll()
    sampledFrames = 0
    menuFramesObserved = 0
    maxSimultaneousPickerGlassCount = 0
    emptyPlatterStreak = 0
    recentPoseRects.removeAll()
    lastSampledBottom = nil
  }

  private func recordViolation(_ key: String, _ detail: String) {
    guard seenViolations.insert(key).inserted else { return }
    violations.append("\(key):\(detail)")
  }

  private func sampleTick() -> MotionDisplayLink.Action {
    guard let controller, controller.isShown else {
      emptyPlatterStreak = 0
      return .stop
    }
    // While the sheet morph display-link is actively stepping `pose`, `stepFrame`
    // calls `sampleCurrentFrame` synchronously after updating `pose` so there is
    // zero 1-frame skew between `pose` and `liveComposerPresentationRectInSpace()`.
    if controller.simulation.phase == .open, controller.simulation.isAllSettled, !controller.simulation.isDragging {
      sampleCurrentFrame(controller: controller)
    }
    return .continue
  }

  func recordExpectedPose(_ rect: CGRect) {
    recentPoseRects.append(rect)
    if recentPoseRects.count > 5 {
      recentPoseRects.removeFirst(recentPoseRects.count - 5)
    }
  }

  func sampleCurrentFrame(controller: OnePickerController) {
    guard controller.isShown else { return }
    sampledFrames &+= 1
    let pose = controller.pose
    recordExpectedPose(pose.rect)

    // 0. The sheet's bottom edge never snaps between consecutive frames (springs
    //    move it under ~85 pt in a 30 Hz frame; a lost keyboard animation jumps ~300).
    let now = CACurrentMediaTime()
    if let last = lastSampledBottom, now - last.time <= 1.0 / 30, abs(pose.rect.maxY - last.y) > 150 {
      recordViolation(
        "poseJump.bottom",
        String(format: "from=%.1f to=%.1f dt=%.3f", last.y, pose.rect.maxY, now - last.time)
      )
    }
    lastSampledBottom = (pose.rect.maxY, now)

    // 1. Picker glass vs interior content & bottom-bar overlap
    if pose.glassOpacity >= 0.25 {
      let maxContent = max(pose.composerOpacity, Double(pose.contentReveal))
      if maxContent < 0.12 {
        recordViolation(
          "emptyGlassSurface.picker",
          String(format: "glass=%.2f composer=%.2f rows=%.2f", pose.glassOpacity, pose.composerOpacity, pose.contentReveal)
        )
      }
    }
    if Double(pose.contentReveal) >= 0.12, pose.glassOpacity < 0.25 {
      recordViolation(
        "contentOutsideOrWithoutGlass.picker",
        String(format: "rows=%.2f glass=%.2f", pose.contentReveal, pose.glassOpacity)
      )
    }
    if pose.composerOpacity >= 0.15, Double(pose.searchBarReveal) >= 0.15 {
      recordViolation(
        "overlappingLabelCrossfade.bottomBar",
        String(format: "composer=%.2f search=%.2f", pose.composerOpacity, pose.searchBarReveal)
      )
    }
    if pose.composerOpacity >= 0.15, let liveComp = controller.liveComposerPresentationRectInSpace() {
      let overBottom = liveComp.maxY - pose.rect.maxY
      let overTop = pose.rect.minY - liveComp.minY
      if overBottom > 3.0 || overTop > 3.0 {
        recordViolation(
          "contentOutsideOrWithoutGlass.composerOutsideSheet",
          String(format: "overBottom=%.1f overTop=%.1f alpha=%.2f", overBottom, overTop, pose.composerOpacity)
        )
      }
      if let liveChip = controller.liveChipPresentationRectInSpace(), liveComp.height >= 72 {
        let minChipMidY = liveComp.minY + liveComp.height * 0.45
        if liveChip.midY < minChipMidY || liveChip.maxY > liveComp.maxY + 4.0 {
          recordViolation(
            "overlappingLabelCrossfade.chipOverMessage",
            String(format: "chipMidY=%.1f comp=%.1f..%.1f", liveChip.midY, liveComp.minY, liveComp.maxY)
          )
        }
      }
    }
    if let liveGlass = controller.liveGlassPresentationRectInSpace() {
      let bestErr = recentPoseRects.map { r in
        max(abs(liveGlass.minY - r.minY), abs(liveGlass.maxY - r.maxY))
      }.min() ?? 0
      if bestErr > 16.0 {
        recordViolation(
          "contentOutsideOrWithoutGlass.glassLayerDesync",
          String(format: "glass=%.1f..%.1f pose=%.1f..%.1f", liveGlass.minY, liveGlass.maxY, pose.rect.minY, pose.rect.maxY)
        )
      }
    }

    // 2. Live UIWindowScene presentation-tree scan across ALL text inside One Picker glass + UIMenu platters
    let composerRoot = controller.composerProbeView?.superview
    let glassInSpace = controller.liveGlassPresentationRectInSpace() ?? pose.rect
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap(\.windows).filter { !$0.isHidden && $0.alpha > 0.01 }
    var textSamples: [TextSample] = []
    for window in windows {
      let winPres = window.layer.presentation() ?? window.layer
      let glassInWin = glassInSpace.offsetBy(
        dx: -controller.windowFrameInSpace.minX,
        dy: -controller.windowFrameInSpace.minY
      )
      scanViewHierarchy(
        root: window,
        in: window,
        winPres: winPres,
        composerRoot: composerRoot,
        glassRectInWin: glassInWin,
        samples: &textSamples
      )
      if let chipView = controller.chipProbeView, chipView.window === window {
        if let (chipAlpha, chipVis) = effectivePresentationAlphaAndRect(of: chipView, in: window, winPres: winPres) {
          let trimmed = chipVis.insetBy(dx: min(4, chipVis.width * 0.1), dy: min(8, chipVis.height * 0.2))
          if chipAlpha >= 0.18, trimmed.width > 4, trimmed.height > 4, trimmed.intersects(glassInWin) {
            textSamples.append(TextSample(surface: "composer", groupKey: "composer-chip", text: "ModelChip", rect: trimmed, alpha: chipAlpha))
          }
        }
      }
    }
    if let overlap = Self.findOverlappingTextPair(textSamples, minAlpha: 0.18) {
      recordViolation("overlappingLabelCrossfade", overlap)
    }
  }

  struct TextSample: Equatable, Sendable {
    var surface: String
    var groupKey: String
    var text: String
    var rect: CGRect
    var alpha: CGFloat
  }

  static func findOverlappingTextPair(_ samples: [TextSample], minAlpha: CGFloat = 0.18) -> String? {
    let active = samples.filter { $0.alpha >= minAlpha && $0.rect.width > 2 && $0.rect.height > 2 }
    guard active.count >= 2 else { return nil }
    for i in 0..<active.count {
      for j in (i + 1)..<active.count {
        let a = active[i], b = active[j]
        let inter = a.rect.intersection(b.rect)
        guard !inter.isNull, inter.width >= 4, inter.height >= 4 else { continue }
        if a.surface != b.surface {
          if inter.width >= 6, inter.height >= 4 {
            return String(
              format: "%@(%@,%.2f)+%@(%@,%.2f)",
              a.surface, a.text, a.alpha, b.surface, b.text, b.alpha
            )
          }
        } else if a.groupKey == b.groupKey, a.text != b.text {
          let minArea = min(a.rect.width * a.rect.height, b.rect.width * b.rect.height)
          if minArea > 0, (inter.width * inter.height) / minArea >= 0.35 {
            return "\(a.surface):\(a.text)+\(b.text)"
          }
        }
      }
    }
    return nil
  }

  private func effectivePresentationAlphaAndRect(
    of view: UIView,
    in window: UIWindow,
    winPres: CALayer
  ) -> (alpha: CGFloat, visibleRect: CGRect)? {
    let leafPres = view.layer.presentation() ?? view.layer
    var visible = leafPres.convert(leafPres.bounds, to: winPres)
    var alpha: CGFloat = 1.0
    var cur: CALayer? = view.layer
    while let layer = cur {
      if layer.isHidden { return nil }
      let p = layer.presentation() ?? layer
      alpha *= CGFloat(p.opacity)
      if alpha < 0.02 { return nil }
      if p.masksToBounds {
        let clip = p.convert(p.bounds, to: winPres)
        visible = visible.intersection(clip)
        if visible.isNull || visible.width <= 1 || visible.height <= 1 { return nil }
      }
      if let mask = p.mask {
        let mp = mask.presentation() ?? mask
        let maskRect = mp.convert(mp.bounds, to: winPres)
        visible = visible.intersection(maskRect)
        if visible.isNull || visible.width <= 1 || visible.height <= 1 { return nil }
      }
      if layer === window.layer { break }
      cur = layer.superlayer
    }
    return (alpha, visible)
  }

  private func scanViewHierarchy(
    root: UIView,
    in window: UIWindow,
    winPres: CALayer,
    composerRoot: UIView?,
    glassRectInWin: CGRect,
    samples: inout [TextSample]
  ) {
    var stack: [UIView] = [root]

    while let view = stack.popLast() {
      guard !view.isHidden else { continue }
      let cls = String(describing: type(of: view))

      // Check presented native UIMenu platter (`_UIContextMenuPlatterView`) separately
      if cls.contains("ContextMenuPlatterView") {
        if let (platterAlpha, _) = effectivePresentationAlphaAndRect(of: view, in: window, winPres: winPres) {
          menuFramesObserved &+= 1
          checkContextMenuPlatter(view, platterAlpha: platterAlpha, winPres: winPres)
        }
        continue
      }

      // Detect UIView.transition(.transitionCrossDissolve) snapshot views inside One Picker
      if cls.contains("ReplicantView"), hasAncestor(view, matching: "OnePickerCollectionView") {
        if let (effAlpha, _) = effectivePresentationAlphaAndRect(of: view, in: window, winPres: winPres), effAlpha > 0.05 {
          recordViolation("overlappingLabelCrossfade.replicant", "cls=\(cls) alpha=\(String(format: "%.2f", effAlpha))")
        }
      }

      let inPickerList = hasAncestor(view, matching: "OnePickerCollectionView")
      let inComposer = composerRoot.map { view.isDescendant(of: $0) } ?? false
      let inPickerSearch = !inPickerList && !inComposer && (view is UITextField || hasAncestor(view, matching: "UITextField"))

      if inPickerList || inComposer || inPickerSearch {
        if let lbl = view as? UILabel, let text = lbl.text, !text.isEmpty {
          if let (ea, vis) = effectivePresentationAlphaAndRect(of: lbl, in: window, winPres: winPres),
             ea >= 0.18, vis.width > 2, vis.height > 2, vis.intersects(glassRectInWin) {
            let surface = inPickerList ? "picker-list" : (inComposer ? "composer" : "picker-search")
            let groupKey: String = if inPickerList, let cell = nearestAncestor(lbl, matching: "OnePickerRowCell") {
              "cell-\(ObjectIdentifier(cell))"
            } else {
              surface
            }
            samples.append(TextSample(surface: surface, groupKey: groupKey, text: text, rect: vis, alpha: ea))
          }
        } else if inComposer, let tv = view as? UITextView {
          if let (ea, vis) = effectivePresentationAlphaAndRect(of: tv, in: window, winPres: winPres),
             ea >= 0.18, vis.width > 12, vis.height > 8, vis.intersects(glassRectInWin) {
            let lineBand = CGRect(
              x: vis.minX + 6,
              y: vis.minY + 4,
              width: min(max(16, vis.width - 12), 140),
              height: min(max(8, vis.height - 6), 24)
            ).intersection(vis)
            if !lineBand.isNull, lineBand.width > 4, lineBand.height > 4 {
              samples.append(TextSample(surface: "composer", groupKey: "composer-input", text: "Message", rect: lineBand, alpha: ea))
            }
          }
        }
      }

      for sub in view.subviews {
        stack.append(sub)
      }
    }
  }

  private func nearestAncestor(_ view: UIView, matching token: String) -> UIView? {
    var cur = view.superview
    while let v = cur {
      if String(describing: type(of: v)).contains(token) { return v }
      cur = v.superview
    }
    return nil
  }

  private func hasAncestor(_ view: UIView, matching token: String) -> Bool {
    nearestAncestor(view, matching: token) != nil
  }

  private func checkContextMenuPlatter(_ platter: UIView, platterAlpha: CGFloat, winPres: CALayer) {
    let pLayer = platter.layer.presentation() ?? platter.layer
    let platterRect = pLayer.convert(pLayer.bounds, to: winPres)
    guard platterRect.width > 20, platterRect.height > 20 else { return }

    var maxLabelAlpha: CGFloat = 0
    var stack: [(UIView, CGFloat)] = [(platter, platterAlpha)]
    while let (v, a) = stack.popLast() {
      guard !v.isHidden else { continue }
      let lp = v.layer.presentation() ?? v.layer
      let ea = a * CGFloat(lp.opacity)
      guard ea > 0.02 else { continue }
      if let lbl = v as? UILabel, let text = lbl.text, !text.isEmpty {
        maxLabelAlpha = max(maxLabelAlpha, ea)
        if ea >= 0.18 {
          let lr = lp.convert(lp.bounds, to: winPres)
          let outL = max(0, platterRect.minX - lr.minX)
          let outT = max(0, platterRect.minY - lr.minY)
          let outR = max(0, lr.maxX - platterRect.maxX)
          let outB = max(0, lr.maxY - platterRect.maxY)
          let over = max(max(outL, outR), max(outT, outB))
          if platterAlpha < 0.12 || over > 6.0 {
            recordViolation(
              "contentOutsideOrWithoutGlass.menu",
              "label=\(text) alpha=\(String(format: "%.2f", ea)) platter=\(String(format: "%.2f", platterAlpha)) over=\(String(format: "%.1f", over))"
            )
          }
        }
      }
      for sub in v.subviews { stack.append((sub, ea)) }
    }

    if platterAlpha >= 0.50, platterRect.width >= 90, platterRect.height >= 90, maxLabelAlpha < 0.08 {
      emptyPlatterStreak &+= 1
      if emptyPlatterStreak >= 2 {
        recordViolation(
          "emptyGlassSurface.menu",
          "platterAlpha=\(String(format: "%.2f", platterAlpha)) size=\(Int(platterRect.width))x\(Int(platterRect.height))"
        )
      }
    } else {
      emptyPlatterStreak = 0
    }
  }
}
#endif
