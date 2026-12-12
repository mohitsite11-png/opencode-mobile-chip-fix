import Testing
@testable import OpenCode

struct AttachmentCameraActivityTests {
  @Test func hiddenAndBackgroundCamerasNeverActivate() {
    for authorized in [false, true] {
      for requests in [false, true] {
        #expect(!AttachmentCameraActivity(visible: false, sceneActive: true, authorized: authorized, requestsAccess: requests).shouldActivate)
        #expect(!AttachmentCameraActivity(visible: true, sceneActive: false, authorized: authorized, requestsAccess: requests).shouldActivate)
      }
    }
  }

  @Test func tileOnlyStartsWithExistingPermission() {
    #expect(!AttachmentCameraActivity(visible: true, sceneActive: true, authorized: false, requestsAccess: false).shouldActivate)
    #expect(AttachmentCameraActivity(visible: true, sceneActive: true, authorized: true, requestsAccess: false).shouldActivate)
  }

  @Test func expandedCameraMayRequestPermission() {
    #expect(AttachmentCameraActivity(visible: true, sceneActive: true, authorized: false, requestsAccess: true).shouldActivate)
  }

  /// The + sheet's viewfinder rests mounted but hidden on every session
  /// screen; pausing and closing it (its appear, a scene change, leaving)
  /// must not build an `AVCaptureSession` nobody opened.
  @MainActor @Test func aRestingViewfinderBuildsNoCaptureSession() {
    let camera = AttachmentCameraState()
    camera.pause()
    camera.pause()
    camera.activate()  // Not visible: nothing to open.
    camera.close()
    #expect(!camera.hasCaptureSession)
  }

  @MainActor @Test func leavingSheetResetsCameraPresentation() {
    let camera = PlusCameraPresentation()
    camera.expanded = true
    camera.mounted = true
    camera.reset()
    #expect(!camera.expanded)
    #expect(!camera.mounted)
    #expect(camera.tile == .zero)
  }

  @MainActor @Test func plusCameraOnlyActivatesWhenExpandedAndSheetIsOpen() {
    let camera = PlusCameraPresentation()
    camera.mounted = true
    camera.viewport = .init(x: 0, y: 400, width: 430, height: 500)
    camera.tile = .init(x: 8, y: 400, width: 140, height: 140)

    // Opening the photo sheet with the camera button visible does not start the camera.
    #expect(!camera.shouldActivateCamera(sheetIsOpen: false))
    #expect(!camera.shouldActivateCamera(sheetIsOpen: true))

    // Explicitly tapping the camera button expands the viewfinder and activates capture.
    camera.expanded = true
    #expect(!camera.shouldActivateCamera(sheetIsOpen: false))
    #expect(camera.shouldActivateCamera(sheetIsOpen: true))

    // Collapsing the viewfinder or closing the sheet immediately deactivates capture.
    camera.expanded = false
    #expect(!camera.shouldActivateCamera(sheetIsOpen: true))
  }

  @MainActor @Test func permissionAlertInactivePhaseKeepsViewfinderExpandedAndResumesOnActive() {
    let camera = PlusCameraPresentation()
    camera.mounted = true
    camera.expanded = true

    // 1. User taps camera tile while authorization is notDetermined:
    // viewfinder expands and requests access.
    #expect(camera.shouldActivateCamera(sheetIsOpen: true))
    #expect(
      AttachmentCameraActivity(
        visible: camera.shouldActivateCamera(sheetIsOpen: true),
        sceneActive: true,
        authorized: false,
        requestsAccess: camera.expanded
      ).shouldActivate
    )

    // 2. System camera permission alert transitions scenePhase to .inactive:
    // PlusCameraPresentation stays expanded while AttachmentCameraActivity pauses.
    camera.handleScenePhase(.inactive)
    #expect(camera.expanded)
    #expect(camera.shouldActivateCamera(sheetIsOpen: true))
    #expect(
      !AttachmentCameraActivity(
        visible: camera.shouldActivateCamera(sheetIsOpen: true),
        sceneActive: false,
        authorized: false,
        requestsAccess: camera.expanded
      ).shouldActivate
    )

    // 3. User taps Allow and scenePhase returns to .active:
    // viewfinder is still expanded and AttachmentCameraActivity immediately activates.
    camera.handleScenePhase(.active)
    #expect(camera.expanded)
    #expect(
      AttachmentCameraActivity(
        visible: camera.shouldActivateCamera(sheetIsOpen: true),
        sceneActive: true,
        authorized: true,
        requestsAccess: camera.expanded
      ).shouldActivate
    )

    // 4. Transitioning to .background collapses the viewfinder.
    camera.handleScenePhase(.background)
    #expect(!camera.expanded)
    #expect(!camera.shouldActivateCamera(sheetIsOpen: true))
  }
}
