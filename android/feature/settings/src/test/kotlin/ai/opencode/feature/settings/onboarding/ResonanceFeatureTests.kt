package ai.opencode.feature.settings.onboarding

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.PasteboardClient
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.store.TestStore
import ai.opencode.core.strings.localized
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.settings.HapticsRecorder
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Action
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Landing
import ai.opencode.feature.settings.onboarding.ResonanceFeature.ManualMethod
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Mode
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Request
import ai.opencode.feature.settings.onboarding.ResonanceFeature.State
import ai.opencode.feature.settings.servers.CameraAuthorization
import ai.opencode.feature.settings.servers.ServerCameraClient
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import kotlin.time.Duration.Companion.seconds

/**
 * The first run's onboarding: each press answers once, a found code locks with `confirm`, and
 * the handshake plays when Connected appears. The announcement that goes with it is the app's
 * (`AppFeatureResonanceTests`).
 */
class ResonanceFeatureTests {
    @get:Rule val isolation = TestIsolationRule()

    private val link = "http://10.0.10.26:4196/auth/connect/abc"

    private fun TestScope.resonanceStore(
        haptics: HapticsRecorder,
        state: State = State(),
        clock: TestClock = TestClock(),
        clipboard: String? = null,
        camera: ServerCameraClient = ServerCameraClient(),
    ) = TestStore(state, ResonanceFeature(), this) {
        this[Clock] = clock
        this[HapticsClient] = haptics.client
        this[PasteboardClient] = PasteboardClient(setURL = {}, string = { clipboard })
        this[ServerCameraClient] = camera
    }

    private fun emptyClipboardMessage() = localized(R.string.settings_resonance_clipboard_empty)

    @Test
    fun resonanceModeChangeIsOneSelection() = runTest {
        val haptics = HapticsRecorder()
        val store = resonanceStore(haptics)
        store.send(Action.ModeTapped(Mode.cli)) { it.copy(mode = Mode.cli) }
        store.send(Action.ModeTapped(Mode.cli))
        store.send(Action.ModeTapped(Mode.desktop)) { it.copy(mode = Mode.desktop) }
        store.finish()
        assertEquals(listOf("selection", "selection"), haptics.value)
    }

