package ai.opencode.feature.settings.onboarding

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.PasteboardClient
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.store.cancellable
import ai.opencode.core.strings.localized
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.servers.CameraAuthorization
import ai.opencode.feature.settings.servers.ServerCameraClient
import ai.opencode.server.OpenCodePairingLink
import kotlin.time.Duration.Companion.seconds

/**
 * The first run's Resonance onboarding: pair with your computer by scanning its code, pasting its
 * link or adding it by hand, over the Resonance field. It holds only what the onboarding itself
 * owns (the Desktop/CLI choice, the camera's answer, a found code's lock, the sheet, the
 * landing's beats); every pairing and connection runs through `AppFeature`'s real flow, whose
 * state the view reads as `AppFeature.State.resonanceScreen`. `AppFeature` mirrors its flow into
 * this state only while the view is on screen ([State.isShowing]).
 */
class ResonanceFeature : Reducer<ResonanceFeature.State, ResonanceFeature.Action> {
    data class State(
        /**
         * The onboarding appeared with no saved server: it leads until its first pairing lands
         * and the connected beat has shown over the app.
         */
        val isFirstRun: Boolean = false,
        /** The view is on screen. */
        val isShowing: Boolean = false,
        val mode: Mode = Mode.desktop,
        /** The camera, once the scanner asked; null before. */
        val camera: CameraAccess? = null,
        /** A code the camera found, held while the viewfinder tightens. */
        val lockedCode: String? = null,
        /** The Add Server sheet. */
        val isManualOpen: Boolean = false,
        val manualMethod: ManualMethod = ManualMethod.link,
        /** The sheet's Paste just filled the link. */
        val linkPasted: Boolean = false,
        /** Why the sheet's link or address can't connect, shown in its hint. */
        val manualProblem: String? = null,
        /**
         * The connection in flight is the sheet's address: the sheet stays open while it
         * connects, and says why if it fails.
         */
        val manualAttempt: Boolean = false,
        /** The link the last pairing redeemed, for Try Again. */
        val retryLink: OpenCodePairingLink? = null,
        val landing: Landing = Landing.None,
        /** The computer the landing is for. */
        val landedName: String? = null,
    )

    /** Where OpenCode runs on the computer: which steps the page lists. */
    enum class Mode { desktop, cli }

    /** What the Add Server sheet asks for: a pairing link, or a server's address and how to sign in. */
    enum class ManualMethod { link, address }

    /**
     * The way in: Pairing shows for at least `pairingMinimum` however fast the computer answers,
     * then Connected for `connectedHold` over the app.
     */
    sealed interface Landing {
        data object None : Landing
        /** [failed] waits for [failureBeatMet], so a pairing that fails at once doesn't flash by. */
        data class Pairing(
            val minimumMet: Boolean,
            val homeReady: Boolean,
            val failureBeatMet: Boolean = false,
            val failed: Boolean = false,
        ) : Landing
        data object Connected : Landing
    }

    sealed interface Request {
        /** Open the scanner. */
        data object Scan : Request

        /** Leave the scanner for the onboarding. */
        data object CancelScan : Request

        /** The camera read this code; pair with it (the lock already answered with a haptic). */
        data class Scanned(val text: String) : Request

        /** Open the Add Server sheet: its fields blank, or the last failed entry. */
        data object OpenManual : Request

        /** Paste into the sheet's link field. */
        data class PasteLink(val text: String) : Request

        /** The sheet's Connect: pair with the link, or connect to the address. */
        data object Connect : Request

        /** Stop pairing and go back to the onboarding. */
        data object CancelPairing : Request

        /** The failure's Try Again. */
        data object TryAgain : Request

        /** The failure's Cancel: back to the onboarding. */
        data object BackToOnboarding : Request
    }

    sealed interface Action {
        data object Appeared : Action
        data object Disappeared : Action
        data class ModeTapped(val mode: Mode) : Action
        data object ScanTapped : Action
        data class CameraChecked(val access: CameraAccess) : Action
        data object CancelScanTapped : Action
        data object OpenSettingsTapped : Action

        /** The camera found a code. */
        data class CodeFound(val text: String) : Action
        data object LockHeld : Action
        data object AddManuallyTapped : Action
        data object ManualCancelTapped : Action
        data object ManualLinkEdited : Action
        data class ManualMethodTapped(val method: ManualMethod) : Action
        data object ManualPasteTapped : Action
        data object PastedLabelExpired : Action
        data object ConnectTapped : Action
        data object CancelPairingTapped : Action
        data object TryAgainTapped : Action
        data object FailureCancelTapped : Action

        /** From `AppFeature`: a pairing or connection started while the onboarding shows. */
        data object PairingBegan : Action
        data object PairingMinimumElapsed : Action
        data object FailureBeatElapsed : Action

