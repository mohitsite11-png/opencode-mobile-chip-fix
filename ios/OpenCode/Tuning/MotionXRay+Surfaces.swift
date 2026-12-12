#if DEBUG
import Foundation
import QuartzCore
import UIKit

extension MotionXRay {
  // MARK: - Synthetic SwiftUI Animatable Surface Overlay

  func appendSyntheticMorphSurfaces(into emitted: inout [LayerRecord], zCounter: inout Int) {
    // 1. Bottom Composer logical surface
    let comp = composerHandoffTelemetry
    if comp.composerRect.count == 4 && comp.composerRect[2] > 0 {
      zCounter += 1
      let compOpacity = comp.handsGlassOverOpen ? 0.0 : 1.0
      emitted.append(LayerRecord(
        id: "S:bottom-composer",
        label: comp.reservedAttachmentCount > 0
          ? "Bottom Composer (Real · +\(comp.reservedAttachmentCount) Attachment Slots)"
          : "Bottom Composer (Real · HandsGlassOver)",
        group: "Bottom Composer",
        viewClass: "SessionView.composerBar",
        layerClass: "HandsGlassOver",
        swiftUIName: "HandsGlassOver(SessionComposer)",
        accessibilityID: "session-composer",
        textSnippet: "Real Bottom Composer (\(Int(comp.composerRect[3]))pt tall)",
        lineage: ["UIWindow(0)", "SessionView", "HandsGlassOver", "session-composer"],
        depth: 3, zOrder: 30, frame: comp.composerRect,
        opacity: compOpacity, effectiveOpacity: compOpacity,
        cornerRadius: Double(ComposerTunables.cornerRadius.value),
        isGlass: true, glassMaterial: "Liquid Glass (.openCodeGlass)",
        tunableAttribution: ["composer.cornerRadius", "composer.morph.close.duration", "composer.flight.row.duration"],
        solverAttribution: "HandsGlassOver(open=\(comp.handsGlassOverOpen), delay=\(comp.closeDelay)s)",
        sourceLocation: "OpenCode/Session/SessionView+Composer.swift:412 · OpenCode/Composer/ComposerMorph.swift:517",
        isSyntheticSurface: true
      ))
    }

    appendAutocompleteSurfaces(into: &emitted, zCounter: &zCounter, composerRect: comp.composerRect)

    // 2. AttachmentMenuOverlay (+ Menu) logical surface
    if let menu = attachmentMenuTelemetry, menu.phase != "closed", menu.menuRect.count == 4, menu.menuRect[2] > 0 {
      let menuOpacity = menu.handedOff ? 0.0 : 1.0
      let menuBlur = menu.handedOff ? 10.0 : 0.0
      emitted.append(LayerRecord(
        id: "S:plus-menu-surface",
        label: menu.handedOff ? "Plus Menu Overlay (Handed Off · Faded at .menu)" : "Plus Menu Overlay (Glass + Rows)",
        group: "Plus Menu",
        viewClass: "AttachmentMenuOverlay",
        layerClass: "GlassEffectLayer",
        swiftUIName: "AttachmentMenuOverlay.glassPanel",
        accessibilityID: "attachment-menu",
        textSnippet: "Camera · Photos · Files · Paste",
        lineage: ["UIWindow(0)", "SessionView", "AttachmentMenuOverlay", "glassPanel"],
        depth: 4, zOrder: 60, frame: menu.menuRect,
        opacity: menuOpacity, effectiveOpacity: menuOpacity,
        cornerRadius: Double(AttachmentMenuMetrics.cornerRadius),
        blurRadius: menuBlur, isGlass: true, glassMaterial: "Liquid Glass (.regular)",
        filters: menuBlur > 0 ? ["gaussianBlur(\(Int(menuBlur)))"] : [],
        tunableAttribution: ["composer.plus.open.duration", "composer.plus.open.bounce", "composer.plus.menuBlur", "composer.plus.menuScale"],
        solverAttribution: "AttachmentMenuOverlay(phase=\(menu.phase), handedOff=\(menu.handedOff))",
        sourceLocation: "OpenCode/Composer/AttachmentMenu.swift:649 · OpenCode/Session/SessionView+Attachments.swift:12",
        isSyntheticSurface: true
      ))
    }

    // 3. ComposerMorphSurface (Photo Sheet) logical surfaces
    if let morph = morphTelemetry["photo-sheet"], morph.progress > 0.001 || morph.phase != "closed" {
      let glassRect = morph.stretchedRect
      let contentShowing = min(max(morph.reveal, 0), 1)
      let contentBlurVal = Self.activeMorphBlur(showing: contentShowing, maxBlur: morph.contentBlur)

      emitted.append(makeMorphGlassLayer(
        morph: morph, titlePrefix: "Photo Sheet", group: "Photo Sheet", zOrder: 90,
        tunables: [
          "composer.morph.photoOpen.duration", "composer.morph.photoOpen.bounce",
          "composer.morph.photoReturn.duration", "composer.morph.widthLead",
          "composer.morph.topRadius", "composer.morph.bottomRadius",
        ],
        sourceLocation: "OpenCode/Session/SessionView+PhotoSheet.swift:57 · OpenCode/Composer/ComposerMorph.swift:662"
      ))

      emitted.append(makeMorphContentLayer(
        morph: morph, label: "Photo Sheet · Grid Content (MorphReveal)", group: "Photo Sheet",
        viewClass: "PlusPhotoSheetContent", accessibilityID: "plus-photo-grid", zOrder: 95,
        tunables: [
          "composer.morph.contentIn.duration", "composer.morph.contentOut.duration",
          "composer.morph.photoContentDelay", "composer.morph.contentBlur", "composer.morph.exitBlur",
        ],
        sourceLocation: "OpenCode/Composer/PlusMenu/PlusPhotoSheet.swift:285 · OpenCode/Composer/ComposerMorph.swift:808"
      ))

      // 3c. Morph Outgoing Stand-In (Duplicate Menu Rows on open/back, OR Fake Stand-In Composer on close to composer!)
      if morph.outgoingShown {
        let showing = 1.0 - contentShowing
        let effectiveOutOpacity = showing * morph.outgoingFade
        let outBlur = Self.activeMorphBlur(showing: showing, maxBlur: morph.outgoingBlur)
        let outScale = morph.outgoingAlignedToBottom ? (0.96 + 0.04 * showing) : morph.outgoingGrowth
        let outRect: [Double] = morph.outgoingAlignedToBottom
          ? [glassRect[0], glassRect[1] + max(0, glassRect[3] - 56), glassRect[2], min(glassRect[3], 56)]
          : [glassRect[0], glassRect[1], morph.sourceRect[2] * morph.outgoingGrowth, morph.sourceRect[3] * morph.outgoingGrowth]
        let standInLabel = morph.outgoingAlignedToBottom
          ? "Photo Sheet · Outgoing Stand-In (Fake 1-Line Composer!)"
          : "Photo Sheet · Outgoing Stand-In (Duplicate Menu Rows)"
        let standInSnippet = morph.outgoingAlignedToBottom
          ? "photoSheetComposerControls (no attachment row!)"
          : "Duplicate AttachmentMenuRows (scale \(String(format: "%.2f×", outScale)))"

        emitted.append(LayerRecord(
          id: "S:photo-sheet-outgoing",
          label: standInLabel,
          group: "Photo Sheet Stand-In",
          viewClass: morph.outgoingAlignedToBottom ? "SessionView.photoSheetComposerControls" : "AttachmentMenuRows (Stand-In)",
          layerClass: "MorphDissolve",
          swiftUIName: "MorphDissolve(\(morph.outgoingAlignedToBottom ? "photoSheetComposerControls" : "AttachmentMenuRows"))",
          accessibilityID: "photo-sheet-outgoing",
          textSnippet: standInSnippet,
          parentID: "S:photo-sheet-glass",
          lineage: ["UIWindow(0)", "SessionView", "ComposerMorphSurface(photo-sheet)", "MorphDissolve", standInLabel],
          depth: 5, zOrder: 100, frame: outRect.map(round2),
          opacity: round3(showing), effectiveOpacity: round3(effectiveOutOpacity),
          scaleX: round3(outScale), scaleY: round3(outScale), ty: morph.drag,
          cornerRadius: morph.bottomRadius, maskFrame: glassRect, maskCornerRadius: morph.bottomRadius,
          blurRadius: round2(outBlur), filters: Self.gaussianBlurFilters(outBlur),
          tunableAttribution: [
            "composer.morph.outgoingBlur", "composer.morph.outgoingGrowth",
            "composer.morph.contentIn.duration", "composer.morph.contentOut.duration",
          ],
          solverAttribution: "MorphDissolve(showing=\(String(format: "%.2f", showing)), fade=\(String(format: "%.2f", morph.outgoingFade)), scale=\(String(format: "%.2f", outScale)))",
          sourceLocation: morph.outgoingAlignedToBottom
            ? "OpenCode/Session/SessionView+PhotoSheet.swift:59, 120 · OpenCode/Composer/ComposerMorph.swift:790"
            : "OpenCode/Session/SessionView+PhotoSheet.swift:61 · OpenCode/Composer/ComposerMorph.swift:697",
          isSyntheticSurface: true
        ))
      }

      // 3d. Photo Sheet Foot (Back + All Photos / Add N)
      let footHeight = 56.0
      let footRect = [glassRect[0], glassRect[1] + max(0, glassRect[3] - footHeight), glassRect[2], min(glassRect[3], footHeight)].map(round2)
      emitted.append(LayerRecord(
        id: "S:photo-sheet-foot",
        label: "Photo Sheet · Foot Controls (Back / Add)",
        group: "Photo Sheet",
        viewClass: "PlusPhotoSheetFoot",
        layerClass: "MorphFootPlacement",
        swiftUIName: "PlusPhotoSheetFoot",
        accessibilityID: "plus-photo-foot",
        textSnippet: "Back · All Photos / Add 2",
        parentID: "S:photo-sheet-glass",
        lineage: ["UIWindow(0)", "SessionView", "ComposerMorphSurface(photo-sheet)", "MorphFootPlacement", "PlusPhotoSheetFoot"],
        depth: 5, zOrder: 105, frame: footRect,
        opacity: round3(contentShowing), effectiveOpacity: round3(contentShowing),
        ty: morph.drag, cornerRadius: morph.bottomRadius, clipsToBounds: false,
        blurRadius: round2(contentBlurVal), isGlass: true, glassMaterial: "Liquid Glass Interactive Circles",
        filters: Self.gaussianBlurFilters(contentBlurVal),
        tunableAttribution: ["composer.morph.contentIn.duration", "composer.morph.contentOut.duration"],
        solverAttribution: "MorphFootPlacement(progress=\(String(format: "%.2f", morph.progress)))",
        sourceLocation: "OpenCode/Composer/PlusMenu/PlusPhotoSheet.swift:463",
        isSyntheticSurface: true
      ))
    }

    // 3B. ComposerMorphSurface / OnePickerSurface (Model Picker Sheet) logical surfaces
    if let morph = morphTelemetry["model-sheet"], morph.progress > 0.001 || morph.phase != "closed" {
      emitted.append(makeMorphGlassLayer(
        morph: morph, titlePrefix: "Model Picker Sheet", group: "Model Picker", zOrder: 92,
        tunables: [
          "modelPicker.one.open.duration", "modelPicker.one.open.bounce",
          "modelPicker.one.close.duration", "modelPicker.one.keyboardRide.duration",
          "composer.morph.open.duration", "composer.morph.open.bounce",
          "composer.morph.close.duration", "composer.morph.close.bounce", "composer.morph.widthLead",
        ],
        sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:91 · OpenCode/Composer/ComposerMorph.swift:662"
      ))

      var contentLayer = makeMorphContentLayer(
        morph: morph, label: "Model Picker Sheet · ModelListPanel (MorphReveal)", group: "Model Picker",
        viewClass: "OnePickerPanelContent", accessibilityID: "model-list", zOrder: 96,
        tunables: [
          "modelPicker.one.contentIn.duration", "modelPicker.one.contentOut.duration",
          "composer.morph.contentIn.duration", "composer.morph.contentOut.duration", "composer.morph.contentBlur",
        ],
        sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSurface.swift:115 · OpenCode/Composer/ModelPicker/ModelPickerOverlays.swift:1"
      )
      if morph.continuousGlass, morph.stretchedRect.count == 4 {
        let gRect = morph.stretchedRect
        let layoutH = max(1.0, gRect[3] - 60.0)
        let topBandH = min(gRect[3], max(0.0, morph.contentClipHeight ?? layoutH))
        contentLayer.frame = [gRect[0], gRect[1], gRect[2], layoutH].map(round2)
        contentLayer.maskFrame = [gRect[0], gRect[1], gRect[2], topBandH].map(round2)
      }
      emitted.append(contentLayer)

      if morph.continuousGlass, morph.stretchedRect.count == 4 {
        let gRect = morph.stretchedRect
        let srcH = morph.sourceRect.count == 4 ? max(50.0, morph.sourceRect[3]) : 56.0
        let barH = min(gRect[3], srcH)
        let barRect = [gRect[0], gRect[1] + max(0, gRect[3] - barH), gRect[2], barH].map(round2)
        let ctrlAlpha = morph.outgoingShown ? morph.outgoingFade : 0
        emitted.append(LayerRecord(
          id: "S:model-sheet-composer-controls",
          label: "Model Picker Sheet · Composer Controls",
          group: "Model Picker",
          viewClass: "SessionView.composerCapsule",
          layerClass: "ComposerControls",
          swiftUIName: "SessionView.composerCapsule.controls",
          accessibilityID: "composer-controls",
          textSnippet: "Message · Model Chip · Mic",
          parentID: "S:model-sheet-glass",
          lineage: ["UIWindow(0)", "SessionView", "OnePickerSurface", "ComposerControls"],
          depth: 5, zOrder: 94, frame: barRect,
          opacity: round3(ctrlAlpha), effectiveOpacity: round3(ctrlAlpha),
          cornerRadius: morph.bottomRadius, maskFrame: gRect, maskCornerRadius: morph.bottomRadius,
          tunableAttribution: ["modelPicker.one.open.duration", "modelPicker.one.close.duration"],
          solverAttribution: "OnePickerSimulation.composerOpacity(\(String(format: "%.2f", ctrlAlpha)))",
          sourceLocation: "OpenCode/Composer/ModelPicker/OnePickerSimulation.swift:560",
          isSyntheticSurface: true
        ))
      }
    }

    // 4. PhotoFlights in overlay window (windowLevel = 10_000_001)
    for (idx, flight) in flightTelemetry.enumerated() {
      emitted.append(LayerRecord(
        id: "S:photo-flight-\(idx)",
        label: "Photo Flight #\(idx + 1) (\(flight.photoID))",
        group: "Photo Flights",
        viewClass: "PhotoFlightCanvas.UIImageView",
        layerClass: "CALayer",
        swiftUIName: "PhotoFlights.Flight(\(flight.photoID))",
        accessibilityID: "photo-flight-\(flight.photoID)",
        textSnippet: "\(flight.photoID) (\(flight.state))",
        lineage: ["UIWindow(10000001)", "PhotoFlightCanvas", "Flight(\(flight.photoID))"],
        depth: 2, zOrder: 200 + idx, windowLevel: 10_000_001,
        frame: flight.rect, opacity: flight.opacity, effectiveOpacity: flight.opacity,
        cornerRadius: flight.radius,
        tunableAttribution: [
          "composer.flight.duration", "composer.flight.bounce",
          "composer.flight.stagger", "composer.flight.arc", "composer.flight.rowSettle",
        ],
        solverAttribution: "SpringSolver(\(flight.photoID), state=\(flight.state), retargets=\(flight.retargets))",
        sourceLocation: "OpenCode/Composer/PlusMenu/PhotoFlight.swift:243, 696",
        isSyntheticSurface: true
      ))
    }
  }

