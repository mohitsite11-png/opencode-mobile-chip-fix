package ai.opencode.app

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.DateClient
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.dependencies.UuidClient
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.sharing.shared
import ai.opencode.core.store.TestStore
import ai.opencode.core.strings.localized
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.drawer.HomeFeature
import ai.opencode.feature.drawer.notices.AccessibilityAnnouncer
import ai.opencode.feature.settings.onboarding.ResonanceFeature
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Landing
import ai.opencode.feature.settings.onboarding.ResonanceFeature.Request
import ai.opencode.feature.settings.onboarding.ResonanceScreen
import ai.opencode.feature.settings.onboarding.ResonanceTunables
import ai.opencode.server.LocalNetworkPermission
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodePairingLink
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ServerSharedKeys
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeHomeSnapshot
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant
import kotlin.time.Duration.Companion.seconds
import ai.opencode.feature.settings.R as SettingsR

/**
 * The first run's onboarding over the real pairing flow: its requests reach the same scan, paste,
 * manual entry and retries, the flow is mirrored into it only while it shows, and the landing keeps
 * Pairing's minimum and Connected's beat with one handshake.
 */
class AppFeatureResonanceTests {
    @get:Rule val isolation = TestIsolationRule()

    private val shared = AppTestShared()
    private lateinit var effects: CoroutineScope

    private val link = "http://10.0.10.26:4196/auth/connect/abc"
    private val paired = OpenCodeServer(url = "http://10.0.10.26:4196", username = "opencode", password = "1790000000.sig")

    private fun showing(state: AppFeature.State = shared.appState()): AppFeature.State =
        state.copy(resonance = ResonanceFeature.State(isFirstRun = true, isShowing = true))

    private fun client(
        redeem: suspend () -> OpenCodeServer = { paired },
        health: suspend () -> Unit = {},
        home: suspend () -> OpenCodeHomeSnapshot = { emptySnapshot },
    ): OpenCodeClient = OpenCodeClient.testValue.copy(
        redeemPairing = { redeem() },
        health = { health() },
        homeSnapshot = { home() },
        transcript = { _, _, _ -> throw OpenCodeClientError("Not prefetched") },
        viewSession = { _, _, _ -> },
    )

    private fun TestScope.resonanceStore(
        state: AppFeature.State,
        clock: Clock = ImmediateClock(),
        openCode: OpenCodeClient = client(),
        haptics: Locked<List<Haptic>> = Locked(emptyList()),
        announcements: Locked<List<String>> = Locked(emptyList()),
        localNetwork: LocalNetworkPermission? = null,
    ): TestStore<AppFeature.State, AppFeature.Action> {
        effects = detachedScope(coroutineContext)
        return shared.appStore(state, effects) {
            this[Clock] = clock
            this[OpenCodeClient] = openCode
            this[DateClient] = DateClient.constant(Instant.ofEpochSecond(100))
            this[UuidClient] = UuidClient.incrementing()
            this[HapticsClient] = HapticsClient(play = { haptic -> haptics.update { it + haptic } })
            this[AccessibilityAnnouncer] = AccessibilityAnnouncer { text, _ -> announcements.update { it + text } }
            if (localNetwork != null) this[LocalNetworkPermission] = localNetwork
        }
    }

    private fun resonance(action: ResonanceFeature.Action) = AppFeature.Action.Resonance(action)

    private fun request(request: Request) = resonance(ResonanceFeature.Action.Delegate(request))

    private fun screen(state: AppFeature.State): ResonanceScreen = shared.run { state.resonanceScreen }

    private fun saveServer() = shared.run { shared(ServerSharedKeys.savedServers).set(listOf(paired)) }

    private fun home(): HomeFeature.State = shared.run { HomeFeature.State(paired, emptySnapshot) }

    // MARK: The landing