    @Test
    fun resonanceFoundCodeLocksWithOneConfirm() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(haptics, clock = clock)
        store.send(Action.CodeFound(link)) { it.copy(lockedCode = link) }
        store.send(Action.CodeFound(link))
        clock.advance(ResonanceTunables.lockHold.value.seconds)
        store.receive(Action.LockHeld) { it.copy(lockedCode = null) }
        store.receive(Action.Delegate(Request.Scanned(link)))
        store.finish()
        assertEquals(listOf("confirm"), haptics.value)
    }

    @Test
    fun resonanceIgnoresACodeOncePairingBegan() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(haptics, state = State(isFirstRun = true, isShowing = true), clock = clock)
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        store.send(Action.CodeFound(link))
        store.send(Action.Disappeared) { it.copy(isShowing = false, isFirstRun = false, landing = Landing.None) }
        clock.advance(10.seconds)
        store.finish()
        assertTrue(haptics.value.isEmpty())
    }

    @Test
    fun resonanceSheetPasteTapsOrSaysWhy() = runTest {
        val emptyHaptics = HapticsRecorder()
        val empty = resonanceStore(emptyHaptics)
        empty.send(Action.ManualPasteTapped) { it.copy(manualProblem = emptyClipboardMessage()) }
        empty.send(Action.ManualLinkEdited) { it.copy(manualProblem = null) }
        empty.send(Action.ManualLinkEdited)
        empty.finish()
        assertEquals(listOf("error"), emptyHaptics.value)

        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(
            haptics,
            state = State(manualProblem = emptyClipboardMessage()),
            clock = clock,
            clipboard = " http://10.0.10.26:4196 ",
        )
        store.send(Action.ManualPasteTapped) { it.copy(manualProblem = null, linkPasted = true) }
        store.receive(Action.Delegate(Request.PasteLink("http://10.0.10.26:4196")))
        clock.advance(ResonanceTunables.pastedHold.value.seconds)
        store.receive(Action.PastedLabelExpired) { it.copy(linkPasted = false) }
        store.finish()
        assertEquals(listOf("tap"), haptics.value)
    }

    @Test
    fun resonanceSheetSwitchesBetweenALinkAndAnAddress() = runTest {
        val haptics = HapticsRecorder()
        val store = resonanceStore(haptics, state = State(isManualOpen = true, manualProblem = emptyClipboardMessage()))
        store.send(Action.ManualMethodTapped(ManualMethod.address)) {
            it.copy(manualMethod = ManualMethod.address, manualProblem = null)
        }
        store.send(Action.ManualMethodTapped(ManualMethod.address))
        store.send(Action.ManualCancelTapped) { it.copy(isManualOpen = false) }
        // Opening it again starts from the link.
        store.send(Action.AddManuallyTapped) { it.copy(isManualOpen = true, manualMethod = ManualMethod.link) }
        store.receive(Action.Delegate(Request.OpenManual))
        store.finish()
        assertEquals(listOf("selection"), haptics.value)
    }

    @Test
    fun resonanceSheetCancelStopsItsOwnConnection() = runTest {
        val haptics = HapticsRecorder()
        val store = resonanceStore(haptics, state = State(isManualOpen = true, manualAttempt = true))
        store.send(Action.ManualCancelTapped) { it.copy(isManualOpen = false) }
        store.receive(Action.Delegate(Request.CancelPairing))
        store.finish()
        assertEquals(emptyList<String>(), haptics.value)
    }

    @Test
    fun resonanceCancelBacksOutAndTryAgainTaps() = runTest {
        val haptics = HapticsRecorder()
        val store = resonanceStore(haptics, state = State(isManualOpen = true))
        store.send(Action.CancelPairingTapped)
        store.receive(Action.Delegate(Request.CancelPairing))
        store.send(Action.TryAgainTapped)
        store.receive(Action.Delegate(Request.TryAgain))
        store.send(Action.FailureCancelTapped)
        store.receive(Action.Delegate(Request.BackToOnboarding))
        store.send(Action.ManualCancelTapped) { it.copy(isManualOpen = false) }
        store.finish()
        assertEquals(listOf("cancel", "tap"), haptics.value)
    }

    @Test
    fun resonanceLandingHoldsPairingThenPlaysTheHandshake() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(haptics, state = State(isFirstRun = true, isShowing = true), clock = clock)
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        store.send(Action.HomeLanded("My Mac")) {
            it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = true), landedName = "My Mac")
        }
        assertTrue("Nothing plays until Connected shows", haptics.value.isEmpty())
        clock.advance(ResonanceTunables.pairingMinimum.value.seconds)
        store.receive(Action.FailureBeatElapsed) {
            it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = true, failureBeatMet = true))
        }
        store.receive(Action.PairingMinimumElapsed) { it.copy(landing = Landing.Connected) }
        assertEquals(listOf("success"), haptics.value)
        clock.advance(ResonanceTunables.connectedHold.value.seconds)
        store.receive(Action.LandingFinished) { it.copy(landing = Landing.None, landedName = null, isFirstRun = false) }
        store.finish()
        assertEquals(listOf("success"), haptics.value)
    }

    @Test
    fun resonanceSheetConnectionLandsOnConnectedAtOnce() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(
            haptics,
            state = State(isFirstRun = true, isShowing = true, isManualOpen = true, manualAttempt = true),
            clock = clock,
        )
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        store.send(Action.HomeLanded("My Mac")) {
            it.copy(landing = Landing.Connected, landedName = "My Mac", isManualOpen = false)
        }
        assertEquals(listOf("success"), haptics.value)
        clock.advance(ResonanceTunables.connectedHold.value.seconds)
        store.receive(Action.LandingFinished) {
            it.copy(landing = Landing.None, landedName = null, isFirstRun = false, manualAttempt = false)
        }
        store.finish()
    }

    @Test
    fun resonanceSlowComputerConnectsAtOnceAndAFailureEndsQuietly() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val store = resonanceStore(haptics, state = State(isFirstRun = true, isShowing = true), clock = clock)
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        clock.advance(ResonanceTunables.pairingMinimum.value.seconds)
        store.receive(Action.FailureBeatElapsed) {
            it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false, failureBeatMet = true))
        }
        store.receive(Action.PairingMinimumElapsed) {
            it.copy(landing = Landing.Pairing(minimumMet = true, homeReady = false, failureBeatMet = true))
        }
        store.send(Action.HomeLanded("My Mac")) { it.copy(landing = Landing.Connected, landedName = "My Mac") }
        assertEquals(listOf("success"), haptics.value)
        store.send(Action.PairingEnded) { it.copy(landing = Landing.None, landedName = null) }
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        store.send(Action.PairingEnded) { it.copy(landing = Landing.None) }
        store.finish()
        assertEquals(listOf("success"), haptics.value)
    }

    /** A pairing that fails at once still shows Pairing for its beat; a later failure shows at once. */
    @Test
    fun resonanceFailureWaitsForPairingsBeat() = runTest {
        val clock = TestClock()
        val store = resonanceStore(HapticsRecorder(), state = State(isFirstRun = true, isShowing = true), clock = clock)
        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        store.send(Action.PairingFailed) {
            it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false, failed = true))
        }
        clock.advance(ResonanceTunables.failureMinimum.value.seconds)
        store.receive(Action.FailureBeatElapsed) { it.copy(landing = Landing.None) }
        clock.advance(10.seconds)

        store.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        clock.advance(ResonanceTunables.failureMinimum.value.seconds)
        store.receive(Action.FailureBeatElapsed) {
            it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false, failureBeatMet = true))
        }
        store.send(Action.PairingFailed) { it.copy(landing = Landing.None) }
        clock.advance(10.seconds)
        store.finish()
    }

    /** Leaving the screen drops the lock, the sheet, the camera's question and the landing. */
    @Test
    fun resonanceDisappearCancelsEverythingItHeld() = runTest {
        val haptics = HapticsRecorder()
        val clock = TestClock()
        val camera = ServerCameraClient(
            isAvailable = { true },
            authorization = { CameraAuthorization.notDetermined },
            authorize = { kotlinx.coroutines.awaitCancellation() },
        )
        val store = resonanceStore(haptics, clock = clock, clipboard = link, camera = camera)
        store.send(Action.Appeared) { it.copy(isShowing = true) }
        store.send(Action.ScanTapped) { it.copy(camera = CameraAccess.notDetermined) }
        store.receive(Action.Delegate(Request.Scan))
        store.send(Action.CodeFound(link)) { it.copy(lockedCode = link) }
        store.send(Action.AddManuallyTapped) { it.copy(isManualOpen = true) }
        store.receive(Action.Delegate(Request.OpenManual))
        store.send(Action.ManualPasteTapped) { it.copy(linkPasted = true) }
        store.receive(Action.Delegate(Request.PasteLink(link)))
        store.send(Action.Disappeared) { it.copy(isShowing = false, lockedCode = null, isManualOpen = false) }
        clock.advance(10.seconds)
        store.finish()
        assertEquals(listOf("confirm", "tap"), haptics.value)

        val landing = resonanceStore(HapticsRecorder(), state = State(isFirstRun = true, isShowing = true), clock = clock)
        landing.send(Action.PairingBegan) { it.copy(landing = Landing.Pairing(minimumMet = false, homeReady = false)) }
        landing.send(Action.Disappeared) {
            it.copy(isShowing = false, isFirstRun = false, landing = Landing.None)
        }
        clock.advance(10.seconds)
        landing.finish()
    }

    /** The scanner asks for the camera once, and the answer reaches the page. */
    @Test
    fun resonanceScanAsksForTheCameraOnce() = runTest {
        val haptics = HapticsRecorder()
        val camera = ServerCameraClient(
            isAvailable = { true },
            authorization = { CameraAuthorization.notDetermined },
            authorize = { true },
        )
        val store = resonanceStore(haptics, camera = camera)
        store.send(Action.ScanTapped) { it.copy(camera = CameraAccess.notDetermined) }
        store.receive(Action.Delegate(Request.Scan))
        store.receive(Action.CameraChecked(CameraAccess.authorized)) { it.copy(camera = CameraAccess.authorized) }
        store.finish()

        val unavailable = resonanceStore(haptics)
        unavailable.send(Action.ScanTapped) { it.copy(camera = CameraAccess.unavailable) }
        unavailable.receive(Action.Delegate(Request.Scan))
        unavailable.finish()
        assertTrue(haptics.value.isEmpty())
    }
}
