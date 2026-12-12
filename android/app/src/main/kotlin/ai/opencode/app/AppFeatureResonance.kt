package ai.opencode.app

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.strings.localized
import ai.opencode.feature.drawer.notices.AccessibilityAnnouncer
import ai.opencode.feature.settings.onboarding.ResonanceFeature
import ai.opencode.feature.settings.onboarding.ResonanceScreen
import ai.opencode.server.OpenCodePairingLink
import ai.opencode.server.friendlyName
import java.net.URI
import ai.opencode.feature.settings.R as SettingsR

/**
 * The first run's Resonance onboarding over the real pairing flow: its requests run the same scan,
 * paste, manual entry and deep link pairing as the rest of the app, and while its view is on screen
 * the flow's progress is mirrored into it ([ResonanceFeature.Landing]) so Pairing and Connected keep
 * their beats. Nothing here runs while the onboarding isn't showing.
 */
internal val AppFeature.resonanceRequests: Reducer<AppFeature.State, AppFeature.Action>
    get() = Reducer { state, action ->
        val resonance = (action as? AppFeature.Action.Resonance)?.action ?: return@Reducer Reduced(state)
        if (resonance == ResonanceFeature.Action.Appeared && state.savedServers.value.isEmpty()) {
            // It leads until this pairing lands, though the server is saved before its sessions load.
            return@Reducer Reduced(state.copy(resonance = state.resonance.copy(isFirstRun = true)))
        }
        if (resonance == ResonanceFeature.Action.LandingFinished) {
            return@Reducer Reduced(state.copy(resonanceRetryArrival = null))
        }
        val delegate = resonance as? ResonanceFeature.Action.Delegate ?: return@Reducer Reduced(state)
        resonanceRequest(delegate.request, state)
    }

private fun AppFeature.resonanceRequest(
    request: ResonanceFeature.Request,
    state: AppFeature.State,
): Reduced<AppFeature.State, AppFeature.Action> {
    when (request) {
        ResonanceFeature.Request.Scan -> {
            val opening = beginScanningPairingCode(state.copy(pasteError = null))
            return cancelConnection(opening)
        }

        ResonanceFeature.Request.CancelScan ->
            return cancelConnection(state.copy(isScanningPairingCode = false))

        is ResonanceFeature.Request.Scanned ->
            return pair(state, request.text, tap = false)

        ResonanceFeature.Request.OpenManual -> {
            // The form's fields as Add Server fills them (the last failed entry, or blank), without the full form.
            val opening = beginNewServer(state).copy(isEditingServer = false, resonanceRetryArrival = null)
            return cancelConnection(opening)
        }

        is ResonanceFeature.Request.PasteLink ->
            return Reduced(state.copy(serverURL = request.text))

        ResonanceFeature.Request.Connect -> return resonanceConnect(state)

        ResonanceFeature.Request.CancelPairing -> {
            // The sessions may have loaded inside Pairing's minimum beat; Cancel still wins.
            val cleared = state.copy(
                resonance = state.resonance.copy(manualAttempt = false, retryLink = null),
                resonanceRetryArrival = null,
                home = null,
            )
            val cancelled = cancelConnection(cleared)
            return Reduced(
                cancelled.state,
                Effect.merge(cancelled.effect, Effect.send(AppFeature.Action.Resonance(ResonanceFeature.Action.PairingEnded))),
            )
        }

        ResonanceFeature.Request.TryAgain -> {
            if (state.pairingError != null) return Reduced(state.copy(pairingError = null))
            return when (state.errorPhase) {
                AppFeature.FailureContext.Phase.Pair -> {
                    val link = state.resonance.retryLink
                        ?: return Reduced(state, Effect.send(AppFeature.Action.Resonance(ResonanceFeature.Action.ScanTapped)))
                    redeem(link, state)
                }
                AppFeature.FailureContext.Phase.Connect, AppFeature.FailureContext.Phase.LoadSessions ->
                    selectServer(state.server, state, pairing = state.resonanceRetryArrival)
                null -> Reduced(state)
            }
        }

        ResonanceFeature.Request.BackToOnboarding -> {
            val cleared = state.copy(
                pairingError = null,
                resonance = state.resonance.copy(manualAttempt = false, retryLink = null),
                resonanceRetryArrival = null,
            )
            return cancelConnection(cleared)
        }
    }
}

/**
 * The Add Server sheet's Connect: a pairing link pairs, an address connects with the sheet still
 * open, anything else says why.
 */
