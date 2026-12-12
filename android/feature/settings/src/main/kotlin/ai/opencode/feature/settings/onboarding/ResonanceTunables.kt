package ai.opencode.feature.settings.onboarding

import ai.opencode.core.tuning.Tunable
import ai.opencode.core.tuning.TunableSpring
import ai.opencode.core.tuning.TuningContext
import ai.opencode.core.tuning.TuningStore
import androidx.compose.ui.graphics.Color
import kotlin.math.max
import kotlin.math.min

/** The Resonance onboarding's values to judge on a phone. */
object ResonanceTunables {
    val lockHold = Tunable("resonance.scan.lockHold", "Lock before pairing (s)", default = 0.42, range = 0.0..1.5, step = 0.02)
    /** Pairing shows at least this long, however fast the computer answers, so the lock reads. */
    val pairingMinimum = Tunable("resonance.pairing.minimum", "Pairing at least (s)", default = 2.4, range = 0.0..6.0, step = 0.1)
    /** Pairing shows at least this long before a failure replaces it. */
    val failureMinimum = Tunable("resonance.pairing.failureMinimum", "Pairing before a failure (s)", default = 1.2, range = 0.0..3.0, step = 0.1)
    val connectedHold = Tunable("resonance.connected.hold", "Connected before the app (s)", default = 1.5, range = 0.4..5.0, step = 0.1)
    val copiedHold = Tunable("resonance.copy.hold", "Copied check (s)", default = 1.6, range = 0.4..4.0, step = 0.1)
    val pastedHold = Tunable("resonance.paste.hold", "Pasted label (s)", default = 1.4, range = 0.4..4.0, step = 0.1)
    /** How far the pairing field creeps toward the next step while it waits (0 … 1 of a step). */
    val progressCreep = Tunable("resonance.field.creep", "Pairing creep", default = 0.2, range = 0.0..0.5, step = 0.01)

    val crossGap = Tunable("resonance.haptics.crossGap", "Grain gap (s)", default = 0.035, range = 0.01..0.2, step = 0.005)

    /** The mark, the mask, the theme and the overlays gliding. */
    val glide = TunableSpring("resonance.field.glide", "Field glide", duration = 0.66, bounce = 0.0)
    /** The state weights: idle, pairing, connected and error blending. */
    val blend = TunableSpring("resonance.field.blend", "State blend", duration = 0.57, bounce = 0.27)
    /** Pairing progress: how fast the computer's wave locks on. */
    val lock = TunableSpring("resonance.field.lock", "Pairing lock", duration = 0.81, bounce = 0.0)
    /** A finger pressing the field. */
    val press = TunableSpring("resonance.field.press", "Finger press", duration = 0.70, bounce = 0.05)
    val thumb = TunableSpring("resonance.segment.thumb", "Segment thumb", duration = 0.55, bounce = 0.22)
    val enter = TunableSpring("resonance.page.enter", "Page enter", duration = 0.7, bounce = 0.0)
    val exit = TunableSpring("resonance.page.exit", "Page exit", duration = 0.4, bounce = 0.0)
    /** The steps swapping between Desktop and CLI. */
    val steps = TunableSpring("resonance.steps.swap", "Steps swap", duration = 0.55, bounce = 0.0)

    /** Lists every knob up front: the field reads most of them only mid-frame. */
    fun register() {
        val store = TuningStore.shared
        store.register(lockHold, pairingMinimum, failureMinimum, connectedHold, copiedHold, pastedHold, progressCreep, crossGap)
        for (spring in listOf(glide, blend, lock, press, thumb, enter, exit, steps)) store.register(spring)
    }
}

val TuningContext.Companion.resonance: TuningContext get() = TuningContext("resonance", label = "Onboarding")

/** The onboarding's colours, one set per theme, in sRGB. */
data class ResonancePalette(
    val canvas: Color,
    val fg: Color,
    val fg2: Color,
    val fg3: Color,
    val hair: Color,
    val sep: Color,
    val track: Color,
    val thumb: Color,
    val well: Color,
    val ctaBackground: Color,
    val ctaForeground: Color,
    val sheet: Color,
    val group: Color,
    val scrim: Color,
    /** The fill of floating controls. */
    val glass: Color,
    val ember: Color,
    /** A hint that says what's wrong. */
    val problem: Color,
) {
    /** Over the live camera: white text whatever the theme. */
    fun overCamera(increasedContrast: Boolean = false): ResonancePalette = copy(
        fg = Color.White,
        fg2 = Color.White.copy(alpha = if (increasedContrast) 0.85f else 0.72f),
        fg3 = Color.White.copy(alpha = if (increasedContrast) 0.65f else 0.44f),
        glass = Color(60, 60, 64).copy(alpha = 0.55f),
    )

    companion object {
        fun make(dark: Boolean, increasedContrast: Boolean = false): ResonancePalette {
            val lift = increasedContrast
            if (dark) {
                return ResonancePalette(
                    canvas = Color.Black,
                    fg = Color(0xFFF7F7F8),
                    fg2 = Color(235, 235, 245).copy(alpha = if (lift) 0.8f else 0.62f),
                    fg3 = Color(235, 235, 245).copy(alpha = if (lift) 0.6f else 0.34f),
                    hair = Color.White.copy(alpha = if (lift) 0.3f else 0.14f),
                    sep = Color.White.copy(alpha = if (lift) 0.2f else 0.08f),
                    track = Color(118, 118, 128).copy(alpha = 0.22f),
                    thumb = Color.White.copy(alpha = 0.15f),
                    well = Color.White.copy(alpha = 0.045f),
                    ctaBackground = Color.White,
                    ctaForeground = Color(0xFF0A0A0C),
                    sheet = Color(0xFF1C1C1E),
                    group = Color(118, 118, 128).copy(alpha = 0.18f),
                    scrim = Color.Black.copy(alpha = 0.5f),
                    glass = Color(38, 38, 41).copy(alpha = 0.78f),
                    ember = Color(0xFFEE6A40),
                    problem = Color(0xFFF59E0B),
                )
            }
            return ResonancePalette(
                canvas = Color(0xFFF6F6F4),
                fg = Color(0xFF111113),
                fg2 = Color(17, 17, 19).copy(alpha = if (lift) 0.8f else 0.62f),
                fg3 = Color(17, 17, 19).copy(alpha = if (lift) 0.6f else 0.38f),
                hair = Color.Black.copy(alpha = if (lift) 0.32f else 0.16f),
                sep = Color.Black.copy(alpha = if (lift) 0.2f else 0.08f),
                track = Color(118, 118, 128).copy(alpha = 0.14f),
                thumb = Color.White,
                well = Color.Black.copy(alpha = 0.035f),
                ctaBackground = Color(0xFF111113),
                ctaForeground = Color.White,
                sheet = Color(0xFFF2F2F4),
                group = Color.White,
                scrim = Color.Black.copy(alpha = 0.22f),
                glass = Color(250, 250, 250).copy(alpha = 0.8f),
                ember = Color(0xFFBD4321),
                problem = Color(0xFFF59E0B),
            )
        }
    }
}

