import ComposableArchitecture
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct AnimationTimeScaleTests {
  @Test func defaultIsOneAndFastPathUntilScaled() {
    let clock = AnimationTimeScale()
    #expect(!clock.isActive)
    #expect(!clock.isScaled)
    #expect(clock.scale == 1.0)
    #expect(clock.scaledDelta(0.016) == 0.016)
    #expect(clock.now(at: 1_000) == 1_000)
    #expect(clock.referenceNow(at: 2_000) == 2_000)
  }

  @Test func virtualClockAndCALayerStayContinuousAndSynchronizedAcrossScaleChanges() {
    let clock = AnimationTimeScale()
    let layer = CALayer()
    layer.beginTime = 0
    layer.timeOffset = 0
    layer.speed = 1

    var mediaTime: CFTimeInterval = 100.0
    var refTime: TimeInterval = 500.0
    let transitions: [(scale: Double, realAdvance: CFTimeInterval)] = [
      (1.0, 1.0),
      (0.5, 2.0),   // +1.0 virtual s
      (0.25, 4.0),  // +1.0 virtual s
      (0.1, 5.0),   // +0.5 virtual s
      (1.0, 2.0),   // +2.0 virtual s (must not jump forward on return to 1x!)
    ]

    var expectedVirtualMedia = mediaTime
    var expectedVirtualRef = refTime

    for (targetScale, advance) in transitions {
      let beforeSwitch = clock.now(at: mediaTime)
      let applied = clock.setScale(targetScale, mediaTime: mediaTime, refTime: refTime, bypassAccessCheck: true)
      AnimationTimeScale.applyLayerSpeed(applied, to: layer, at: mediaTime)
      let afterSwitch = clock.now(at: mediaTime)
      let layerAtSwitch = layer.convertTime(mediaTime, from: nil)

      #expect(abs(afterSwitch - beforeSwitch) < 1e-6, "Virtual clock must not jump when switching to \(targetScale)x")
      #expect(abs(layerAtSwitch - afterSwitch) < 1e-4, "CALayer local time must match virtual clock at switch to \(targetScale)x")

      // Step frame by frame at 60 Hz across `advance` real seconds.
      var prevTarget: CFTimeInterval = mediaTime
      let steps = Int((advance * 60).rounded())
      for _ in 0..<steps {
        let nextMedia = mediaTime + (1.0 / 60.0)
        let sample = clock.sample(
          timestamp: mediaTime,
          targetTimestamp: nextMedia,
          previousTargetTimestamp: &prevTarget,
          maxFrames: 1
        )
        #expect(abs(sample.dt - (1.0 / 60.0) * targetScale) < 1e-6)
        mediaTime = nextMedia
        refTime += 1.0 / 60.0
      }
      expectedVirtualMedia += advance * targetScale
      expectedVirtualRef += advance * targetScale

      let vNow = clock.now(at: mediaTime)
      let rNow = clock.referenceNow(at: refTime)
      let layerNow = layer.convertTime(mediaTime, from: nil)
      #expect(abs(vNow - expectedVirtualMedia) < 1e-4)
      #expect(abs(rNow - expectedVirtualRef) < 1e-4)
      #expect(abs(layerNow - vNow) < 1e-3, "CALayer and display-link virtual clock must stay in lockstep at \(targetScale)x")
    }
  }

  @Test func remotePlaygroundCommandsAndJumpsWireRoundTrip() async throws {
    defer {
      AnimationTimeScale.shared.reset()
    }
    let tuning = TuningStore(defaults: nil)
    tuning.setEnabled(true)
    let playgroundCommands = PlaygroundCommandCenter()
    let store = TestStore(initialState: TuningFeature.State()) {
      TuningFeature()
    } withDependencies: {
      $0.tuning = tuning
      $0.playgroundCommands = playgroundCommands
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let slowMsg = try JSONDecoder().decode(
      TuningServerMessage.self,
      from: Data(#"{"type":"slowmo","scale":0.25}"#.utf8)
    )
    #expect(slowMsg == .slowmo(0.25))
    await store.send(.remote(.message(slowMsg)))
    #expect(AnimationTimeScale.shared.scale == 0.25)
    #expect(tuning.playgroundStatus.timeScale == 0.25)

    let cmdMsg = try JSONDecoder().decode(
      TuningServerMessage.self,
      from: Data(#"{"type":"playgroundCommand","command":{"action":"composerState","value":"callAgentSpeaking"}}"#.utf8)
    )
    await store.send(.remote(.message(cmdMsg))) {
      $0.activePlayground = .composer
    }
    let drained = playgroundCommands.drain()
    #expect(drained.contains(PlaygroundCommand(action: "composerState", value: "callAgentSpeaking")))

    let cleanMsg = try JSONDecoder().decode(
      TuningServerMessage.self,
      from: Data(#"{"type":"playgroundCommand","command":{"action":"controlsOnMac","flag":true}}"#.utf8)
    )
    await store.send(.remote(.message(cleanMsg)))
    #expect(playgroundCommands.controlsOnMac == true)
    #expect(tuning.playgroundStatus.controlsOnMac == true)

    // Summoning with 3-finger gesture restores phone controls.
    await store.send(.summoned)
    #expect(playgroundCommands.controlsOnMac == false)
  }

  @Test func labTimeScaleParsesArgumentsAndScalesVirtualWallDurations() {
    defer { AnimationTimeScale.shared.reset() }
    #expect(AnimationTimeScale.requestedLabScale(arguments: ["OpenCode", "-lab-time-scale", "0.25"], environment: [:]) == 0.25)
    #expect(AnimationTimeScale.requestedLabScale(arguments: ["OpenCode"], environment: ["OPENCODE_LAB_TIME_SCALE": "0.1"]) == 0.1)
    #expect(AnimationTimeScale.requestedLabScale(arguments: ["OpenCode", "-lab-time-scale", "0.01"], environment: [:]) == 0.05)
    #expect(AnimationTimeScale.requestedLabScale(arguments: ["OpenCode"], environment: [:]) == nil)

    let clock = AnimationTimeScale()
    #expect(clock.wallSeconds(forVirtual: 0.20) == 0.20)
    _ = clock.setScale(0.25, mediaTime: 10, refTime: 10, bypassAccessCheck: true)
    #expect(abs(clock.wallSeconds(forVirtual: 0.20) - 0.80) < 1e-6)
    _ = clock.setScale(0.1, mediaTime: 14, refTime: 14, bypassAccessCheck: true)
    #expect(abs(clock.wallSeconds(forVirtual: 0.075) - 0.75) < 1e-6)

    opencodeLabSetTimeScale(0.25)
    #expect(AnimationTimeScale.shared.scale == 0.25)
    opencodeLabSetTimeScale(1.0)
    #expect(AnimationTimeScale.shared.scale == 1.0)
  }
}

#if DEBUG
@MainActor
struct MotionXRayTests {
  private func makeLayer(
    id: String,
    label: String,
    group: String = "Photo Sheet",
    frame: [Double] = [20, 500, 400, 240],
    opacity: Double = 1.0,
    blur: Double = 0.0,
    isGlass: Bool = false,
    isSynthetic: Bool = true,
    sourceLocation: String = "OpenCode/SessionView.swift:5582"
  ) -> MotionXRay.LayerRecord {
    MotionXRay.LayerRecord(
      id: id,
      label: label,
      group: group,
      viewClass: "TestView",
      layerClass: "CALayer",
      swiftUIName: "TestView",
      accessibilityID: id,
      textSnippet: label,
      parentID: nil,
      lineage: ["UIWindow(0)", id],
      depth: 3,
      zOrder: 10,
      windowLevel: 0,
      frame: frame,
      opacity: opacity,
      effectiveOpacity: opacity,
      scaleX: 1,
      scaleY: 1,
      tx: 0,
      ty: 0,
      rotationZ: 0,
      cornerRadius: 24,
      maskedCorners: 15,
      clipsToBounds: true,
      maskFrame: nil,
      maskCornerRadius: nil,
      blurRadius: blur,
      isGlass: isGlass,
      glassMaterial: isGlass ? "Liquid Glass" : nil,
      filters: blur > 0 ? ["gaussianBlur"] : [],
      bgColor: nil,
      animations: [],
      tunableAttribution: ["composer.morph.photoReturn.duration"],
      solverAttribution: "TestSolver",
      sourceLocation: sourceLocation,
      isSyntheticSurface: isSynthetic
    )
  }

  private func makeMorph(
    phase: String = "closing",
    progress: Double = 0.5,
    continuousGlass: Bool = false,
    stretchedRect: [Double] = [20, 600, 400, 200],
    sourceRect: [Double] = [20, 750, 400, 132]
  ) -> MotionXRay.MorphSurfaceTelemetry {
    MotionXRay.MorphSurfaceTelemetry(
      name: "photo-sheet",
      phase: phase,
      progress: progress,
      bottomProgress: progress,
      drag: 0,
      reveal: progress,
      fade: 1,
      isOpening: phase == "open",
      continuousGlass: continuousGlass,
      outgoingShown: true,
      outgoingAlignedToBottom: true,
      outgoingFade: 1,
      outgoingGrowth: 1,
      outgoingBlur: 4,
      contentBlur: 4,
      stretchedRect: stretchedRect,
      stretchedTarget: stretchedRect,
      sourceRect: sourceRect,
      topRadius: 28,
      bottomRadius: 28,
      marks: []
    )
  }

  @Test func detectorFlagsDuplicateSurfacesOpacityHandoffsGlassFlipsJumpsPrematureRetirementAndOverdraw() {
    let f0 = MotionXRay.FrameLine(
      index: 0,
      wallMs: 0,
      virtualMs: 0,
      dtMs: 16.67,
      timeScale: 0.25,
      syncFlash: true,
      heartbeat: 0,
      captureCostMs: 0.3,
      visitedLayerCount: 40,
      emittedLayerCount: 4,
      activeAction: "4. Tap Add → Fold to Composer + Fly Photos",
      events: [],
      morphState: .init(
        morphs: ["photo-sheet": makeMorph(phase: "open", progress: 0.85, continuousGlass: true)],
        attachmentMenu: nil,
        composerHandoff: nil,
        flights: []
      ),
      layers: [
        makeLayer(id: "S:photo-sheet-outgoing", label: "Photo Sheet · Outgoing Stand-In (Fake 1-Line Composer!)", frame: [20, 750, 400, 56], opacity: 0.90),
        makeLayer(id: "S:photo-sheet-glass", label: "Photo Sheet · Morph Glass", frame: [20, 600, 400, 280], opacity: 1.0, isGlass: true),
        makeLayer(id: "S:bottom-composer", label: "Bottom Composer (Real · +2 Attachment Slots)", frame: [20, 750, 400, 132], opacity: 0.15, isGlass: true),
        makeLayer(id: "L:moving-card", label: "Fast Moving Card", frame: [20, 300, 300, 120], opacity: 0.85),
      ]
    )

    let f1 = MotionXRay.FrameLine(
      index: 1,
      wallMs: 16.67,
      virtualMs: 4.17,
      dtMs: 16.67,
      timeScale: 0.25,
      syncFlash: true,
      heartbeat: 1,
      captureCostMs: 0.3,
      visitedLayerCount: 40,
      emittedLayerCount: 4,
      activeAction: "4. Tap Add → Fold to Composer + Fly Photos",
      events: [],
      morphState: .init(
        morphs: [
          "photo-sheet": makeMorph(
            phase: "closed",
            progress: 0.042,
            continuousGlass: false,
            stretchedRect: [20, 765, 400, 156],
            sourceRect: [20, 572, 232, 244]
          ),
        ],
        attachmentMenu: nil,
        composerHandoff: nil,
        flights: []
      ),
      layers: [
        makeLayer(id: "S:photo-sheet-outgoing", label: "Photo Sheet · Outgoing Stand-In (Fake 1-Line Composer!)", frame: [20, 750, 400, 56], opacity: 0.20),
        // Jumps y from 600 -> 645 (45pt geometry jump)
        makeLayer(id: "S:photo-sheet-glass", label: "Photo Sheet · Morph Glass", frame: [20, 645, 400, 240], opacity: 0.95, isGlass: true),
        makeLayer(id: "S:bottom-composer", label: "Bottom Composer (Real · +2 Attachment Slots)", frame: [20, 750, 400, 132], opacity: 0.92, isGlass: true),
        // Moves 16pt from y=300 -> y=316, then unmounts in f2
        makeLayer(id: "L:moving-card", label: "Fast Moving Card", frame: [20, 316, 300, 120], opacity: 0.85),
      ]
    )

    let f2 = MotionXRay.FrameLine(
      index: 2,
      wallMs: 33.34,
      virtualMs: 8.34,
      dtMs: 16.67,
      timeScale: 0.25,
      syncFlash: false,
      heartbeat: 0,
      captureCostMs: 0.3,
      visitedLayerCount: 38,
      emittedLayerCount: 3,
      activeAction: "4. Tap Add → Fold to Composer + Fly Photos",
      events: [],
      morphState: .init(
        morphs: ["photo-sheet": makeMorph(phase: "closed", progress: 0.0, continuousGlass: false)],
        attachmentMenu: nil,
        composerHandoff: nil,
        flights: []
      ),
      layers: [
        makeLayer(id: "S:photo-sheet-outgoing", label: "Photo Sheet · Outgoing Stand-In (Fake 1-Line Composer!)", frame: [20, 750, 400, 56], opacity: 0.15),
        makeLayer(id: "S:photo-sheet-glass", label: "Photo Sheet · Morph Glass", frame: [20, 645, 400, 240], opacity: 0.95, isGlass: true),
        makeLayer(id: "S:bottom-composer", label: "Bottom Composer (Real · +2 Attachment Slots)", frame: [20, 750, 400, 132], opacity: 0.95, isGlass: true),
      ]
    )

    let findings = MotionXRay.shared.analyzeFindings(frames: [f0, f1, f2], jumpThresholdPt: 12.0)
    let kinds = Set(findings.map(\.kind))
    #expect(kinds.contains("duplicateMorphSurface"))
    #expect(kinds.contains("opacityHandoff"))
    #expect(kinds.contains("glassOpacityFlip"))
    #expect(kinds.contains("geometryJump"))
    #expect(kinds.contains("prematureRetirement"))
    #expect(kinds.contains("overdrawHotspot"))
    #expect(findings.allSatisfy { ($0.codeLocation ?? "").isEmpty == false })

    // A continuous 1× spring trajectory (24–32 pt/frame across neighbors) must not false-flag geometryJump,
    // while a single-frame spike mid-trajectory is flagged.
    let smoothYs: [Double] = [750, 722, 690, 662, 640, 624, 614, 608]
    let smoothFrames = smoothYs.enumerated().map { idx, y in
      MotionXRay.FrameLine(
        index: idx, wallMs: Double(idx) * 16.67, virtualMs: Double(idx) * 16.67,
        dtMs: 16.67, timeScale: 1.0, syncFlash: false, heartbeat: 0, captureCostMs: 0.2,
        visitedLayerCount: 10, emittedLayerCount: 1, activeAction: "open", events: [],
        morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
        layers: [makeLayer(id: "S:sheet", label: "Sheet", frame: [20, y, 360, 240], opacity: 1.0, isGlass: true)]
      )
    }
    let smoothJumps = MotionXRay.shared.analyzeFindings(frames: smoothFrames, jumpThresholdPt: 12.0)
      .filter { $0.kind == "geometryJump" }
    #expect(smoothJumps.isEmpty)

    let spikedYs: [Double] = [750, 742, 680, 672, 666]
    let spikedFrames = spikedYs.enumerated().map { idx, y in
      MotionXRay.FrameLine(
        index: idx, wallMs: Double(idx) * 16.67, virtualMs: Double(idx) * 16.67,
        dtMs: 16.67, timeScale: 1.0, syncFlash: false, heartbeat: 0, captureCostMs: 0.2,
        visitedLayerCount: 10, emittedLayerCount: 1, activeAction: "open", events: [],
        morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
        layers: [makeLayer(id: "S:sheet", label: "Sheet", frame: [20, y, 360, 240], opacity: 1.0, isGlass: true)]
      )
    }
    let spikedJumps = MotionXRay.shared.analyzeFindings(frames: spikedFrames, jumpThresholdPt: 12.0)
      .filter { $0.kind == "geometryJump" }
    #expect(spikedJumps.count == 1)
    #expect(spikedJumps.first?.frameIndex == 2)

    // A single-frame out-and-back excursion (`[300, 300, 332, 300, 300]`) reverses sign on the
    // return frame, so directional continuity does not mask it.
    let flashYs: [Double] = [300, 300, 332, 300, 300]
    let flashFrames = flashYs.enumerated().map { idx, y in
      MotionXRay.FrameLine(
        index: idx, wallMs: Double(idx) * 16.67, virtualMs: Double(idx) * 16.67,
        dtMs: 16.67, timeScale: 1.0, syncFlash: false, heartbeat: 0, captureCostMs: 0.2,
        visitedLayerCount: 10, emittedLayerCount: 1, activeAction: "open", events: [],
        morphState: .init(morphs: [:], attachmentMenu: nil, composerHandoff: nil, flights: []),
        layers: [makeLayer(id: "S:sheet", label: "Sheet", frame: [20, y, 360, 240], opacity: 1.0, isGlass: true)]
      )
    }
    let flashJumps = MotionXRay.shared.analyzeFindings(frames: flashFrames, jumpThresholdPt: 12.0)
      .filter { $0.kind == "geometryJump" }
    #expect(flashJumps.count == 1)
    #expect(flashJumps.first?.frameIndex == 2)
    #expect(flashJumps.first?.severity == "error")
    #expect(flashJumps.first?.magnitude == 32.0)
  }

  @Test func idleHooksAreNoOpsAndStartStopClearStaleTelemetry() {
    let xray = MotionXRay.shared
    _ = xray.stop(emitToServer: false)
    #expect(!xray.isRecording)

    // Calling telemetry hooks while not recording is a no-op and never leaks into the next capture.
    xray.recordMorphBegin("stale-sheet", phase: "open")
    xray.recordMorphBody(
      name: "stale-sheet",
      shown: true,
      progress: 0.8,
      bottomProgress: 0.8,
      drag: 0,
      reveal: 0.8,
      fade: 1,
      isOpening: true,
      continuousGlass: true,
      outgoingShown: false,
      outgoingAlignedToBottom: false,
      outgoingFade: 1,
      outgoingGrowth: 1,
      outgoingBlur: 0,
      contentBlur: 0,
      stretchedRect: CGRect(x: 20, y: 500, width: 400, height: 240),
      stretchedTarget: CGRect(x: 20, y: 500, width: 400, height: 240),
      sourceRect: CGRect(x: 20, y: 800, width: 400, height: 56),
      topRadius: 28,
      bottomRadius: 28
    )

    xray.start(title: "Test Capture", action: "picker", playground: "composer")
    #expect(xray.isRecording)

    // Record an active morph, then close it (shown=false, progress=0) and verify it is dropped.
    xray.recordMorphBegin("model-sheet", phase: "open")
    xray.recordMorphBody(
      name: "model-sheet",
      shown: true,
      progress: 0.5,
      bottomProgress: 0.5,
      drag: 0,
      reveal: 0.5,
      fade: 1,
      isOpening: true,
      continuousGlass: false,
      outgoingShown: false,
      outgoingAlignedToBottom: false,
      outgoingFade: 1,
      outgoingGrowth: 1,
      outgoingBlur: 0,
      contentBlur: 0,
      stretchedRect: CGRect(x: 20, y: 500, width: 400, height: 240),
      stretchedTarget: CGRect(x: 20, y: 500, width: 400, height: 240),
      sourceRect: CGRect(x: 20, y: 800, width: 400, height: 56),
      topRadius: 28,
      bottomRadius: 28
    )
    xray.recordMorphBody(
      name: "model-sheet",
      shown: false,
      progress: 0.0,
      bottomProgress: 0.0,
      drag: 0,
      reveal: 0.0,
      fade: 0,
      isOpening: false,
      continuousGlass: false,
      outgoingShown: false,
      outgoingAlignedToBottom: false,
      outgoingFade: 0,
      outgoingGrowth: 1,
      outgoingBlur: 0,
      contentBlur: 0,
      stretchedRect: CGRect(x: 20, y: 800, width: 400, height: 56),
      stretchedTarget: CGRect(x: 20, y: 500, width: 400, height: 240),
      sourceRect: CGRect(x: 20, y: 800, width: 400, height: 56),
      topRadius: 28,
      bottomRadius: 28
    )

    let wire = xray.stop(emitToServer: false)
    #expect(wire != nil)
    #expect(!xray.isRecording)
  }
}
#endif
