package ai.opencode.feature.session.agentactivity

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.sin

// The side-question glyph's engine, on the orb's 7-wide LED disc.
//
// Answering, three dots lift in turn. An answer flashes the disc once and leaves two lines of
// text; a failure leaves an exclamation mark. Each dot follows its target through a phosphor, so
// one state fades into the next.

class SideQuestionMark(look: Look, val reduceMotion: Boolean = false) {
    enum class Shape { answering, answered, failed }

    /** [isUnread]: an answer nobody has opened yet, drawn in blue. */
    data class Look(val shape: Shape, val isUnread: Boolean = false)

    var look: Look = look
        private set

    /** Seconds since the shape began. */
    private var age = if (look.shape == Shape.answering) 0.0 else ARRIVED
    private var flashes = false
    private var glow = 0.0
    private var light = DoubleArray(0)
    private val weights = DoubleArray(ActivityAccent.entries.size)
    private var snaps = true
    private var settled = false

    /** Nothing moves until the look changes: stepping on draws the same field. */
    val isResting: Boolean get() = settled && (reduceMotion || (look.shape != Shape.answering && age >= ARRIVED))

    /** [immediate] shows the look as it stands, past its arrival. */
    fun set(look: Look, immediate: Boolean = false) {
        val now = immediate || reduceMotion
        if (look.shape != this.look.shape) {
            flashes = !now && this.look.shape == Shape.answering && look.shape == Shape.answered
            age = if (now && look.shape != Shape.answering) ARRIVED else 0.0
        }
        this.look = look
        if (now) snaps = true
        settled = false
    }

    fun step(dt: Double) {
        age += dt
    }

    /** The LED field for [cells], through each dot's phosphor. */
    fun fill(cells: List<GyroCell>, dt: Double = 1.0 / 60): GyroField {
        val t = age
        val flash = if (flashes) Gyro.sstep(0.0, 0.06, t) * (1 - Gyro.sstep(0.1, 0.7, t)) else 0.0

        val snap = snaps || reduceMotion || light.size != cells.size
        snaps = false
        if (light.size != cells.size) light = DoubleArray(cells.size)
        var unsettled = 0.0

        val accent = when {
            look.shape == Shape.failed -> ActivityAccent.red
            look.isUnread -> ActivityAccent.blue
            else -> null
        }
        val shown = HashMap<ActivityAccent, Double>(weights.size)
        for (a in ActivityAccent.entries) {
            val target = if (a == accent) 1.0 else 0.0
            weights[a.ordinal] = follow(weights[a.ordinal], target, dt, snap)
            unsettled = max(unsettled, abs(target - weights[a.ordinal]))
            if (weights[a.ordinal] > 1e-3) shown[a] = weights[a.ordinal]
        }
        val glowTarget = (if (accent == null) 0.12 else 0.3) + 0.4 * flash
        glow = follow(glow, glowTarget, dt, snap)
        unsettled = max(unsettled, abs(glowTarget - glow))

        val dots = ArrayList<GyroField.Dot>(cells.size)
        cells.forEachIndexed { i, cell ->
            val target = max(lit(cell.column, cell.row, t), 0.55 * flash)
            light[i] = follow(light[i], target, dt, snap)
            unsettled = max(unsettled, abs(target - light[i]))
            dots.add(GyroField.Dot(light = light[i], fresh = 1.0, accent = 1 - flash, size = cell.size))
        }
        settled = unsettled < 0.001
        return GyroField(dots = dots, glow = glow, weights = shown, heat = flash)
    }

    private fun lit(column: Int, row: Int, t: Double): Double = when (look.shape) {
        Shape.answering -> {
            val dot = (column - 1) / 2
            if (column % 2 == 0 || dot !in 0..2 || row !in 2..3) {
                0.0
            } else {
                // Each dot lifts a row and comes back, one after the other.
                val phase = (t * 1.15 - dot * 0.17).mod(1.0)
                val lift = if (reduceMotion || phase >= 0.42) 0.0 else sin(phase / 0.42 * PI)
                if (row == 3) 1 - 0.85 * lift else lift
            }
        }
        Shape.answered -> if ((row == 2 && column in 1..5) || (row == 4 && column in 1..3)) 1.0 else 0.0
        Shape.failed -> if (column == 3 && (row in 1..3 || row == 5)) 1.0 else 0.0
    }

    /** A phosphor: quick to light, slower to fade. */
    private fun follow(value: Double, target: Double, dt: Double, snap: Boolean): Double {
        if (snap) return target
        return value + (target - value) * (1 - exp(-dt / (if (target > value) ATTACK else DECAY)))
    }

    companion object {
        /** An answer or a failure has arrived by now. */
        const val ARRIVED = 1.0

        private const val ATTACK = 0.03
        private const val DECAY = 0.12
    }
}