/**
 * Where things sit, in dp. The design is one 390 × 844 screen with absolute positions; on any
 * other screen, everything from a page's text down keeps its distance from the bottom, and the
 * mark and its field scale between the top edge and that text. At 390 × 844 this returns the
 * design's numbers.
 */
data class ResonanceGeometry(val width: Float, val height: Float, val safeTop: Float) {
    /** Where the field may begin: under the status bar. */
    val top: Float get() = max(DESIGN_TOP, safeTop + 4f)

    /** Bottom-anchored offset: a design y below the mark lands this much lower. */
    val dy: Float get() = height - DESIGN_HEIGHT

    /** The mark's centre x: the screen's middle. */
    val midX: Float get() = width / 2f

    /** A design y for text or controls: same distance from the bottom. */
    fun bottomAnchored(designY: Float): Float = designY + dy

    /**
     * One page's field placement: the mark's centre y, the field's radius and edges, and the top
     * of the text the field must clear.
     */
    data class Placement(val markY: Float, val radius: Float, val maskTop: Float, val maskBottom: Float, val textTop: Float)

    /** The field's placement while the pages flow under large font scales. */
    val accessiblePlacement: Placement
        get() = Placement(
            markY = top + 64f,
            radius = 160f,
            maskTop = top,
            maskBottom = top + ACCESSIBLE_BAND,
            textTop = top + ACCESSIBLE_BAND,
        )

    /**
     * The placement on this screen. [measuredTextTop] is where the page's text actually starts
     * (a larger font scale pushes it up); null uses the design's, bottom-anchored.
     */
    fun placement(page: ResonanceFieldPage, measuredTextTop: Float? = null): Placement {
        val d = design(page)
        val textTop = measuredTextTop ?: bottomAnchored(d.textTop)
        val span = max(1f, d.textTop - DESIGN_TOP)
        val scale = max(0.4f, (textTop - top) / span)
        return Placement(
            markY = top + (d.markY - DESIGN_TOP) * scale,
            radius = d.radius * min(1.15f, scale),
            maskTop = top + (d.maskTop - DESIGN_TOP),
            maskBottom = d.maskBottom + (textTop - d.textTop),
            textTop = textTop,
        )
    }

    companion object {
        const val DESIGN_HEIGHT = 844f

        /** The design's top edge of the field. */
        const val DESIGN_TOP = 58f

        /** The OpenCode mark's module: the mark is 4 × 5 of them. */
        const val MARK_UNIT = 18f

        /** Under large font scales the mark keeps this band at the top to itself. */
        const val ACCESSIBLE_BAND = 132f

        /** The field's design placement for each page. */
        fun design(page: ResonanceFieldPage): Placement = when (page) {
            ResonanceFieldPage.onboarding -> Placement(markY = 262f, radius = 262f, maskTop = 58f, maskBottom = 492f, textTop = 491f)
            ResonanceFieldPage.scanLive -> Placement(markY = 392f, radius = 222f, maskTop = 104f, maskBottom = 720f, textTop = 580f)
            ResonanceFieldPage.scanNoCamera -> Placement(markY = 262f, radius = 220f, maskTop = 58f, maskBottom = 446f, textTop = 452f)
            ResonanceFieldPage.pairing -> Placement(markY = 300f, radius = 320f, maskTop = 58f, maskBottom = 566f, textTop = 578f)
            ResonanceFieldPage.connected -> Placement(markY = 312f, radius = 330f, maskTop = 58f, maskBottom = 578f, textTop = 590f)
            ResonanceFieldPage.failure -> Placement(markY = 276f, radius = 270f, maskTop = 58f, maskBottom = 516f, textTop = 524f)
            ResonanceFieldPage.manual -> Placement(markY = 206f, radius = 188f, maskTop = 58f, maskBottom = 360f, textTop = 372f)
        }
    }
}

/** Which page's placement the field takes, with the scanner split by whether a camera feed shows. */
enum class ResonanceFieldPage { onboarding, scanLive, scanNoCamera, pairing, connected, failure, manual }
