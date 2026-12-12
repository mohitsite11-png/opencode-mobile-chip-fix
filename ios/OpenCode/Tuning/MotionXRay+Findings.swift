#if DEBUG
import Foundation

extension MotionXRay {
  // MARK: - Automated Discontinuity / Morph / Glass / Overdraw Analysis

  func analyzeFindings(frames: [FrameLine], jumpThresholdPt: Double = 12.0) -> [FindingRecord] {
    var findings: [FindingRecord] = []
    guard !frames.isEmpty else { return findings }
    if frames.count >= 2 {

    // 1. Detect duplicate surfaces cross-fading while pretending to morph:
    // Case A: Plus Menu (S:plus-menu-surface) vs Photo Sheet Outgoing Stand-In (S:photo-sheet-outgoing) + Bottom Composer dropping out
    if let openStart = frames.first(where: { f in
      f.layers.contains(where: { $0.id == "S:photo-sheet-outgoing" && !$0.label.contains("Fake 1-Line") && $0.effectiveOpacity > 0.1 })
    }) {
      let openEnd = frames.last(where: { f in
        f.index > openStart.index && f.layers.contains(where: { $0.id == "S:photo-sheet-outgoing" && !$0.label.contains("Fake 1-Line") && $0.effectiveOpacity > 0.05 })
      }) ?? openStart
      findings.append(FindingRecord(
        id: "finding-open-handoff-triplicate", kind: "duplicateMorphSurface", severity: "error",
        frameIndex: openStart.index, endFrameIndex: openEnd.index,
        wallMs: openStart.wallMs, virtualMs: openStart.virtualMs,
        layerIDs: ["S:plus-menu-surface", "S:photo-sheet-glass", "S:photo-sheet-outgoing", "S:bottom-composer"],
        layerLabels: ["Plus Menu Overlay", "Photo Sheet · Morph Glass", "Photo Sheet · Outgoing Stand-In (Duplicate Menu Rows)", "Bottom Composer"],
        title: "Menu → Photos Handoff: 3 Separate Glass Views & Duplicate Menu Rows",
        detail: "Tapping Photos keeps AttachmentMenuOverlay mounted at .menu while fading it out (0.14s), mounts a second full-opacity ComposerMorphSurface on top (continuousGlass=true) containing a duplicate AttachmentMenuRows stand-in that scales to 1.12×, and simultaneously fades the real Bottom Composer to opacity 0 in place over 0.12s (HandsGlassOver).",
        codeLocation: "OpenCode/Session/SessionView+PhotoSheet.swift:61 · OpenCode/Composer/ComposerMorph.swift:524, 697 · OpenCode/Composer/AttachmentMenu.swift:663",
        magnitude: 1.12
      ))
    }

    // Case B: Photo Sheet folding into Composer ("composer fusing into the composer")
    if let foldStart = frames.first(where: { f in
      f.layers.contains(where: { $0.id == "S:photo-sheet-outgoing" && $0.label.contains("Fake 1-Line") && $0.effectiveOpacity > 0.05 })
    }) {
      let foldEnd = frames.last(where: { f in
        f.index > foldStart.index && f.layers.contains(where: { $0.id == "S:photo-sheet-glass" && $0.effectiveOpacity > 0.05 })
      }) ?? foldStart
      findings.append(FindingRecord(
        id: "finding-composer-fusing-into-composer", kind: "duplicateMorphSurface", severity: "error",
        frameIndex: foldStart.index, endFrameIndex: foldEnd.index,
        wallMs: foldStart.wallMs, virtualMs: foldStart.virtualMs,
        layerIDs: ["S:photo-sheet-outgoing", "S:photo-sheet-glass", "S:bottom-composer", "S:photo-flight-0", "S:photo-flight-1"],
        layerLabels: [
          "Photo Sheet · Outgoing Stand-In (Fake 1-Line Composer!)",
          "Photo Sheet · Morph Glass",
          "Bottom Composer (Real · +2 Attachment Slots)",
          "Photo Flight #1 (lab-photo-0)",
          "Photo Flight #2 (lab-photo-1)",
        ],
        title: "Composer Fusing into Composer: Fake 1-Line Stand-In vs Growing 2-Row Real Composer",
        detail: "On Add 2 Photos, ComposerMorphSurface swaps its outgoing view to photoSheetComposerControls (a fake 1-line stand-in composer with NO attachment strip, scaling 0.96→1.0 inside the shrinking sheet) while the real Bottom Composer underneath simultaneously expands by +76pt for the reserved attachment row (0.3s spring) and fades in after a 0.174s delay (HandsGlassOver), while PhotoFlights flies thumbnails in a separate overlay window (windowLevel 10,000,001).",
        codeLocation: "OpenCode/Session/SessionView+PhotoSheet.swift:59, 120 · OpenCode/Composer/ComposerMorph.swift:518, 701, 790",
        magnitude: 76.0
      ))
    }

    // 2. General opacity hand-offs between separate overlapping surfaces (one fades out while another fades in)
    var reportedHandoffPairs: Set<String> = []
    let windowSpan = min(16, max(1, frames.count - 1))
    for i in 0..<(frames.count - windowSpan) {
      let f0 = frames[i]
      let f1 = frames[i + windowSpan]
      var fadingOut: [(LayerRecord, LayerRecord, Double)] = []
      var fadingIn: [(LayerRecord, LayerRecord, Double)] = []
      for l0 in f0.layers {
        guard l0.isSyntheticSurface || l0.accessibilityID != nil || l0.isGlass || l0.blurRadius > 0.5 else { continue }
        guard let l1 = f1.layers.first(where: { $0.id == l0.id }) else { continue }
        let dOp = l1.effectiveOpacity - l0.effectiveOpacity
        if dOp <= -0.25 && l0.effectiveOpacity >= 0.3 {
          fadingOut.append((l0, l1, dOp))
        } else if dOp >= 0.25 && l1.effectiveOpacity >= 0.3 {
          fadingIn.append((l0, l1, dOp))
        }
      }
      for (out0, out1, dOut) in fadingOut {
        for (in0, in1, dIn) in fadingIn where out0.id != in0.id {
          // Skip parent/child inside the same surface, or disjoint sibling bands inside one continuous glass
          guard out0.parentID != in0.id && in0.parentID != out0.id else { continue }
          if let pOut = out0.parentID, pOut == in0.parentID {
            let vOut0 = Self.visibleRect(of: out0) ?? out0.frame
            let vIn0 = Self.visibleRect(of: in0) ?? in0.frame
            let vOut1 = Self.visibleRect(of: out1) ?? out1.frame
            let vIn1 = Self.visibleRect(of: in1) ?? in1.frame
            let f0Overlap = (out0.effectiveOpacity > 0.05 && in0.effectiveOpacity > 0.05)
              ? Self.rectOverlapRatio(vOut0, vIn0) : 0
            let f1Overlap = (out1.effectiveOpacity > 0.05 && in1.effectiveOpacity > 0.05)
              ? Self.rectOverlapRatio(vOut1, vIn1) : 0
            if max(f0Overlap, f1Overlap) < 0.25 { continue }
          }
          let normOut = Self.normalizeSurfaceLabel(out0.label)
          let normIn = Self.normalizeSurfaceLabel(in1.label)
          guard normOut != normIn else { continue }
          let pairKey = [out0.id, in0.id].sorted().joined(separator: "|")
          let labelKey = [normOut, normIn].sorted().joined(separator: "|")
          guard !reportedHandoffPairs.contains(pairKey), !reportedHandoffPairs.contains(labelKey) else { continue }
          let overlap = max(
            Self.rectOverlapRatio(out0.frame, in0.frame),
            Self.rectOverlapRatio(out0.frame, in1.frame)
          )
          guard overlap >= 0.25 else { continue }
          reportedHandoffPairs.insert(pairKey)
          reportedHandoffPairs.insert(labelKey)
          findings.append(FindingRecord(
            id: "finding-opacity-handoff-\(out0.id)-\(in0.id)-\(f0.index)", kind: "opacityHandoff", severity: "warning",
            frameIndex: f0.index, endFrameIndex: f1.index, wallMs: f0.wallMs, virtualMs: f0.virtualMs,
            layerIDs: [out0.id, in0.id], layerLabels: [out0.label, in1.label],
            title: "Opacity Cross-Fade Handoff: \(out0.label) → \(in1.label)",
            detail: String(
              format: "Separate layers cross-fade over the same region (%.0f%% spatial overlap): %@ fades %.2f→%.2f (Δ%.2f) while %@ fades %.2f→%.2f (+%.2f) across frames %d–%d.",
              overlap * 100, out0.id, out0.effectiveOpacity, out0.effectiveOpacity + dOut, dOut,
              in0.id, in0.effectiveOpacity, in0.effectiveOpacity + dIn, dIn, f0.index, f1.index
            ),
            codeLocation: [out0.sourceLocation, in1.sourceLocation].compactMap { $0 }.first ?? "OpenCode/Composer/ComposerMorph.swift:517",
            magnitude: round2(abs(dOut) + abs(dIn))
          ))
        }
      }
    }

    // 2b. One surface blinking through the backdrop: shown, dips below 0.75, shown again
    // (a fill dissolving to nothing between two opaque colours instead of blending).
    let blinkIDs = Self.uniqueLayerIDs(in: frames) {
      $0.isSyntheticSurface && $0.id != "S:bottom-composer" && $0.id != "S:model-sheet-composer-controls"
    }
    for id in blinkIDs {
      var shownFrame: FrameLine?
      var dipFrame: FrameLine?
      var dipOpacity = 1.0
      for f in frames {
        guard let l = f.layers.first(where: { $0.id == id }) else {
          shownFrame = nil
          dipFrame = nil
          dipOpacity = 1
          continue
        }
        let opacity = l.effectiveOpacity
        if let shown = shownFrame, let dip = dipFrame {
          dipOpacity = min(dipOpacity, opacity)
          guard opacity >= 0.9 else { continue }
          findings.append(FindingRecord(
            id: "finding-opacity-blink-\(id)-\(dip.index)", kind: "opacityHandoff", severity: "warning",
            frameIndex: shown.index, endFrameIndex: f.index, wallMs: shown.wallMs, virtualMs: shown.virtualMs,
            layerIDs: [id], layerLabels: [l.label],
            title: "Surface Blinks Through the Backdrop: \(l.label)",
            detail: String(
              format: "%@ is shown (≥0.90) at frame %d, dips to %.2f around frame %d, and is shown again at frame %d: it flashes through what's behind it instead of blending.",
              id, shown.index, dipOpacity, dip.index, f.index
            ),
            codeLocation: l.sourceLocation ?? l.solverAttribution,
            magnitude: round2(1 - dipOpacity)
          ))
          break
        } else if opacity >= 0.9 {
          shownFrame = f
        } else if shownFrame != nil, opacity < 0.75 {
          dipFrame = f
          dipOpacity = opacity
        }
      }
    }

    // 3. Detect glass mode switches & premature morph retirement before spring settles
    for (prev, curr) in zip(frames, frames.dropFirst()) {
      for (morphName, m0) in prev.morphState.morphs {
        guard let m1 = curr.morphState.morphs[morphName] else { continue }
        let glassID = "S:\(morphName)-glass"
        if m0.continuousGlass != m1.continuousGlass {
          findings.append(FindingRecord(
            id: "finding-glass-mode-switch-\(morphName)-\(curr.index)", kind: "glassOpacityFlip", severity: "warning",
            frameIndex: curr.index, wallMs: curr.wallMs, virtualMs: curr.virtualMs,
            layerIDs: [glassID, "S:bottom-composer"], layerLabels: ["\(morphName) · Morph Glass", "Bottom Composer"],
            title: "Glass Handoff Mode Flips (\(morphName) continuousGlass: \(m0.continuousGlass) → \(m1.continuousGlass))",
            detail: "ComposerMorph(\(morphName)) flipped continuousGlass from \(m0.continuousGlass) to \(m1.continuousGlass) at frame \(curr.index) (progress=\(String(format: "%.3f", m1.progress))), changing glass opacity curve mid-transition.",
            codeLocation: "OpenCode/Session/SessionView+PhotoSheet.swift:78 · OpenCode/Composer/ComposerMorph.swift:662",
            magnitude: 1.0
          ))
        }

        // Premature retirement: phase flips to closed or sourceRect snaps while progress > 0.001
        let sourceDelta = hypot(m1.sourceRect[0] - m0.sourceRect[0], m1.sourceRect[1] - m0.sourceRect[1])
          + hypot(m1.sourceRect[2] - m0.sourceRect[2], m1.sourceRect[3] - m0.sourceRect[3])
        if (m0.phase != "closed" && m1.phase == "closed" && m1.progress > 0.001)
          || (m1.progress > 0.001 && sourceDelta > 20.0 && m0.continuousGlass != m1.continuousGlass) {
          let rectDelta = hypot(m1.stretchedRect[1] - m0.stretchedRect[1], m1.stretchedRect[3] - m0.stretchedRect[3])
          findings.append(FindingRecord(
            id: "finding-premature-retire-\(morphName)-\(curr.index)", kind: "prematureRetirement", severity: "error",
            frameIndex: curr.index, wallMs: curr.wallMs, virtualMs: curr.virtualMs,
            layerIDs: [glassID], layerLabels: ["\(morphName) · Morph Glass"],
            title: "Animation Retires Before Spring Settles (\(morphName) at progress=\(String(format: "%.3f", m1.progress)))",
            detail: String(
              format: "ComposerMorph(%@) retired settleTask / reset source at frame %d while spring progress was still %.3f, snapping sourceRect by %.1fpt and stretchedRect by %.1fpt.",
              morphName, curr.index, m1.progress, sourceDelta, rectDelta
            ),
            codeLocation: "OpenCode/Composer/ComposerMorph.swift:268–275 · OpenCode/Session/SessionView+PhotoSheet.swift:120",
            magnitude: round2(max(rectDelta, sourceDelta))
          ))
        }
      }
    }

    // 4. Per-layer frame-to-frame geometry jumps, opacity pops, and abrupt cutoffs while moving
    let allLayerIDs = Self.uniqueLayerIDs(in: frames)

    for id in allLayerIDs {
      var prevLayer: LayerRecord?
      var prevFrameIdx = -1
      var prevVelocity: Double = 0
      var prevStep: (dx: Double, dy: Double, dw: Double, dh: Double) = (0, 0, 0, 0)
      var reportedJump = false
      var reportedCutoff = false

      for (framePos, f) in frames.enumerated() {
        guard let curr = f.layers.first(where: { $0.id == id }) else {
          // Layer disappeared this frame: check if it was still moving fast & visible on the previous frame!
          if !reportedCutoff, let prev = prevLayer, f.index == prevFrameIdx + 1,
             prev.effectiveOpacity >= 0.12, prevVelocity >= 2.0 {
            reportedCutoff = true
            findings.append(FindingRecord(
              id: "finding-cutoff-\(id)-\(f.index)", kind: "prematureRetirement", severity: "warning",
              frameIndex: f.index, wallMs: f.wallMs, virtualMs: f.virtualMs,
              layerIDs: [id], layerLabels: [prev.label],
              title: "Layer Unmounted Mid-Motion (\(prev.label))",
              detail: String(
                format: "Layer %@ unmounted at frame %d while effectiveOpacity=%.2f and velocity=%.1fpt/frame.",
                prev.label, f.index, prev.effectiveOpacity, prevVelocity
              ),
              codeLocation: prev.sourceLocation ?? prev.solverAttribution,
              magnitude: round2(prevVelocity)
            ))
          }
          prevLayer = nil
          prevVelocity = 0
          prevStep = (0, 0, 0, 0)
          continue
        }

        if let prev = prevLayer, f.index == prevFrameIdx + 1 {
          let dx = curr.frame[0] - prev.frame[0]
          let dy = curr.frame[1] - prev.frame[1]
          let dw = curr.frame[2] - prev.frame[2]
          let dh = curr.frame[3] - prev.frame[3]
          let posJump = hypot(dx, dy)
          let sizeJump = hypot(dw, dh)
          let maxDelta = max(posJump, sizeJump)
          let dOp = abs(curr.effectiveOpacity - prev.effectiveOpacity)

          // Check signed directional continuity against neighboring frames so
          // smooth 1× springs (20–40 pt/frame in one direction) are not misclassified
          // as jumps, while single-frame spikes and out-and-back flashes (`300 -> 332 -> 300`,
          // where the return step has opposite sign) are caught immediately.
          let nextStep: (dx: Double, dy: Double, dw: Double, dh: Double) = {
            guard framePos + 1 < frames.count else { return (0, 0, 0, 0) }
            let nextFrame = frames[framePos + 1]
            guard nextFrame.index == f.index + 1,
                  let next = nextFrame.layers.first(where: { $0.id == id }) else { return (0, 0, 0, 0) }
            return (
              next.frame[0] - curr.frame[0],
              next.frame[1] - curr.frame[1],
              next.frame[2] - curr.frame[2],
              next.frame[3] - curr.frame[3]
            )
          }()
          let frameScale = max(0.25, min(2.0, (f.dtMs / (1_000.0 / 60.0)) * max(0.1, f.timeScale)))
          let posSupport: Double = posJump > 0
            ? max(
              max(0, (prevStep.dx * dx + prevStep.dy * dy) / posJump),
              max(0, (nextStep.dx * dx + nextStep.dy * dy) / posJump)
            )
            : 0
          let sizeSupport: Double = sizeJump > 0
            ? max(
              max(0, (prevStep.dw * dw + prevStep.dh * dh) / sizeJump),
              max(0, (nextStep.dw * dw + nextStep.dh * dh) / sizeJump)
            )
            : 0
          let isPosSpike = posJump >= jumpThresholdPt
            && (posJump > max(posSupport * 2.2, 2.0) || posJump >= 72.0 * frameScale)
          let isSizeSpike = sizeJump >= jumpThresholdPt
            && (sizeJump > max(sizeSupport * 2.2, 2.0) || sizeJump >= 72.0 * frameScale)
          let jumpMagnitude = max(isPosSpike ? posJump : 0, isSizeSpike ? sizeJump : 0)

          if !reportedJump && (isPosSpike || isSizeSpike) && max(curr.effectiveOpacity, prev.effectiveOpacity) > 0.05 {
            // Only flag synthetic surfaces or primary named views to avoid child sublayer echo
            if curr.isSyntheticSurface || curr.accessibilityID != nil || curr.depth <= 4 {
              reportedJump = true
              findings.append(FindingRecord(
                id: "finding-jump-\(id)-\(f.index)", kind: "geometryJump", severity: jumpMagnitude >= 28 ? "error" : "warning",
                frameIndex: f.index, wallMs: f.wallMs, virtualMs: f.virtualMs,
                layerIDs: [id], layerLabels: [curr.label],
                title: "Single-Frame Geometry Jump on \(curr.label) (\(String(format: "%.1fpt", jumpMagnitude)))",
                detail: String(
                  format: "Frame %d → %d: pos Δ=%.1fpt (x: %.1f→%.1f, y: %.1f→%.1f), size Δ=%.1fpt (w: %.1f→%.1f, h: %.1f→%.1f).",
                  prevFrameIdx, f.index, posJump, prev.frame[0], curr.frame[0], prev.frame[1], curr.frame[1],
                  sizeJump, prev.frame[2], curr.frame[2], prev.frame[3], curr.frame[3]
                ),
                codeLocation: curr.sourceLocation ?? curr.solverAttribution,
                magnitude: round2(jumpMagnitude)
              ))
            }
          }

          if dOp > 0.45 && id != "S:bottom-composer" && (curr.isSyntheticSurface || curr.isGlass) {
            findings.append(FindingRecord(
              id: "finding-opacity-pop-\(id)-\(f.index)", kind: curr.isGlass ? "glassOpacityFlip" : "opacityPop", severity: "warning",
              frameIndex: f.index, wallMs: f.wallMs, virtualMs: f.virtualMs,
              layerIDs: [id], layerLabels: [curr.label],
              title: "Abrupt Opacity Step on \(curr.label)",
              detail: String(
                format: "Effective opacity jumped %.2f → %.2f in a single display frame.",
                prev.effectiveOpacity, curr.effectiveOpacity
              ),
              codeLocation: curr.sourceLocation ?? curr.solverAttribution,
              magnitude: round2(dOp)
            ))
          }

          prevVelocity = maxDelta
          prevStep = (dx, dy, dw, dh)
        } else {
          prevVelocity = 0
          prevStep = (0, 0, 0, 0)
        }
        prevLayer = curr
        prevFrameIdx = f.index
      }
    }

    // 5. Overdraw hot spots (>= 3 overlapping glass/blur/surface layers over >= 10,000 pt²)
    var overdrawStartFrame: FrameLine?
    var overdrawEndFrame: FrameLine?
    var peakOverdrawCount = 0
    var overdrawLayerIDs: [String] = []
    var overdrawLayerLabels: [String] = []

    for f in frames {
      var seenSurfaceGroups: Set<String> = []
      let heavyLayers = f.layers.filter { l in
        guard l.effectiveOpacity >= 0.12
          && (l.isGlass || l.blurRadius > 0.5 || (l.isSyntheticSurface && l.parentID == nil))
          && (l.frame[2] * l.frame[3]) >= 8_000 else { return false }
        let surfKey = l.isSyntheticSurface ? l.id : "\(l.group)::\(Self.normalizeSurfaceLabel(l.label))"
        return seenSurfaceGroups.insert(surfKey).inserted
      }
      var maxStack = 0
      var maxGroup: [LayerRecord] = []
      for base in heavyLayers {
        let overlapping = heavyLayers.filter { other in
          Self.rectIntersectionArea(base.frame, other.frame) >= 8_000
        }
        if overlapping.count > maxStack {
          maxStack = overlapping.count
          maxGroup = overlapping
        }
      }
      if maxStack >= 3 {
        if overdrawStartFrame == nil {
          overdrawStartFrame = f
        }
        overdrawEndFrame = f
        if maxStack > peakOverdrawCount {
          peakOverdrawCount = maxStack
          overdrawLayerIDs = maxGroup.map(\.id)
          overdrawLayerLabels = maxGroup.map(\.label)
        }
      }
    }

    if let start = overdrawStartFrame, peakOverdrawCount >= 3 {
      let end = overdrawEndFrame ?? start
      findings.append(FindingRecord(
        id: "finding-overdraw-hotspot-\(start.index)", kind: "overdrawHotspot", severity: "warning",
        frameIndex: start.index, endFrameIndex: end.index, wallMs: start.wallMs, virtualMs: start.virtualMs,
        layerIDs: overdrawLayerIDs, layerLabels: overdrawLayerLabels,
        title: "Glass & Blur Overdraw Hot Spot (\(peakOverdrawCount)× Stacked Surfaces)",
        detail: "\(peakOverdrawCount) overlapping glass/blur/morph surfaces render simultaneously over the same screen region across frames \(start.index)–\(end.index): \(overdrawLayerLabels.joined(separator: ", ")).",
        codeLocation: "OpenCode/Session/SessionView+PhotoSheet.swift:57 · OpenCode/Composer/ComposerMorph.swift:662",
        magnitude: Double(peakOverdrawCount)
      ))
    }
    }

    // 6A. Glass visible without its content (`emptyGlassSurface`, e.g. t785-r10-4.8s)
    var glassIDsWithChildren: Set<String> = []
    for f in frames {
      for l in f.layers where !l.isGlass {
        if let pid = l.parentID { glassIDsWithChildren.insert(pid) }
      }
    }
    var reportedEmptyGlass: Set<String> = []
    for f in frames {
      for g in f.layers where g.isGlass && glassIDsWithChildren.contains(g.id) {
        guard !reportedEmptyGlass.contains(g.id),
              g.effectiveOpacity >= 0.25,
              g.frame.count == 4,
              (g.frame[2] * g.frame[3]) >= 1_800 else { continue }
        let children = f.layers.filter { !$0.isGlass && $0.parentID == g.id }
        let maxChildOpacity = children.map(\.effectiveOpacity).max() ?? 0
        if maxChildOpacity < 0.08 {
          reportedEmptyGlass.insert(g.id)
          findings.append(FindingRecord(
            id: "finding-empty-glass-\(g.id)-\(f.index)",
            kind: "emptyGlassSurface",
            severity: "error",
            frameIndex: f.index,
            wallMs: f.wallMs,
            virtualMs: f.virtualMs,
            layerIDs: [g.id] + children.map(\.id),
            layerLabels: [g.label] + children.map(\.label),
            title: "Glass Visible Without Content: \(g.label)",
            detail: String(
              format: "Frame %d: %@ draws at opacity %.2f (%.0f×%.0fpt) while its interior content max opacity is %.2f.",
              f.index, g.id, g.effectiveOpacity, g.frame[2], g.frame[3], maxChildOpacity
            ),
            codeLocation: g.sourceLocation ?? "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:95",
            magnitude: round2(g.effectiveOpacity - maxChildOpacity)
          ))
        }
      }
    }

    // 6B. Content drawn outside or without its glass (`contentOutsideOrWithoutGlass`, e.g. t785-r10-8.6s)
    var reportedUnbackedContent: Set<String> = []
    var reportedOutsideGlass: Set<String> = []
    for f in frames {
      for c in f.layers where !c.isGlass && c.effectiveOpacity >= 0.12 {
        guard let pid = c.parentID,
              pid.hasSuffix("-glass") || pid == "S:plus-menu-surface" else { continue }
        let parent = f.layers.first { $0.id == pid && $0.isGlass }
        let fallbackLoc = c.sourceLocation ?? parent?.sourceLocation ?? "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:116"
        if parent == nil || (parent?.effectiveOpacity ?? 0) < 0.12 {
          guard !reportedUnbackedContent.contains(c.id) else { continue }
          reportedUnbackedContent.insert(c.id)
          let pOp = parent?.effectiveOpacity ?? 0
          findings.append(FindingRecord(
            id: "finding-unbacked-content-\(c.id)-\(f.index)",
            kind: "contentOutsideOrWithoutGlass",
            severity: "error",
            frameIndex: f.index,
            wallMs: f.wallMs,
            virtualMs: f.virtualMs,
            layerIDs: [c.id, pid],
            layerLabels: [c.label, parent?.label ?? pid],
            title: "Content Drawn Without Its Glass: \(c.label)",
            detail: String(
              format: "Frame %d: %@ draws at opacity %.2f while its backing glass %@ is at opacity %.2f.",
              f.index, c.id, c.effectiveOpacity, pid, pOp
            ),
            codeLocation: fallbackLoc,
            magnitude: round2(c.effectiveOpacity - pOp)
          ))
        } else if let g = parent, g.frame.count == 4 {
          let vis = (c.maskFrame?.count == 4 ? c.maskFrame : nil) ?? c.frame
          guard vis.count == 4, !reportedOutsideGlass.contains(c.id) else { continue }
          let overLeft = max(0, g.frame[0] - vis[0])
          let overTop = max(0, g.frame[1] - vis[1])
          let overRight = max(0, (vis[0] + vis[2]) - (g.frame[0] + g.frame[2]))
          let overBottom = max(0, (vis[1] + vis[3]) - (g.frame[1] + g.frame[3]))
          let protrusion = max(max(overLeft, overRight), max(overTop, overBottom))
          if protrusion > 2.5 {
            reportedOutsideGlass.insert(c.id)
            findings.append(FindingRecord(
              id: "finding-outside-glass-\(c.id)-\(f.index)",
              kind: "contentOutsideOrWithoutGlass",
              severity: "error",
              frameIndex: f.index,
              wallMs: f.wallMs,
              virtualMs: f.virtualMs,
              layerIDs: [c.id, g.id],
              layerLabels: [c.label, g.label],
              title: "Content Protrudes Outside Its Glass: \(c.label)",
              detail: String(
                format: "Frame %d: %@ extends %.1fpt beyond its backing glass %@.",
                f.index, c.id, protrusion, g.id
              ),
              codeLocation: fallbackLoc,
              magnitude: round2(protrusion)
            ))
          }
        }
      }
    }

    // 6C. Two labels/bars overlapping mid-crossfade (`overlappingLabelCrossfade`, e.g. "Mightium" in t785-r10-4.8s)
    var reportedLabelOverlaps: Set<String> = []
    for f in frames {
      for l in f.layers where !l.isGlass && l.effectiveOpacity >= 0.12 {
        if l.layerClass.contains("Replicant") || l.swiftUIName?.contains("CrossDissolve") == true {
          guard !reportedLabelOverlaps.contains(l.id) else { continue }
          reportedLabelOverlaps.insert(l.id)
          findings.append(FindingRecord(
            id: "finding-replicant-crossfade-\(l.id)-\(f.index)",
            kind: "overlappingLabelCrossfade",
            severity: "error",
            frameIndex: f.index,
            wallMs: f.wallMs,
            virtualMs: f.virtualMs,
            layerIDs: [l.id],
            layerLabels: [l.label],
            title: "Snapshot Cross-Dissolve Over Label: \(l.label)",
            detail: "Frame \(f.index): \(l.id) (\(l.layerClass)) cross-dissolves a snapshot over live text at opacity \(String(format: "%.2f", l.effectiveOpacity)).",
            codeLocation: l.sourceLocation ?? "OpenCode/Composer/ModelPicker/OnePickerListView.swift:720",
            magnitude: round2(l.effectiveOpacity)
          ))
        }
      }
      let candidates = f.layers.filter { !$0.isGlass && $0.effectiveOpacity >= 0.18 && $0.frame.count == 4 }
      let glassLayers = f.layers.filter { $0.isGlass && $0.effectiveOpacity >= 0.5 && $0.frame.count == 4 }
      for i in 0..<candidates.count {
        for j in (i + 1)..<candidates.count {
          let a = candidates[i]
          let b = candidates[j]
          guard a.id != b.id,
                a.isSyntheticSurface == b.isSyntheticSurface,
                (a.textSnippet ?? a.label) != (b.textSnippet ?? b.label) else { continue }
          let sameParent = a.parentID != nil && a.parentID == b.parentID
          let crossSurfaceInPicker = (a.group == "Model Picker" || b.group == "Model Picker")
            && (a.textSnippet != nil || a.isSyntheticSurface)
            && (b.textSnippet != nil || b.isSyntheticSurface)
          guard sameParent || crossSurfaceInPicker else { continue }
          guard let visA = Self.visibleRect(of: a), let visB = Self.visibleRect(of: b) else { continue }
          // Skip when an elevated glass platter (e.g. a presented UIMenu) sits strictly between `a` and `b` in z-order.
          let zLow = min(a.zOrder, b.zOrder)
          let zHigh = max(a.zOrder, b.zOrder)
          let separatedByMenuPlatter = glassLayers.contains { g in
            g.zOrder > zLow && g.zOrder < zHigh && Self.rectOverlapRatio(g.frame, zLow == a.zOrder ? visB : visA) >= 0.5
          }
          guard !separatedByMenuPlatter else { continue }
          let pairKey = [a.id, b.id].sorted().joined(separator: "|")
          guard !reportedLabelOverlaps.contains(pairKey) else { continue }
          let overlap = Self.rectOverlapRatio(visA, visB)
          let interArea = Self.rectIntersectionArea(visA, visB)
          let threshold = sameParent ? 0.35 : 0.20
          guard overlap >= threshold || (!sameParent && interArea >= 240) else { continue }
          reportedLabelOverlaps.insert(pairKey)
          findings.append(FindingRecord(
            id: "finding-label-overlap-\(a.id)-\(b.id)-\(f.index)",
            kind: "overlappingLabelCrossfade",
            severity: "error",
            frameIndex: f.index,
            wallMs: f.wallMs,
            virtualMs: f.virtualMs,
            layerIDs: [a.id, b.id],
            layerLabels: [a.label, b.label],
            title: "Overlapping Labels Mid-Crossfade: \(a.label) + \(b.label)",
            detail: String(
              format: "Frame %d: %@ (opacity %.2f) and %@ (opacity %.2f) overlap by %.0f%% inside One Picker glass.",
              f.index, a.id, a.effectiveOpacity, b.id, b.effectiveOpacity, overlap * 100
            ),
            codeLocation: a.sourceLocation ?? b.sourceLocation ?? "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:172",
            magnitude: round2(overlap)
          ))
        }
      }
    }

    return findings
  }

