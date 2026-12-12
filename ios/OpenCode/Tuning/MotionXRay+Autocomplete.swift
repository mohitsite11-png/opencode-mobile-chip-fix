#if DEBUG
import CoreGraphics
import Foundation

/// Composer Autocomplete as Motion X-ray surfaces (OC-474): the grown glass,
/// the list window, each row (alpha, blur, scale) and the highlight, placed
/// above the composer's window rect so a capture shows what each keystroke
/// animates. `AutocompleteMotionController` reports every frame it draws.
extension MotionXRay {
  func recordAutocomplete(_ frame: AutocompleteSimulation.Frame) {
    guard isRecording else { return }
    autocompleteFrame = frame.isShown ? frame : nil
  }

  func appendAutocompleteSurfaces(into emitted: inout [LayerRecord], zCounter: inout Int, composerRect: [Double]) {
    guard let frame = autocompleteFrame, composerRect.count == 4 else { return }
    let originX = composerRect[0]
    let composerTop = composerRect[1]
    let listOrigin = CGPoint(x: originX + Double(frame.padding), y: composerTop - Double(frame.listHeight))

    func record(
      id: String,
      label: String,
      rect: CGRect,
      opacity: Double = 1,
      blur: Double = 0,
      scale: Double = 1,
      cornerRadius: Double = 0,
      isGlass: Bool = false,
      tunables: [String],
      detail: String
    ) -> LayerRecord {
      zCounter += 1
      return LayerRecord(
        id: id,
        label: label,
        group: "Composer Autocomplete",
        viewClass: "ComposerAutocompletePanel",
        layerClass: "AutocompleteSimulation",
        swiftUIName: "ComposerAutocompletePanel",
        accessibilityID: "composer-autocomplete-list",
        textSnippet: detail,
        parentID: id == "S:autocomplete-glass" ? nil : "S:autocomplete-glass",
        lineage: ["UIWindow(0)", "SessionView", "ComposerAutocompletePanel"],
        depth: 4,
        zOrder: 40 + zCounter,
        frame: rectArray(rect),
        opacity: round2(opacity),
        effectiveOpacity: round2(opacity),
        scaleX: round2(scale),
        scaleY: round2(scale),
        cornerRadius: cornerRadius,
        blurRadius: round2(blur),
        isGlass: isGlass,
        glassMaterial: isGlass ? "Liquid Glass (composer capsule)" : nil,
        filters: blur > 0.01 ? ["gaussianBlur(\(round2(blur)))"] : [],
        tunableAttribution: tunables,
        solverAttribution: "AutocompleteSimulation",
        sourceLocation: "OpenCode/Composer/AutocompleteViews.swift · OpenCode/Composer/AutocompleteSimulation.swift",
        isSyntheticSurface: true
      )
    }

    emitted.append(record(
      id: "S:autocomplete-glass",
      label: "Autocomplete · Composer Glass Growth",
      rect: CGRect(x: originX, y: composerTop - Double(frame.glassLift), width: composerRect[2], height: Double(frame.glassLift)),
      isGlass: true,
      tunables: ["composer.autocomplete.open.duration", "composer.autocomplete.close.duration", "composer.autocomplete.reflow.duration"],
      detail: String(format: "lift=%.1f", frame.glassLift)
    ))
    emitted.append(record(
      id: "S:autocomplete-list",
      label: "Autocomplete · List Window",
      rect: CGRect(x: listOrigin.x, y: listOrigin.y, width: Double(frame.listWidth), height: Double(frame.listHeight)),
      opacity: Double(frame.contentAlpha),
      blur: Double(frame.contentBlur),
      scale: Double(frame.contentScale),
      tunables: ["composer.autocomplete.reflow.duration", "composer.autocomplete.resize.duration", "composer.autocomplete.contentIn.duration"],
      detail: String(format: "height=%.1f rows=%d", frame.listHeight, frame.rows.count)
    ))
    for row in frame.rows {
      emitted.append(record(
        id: "S:autocomplete-row-\(row.id)",
        label: "Autocomplete · Row \(row.item.kind.rawValue)\(row.isLeaving ? " (leaving)" : "")",
        rect: row.rect.offsetBy(dx: listOrigin.x, dy: listOrigin.y),
        opacity: Double(row.alpha),
        blur: Double(row.blur),
        scale: Double(row.scale),
        cornerRadius: Double(row.cornerRadius),
        tunables: ["composer.autocomplete.rowIn.duration", "composer.autocomplete.rowOut.duration", "composer.autocomplete.reflow.duration", "composer.autocomplete.rowBlur", "composer.autocomplete.rowScale"],
        detail: row.isLeaving ? "leaving" : "entering"
      ))
    }
    if let highlight = frame.highlight {
      emitted.append(record(
        id: "S:autocomplete-highlight",
        label: "Autocomplete · Highlight",
        rect: highlight.rect.offsetBy(dx: listOrigin.x, dy: listOrigin.y),
        opacity: Double(highlight.alpha),
        cornerRadius: Double(highlight.cornerRadius),
        tunables: ["composer.autocomplete.highlight.duration"],
        detail: "highlight"
      ))
    }
  }
}
#endif
