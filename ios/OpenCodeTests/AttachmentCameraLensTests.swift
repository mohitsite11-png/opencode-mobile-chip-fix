import Foundation
import Testing
@testable import OpenCode

struct AttachmentCameraLensTests {
  /// iPhone 15 Pro–style triple camera: ultra wide at 1.0, wide at 2.0, 3× telephoto at 6.0.
  private let triple = CameraDeviceDescription(
    position: .back,
    lenses: [.ultraWide, .wide, .telephoto],
    switchOverFactors: [2, 6],
    minZoom: 1,
    maxZoom: 123,
    nativeCropFactors: [4]
  )

  private func displayed(_ model: CameraZoomModel) -> [Double] { model.presets.map(\.displayFactor) }

  @Test
  func tripleCameraShowsUltraWideWideCropAndTelephoto() {
    let model = CameraZoomModel(triple)

    #expect(model.wideFactor == 2)
    #expect(displayed(model) == [0.5, 1, 2, 3])
    #expect(model.presets.map(\.accessibilityLabel) == ["Ultra Wide", "Wide", "Wide 2×", "Telephoto 3×"])
    #expect(model.defaultFactor == 2)
  }

  @Test
  func lensOrderDoesNotDependOnConstituentOrder() {
    var shuffled = triple
    shuffled.lenses = [.telephoto, .ultraWide, .wide]
    #expect(CameraZoomModel(shuffled) == CameraZoomModel(triple))
  }

  @Test
  func fiveTimesTelephotoLabelsFromItsSwitchOver() {
    var device = triple
    device.switchOverFactors = [2, 10]
    device.nativeCropFactors = []
    let model = CameraZoomModel(device)

    #expect(displayed(model) == [0.5, 1, 5])
    #expect(model.presets.last?.accessibilityLabel == "Telephoto 5×")
  }

  @Test
  func dualWideCameraHasUltraWideAndWide() {
    let model = CameraZoomModel(CameraDeviceDescription(
      position: .back, lenses: [.ultraWide, .wide], switchOverFactors: [2], minZoom: 1, maxZoom: 123
    ))

    #expect(displayed(model) == [0.5, 1])
    #expect(model.range == 1...20)
  }

  @Test
  func dualCameraHasWideAndTwoTimesTelephoto() {
    let model = CameraZoomModel(CameraDeviceDescription(
      position: .back, lenses: [.wide, .telephoto], switchOverFactors: [2], minZoom: 1, maxZoom: 16
    ))

    #expect(model.wideFactor == 1)
    #expect(displayed(model) == [1, 2])
    #expect(model.presets.map(\.accessibilityLabel) == ["Wide", "Telephoto 2×"])
    #expect(model.range == 1...10)
  }

  @Test
  func singleWideCameraClampsToTheDevicesMaximum() {
    let model = CameraZoomModel(CameraDeviceDescription(position: .back, lenses: [.wide], minZoom: 1, maxZoom: 5))

    #expect(displayed(model) == [1])
    #expect(model.range == 1...5)
    #expect(model.clamp(9) == 5)
    #expect(model.clamp(0.4) == 1)
  }

  @Test
  func frontCameraZoomsToTwoTimesWithoutUltraWide() {
    let model = CameraZoomModel(CameraDeviceDescription(position: .front, lenses: [.wide], minZoom: 1, maxZoom: 16))

    #expect(displayed(model) == [1])
    #expect(model.range == 1...2)
    #expect(model.canZoom)
  }

  @Test
  func cropsDuplicatingALensOrPastTheNextLensAreDropped() {
    var device = triple
    device.nativeCropFactors = [2, 6.1, 8, 0.5]
    #expect(displayed(CameraZoomModel(device)) == [0.5, 1, 3])
  }

  @Test
  func mismatchedSwitchOverFactorsKeepOnlyKnownLenses() {
    let model = CameraZoomModel(CameraDeviceDescription(
      position: .back, lenses: [.ultraWide, .wide, .telephoto], switchOverFactors: [2], minZoom: 1, maxZoom: 100
    ))
    #expect(displayed(model) == [0.5, 1])
  }

  @Test
  func pinchMultipliesTheStartingZoomAndClamps() {
    let model = CameraZoomModel(triple)

    #expect(model.pinched(from: 2, scale: 1.6) == 3.2)
    #expect(model.displayed(model.pinched(from: 2, scale: 1.6)) == 1.6)
    #expect(model.pinched(from: 2, scale: 0.1) == 1)
    #expect(model.pinched(from: 2, scale: 50) == 20)
    #expect(model.pinched(from: 2, scale: 0) == 1)
  }

  @Test
  func activePresetIsTheNarrowestLensAtOrBelowTheZoom() {
    let model = CameraZoomModel(triple)

    #expect(model.activePreset(at: 1)?.displayFactor == 0.5)
    #expect(model.activePreset(at: 1.9)?.displayFactor == 0.5)
    #expect(model.activePreset(at: 2)?.displayFactor == 1)
    #expect(model.activePreset(at: 3.2)?.displayFactor == 1)
    #expect(model.activePreset(at: 4)?.displayFactor == 2)
    #expect(model.activePreset(at: 5.9)?.displayFactor == 2)
    #expect(model.activePreset(at: 6)?.displayFactor == 3)
    #expect(model.activePreset(at: 20)?.displayFactor == 3)
  }