  private func makeMorphGlassLayer(
    morph: MorphSurfaceTelemetry, titlePrefix: String, group: String,
    zOrder: Int, tunables: [String], sourceLocation: String
  ) -> LayerRecord {
    let glassRect = morph.stretchedRect
    return LayerRecord(
      id: "S:\(morph.name)-glass",
      label: "\(titlePrefix) · Morph Glass (\(morph.continuousGlass ? "Continuous Opaque" : "Cross-Fade 0..10%"))",
      group: group,
      viewClass: "ComposerMorphSurface",
      layerClass: "MorphBody.Glass",
      swiftUIName: morph.name == "photo-sheet" ? "MorphBody.openCodeGlass" : "MorphBody.openCodeGlass(\(morph.name))",
      accessibilityID: "\(morph.name)-glass",
      textSnippet: String(format: "progress=%.2f fade=%.2f", morph.progress, morph.fade),
      lineage: ["UIWindow(0)", "SessionView", "ComposerMorphSurface(\(morph.name))", "MorphBody.Glass"],
      depth: 4, zOrder: zOrder, frame: glassRect,
      opacity: morph.fade, effectiveOpacity: morph.fade, ty: morph.drag,
      cornerRadius: morph.topRadius, maskFrame: glassRect, maskCornerRadius: morph.topRadius,
      isGlass: true,
      glassMaterial: "Liquid Glass (UnevenRoundedRectangle \(Int(morph.topRadius))/\(Int(morph.bottomRadius)))",
      tunableAttribution: tunables,
      solverAttribution: "ComposerMorph(\(morph.name), progress=\(String(format: "%.2f", morph.progress)))",
      sourceLocation: sourceLocation,
      isSyntheticSurface: true
    )
  }

