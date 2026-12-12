package ai.opencode.feature.settings.onboarding

import ai.opencode.server.OpenCodeServer
import androidx.compose.ui.geometry.Offset

/**
 * What the Resonance onboarding shows, read from `AppFeature`'s real pairing state
 * (`AppFeature.State.resonanceScreen`): the view draws this and sends actions; it decides
 * nothing itself.
 */
/** What the Add Server sheet's fields hold. [headerProblem] is why its headers can't be sent, if they can't. */
data class ResonanceManualEntry(
    val link: String = "",
    val name: String = "",
    val username: String = "",
    val password: String = "",
    val headers: List<OpenCodeServer.Header> = emptyList(),
    val headerProblem: String? = null,
)

data class ResonanceScreen(
    val page: Page = Page.Onboarding,
    /** The Add Server sheet, over the onboarding page. */
    val isManualOpen: Boolean = false,
    val manualMethod: ResonanceFeature.ManualMethod = ResonanceFeature.ManualMethod.link,
    /** The sheet's connection in flight (“Connecting”), shown on its Connect button. */
    val manualProgress: String? = null,
    val deepLink: DeepLink? = null,
    val mode: ResonanceFeature.Mode = ResonanceFeature.Mode.desktop,
    /** The camera, once the scanner asked; null before. */
    val camera: CameraAccess? = null,
    /** A code was found: the viewfinder tightens before pairing starts. */
    val isLocked: Boolean = false,
    /** The computer's address as it reads (`dax-macbook.local`): pairing, connected, failure. */
    val host: String? = null,
    /** Connected: the computer's name (“Dax’s MacBook”). */
    val computerName: String? = null,
    /** Failure: its title (“Couldn’t Pair”) and its reason (Markdown: `code` spans). */
    val failureTitle: String? = null,
    val failureMessage: String? = null,
    /** Failure: a report exists to copy. */
    val canCopyErrorReport: Boolean = false,
    /** Why Paste Link didn't pair; shown in place of the scanner's hint. */
    val scanProblem: String? = null,
    /** The Add Server sheet's hint, when it says what's wrong (Markdown: `code` spans). */
    val manualProblem: String? = null,
    /** Paste in the sheet just filled the link: its button reads “Pasted”. */
    val linkPasted: Boolean = false,
    val isConnectEnabled: Boolean = false,
    /** The server name field's placeholder: the name the typed link suggests, or empty. */
    val namePrompt: String = "",
) {
    sealed interface Page {
        /** Pair with your computer: Desktop or CLI steps, Scan Code, Add Server Manually. */
        data object Onboarding : Page

        /** The scanner: a live camera, or no camera (denied or none). */
        data object Scan : Page

        /** A code was read or a link pasted: redeeming it, then connecting. */
        data class Pairing(val step: PairingStep) : Page

        /** The first computer answered and its sessions loaded: shown over the app for a beat. */
        data object Connected : Page

        /** Pairing or connecting failed. */
        data object Failure : Page
    }

    enum class PairingStep {
        /** Exchanging the one-time code for a token. */
        redeeming,

        /** Racing the computer's addresses. */
        connecting,

        /** Reading its sessions. */
        loadingSessions,
    }

    /** A pairing link that arrived on its own, waiting for Pair or Cancel. */
    data class DeepLink(val id: String, val title: String, val message: String)

    /** Over the camera, text and controls are white whatever the theme. */
    val isOverCamera: Boolean get() = page == Page.Scan && camera == CameraAccess.authorized

    /** The field's placement for what shows. */
    val fieldPage: ResonanceFieldPage
        get() {
            if (isManualOpen) return ResonanceFieldPage.manual
            return when (page) {
                Page.Onboarding -> ResonanceFieldPage.onboarding
                Page.Scan -> if (camera == CameraAccess.authorized) ResonanceFieldPage.scanLive else ResonanceFieldPage.scanNoCamera
                is Page.Pairing -> ResonanceFieldPage.pairing
                Page.Connected -> ResonanceFieldPage.connected
                Page.Failure -> ResonanceFieldPage.failure
            }
        }

    val fieldState: ResonanceFieldState
        get() = when (page) {
            Page.Onboarding, Page.Scan -> ResonanceFieldState.idle
            is Page.Pairing -> ResonanceFieldState.pairing
            Page.Connected -> ResonanceFieldState.connected
            Page.Failure -> ResonanceFieldState.error
        }

    /** How far pairing has come, for the field's lock (0 … 1). */
    val progress: Double
        get() = when (page) {
            is Page.Pairing -> when (page.step) {
                PairingStep.redeeming -> 0.25
                PairingStep.connecting -> 0.5
                PairingStep.loadingSessions -> 0.75
            }
            Page.Connected -> 1.0
            else -> 0.0
        }
}

/** The field's four states: their weights blend on a spring. */
enum class ResonanceFieldState { idle, pairing, connected, error }

/**
 * What the Resonance field draws, in the field view's dp (full screen, origin top left). Every
 * number is a spring target: the renderer glides toward it, so a change mid-flight keeps its
 * velocity.
 */
data class ResonanceFieldScene(
    val state: ResonanceFieldState = ResonanceFieldState.idle,
    /** The OpenCode mark's centre: the field's source. */
    val mark: Offset = Offset(195f, 262f),
    /** Where the field may live: its radius around the mark, its top and bottom edges. */
    val radius: Float = 262f,
    val maskTop: Float = 58f,
    val maskBottom: Float = 492f,
    /**
     * Over the live camera: only the needles draw, the mark hides, the source widens to the
     * viewfinder, waves travel inward, and the needles part around the viewfinder.
     */
    val isLive: Boolean = false,
    /** Pairing progress (0 … 1): the computer's wave locks onto the mark's as it grows. */
    val progress: Double = 0.0,
    /** The computer's wave, off the top corner, while pairing. */
    val showsComputer: Boolean = false,
    val highContrast: Boolean = false,
) {
    companion object {
        /**
         * The scene for a screen on this geometry. [measuredTextTop] is where the page's text
         * starts (null: the design's, bottom-anchored); [isAccessibilitySize] keeps the mark in
         * its band over flowing pages (the live camera's viewfinder keeps its place).
         */
        fun make(
            screen: ResonanceScreen,
            geometry: ResonanceGeometry,
            measuredTextTop: Float? = null,
            isAccessibilitySize: Boolean = false,
            highContrast: Boolean = false,
        ): ResonanceFieldScene {
            val placement =
                if (isAccessibilitySize && screen.fieldPage != ResonanceFieldPage.scanLive) geometry.accessiblePlacement
                else geometry.placement(screen.fieldPage, measuredTextTop)
            return ResonanceFieldScene(
                state = screen.fieldState,
                mark = Offset(geometry.midX, placement.markY),
                radius = placement.radius,
                maskTop = placement.maskTop,
                maskBottom = placement.maskBottom,
                isLive = screen.fieldPage == ResonanceFieldPage.scanLive,
                progress = screen.progress,
                showsComputer = screen.fieldState == ResonanceFieldState.pairing,
                highContrast = highContrast,
            )
        }
    }
}

/** Whether the scanner can use the camera. */
enum class CameraAccess {
    /** No camera on this device. */
    unavailable,
    notDetermined,
    authorized,
    denied,
}
