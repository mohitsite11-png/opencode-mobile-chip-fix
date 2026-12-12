package ai.opencode.core.haptics

import kotlin.math.roundToInt

/** One short primitive the field plays: a soft [Kind.low] tick or a crisper [Kind.fine] one, at a quantised level. */
object FieldGrain {
    enum class Kind { low, fine }

    const val LEVELS = 9

    fun level(scale: Double): Int = (scale.coerceIn(0.0, 1.0) * (LEVELS - 1)).roundToInt()

    fun scale(level: Int): Float = level.coerceIn(0, LEVELS - 1).toFloat() / (LEVELS - 1)
}

/**
 * The field's feel as single primitives: a soft tick as the finger lands, a fine tick per crest
 * crossed (never closer than [MIN_GAP_NANOS]) and a soft one as a drag lifts. Prepare and drag
 * speed play nothing, so it never buzzes.
 */
internal class LiveFieldHaptics(
    private val grain: (FieldGrain.Kind, Int) -> Unit,
    private val nanoTime: () -> Long = System::nanoTime,
) {
    private var lastGrain = Long.MIN_VALUE

    fun play(event: FieldHapticEvent) {
        when (event) {
            FieldHapticEvent.Prepare, is FieldHapticEvent.Drag -> Unit
            is FieldHapticEvent.TouchDown -> emit(FieldGrain.Kind.low, 0.5 + 0.5 * event.strength, gated = false)
            is FieldHapticEvent.Crossed -> emit(FieldGrain.Kind.fine, 0.3 + 0.5 * event.strength, gated = true)
            is FieldHapticEvent.Lift -> if (event.moved) emit(FieldGrain.Kind.low, 0.58, gated = true)
        }
    }

    private fun emit(kind: FieldGrain.Kind, scale: Double, gated: Boolean) {
        val now = nanoTime()
        if (gated && lastGrain != Long.MIN_VALUE && now - lastGrain < MIN_GAP_NANOS) return
        lastGrain = now
        grain(kind, FieldGrain.level(scale))
    }

    companion object {
        const val MIN_GAP_NANOS = 80_000_000L
    }
}