  private func makeMorphContentLayer(
    morph: MorphSurfaceTelemetry, label: String, group: String,
    viewClass: String, accessibilityID: String, zOrder: Int,
    tunables: [String], sourceLocation: String
  ) -> LayerRecord {
    let contentShowing = min(max(morph.reveal, 0), 1)
    let contentBlurVal = Self.activeMorphBlur(showing: contentShowing, maxBlur: morph.contentBlur)
    return LayerRecord(
      id: "S:\(morph.name)-content",
      label: label,
      group: group,
      viewClass: viewClass,
      layerClass: "MorphReveal",
      swiftUIName: "MorphReveal(\(viewClass))",
      accessibilityID: accessibilityID,
      textSnippet: String(format: "reveal=%.2f blur=%.1fpt", contentShowing, contentBlurVal),
      parentID: "S:\(morph.name)-glass",
      lineage: ["UIWindow(0)", "SessionView", "ComposerMorphSurface(\(morph.name))", "MorphReveal", viewClass],
      depth: 5, zOrder: zOrder, frame: morph.stretchedTarget,
      opacity: round3(contentShowing), effectiveOpacity: round3(contentShowing), ty: morph.drag,
      cornerRadius: morph.topRadius, maskFrame: morph.stretchedRect, maskCornerRadius: morph.topRadius,
      blurRadius: round2(contentBlurVal), filters: Self.gaussianBlurFilters(contentBlurVal),
      tunableAttribution: tunables,
      solverAttribution: "MorphReveal(reveal=\(String(format: "%.2f", contentShowing)), blur=\(String(format: "%.1f", contentBlurVal)))",
      sourceLocation: sourceLocation,
      isSyntheticSurface: true
    )
  }