  @Test
  func labelsShowTheLiveValueOnTheActiveLens() {
    #expect(CameraZoomModel.label(1, active: true) == "1×")
    #expect(CameraZoomModel.label(1.6, active: true) == "1.6×")
    #expect(CameraZoomModel.label(1.04, active: true) == "1×")
    #expect(CameraZoomModel.label(0.5, active: true) == "0.5×")
    #expect(CameraZoomModel.label(0.5, active: false) == ".5")
    #expect(CameraZoomModel.label(3, active: false) == "3")
    #expect(CameraZoomModel.label(9.97, active: true) == "10×")
    #expect(CameraZoomModel.label(12.4, active: true) == "12×")
  }

  @Test
  func voiceOverStepsThroughLensesAndWholeZooms() {
    let model = CameraZoomModel(triple)
    var factor = model.range.lowerBound
    var stops = [model.displayed(factor)]
    while true {
      let next = model.step(from: factor, up: true)
      if next == factor { break }
      factor = next
      stops.append(model.displayed(factor))
    }

    #expect(stops == [0.5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
    #expect(model.displayed(model.step(from: 3.2, up: false)) == 1)
    #expect(model.step(from: model.range.lowerBound, up: false) == model.range.lowerBound)
  }

  private func preset(_ display: Double, in model: CameraZoomModel) throws -> CameraZoomModel.Preset {
    try #require(model.presets.first { $0.displayFactor == display })
  }

  @Test
  func liftingAPinchKeepsItsLastZoomDespiteLateReports() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 2)
    let earlier = UUID()
    _ = state.select(try preset(3, in: model), in: model, animated: true, id: earlier)
    state.rampProgressed(earlier, to: 3)

    state.beginPinch()
    _ = state.pinch(scale: 1.2, in: model)
    let last = state.pinch(scale: 1.5, in: model)
    state.endPinch()
    // Reports from the interrupted ramp drain after the lift.
    state.rampProgressed(earlier, to: 4)
    state.rampProgressed(earlier, to: 12)

    #expect(last == 4.5)
    #expect(state.factor == 4.5)
    #expect(state.shownFactor == 4.5)
    #expect(model.activePreset(at: state.shownFactor)?.displayFactor == 2)
  }

  @Test
  func aTappedLensShowsAsChosenThroughoutItsRamp() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 1)
    let id = UUID()
    let (target, ramp) = state.select(try preset(3, in: model), in: model, animated: true, id: id)

    #expect(target == 6)
    #expect(ramp == id)
    for value in [1.4, 2.2, 3.5, 4.8] {
      state.rampProgressed(id, to: value)
      #expect(model.activePreset(at: state.shownFactor)?.displayFactor == 3)
      #expect(CameraZoomModel.label(model.displayed(state.shownFactor), active: true) == "3×")
    }
    state.rampProgressed(id, to: 6)
    #expect(state.ramp == nil)
    #expect(state.factor == 6)
  }

  @Test
  func pinchingMidRampTakesOverFromWhereTheRampIs() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 1)
    let id = UUID()
    _ = state.select(try preset(3, in: model), in: model, animated: true, id: id)
    state.rampProgressed(id, to: 3)

    state.beginPinch()
    #expect(state.ramp == nil)
    #expect(state.shownFactor == 3)
    let pinched = state.pinch(scale: 1.5, in: model)
    #expect(pinched == 4.5)
    state.rampProgressed(id, to: 5)
    #expect(state.factor == 4.5)
  }

  @Test
  func reduceMotionAndRepeatTapsSetTheZoomWithoutARamp() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 2)

    let direct = state.select(try preset(0.5, in: model), in: model, animated: false)
    #expect(direct.target == 1)
    #expect(direct.ramp == nil)
    #expect(state.factor == 1)
    let ultraWide = try preset(0.5, in: model)
    let repeated = state.select(ultraWide, in: model, animated: true)
    #expect(repeated.ramp == nil)
    #expect(state.ramp == nil)
  }

  @Test
  func voiceOverStepsFromATappedLensAndCancelsItsRamp() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 1)
    let id = UUID()
    _ = state.select(try preset(1, in: model), in: model, animated: true, id: id)

    let stepped = state.step(up: true, in: model)
    #expect(stepped == 4)
    #expect(state.ramp == nil)
    state.rampProgressed(id, to: 1.5)
    #expect(state.factor == 4)
  }

  @Test
  func resettingEndsAPinchAndARamp() throws {
    let model = CameraZoomModel(triple)
    var state = CameraZoomState()
    state.reset(to: 2)
    state.beginPinch()
    state.reset(to: 1)

    #expect(!state.isPinching)
    let ignored = state.pinch(scale: 2, in: model)
    #expect(ignored == nil)
    let id = UUID()
    _ = state.select(try preset(3, in: model), in: model, animated: true, id: id)
    state.reset(to: 1)
    #expect(state.shownFactor == 1)
  }

  @Test
  func flashCyclesOffAutoOn() {
    #expect(AttachmentCameraFlash.off.next == .auto)
    #expect(AttachmentCameraFlash.auto.next == .on)
    #expect(AttachmentCameraFlash.on.next == .off)
  }
}
