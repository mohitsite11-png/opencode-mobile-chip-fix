import ComposableArchitecture
import SwiftUI

/// The composer's @ and / autocomplete: its panel's motion, chip flights and text bridge.
extension SessionView {
  func attachComposerAutocomplete<V: View>(to content: V) -> some View {
    content
      .overlay(alignment: .topLeading) {
        if !autocompleteController.currentFrame.flights.isEmpty {
          AutocompleteFlightOverlay(controller: autocompleteController)
        }
      }
      .onChange(of: store.autocomplete, initial: true) { _, next in
        syncComposerAutocomplete(state: next)
      }
      .onChange(of: scrollEdgeBridge.composerFrame?.size, initial: true) { _, _ in
        syncComposerAutocomplete(state: store.autocomplete)
      }
  }

  var configuredAutocompleteBridge: ComposerAutocompleteTextBridge {
    autocompleteBridge.isEnabled = true
    autocompleteBridge.isOpen = store.autocomplete.isOpen
    autocompleteBridge.hasSelectableRow = store.autocomplete.rows.contains(where: \.isSelectable)
    autocompleteBridge.activeTrigger = store.autocomplete.activeTrigger
    autocompleteBridge.chips = store.autocomplete.chips
    autocompleteBridge.caretUTF16Offset = store.autocomplete.caretUTF16Offset
    autocompleteBridge.motionController = autocompleteController
    autocompleteBridge.onMoveHighlight = { delta in
      store.send(.autocomplete(.moveHighlight(delta)))
    }
    autocompleteBridge.onConfirmSelection = {
      store.send(.autocomplete(.confirmSelection))
    }
    autocompleteBridge.onDismiss = {
      store.send(.autocomplete(.dismissed))
    }
    autocompleteBridge.onDeleteChip = { chipID in
      store.send(.autocomplete(.chipDeleted(chipID)))
    }
    autocompleteBridge.onCaretChanged = { offset in
      store.send(.autocomplete(.caretChanged(offset)))
    }
    return autocompleteBridge
  }

  private func syncComposerAutocomplete(state: ComposerAutocompleteState) {
    let bridge = configuredAutocompleteBridge
    autocompleteController.chipSlotProvider = { [weak bridge, weak scrollEdgeBridge] chipID in
      guard let bridge, let composerFrame = scrollEdgeBridge?.composerFrame, composerFrame.width > 0,
            let windowRect = bridge.chipSlotInWindow(chipID: chipID)
      else { return nil }
      return windowRect.offsetBy(dx: -composerFrame.minX, dy: -composerFrame.minY)
    }
    autocompleteController.onChipFlightLanded = { [weak bridge, weak scrollEdgeBridge] in
      if let textView = scrollEdgeBridge?.sendTransition.input {
        bridge?.layoutChips(in: textView)
      }
    }
    if let textView = scrollEdgeBridge.sendTransition.input {
      // ComposerTextInput is the only draft writer. Autocomplete and geometry
      // observations can run before the text binding's update has landed.
      bridge.sync(in: textView)
    }
    let measuredFrame = scrollEdgeBridge.composerFrame ?? .zero
    let width = measuredFrame.width > 40 ? measuredFrame.width : 350
    let height = measuredFrame.height > 20 ? measuredFrame.height : max(ComposerTunables.barHeight.value, dictationCapsuleGeometry.height)
    let scale = scrollEdgeBridge.sendTransition.input?.traitCollection.displayScale ?? UITraitCollection.current.displayScale
    autocompleteController.sync(
      state: state,
      composerWidth: width,
      composerHeight: height,
      displayScale: max(scale, 1),
      reducedMotion: reducedMotion
    )
    if let textView = scrollEdgeBridge.sendTransition.input {
      bridge.layoutChips(in: textView)
    }
  }
}