  private static func activeMorphBlur(showing: Double, maxBlur: Double) -> Double {
    (showing < 0.02 || showing > 0.98) ? 0.0 : (1.0 - showing) * maxBlur
  }

  private static func gaussianBlurFilters(_ radius: Double) -> [String] {
    radius > 0 ? [String(format: "gaussianBlur(%.1f)", radius)] : []
  }

  // MARK: - Layer Classification & Inspection Helpers

  func classifyLayer(
    id: String, viewClass: String, layerClass: String, swiftUIName: String?,
    axID: String?, textSnippet: String?, winRect: CGRect, windowLevel: Double,
    isGlass: Bool, blurRadius: Double, lineage: [String]
  ) -> (group: String, label: String, tunables: [String], solver: String?, sourceLocation: String?) {
    let lineageText = lineage.joined(separator: " ")
    let ax = axID ?? ""

    if windowLevel >= 10_000_000 || viewClass.contains("PhotoFlight") || ax.hasPrefix("photo-flight") {
      let name = ax.isEmpty ? (textSnippet ?? viewClass) : ax
      return ("Photo Flights", "Photo Flight · \(name)", ["composer.flight.duration", "composer.flight.bounce", "composer.flight.arc"], "PhotoFlights.Flight", "OpenCode/Composer/PlusMenu/PhotoFlight.swift:470")
    }
    if ax.hasPrefix("plus-photo") || lineageText.contains("plus-photo") {
      let itemLabel = ax.isEmpty ? (textSnippet ?? swiftUIName ?? viewClass) : ax
      return ("Photo Sheet", "Photo Sheet · \(itemLabel)", ["composer.morph.photoOpen.duration", "composer.morph.contentIn.duration"], "ComposerMorph(photo-sheet)", "OpenCode/Composer/PlusMenu/PlusPhotoSheet.swift:285")
    }
    if ax == "attachment-menu" || lineageText.contains("attachment-menu") {
      let itemLabel = textSnippet ?? (isGlass ? "Plus Menu Glass" : viewClass)
      return ("Plus Menu", "Plus Menu · \(itemLabel)", ["composer.plus.open.duration", "composer.plus.open.bounce", "composer.plus.menuBlur"], "AttachmentMenuOverlay", "OpenCode/Composer/AttachmentMenu.swift:649")
    }
    if ax.contains("model-list") || ax.contains("model-picker") || lineageText.contains("ModelListPanel") {
      let itemLabel = textSnippet ?? (ax.isEmpty ? (isGlass ? "Model Picker Glass" : viewClass) : ax)
      return ("Model Picker", "Model Picker · \(itemLabel)", ["composer.morph.open.duration", "composer.morph.close.duration"], "ComposerMorph(model-sheet)", "OpenCode/Session/SessionView+ModelPicker.swift:71 · OpenCode/Composer/ModelPicker/ModelPickerOverlays.swift:1")
    }
    if ax.contains("level") || lineageText.contains("ModelLevelOverlay") {
      let itemLabel = textSnippet ?? (ax.isEmpty ? (isGlass ? "Level Scrubber Glass" : viewClass) : ax)
      return ("Level Scrubber", "Level Scrubber · \(itemLabel)", ["composer.level.style", "composer.level.blurRadius"], "ModelLevelOverlay", "OpenCode/Composer/ModelPicker/ModelPickerOverlays.swift:1302")
    }
    if viewClass.contains("Drawer") || lineageText.contains("SessionDrawerContainer") || ax.contains("drawer") {
      let itemLabel = textSnippet ?? (ax.isEmpty ? viewClass : ax)
      return ("Drawer", "Drawer · \(itemLabel)", ["drawer.card.omega", "drawer.card.zeta", "drawer.edge.fade"], "SessionDrawerContainer.DrawerSpring", "OpenCode/Drawer/SessionDrawerContainer.swift:1")
    }
    if ax.contains("composer") || lineageText.contains("session-composer") || ax == "attachment-menu-button" {
      let sub = textSnippet ?? (ax.isEmpty ? (isGlass ? "Composer Glass" : viewClass) : ax)
      return ("Bottom Composer", "Composer · \(sub)", ["composer.cornerRadius", "composer.morph.close.duration", "composer.flight.row.duration"], "SessionView.composerBar", "OpenCode/Session/SessionView+Composer.swift:412")
    }

    // Spatial/state correlation with active Photo Sheet morph
    if let morph = morphTelemetry["photo-sheet"], morph.progress > 0.01 {
      let mRect = CGRect(x: morph.stretchedRect[0], y: morph.stretchedRect[1], width: morph.stretchedRect[2], height: morph.stretchedRect[3])
      if mRect.insetBy(dx: -12, dy: -12).intersects(winRect) && winRect.minY >= mRect.minY - 24 {
        if isGlass && abs(winRect.width - mRect.width) < 16 && abs(winRect.height - mRect.height) < 24 {
          return ("Photo Sheet", "Photo Sheet · Glass Layer (\(layerClass))", ["composer.morph.photoOpen.duration", "composer.morph.photoReturn.duration"], "ComposerMorph(photo-sheet).Glass", "OpenCode/Composer/ComposerMorph.swift:662")
        }
        if blurRadius > 0.1 {
          return ("Photo Sheet", "Photo Sheet · Blurred Layer (\(String(format: "%.1fpt", blurRadius)))", ["composer.morph.contentBlur", "composer.morph.outgoingBlur"], "MorphReveal / MorphDissolve", "OpenCode/Composer/ComposerMorph.swift:733")
        }
      }
    }

    if winRect.maxY <= 125 {
      return ("Header", "Header · \(textSnippet ?? axID ?? viewClass)", ["header.blur"], nil, "OpenCode/Session/SessionView+Header.swift:1")
    }
    if winRect.minY >= 740 {
      return ("Bottom Composer", "Bottom Bar · \(textSnippet ?? axID ?? (isGlass ? "Glass Surface" : viewClass))", ["composer.cornerRadius"], nil, "OpenCode/Session/SessionView+Composer.swift:412")
    }
    if isGlass && winRect.width >= 380 && winRect.height >= 400 {
      return ("Backdrop", "Backdrop Blur · \(layerClass)", ["composer.morph.photoBackdropBlur"], "ComposerMorphBackdrop", "OpenCode/Composer/ComposerMorph.swift:542")
    }
    return ("Transcript", "Transcript · \(textSnippet ?? axID ?? viewClass)", [], nil, "OpenCode/Transcript/TranscriptListViewController.swift:1")
  }