private fun AppFeature.resonanceConnect(state: AppFeature.State): Reduced<AppFeature.State, AppFeature.Action> {
    val typed = state.serverURL.trim()
    if (OpenCodePairingLink.decode(typed) != null) {
        // The sheet's name, when one was typed, names the paired computer.
        val name = state.serverName.trim()
        val closed = state.copy(resonance = state.resonance.copy(isManualOpen = false), serverURL = "")
        return pair(closed, typed, tap = true, naming = name.ifEmpty { null })
    }
    if (OpenCodePairingLink.isPairingEndpoint(typed)) {
        val closed = state.copy(resonance = state.resonance.copy(isManualOpen = false))
        return Reduced(closed, Effect.send(AppFeature.Action.ConnectButtonTapped))
    }
    val haptics = dependency(HapticsClient)
    if (!isServerAddress(typed)) {
        haptics.play(Haptic.error)
        val problem = when (state.resonance.manualMethod) {
            ResonanceFeature.ManualMethod.link -> localized(SettingsR.string.settings_resonance_link_problem)
            ResonanceFeature.ManualMethod.address -> localized(SettingsR.string.settings_resonance_address_problem)
        }
        return Reduced(state.copy(resonance = state.resonance.copy(manualProblem = problem)))
    }
    // An address: the sheet stays open, and a failure is its problem (`mirrorResonance`).
    haptics.play(Haptic.tap)
    val trying = state.copy(resonance = state.resonance.copy(manualProblem = null, manualAttempt = true))
    return Reduced(trying, Effect.send(AppFeature.Action.ConnectButtonTapped))
}

/**
 * Mirrors the pairing flow into the onboarding while it shows: a pairing or connection starting,
 * failing or being cancelled, and the computer's sessions loading under it.
 */
internal fun mirrorResonance(old: ResonanceFlow?, state: AppFeature.State): Reduced<AppFeature.State, AppFeature.Action> {
    val new = state.resonanceFlow
    if (old == null || new == null || old == new) return Reduced(state)
    val server = state.home?.server
    if (new.hasHome && !old.hasHome && server != null) {
        val next = state.copy(resonance = state.resonance.copy(manualAttempt = false))
        return Reduced(next, Effect.send(AppFeature.Action.Resonance(ResonanceFeature.Action.HomeLanded(server.friendlyName))))
    }
    if (new.isInProgress && !old.isInProgress) {
        if (state.resonance.landing != ResonanceFeature.Landing.None && new.hasHome) return Reduced(state)
        return Reduced(state, Effect.send(AppFeature.Action.Resonance(ResonanceFeature.Action.PairingBegan)))
    }
    if (old.isInProgress && !new.isInProgress && !new.hasHome) {
        if (new.isFailed && state.resonance.manualAttempt && state.resonance.isManualOpen) {
            // The sheet's address didn't connect: the sheet keeps its values and says why.
            val failed = state.resonance.copy(
                manualAttempt = false,
                manualMethod = ResonanceFeature.ManualMethod.address,
                manualProblem = state.errorMessage,
            )
            val cancelled = cancelConnection(state.copy(resonance = failed))
            val ended = Effect.send<AppFeature.Action>(AppFeature.Action.Resonance(ResonanceFeature.Action.PairingEnded))
            return Reduced(cancelled.state, Effect.merge(cancelled.effect, ended))
        }
        val ended = if (new.isFailed) ResonanceFeature.Action.PairingFailed else ResonanceFeature.Action.PairingEnded
        return Reduced(state, Effect.send(AppFeature.Action.Resonance(ended)))
    }
    return Reduced(state)
}

/** The onboarding's Connected page says who answered; the handshake haptic is the onboarding's own. */
internal fun announceResonanceLanding(connected: Boolean, state: AppFeature.State): Reduced<AppFeature.State, AppFeature.Action> {
    val name = state.resonance.landedName
    if (connected && name != null) {
        dependency(AccessibilityAnnouncer).announce(localized(R.string.app_pairing_connected_announcement, name), false)
    }
    return Reduced(state)
}

/** Text that can be tried as a server's address: one token, with or without a scheme, naming a host. */
internal fun isServerAddress(text: String): Boolean {
    if (text.isEmpty()) return false
    for (character in text) {
        if (character.isWhitespace()) return false
    }
    val uri = try {
        URI(AppFeature.withDefaultScheme(text))
    } catch (_: Exception) {
        return false
    }
    val scheme = uri.scheme?.lowercase()
    if (scheme != "http" && scheme != "https") return false
    val host = uri.host ?: uri.rawAuthority?.substringAfterLast('@')?.substringBefore(':')
    return !host.isNullOrEmpty()
}

/** What the pairing flow is doing, as the onboarding mirrors it. */
internal data class ResonanceFlow(
    val isInProgress: Boolean,
    val isFailed: Boolean,
    val hasHome: Boolean,
)

/**
 * The onboarding leads the app: no server yet, or this launch's first pairing is still on its way
 * in (its Pairing and Connected beats).
 */