    /**
     * Through the real pairing flow with the onboarding on screen: the camera's lock is the only
     * press-time haptic, and the app's own landing handshake gives way to the onboarding's, so
     * `success` and the announcement play once.
     */
    @Test
    fun resonanceScannedPairingPlaysLockThenOneHandshake() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val announcements = Locked<List<String>>(emptyList())
        val clock = TestClock()
        val store = resonanceStore(showing(), clock = clock, haptics = haptics, announcements = announcements)
        store.exhaustive = false
        store.send(resonance(ResonanceFeature.Action.CodeFound(link)))
        clock.advance(ResonanceTunables.lockHold.value.seconds)
        store.receive(request(Request.Scanned(link)))
        store.receive(resonance(ResonanceFeature.Action.PairingBegan))
        store.receiveCase<AppFeature.Action.HomeResponse>()
        store.receive(resonance(ResonanceFeature.Action.HomeLanded(paired.friendlyName)))
        assertNotNull(store.state.home)
        assertTrue("The onboarding stays over the app until Connected has shown", store.state.showsResonance)
        assertEquals(Landing.Pairing(minimumMet = false, homeReady = true), store.state.resonance.landing)
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), screen(store.state).page)
        assertEquals(listOf(Haptic.confirm), haptics.value)
        clock.advance(ResonanceTunables.pairingMinimum.value.seconds)
        store.receive(resonance(ResonanceFeature.Action.PairingMinimumElapsed))
        assertEquals(Landing.Connected, store.state.resonance.landing)
        assertEquals(ResonanceScreen.Page.Connected, screen(store.state).page)
        assertEquals(listOf(Haptic.confirm, Haptic.success), haptics.value)
        assertEquals(listOf("Connected to ${paired.friendlyName}"), announcements.value)
        clock.advance(ResonanceTunables.connectedHold.value.seconds)
        store.receive(resonance(ResonanceFeature.Action.LandingFinished))
        assertFalse(store.state.showsResonance)
        assertNull(store.state.resonanceRetryArrival)
        assertEquals(listOf(Haptic.confirm, Haptic.success), haptics.value)
        effects.skipInFlightEffects()
    }

    /** A pairing that starts while another is landing takes Home away, so its beats start over. */
    @Test
    fun resonancePairingDuringALandingStartsItsBeatsOver() = runTest {
        val clock = TestClock()
        val store = resonanceStore(showing(), clock = clock)
        store.exhaustive = false
        store.send(AppFeature.Action.PairingCodeScanned(link))
        store.receive(resonance(ResonanceFeature.Action.PairingBegan))
        store.receive(resonance(ResonanceFeature.Action.HomeLanded(paired.friendlyName)))
        assertEquals(Landing.Pairing(minimumMet = false, homeReady = true), store.state.resonance.landing)
        store.send(AppFeature.Action.PairingCodeScanned(link))
        store.receive(resonance(ResonanceFeature.Action.PairingBegan))
        assertEquals(Landing.Pairing(minimumMet = false, homeReady = false), store.state.resonance.landing)
        assertNull(store.state.resonance.landedName)
        effects.skipInFlightEffects()
    }

    /** Not on screen: the onboarding mirrors nothing and the app's landing keeps its own handshake. */
    @Test
    fun resonanceOffScreenLeavesThePairingFlowAlone() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val announcements = Locked<List<String>>(emptyList())
        val store = resonanceStore(shared.appState(), haptics = haptics, announcements = announcements)
        store.exhaustive = false
        store.send(AppFeature.Action.PairingCodeScanned(link))
        store.receiveCase<AppFeature.Action.HomeResponse>()
        assertEquals(Landing.None, store.state.resonance.landing)
        assertNull(store.state.resonance.retryLink)
        assertEquals(listOf(Haptic.tap, Haptic.success), haptics.value)
        assertEquals(listOf("Connected to ${paired.friendlyName}"), announcements.value)
        effects.skipInFlightEffects()
    }

    /** A slow computer: Pairing's minimum has passed, so Connected follows the sessions at once. */
    @Test
    fun resonanceSlowHomeConnectsAsSoonAsItLoads() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val clock = TestClock()
        val snapshots = Channel<OpenCodeHomeSnapshot>(Channel.UNLIMITED)
        val store = resonanceStore(
            showing(),
            clock = clock,
            openCode = client(home = { snapshots.receive() }),
            haptics = haptics,
        )
        store.exhaustive = false
        store.send(request(Request.Scanned(link)))
        store.receive(resonance(ResonanceFeature.Action.PairingBegan))
        store.receiveCase<AppFeature.Action.HealthResponse>()
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), screen(store.state).page)
        clock.advance(ResonanceTunables.pairingMinimum.value.seconds)
        store.receive(resonance(ResonanceFeature.Action.PairingMinimumElapsed))
        assertEquals(Landing.Pairing(minimumMet = true, homeReady = false, failureBeatMet = true), store.state.resonance.landing)
        assertTrue(haptics.value.isEmpty())
        snapshots.trySend(emptySnapshot)
        store.receive(resonance(ResonanceFeature.Action.HomeLanded(paired.friendlyName)))
        assertEquals(Landing.Connected, store.state.resonance.landing)
        assertEquals(listOf(Haptic.success), haptics.value)
        effects.skipInFlightEffects()
    }

    // MARK: When it shows

    @Test
    fun resonanceAppearsAsTheFirstRunWithoutASavedServer() = runTest {
        val store = resonanceStore(shared.appState())
        assertTrue(store.state.showsResonance)
        store.send(resonance(ResonanceFeature.Action.Appeared)) {
            it.copy(resonance = it.resonance.copy(isShowing = true, isFirstRun = true))
        }
        store.finish()
    }

    @Test
    fun resonanceShowsUntilItsFirstPairingHasLanded() {
        assertTrue("No server yet", shared.appState().showsResonance)
        saveServer()
        val saved = shared.appState().copy(home = null)
        assertFalse("A saved server opens the server list", saved.showsResonance)
        assertTrue(
            "The first pairing is saved before its sessions load",
            saved.copy(resonance = ResonanceFeature.State(isFirstRun = true)).showsResonance,
        )
        val landed = saved.copy(home = home(), resonance = ResonanceFeature.State(isFirstRun = true))
        assertFalse("Home has loaded and nothing is landing", landed.showsResonance)
        assertTrue(
            "Connected holds over the loaded Home",
            landed.copy(resonance = ResonanceFeature.State(landing = Landing.Connected)).showsResonance,
        )
    }

    // MARK: The screen

    @Test
    fun resonanceScreenFollowsTheFlow() {
        val idle = showing()
        val onboarding = screen(idle)
        assertEquals(ResonanceScreen.Page.Onboarding, onboarding.page)
        assertEquals("Name", onboarding.namePrompt)
        assertTrue(onboarding.isConnectEnabled)

        assertEquals(ResonanceScreen.Page.Scan, screen(idle.copy(isScanningPairingCode = true)).page)

        val attempt = AppFeature.ConnectionAttempt(id = 1, server = paired)
        val redeeming = screen(idle.copy(connection = AppFeature.State.Connection.Pairing, connectionAttempt = attempt))
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.redeeming), redeeming.page)
        assertEquals(paired.host, redeeming.host)
        assertFalse(redeeming.isConnectEnabled)
        val connecting = screen(idle.copy(connection = AppFeature.State.Connection.Connecting, connectionAttempt = attempt))
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.connecting), connecting.page)
        assertEquals(paired.host, connecting.host)
        val loading = screen(idle.copy(connection = AppFeature.State.Connection.LoadingHome(paired)))
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), loading.page)
        assertEquals(paired.host, loading.host)

        val landing = idle.copy(home = home(), connection = AppFeature.State.Connection.Connected)
        val ready = screen(landing.copy(resonance = idle.resonance.copy(landing = Landing.Pairing(minimumMet = false, homeReady = true))))
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), ready.page)
        assertEquals(paired.host, ready.host)
        val connected = screen(landing.copy(resonance = idle.resonance.copy(landing = Landing.Connected)))
        assertEquals(ResonanceScreen.Page.Connected, connected.page)
        assertEquals(paired.friendlyName, connected.computerName)
        assertEquals(paired.host, connected.host)
    }

    @Test
    fun resonanceScreenTitlesEachFailure() {
        val idle = showing()
        val pair = screen(idle.copy(connection = AppFeature.State.Connection.Failed("Expired", phase = AppFeature.FailureContext.Phase.Pair)))
        assertEquals(ResonanceScreen.Page.Failure, pair.page)
        assertEquals("Couldn’t Pair", pair.failureTitle)
        assertEquals("Expired", pair.failureMessage)
        assertTrue(pair.canCopyErrorReport)

        val context = AppFeature.FailureContext.of(paired, AppFeature.FailureContext.Phase.Connect, 1, emptyList())
        val connect = screen(idle.copy(connection = AppFeature.State.Connection.Failed("Refused", context = context)))
        assertEquals("Couldn’t Connect to ${context.friendlyName}", connect.failureTitle)
        val unnamed = screen(idle.copy(connection = AppFeature.State.Connection.Failed("Refused")))
        assertEquals("Couldn’t Connect to Server", unnamed.failureTitle)
        val sessions = screen(idle.copy(connection = AppFeature.State.Connection.Failed("Gone", phase = AppFeature.FailureContext.Phase.LoadSessions)))
        assertEquals("Couldn’t Load Sessions", sessions.failureTitle)

        val pairingError = screen(idle.copy(pairingError = "Not a pairing code"))
        assertEquals(ResonanceScreen.Page.Failure, pairingError.page)
        assertEquals("Couldn’t Pair", pairingError.failureTitle)
        assertEquals("Not a pairing code", pairingError.failureMessage)
        assertFalse(pairingError.canCopyErrorReport)
    }

    @Test
    fun resonanceScreenCarriesTheDeepLinkAndTheSheet() {
        val decoded = OpenCodePairingLink.decode(link)!!
        val pending = AppFeature.PendingPairing(id = "deep-1", link = decoded)
        val state = showing().copy(
            pendingPairing = pending,
            serverURL = link,
            pasteError = "Nothing to paste",
            resonance = ResonanceFeature.State(isShowing = true, isManualOpen = true, linkPasted = true, manualProblem = "Why", lockedCode = link),
        )
        val screen = screen(state)
        assertEquals(ResonanceScreen.DeepLink(id = "deep-1", title = pending.title, message = pending.message), screen.deepLink)
        assertEquals(decoded.name ?: decoded.server.friendlyName, screen.namePrompt)
        assertTrue(screen.isManualOpen && screen.linkPasted && screen.isLocked)
        assertEquals("Why", screen.manualProblem)
        assertEquals("Nothing to paste", screen.scanProblem)
    }

    // MARK: Requests

    @Test
    fun resonanceScanOpensTheRealScanner() = runTest {
        val store = resonanceStore(showing())
        store.exhaustive = false
        store.send(request(Request.Scan))
        assertTrue(store.state.isScanningPairingCode)
        assertEquals(ResonanceScreen.Page.Scan, screen(store.state).page)
        store.send(request(Request.CancelScan))
        assertFalse(store.state.isScanningPairingCode)
        assertEquals(ResonanceScreen.Page.Onboarding, screen(store.state).page)
        store.finish()
    }

    @Test
    fun resonanceSheetPastesAndSaysWhyALinkCantConnect() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val store = resonanceStore(showing().copy(serverURL = "not a link"), haptics = haptics)
        store.send(resonance(ResonanceFeature.Action.ConnectTapped))
        store.receive(request(Request.Connect)) {
            it.copy(resonance = it.resonance.copy(manualProblem = localized(SettingsR.string.settings_resonance_link_problem)))
        }
        store.send(request(Request.PasteLink(link))) { it.copy(serverURL = link) }
        store.finish()
        assertEquals(listOf(Haptic.error), haptics.value)
    }

    /** A header that can't be sent holds an address back, not a pairing link. */
    @Test
    fun resonanceSheetHoldsConnectForABadHeaderOnlyWithAnAddress() = runTest {
        val link = showing().copy(headers = listOf(OpenCodeServer.Header("bad name", "1"))).let {
            it.copy(resonance = it.resonance.copy(isManualOpen = true))
        }
        assertEquals(true, screen(link).isConnectEnabled)
        val address = link.copy(resonance = link.resonance.copy(manualMethod = ResonanceFeature.ManualMethod.address))
        assertEquals(false, screen(address).isConnectEnabled)
        assertEquals(true, screen(address.copy(headers = listOf(OpenCodeServer.Header("CF-Access-Client-Id", "1")))).isConnectEnabled)
    }

    /** The sheet's address didn't answer: the sheet stays open with what was typed and says why. */
    @Test
    fun resonanceManualAddressFailureStaysInTheSheet() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val address = "10.0.10.26:4196"
        val open = showing().copy(serverURL = address).let { it.copy(resonance = it.resonance.copy(isManualOpen = true)) }
        val store = resonanceStore(open, openCode = client(health = { throw OpenCodeClientError("Refused") }), haptics = haptics)
        store.exhaustive = false
        store.send(request(Request.Connect))
        assertTrue(store.state.resonance.manualAttempt)
        store.receive(resonance(ResonanceFeature.Action.PairingBegan))
        // Connecting shows on the sheet's button, over the page it opened from.
        assertTrue(store.state.resonance.isManualOpen)
        assertEquals(ResonanceScreen.Page.Onboarding, screen(store.state).page)
        assertNotNull(screen(store.state).manualProgress)
        store.receive(resonance(ResonanceFeature.Action.PairingEnded))
        assertTrue(store.state.resonance.isManualOpen)
        assertFalse(store.state.isEditingServer)
        assertEquals(ResonanceFeature.ManualMethod.address, store.state.resonance.manualMethod)
        assertNotNull(store.state.resonance.manualProblem)
        assertEquals(store.state.resonance.manualProblem, screen(store.state).manualProblem)
        assertNull(screen(store.state).manualProgress)
        assertTrue(screen(store.state).isConnectEnabled)
        assertTrue(store.state.serverURL.contains(address))
        assertFalse(store.state.resonance.manualAttempt)
        assertEquals(Landing.None, store.state.resonance.landing)
        assertEquals(Haptic.tap, haptics.value.first())
        effects.skipInFlightEffects()
    }

    @Test
    fun resonanceSheetSaysWhatAnAddressNeeds() = runTest {
        val open = showing().copy(serverURL = "not an address").let {
            it.copy(resonance = it.resonance.copy(isManualOpen = true, manualMethod = ResonanceFeature.ManualMethod.address))
        }
        val store = resonanceStore(open)
        store.send(request(Request.Connect)) {
            it.copy(resonance = it.resonance.copy(manualProblem = "Enter a valid HTTP or HTTPS server address."))
        }
        store.finish()
    }

    @Test
    fun resonanceTryAgainRedeemsTheSameLinkAgain() = runTest {
        val redeems = Locked(0)
        val store = resonanceStore(
            showing(),
            openCode = client(redeem = {
                redeems.update { it + 1 }
                if (redeems.value == 1) throw OpenCodeClientError("Expired")
                paired
            }),
        )
        store.exhaustive = false
        store.send(request(Request.Scanned(link)))
        store.receiveCase<AppFeature.Action.PairingRedeemed>()
        assertEquals(AppFeature.FailureContext.Phase.Pair, store.state.errorPhase)
        assertEquals(ResonanceScreen.Page.Failure, screen(store.state).page)
        assertNotNull(store.state.resonance.retryLink)
        store.send(resonance(ResonanceFeature.Action.TryAgainTapped))
        store.receiveCase<AppFeature.Action.HomeResponse>()
        assertNotNull(store.state.home)
        assertEquals(2, redeems.value)
        effects.skipInFlightEffects()
    }

    @Test
    fun resonanceTryAgainReconnectsAsTheSamePairing() = runTest {
        val probes = Locked(0)
        val store = resonanceStore(
            showing(),
            openCode = client(health = {
                probes.update { it + 1 }
                if (probes.value == 1) throw OpenCodeClientError("Refused")
            }),
        )
        store.exhaustive = false
        store.send(request(Request.Scanned(link)))
        store.receiveCase<AppFeature.Action.HealthResponse>()
        assertEquals(AppFeature.FailureContext.Phase.Connect, store.state.errorPhase)
        assertEquals(PairingArrival.firstComputer, store.state.resonanceRetryArrival)
        store.send(resonance(ResonanceFeature.Action.TryAgainTapped))
        store.receive(request(Request.TryAgain))
        assertEquals(PairingArrival.firstComputer, store.state.connectionAttempt?.pairing)
        store.receiveCase<AppFeature.Action.HomeResponse>()
        assertNotNull(store.state.home)
        effects.skipInFlightEffects()
    }

    @Test
    fun resonanceCancelPairingGoesBackToTheOnboarding() = runTest {
        val haptics = Locked<List<Haptic>>(emptyList())
        val store = resonanceStore(showing(), openCode = client(health = { awaitCancellation() }), haptics = haptics)
        store.exhaustive = false
        store.send(request(Request.Scanned(link)))
        store.receiveCase<AppFeature.Action.PairingRedeemed>()
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.connecting), screen(store.state).page)
        store.send(resonance(ResonanceFeature.Action.CancelPairingTapped))
        store.receive(resonance(ResonanceFeature.Action.PairingEnded))
        assertEquals(Landing.None, store.state.resonance.landing)
        assertNull(store.state.resonance.retryLink)
        assertNull(store.state.resonanceRetryArrival)
        assertEquals(ResonanceScreen.Page.Onboarding, screen(store.state).page)
        assertEquals(listOf(Haptic.cancel), haptics.value)
        effects.skipInFlightEffects()
    }

    /**
     * Android 17's local network access: Pairing stays up while the system asks, and a denial
     * lands on the failure page with the way to turn it on.
     */
    @Test
    fun resonanceLocalNetworkDenialLandsOnTheFailurePage() = runTest {
        val denied = LocalNetworkPermission(isGranted = { false }, openSettings = {})
        val clock = TestClock()
        val store = resonanceStore(
            showing(),
            clock = clock,
            openCode = client(redeem = { throw OpenCodeClientError("Timed out") }),
            localNetwork = denied,
        )
        store.exhaustive = false
        store.send(request(Request.Scanned(link)))
        assertEquals(ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.redeeming), screen(store.state).page)
        store.receiveCase<AppFeature.Action.PairingRedeemed>()
        store.receive(resonance(ResonanceFeature.Action.PairingFailed))
        assertEquals(
            "A failure inside Pairing's beat waits for it",
            ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.redeeming),
            screen(store.state).page,
        )
        clock.advance(ResonanceTunables.failureMinimum.value.seconds)
        store.receive(resonance(ResonanceFeature.Action.FailureBeatElapsed))
        val failure = screen(store.state)
        assertEquals(ResonanceScreen.Page.Failure, failure.page)
        assertEquals(LocalNetworkPermission.DENIED_MESSAGE, failure.failureMessage)
        assertTrue(store.state.errorNeedsLocalNetwork)
        assertEquals(Landing.None, store.state.resonance.landing)
        effects.skipInFlightEffects()
    }

    @Test
    fun resonanceServerAddressAcceptsOnlyAHost() {
        assertTrue(isServerAddress("10.0.10.26:4196"))
        assertTrue(isServerAddress("https://studio.local"))
        assertTrue(isServerAddress("studio.tail1234.ts.net"))
        assertFalse(isServerAddress(""))
        assertFalse(isServerAddress("not a link"))
        assertFalse(isServerAddress("ftp://studio.local"))
    }
}