  static func windowFrame(of presentation: CALayer, modelLayer: CALayer, in rootLayer: CALayer) -> CGRect {
    if let superlayer = modelLayer.superlayer {
      let superPres = superlayer.presentation() ?? superlayer
      return superPres.convert(presentation.frame, to: rootLayer.presentation() ?? rootLayer)
    }
    return presentation.frame
  }

  static func decomposeTransform(_ t: CATransform3D) -> (scaleX: Double, scaleY: Double, tx: Double, ty: Double, rotationZ: Double, isIdentity: Bool) {
    if CATransform3DIsIdentity(t) { return (1, 1, 0, 0, 0, true) }
    let sx = sqrt(Double(t.m11 * t.m11 + t.m12 * t.m12 + t.m13 * t.m13))
    let sy = sqrt(Double(t.m21 * t.m21 + t.m22 * t.m22 + t.m23 * t.m23))
    let rz = atan2(Double(t.m12), Double(t.m11)) * 180.0 / .pi
    let tx = Double(t.m41)
    let ty = Double(t.m42)
    let isId = abs(sx - 1) < 0.001 && abs(sy - 1) < 0.001 && abs(tx) < 0.05 && abs(ty) < 0.05 && abs(rz) < 0.05
    return (sx, sy, tx, ty, rz, isId)
  }