        /** From `AppFeature`: the pairing or connection failed. */
        data object PairingFailed : Action

        /** From `AppFeature`: the computer's sessions loaded; the app is ready under the onboarding. */
        data class HomeLanded(val name: String) : Action

        /** From `AppFeature`: the pairing failed or was cancelled. */
        data object PairingEnded : Action
        data object LandingFinished : Action
        data class Delegate(val request: Request) : Action
    }

    enum class CancelID { Lock, Pasted, Landing, Camera }

    override fun reduce(state: State, action: Action): Reduced<State, Action> = when (action) {
        Action.Appeared -> Reduced(state.copy(isShowing = true))

        // Nothing it held carries on unseen: a lock can't pair, a landing can't withhold the app.
        Action.Disappeared -> Reduced(
            state.copy(
                isShowing = false,
                isFirstRun = false,
                lockedCode = null,
                isManualOpen = false,
                landing = Landing.None,
                landedName = null,
            ),
            Effect.cancel(listOf(CancelID.Lock, CancelID.Pasted, CancelID.Camera, CancelID.Landing)),
        )

        is Action.ModeTapped ->
            if (action.mode == state.mode) {
                Reduced(state)
            } else {
                dependency(HapticsClient).play(Haptic.selection)
                Reduced(state.copy(mode = action.mode))
            }

        Action.ScanTapped -> {
            val camera = dependency(ServerCameraClient)
            val access = camera.access()
            val open: Effect<Action> = Effect.send(Action.Delegate(Request.Scan))
            val next = state.copy(camera = access, lockedCode = null)
            if (access != CameraAccess.notDetermined) {
                Reduced(next, open)
            } else {
                Reduced(
                    next,
                    Effect.merge(
                        open,
                        Effect.run<Action> { send ->
                            val granted = camera.authorize()
                            send(Action.CameraChecked(if (granted) CameraAccess.authorized else CameraAccess.denied))
                        }.cancellable(CancelID.Camera, cancelInFlight = true),
                    ),
                )
            }
        }

        is Action.CameraChecked -> Reduced(state.copy(camera = action.access))

        Action.CancelScanTapped -> Reduced(
            state.copy(lockedCode = null),
            Effect.merge(
                Effect.cancel(listOf(CancelID.Lock, CancelID.Camera)),
                Effect.send(Action.Delegate(Request.CancelScan)),
            ),
        )

        Action.OpenSettingsTapped -> {
            val camera = dependency(ServerCameraClient)
            Reduced(state, Effect.run { camera.openSettings() })
        }

        // One code per scan: a QR in frame reports itself many times a second.
        is Action.CodeFound ->
            if (state.lockedCode != null || state.landing != Landing.None || action.text.isBlank()) {
                Reduced(state)
            } else {
                dependency(HapticsClient).play(Haptic.confirm)
                Reduced(
                    state.copy(lockedCode = action.text),
                    after(ResonanceTunables.lockHold.value, Action.LockHeld).cancellable(CancelID.Lock, cancelInFlight = true),
                )
            }

        Action.LockHeld -> {
            val code = state.lockedCode
            if (code == null) Reduced(state)
            else Reduced(state.copy(lockedCode = null), Effect.send(Action.Delegate(Request.Scanned(code))))
        }

        Action.AddManuallyTapped -> Reduced(
            state.copy(isManualOpen = true, manualMethod = ManualMethod.link, manualProblem = null, linkPasted = false),
            Effect.send(Action.Delegate(Request.OpenManual)),
        )

        // Cancel also stops the sheet's own connection.
        Action.ManualCancelTapped -> Reduced(
            state.copy(isManualOpen = false, manualProblem = null),
            if (state.manualAttempt) {
                Effect.merge(Effect.cancel(CancelID.Pasted), Effect.send(Action.Delegate(Request.CancelPairing)))
            } else {
                Effect.cancel(CancelID.Pasted)
            },
        )

        is Action.ManualMethodTapped ->
            if (action.method == state.manualMethod) {
                Reduced(state)
            } else {
                dependency(HapticsClient).play(Haptic.selection)
                Reduced(state.copy(manualMethod = action.method, manualProblem = null))
            }

        Action.ManualLinkEdited ->
            if (state.manualProblem == null) Reduced(state) else Reduced(state.copy(manualProblem = null))

        Action.ManualPasteTapped -> {
            val text = dependency(PasteboardClient).string().orEmpty().trim()
            if (text.isEmpty()) {
                dependency(HapticsClient).play(Haptic.error)
                Reduced(state.copy(manualProblem = localized(R.string.settings_resonance_clipboard_empty)))
            } else {
                dependency(HapticsClient).play(Haptic.tap)
                Reduced(
                    state.copy(manualProblem = null, linkPasted = true),
                    Effect.merge(
                        Effect.send(Action.Delegate(Request.PasteLink(text))),
                        after(ResonanceTunables.pastedHold.value, Action.PastedLabelExpired)
                            .cancellable(CancelID.Pasted, cancelInFlight = true),
                    ),
                )
            }
        }

        Action.PastedLabelExpired -> Reduced(state.copy(linkPasted = false))

        Action.ConnectTapped -> Reduced(state, Effect.send(Action.Delegate(Request.Connect)))

        Action.CancelPairingTapped -> {
            dependency(HapticsClient).play(Haptic.cancel)
            Reduced(state, Effect.send(Action.Delegate(Request.CancelPairing)))
        }

        Action.TryAgainTapped -> {
            dependency(HapticsClient).play(Haptic.tap)
            Reduced(state, Effect.send(Action.Delegate(Request.TryAgain)))
        }

        Action.FailureCancelTapped -> Reduced(state, Effect.send(Action.Delegate(Request.BackToOnboarding)))

        // A deep link can start it over the sheet or a code's lock: Pairing replaces both.
        Action.PairingBegan -> Reduced(
            state.copy(
                landing = Landing.Pairing(minimumMet = false, homeReady = false),
                landedName = null,
                isManualOpen = state.isManualOpen && state.manualAttempt,
                manualProblem = null,
                lockedCode = null,
            ),
            Effect.merge(
                Effect.cancel(listOf(CancelID.Lock, CancelID.Pasted, CancelID.Camera)),
                Effect.merge(
                    after(ResonanceTunables.failureMinimum.value, Action.FailureBeatElapsed),
                    after(ResonanceTunables.pairingMinimum.value, Action.PairingMinimumElapsed),
                ).cancellable(CancelID.Landing, cancelInFlight = true),
            ),
        )

        Action.FailureBeatElapsed -> {
            val landing = state.landing
            if (landing !is Landing.Pairing) Reduced(state)
            else if (landing.failed) Reduced(state.copy(landing = Landing.None, landedName = null), Effect.cancel(CancelID.Landing))
            else Reduced(state.copy(landing = landing.copy(failureBeatMet = true)))
        }

        Action.PairingFailed -> {
            val landing = state.landing
            if (landing !is Landing.Pairing) Reduced(state)
            else if (landing.failureBeatMet) Reduced(state.copy(landing = Landing.None, landedName = null), Effect.cancel(CancelID.Landing))
            else Reduced(state.copy(landing = landing.copy(failed = true)))
        }

        Action.PairingMinimumElapsed -> {
            val landing = state.landing
            if (landing !is Landing.Pairing) Reduced(state)
            else if (landing.homeReady) connect(state)
            else Reduced(state.copy(landing = landing.copy(minimumMet = true)))
        }

        is Action.HomeLanded -> {
            val landing = state.landing
            if (landing !is Landing.Pairing) {
                Reduced(state)
            } else {
                val next = state.copy(landing = landing.copy(homeReady = true), landedName = action.name, isManualOpen = false)
                // The sheet showed its own progress, so Pairing doesn't follow it.
                if (landing.minimumMet || state.isManualOpen) connect(next) else Reduced(next)
            }
        }

        Action.PairingEnded ->
            if (state.landing == Landing.None) Reduced(state)
            else Reduced(state.copy(landing = Landing.None, landedName = null), Effect.cancel(CancelID.Landing))

        Action.LandingFinished -> Reduced(
            state.copy(
                landing = Landing.None,
                landedName = null,
                isFirstRun = false,
                retryLink = null,
                manualAttempt = false,
            ),
        )

        is Action.Delegate -> Reduced(state)
    }

    /** Connected appears: the handshake, then the app after `connectedHold`. */
    private fun connect(state: State): Reduced<State, Action> {
        dependency(HapticsClient).play(Haptic.success)
        return Reduced(
            state.copy(landing = Landing.Connected),
            after(ResonanceTunables.connectedHold.value, Action.LandingFinished)
                .cancellable(CancelID.Landing, cancelInFlight = true),
        )
    }

    private fun after(seconds: Double, action: Action): Effect<Action> {
        val clock = dependency(Clock)
        return Effect.run { send ->
            clock.sleep(seconds.seconds)
            send(action)
        }
    }
}

/** The scanner's camera, as the onboarding reads it. */
internal fun ServerCameraClient.access(): CameraAccess =
    if (!isAvailable()) {
        CameraAccess.unavailable
    } else {
        when (authorization()) {
            CameraAuthorization.notDetermined -> CameraAccess.notDetermined
            CameraAuthorization.authorized -> CameraAccess.authorized
            CameraAuthorization.denied -> CameraAccess.denied
        }
    }