  private static func uniqueLayerIDs(
    in frames: [FrameLine],
    where predicate: (LayerRecord) -> Bool = { _ in true }
  ) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for frame in frames {
      for layer in frame.layers where predicate(layer) && seen.insert(layer.id).inserted {
        result.append(layer.id)
      }
    }
    return result
  }

  private static func normalizeSurfaceLabel(_ label: String) -> String {
    var out = label
    if let range = out.range(of: #"\s*\([0-9]+(\.[0-9]+)?pt\)"#, options: .regularExpression) {
      out.removeSubrange(range)
    }
    if out.contains("Glass Layer (") { return "Photo Sheet · Glass Layer" }
    if out.hasPrefix("Transcript · ") && (out.contains("SDF") || out.contains("GlassGroup") || out.contains("VisualEffect") || out.contains("Backdrop")) {
      return "Transcript · Backdrop Glass"
    }
    if out.hasPrefix("Header · ") && (out.contains("SDF") || out.contains("Backdrop") || out.contains("Inherited")) {
      return "Header · Backdrop Glass"
    }
    if out.hasPrefix("Backdrop Blur · ") { return "Backdrop Blur" }
    return out
  }

  private static func visibleRect(of layer: LayerRecord) -> [Double]? {
    guard layer.frame.count == 4, layer.frame[2] > 1, layer.frame[3] > 1 else { return nil }
    guard let mask = layer.maskFrame, mask.count == 4 else { return layer.frame }
    let x0 = max(layer.frame[0], mask[0])
    let y0 = max(layer.frame[1], mask[1])
    let x1 = min(layer.frame[0] + layer.frame[2], mask[0] + mask[2])
    let y1 = min(layer.frame[1] + layer.frame[3], mask[1] + mask[3])
    guard x1 - x0 > 1, y1 - y0 > 1 else { return nil }
    return [x0, y0, x1 - x0, y1 - y0]
  }

  private static func rectIntersectionArea(_ a: [Double], _ b: [Double]) -> Double {
    guard a.count == 4, b.count == 4 else { return 0 }
    let x0 = max(a[0], b[0])
    let y0 = max(a[1], b[1])
    let x1 = min(a[0] + a[2], b[0] + b[2])
    let y1 = min(a[1] + a[3], b[1] + b[3])
    guard x1 > x0, y1 > y0 else { return 0 }
    return (x1 - x0) * (y1 - y0)
  }

  private static func rectOverlapRatio(_ a: [Double], _ b: [Double]) -> Double {
    let inter = rectIntersectionArea(a, b)
    guard inter > 0 else { return 0 }
    let minArea = min(max(1, a[2] * a[3]), max(1, b[2] * b[3]))
    return inter / minArea
  }
}
#endif