  static func extractGaussianBlur(from pres: CALayer, fallback: CALayer) -> Double {
    ((pres.value(forKeyPath: "filters.gaussianBlur.inputRadius")
      ?? fallback.value(forKeyPath: "filters.gaussianBlur.inputRadius")) as? NSNumber)?.doubleValue ?? 0
  }

  static func extractFilterNames(from pres: CALayer, fallback: CALayer) -> [String] {
    let rawFilters = (pres.filters ?? fallback.filters) ?? []
    guard !rawFilters.isEmpty else { return [] }
    let nameSel = NSSelectorFromString("name")
    return rawFilters.map { item in
      let obj = item as AnyObject
      let name = (obj.responds(to: nameSel) ? obj.value(forKey: "name") as? String : nil) ?? shortTypeName(of: obj)
      if name == "gaussianBlur",
         let r = (pres.value(forKeyPath: "filters.gaussianBlur.inputRadius") as? NSNumber)?.doubleValue {
        return String(format: "gaussianBlur(%.1f)", r)
      }
      return name
    }
  }

  static func detectGlass(
    layer: CALayer, pres: CALayer, viewClass: String, layerClass: String, filters: [String]
  ) -> (Bool, String?) {
    if layerClass.contains("Backdrop") || viewClass.contains("Backdrop") || layerClass.contains("SDF") || viewClass.contains("Glass") {
      return (true, "\(layerClass) (\(viewClass))")
    }
    if viewClass.contains("VisualEffect") {
      return (true, viewClass)
    }
    if filters.contains(where: { $0.contains("luminance") || $0.contains("colorSaturate") || $0.contains(" vibrant") }) {
      return (true, "Filter Glass (\(filters.joined(separator: "+")))")
    }
    return (false, nil)
  }