internal val AppFeature.State.showsResonance: Boolean
    get() = resonance.landing != ResonanceFeature.Landing.None ||
        (home == null && (savedServers.value.isEmpty() || resonance.isFirstRun))

/** The flow as the onboarding mirrors it; null while it isn't showing. */
internal val AppFeature.State.resonanceFlow: ResonanceFlow?
    get() {
        if (!resonance.isShowing) return null
        val inProgress = when (connection) {
            AppFeature.State.Connection.Pairing, AppFeature.State.Connection.Connecting, is AppFeature.State.Connection.LoadingHome -> true
            else -> false
        }
        return ResonanceFlow(isInProgress = inProgress, isFailed = errorMessage != null, hasHome = home != null)
    }

/** What the onboarding shows, from the real flow. */
internal val AppFeature.State.resonanceScreen: ResonanceScreen
    get() {
        val typed = serverURL.trim()
        val link = OpenCodePairingLink.decode(typed)
        val namePrompt = when {
            link != null -> link.name ?: link.server.friendlyName
            !isServerAddress(typed) -> localized(R.string.app_resonance_name_prompt)
            else -> credentialNamePrompt
        }
        val pending = pendingPairing
        val screen = ResonanceScreen(
            mode = resonance.mode,
            camera = resonance.camera,
            isLocked = resonance.lockedCode != null,
            isManualOpen = resonance.isManualOpen,
            manualMethod = resonance.manualMethod,
            linkPasted = resonance.linkPasted,
            manualProblem = resonance.manualProblem,
            scanProblem = pasteError,
            // Always tappable: an empty or wrong link says why in the hint.
            isConnectEnabled = connectionProgressLabel == null &&
                (resonance.manualMethod == ResonanceFeature.ManualMethod.link || headerProblem == null),
            namePrompt = namePrompt,
            deepLink = pending?.let { ResonanceScreen.DeepLink(id = it.id, title = it.title, message = it.message) },
        )
        // The sheet's own attempt shows on its Connect button, over the page it opened from.
        if (resonance.isManualOpen && resonance.manualAttempt) return screen.copy(manualProgress = connectionProgressLabel)
        val landing = resonance.landing
        if (landing == ResonanceFeature.Landing.Connected) {
            return screen.copy(
                page = ResonanceScreen.Page.Connected,
                computerName = home?.server?.friendlyName,
                host = home?.server?.host,
            )
        }
        if (landing is ResonanceFeature.Landing.Pairing && landing.homeReady) {
            return screen.copy(page = ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), host = home?.server?.host)
        }
        if (landing is ResonanceFeature.Landing.Pairing && landing.failed) {
            val step = when (errorPhase) {
                AppFeature.FailureContext.Phase.Pair, null -> ResonanceScreen.PairingStep.redeeming
                AppFeature.FailureContext.Phase.Connect -> ResonanceScreen.PairingStep.connecting
                AppFeature.FailureContext.Phase.LoadSessions -> ResonanceScreen.PairingStep.loadingSessions
            }
            val tried = if (step == ResonanceScreen.PairingStep.redeeming) resonance.retryLink?.server else server
            return screen.copy(page = ResonanceScreen.Page.Pairing(step), host = tried?.host, isConnectEnabled = false)
        }
        return when (val connection = connection) {
            AppFeature.State.Connection.Pairing ->
                screen.copy(page = ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.redeeming), host = connectionAttempt?.server?.host)
            AppFeature.State.Connection.Connecting ->
                screen.copy(page = ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.connecting), host = connectionAttempt?.server?.host)
            is AppFeature.State.Connection.LoadingHome ->
                screen.copy(page = ResonanceScreen.Page.Pairing(ResonanceScreen.PairingStep.loadingSessions), host = connection.server.host)
            is AppFeature.State.Connection.Failed -> {
                val title = when (errorPhase) {
                    AppFeature.FailureContext.Phase.Pair, null -> localized(R.string.app_error_title_pair)
                    AppFeature.FailureContext.Phase.Connect -> localized(
                        R.string.app_resonance_title_connect,
                        connection.context?.friendlyName ?: localized(R.string.app_resonance_server_fallback_name),
                    )
                    AppFeature.FailureContext.Phase.LoadSessions -> localized(R.string.app_error_title_load_sessions)
                }
                screen.copy(
                    page = ResonanceScreen.Page.Failure,
                    failureTitle = title,
                    failureMessage = connection.message,
                    canCopyErrorReport = true,
                )
            }
            else -> {
                val error = pairingError
                when {
                    error != null -> screen.copy(
                        page = ResonanceScreen.Page.Failure,
                        failureTitle = localized(R.string.app_error_title_pair),
                        failureMessage = error,
                    )
                    isScanningPairingCode -> screen.copy(page = ResonanceScreen.Page.Scan)
                    else -> screen
                }
            }
        }
    }