  static func extractAnimations(from layer: CALayer) -> [CAAnimationRecord] {
    guard let keys = layer.animationKeys(), !keys.isEmpty else { return [] }
    return keys.prefix(6).compactMap { key in
      guard let anim = layer.animation(forKey: key) else { return nil }
      if let spring = anim as? CASpringAnimation {
        return CAAnimationRecord(
          key: key, keyPath: spring.keyPath, kind: "CASpringAnimation",
          duration: round3(spring.settlingDuration),
          mass: round2(Double(spring.mass)), stiffness: round2(Double(spring.stiffness)),
          damping: round2(Double(spring.damping)), initialVelocity: round2(Double(spring.initialVelocity))
        )
      }
      if let basic = anim as? CABasicAnimation {
        return CAAnimationRecord(key: key, keyPath: basic.keyPath, kind: "CABasicAnimation", duration: round3(basic.duration))
      }
      return CAAnimationRecord(key: key, keyPath: nil, kind: shortTypeName(of: anim), duration: round3(anim.duration))
    }
  }

  static func resolveAccessibilityID(for view: UIView?) -> String? {
    var cursor = view
    for _ in 0..<3 {
      guard let current = cursor else { break }
      if let id = current.accessibilityIdentifier, !id.isEmpty { return id }
      cursor = current.superview
    }
    return nil
  }

  static func extractSwiftUIName(view: UIView?, layer: CALayer) -> String? {
    guard let view else { return nil }
    let clsName = NSStringFromClass(type(of: view))
    guard clsName.contains("SwiftUI") || clsName.contains("Hosting") else { return nil }
    let raw = String(reflecting: type(of: view))
    guard let range = raw.range(of: "<") else { return nil }
    let inner = String(raw[range.upperBound...]).replacingOccurrences(of: ">", with: "")
    guard let last = inner.split(separator: ".").last, !last.isEmpty else { return nil }
    return String(last.prefix(48))
  }

  static func extractTextSnippet(view: UIView?) -> String? {
    let raw = (view as? UILabel)?.text ?? (view as? UITextView)?.text
    guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    return String(text.prefix(36))
  }

  static func shortTypeName(of object: AnyObject) -> String {
    let full = NSStringFromClass(type(of: object))
    return full.split(separator: ".").last.map(String.init) ?? full
  }

  static func hexColor(_ cgColor: CGColor?) -> String? {
    guard let cgColor, cgColor.alpha > 0.01, let comps = cgColor.components, !comps.isEmpty else { return nil }
    let r = Int((comps[0] * 255).rounded())
    let g = Int(((comps.count > 2 ? comps[1] : comps[0]) * 255).rounded())
    let b = Int(((comps.count > 2 ? comps[2] : comps[0]) * 255).rounded())
    let a = cgColor.alpha
    return a < 0.99
      ? String(format: "rgba(%d,%d,%d,%.2f)", r, g, b, a)
      : String(format: "#%02X%02X%02X", r, g, b)
  }
}
#endif
