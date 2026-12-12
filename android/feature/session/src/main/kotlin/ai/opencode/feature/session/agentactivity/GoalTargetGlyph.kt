package ai.opencode.feature.session.agentactivity

import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.sqrt

// The goal glyph's engine: the desktop's goal mark on the orb's 7-wide LED disc.
//
// Following, a ring and a centre dot stand while a pulse travels out from the centre. Paused, the
// centre gives way to pause bars. Reached, the ring brightens, the disc flashes and cools into a
// check; then nothing moves. Each dot follows its target through a phosphor, so one state fades
// into the next.

class GoalTargetGlyph(state: State, val reduceMotion: Boolean = false) {
    enum class State { following, paused, reached }

    var state: State = state
        private set

    /** Seconds since the state began. */
    private var age = 0.0
    private var glow = 0.0
    private var light = DoubleArray(0)
    private val weights = DoubleArray(ActivityAccent.entries.size)
    private var snaps = true
    private var settled = false

    init {
        set(state, immediate = true)
    }

    /** Nothing moves until the state changes: stepping on draws the same field. */
    val isResting: Boolean get() = settled && (reduceMotion || (state != State.following && age >= ARRIVED))

    /** [immediate] shows the state as it stands, past its arrival. */
    fun set(state: State, immediate: Boolean = false) {
        this.state = state
        val now = immediate || reduceMotion
        age = if (now && state != State.following) ARRIVED else 0.0
        if (now) snaps = true
        settled = false
    }

    fun step(dt: Double) {
        age += dt
    }

    /** The LED field for [cells], through each dot's phosphor. */
    fun fill(cells: List<GyroCell>, dt: Double = 1.0 / 60): GyroField {
        val t = age
        var pulse = 0.0
        var radius = 0.0
        var settle = 0.0
        var flash = 0.0
        val glowTarget: Double
        when (state) {
            State.following -> {
                if (!reduceMotion) {
                    val p = (t % PERIOD) / PERIOD
                    radius = p * 3.8
                    pulse = (1 - p).pow(0.7)
                }
                glowTarget = 0.35 + 0.2 * pulse
            }
            State.paused -> {
                settle = Gyro.sstep(0.0, 0.35, t)
                glowTarget = mix(0.4, 0.16, settle)
            }
            State.reached -> {
                flash = Gyro.sstep(0.25, 0.45, t) * (1 - Gyro.sstep(0.5, 1.3, t))
                settle = Gyro.sstep(0.4, 1.0, t)
                glowTarget = mix(0.45, 0.3, settle) + 0.4 * flash
            }
        }

        val snap = snaps || reduceMotion || light.size != cells.size
        snaps = false
        if (light.size != cells.size) light = DoubleArray(cells.size)
        var unsettled = 0.0

        val accent = when (state) {
            State.following -> ActivityAccent.blue
            State.paused -> ActivityAccent.orange
            State.reached -> ActivityAccent.green
        }
        val shown = HashMap<ActivityAccent, Double>(weights.size)
        for (a in ActivityAccent.entries) {
            val target = if (a == accent) 1.0 else 0.0
            weights[a.ordinal] = follow(weights[a.ordinal], target, dt, snap)
            unsettled = max(unsettled, abs(target - weights[a.ordinal]))
            if (weights[a.ordinal] > 1e-3) shown[a] = weights[a.ordinal]
        }
        glow = follow(glow, glowTarget, dt, snap)
        unsettled = max(unsettled, abs(glowTarget - glow))

        val dots = ArrayList<GyroField.Dot>(cells.size)
        cells.forEachIndexed { i, cell ->
            val x = cell.column - 3
            val y = cell.row - 3
            val d = sqrt((x * x + y * y).toDouble())
            val ring = if (d >= RIM) 0.42 else 0.03
            val target = when (state) {
                State.following -> if (x == 0 && y == 0) 1.0 else max(ring, 0.85 * pulse * Gyro.gauss(d - radius, 0.5))
                State.paused -> if (isPauseBar(x, y)) mix(0.3, 0.92, settle) else ring * mix(1.0, 0.8, settle)
                State.reached -> {
                    val before = if (d >= RIM) 0.9 else 0.2
                    val after = if (isCheck(x, y)) 1.0 else ring
                    max(mix(before, after, settle), 0.55 * flash)
                }
            }
            light[i] = follow(light[i], target, dt, snap)
            unsettled = max(unsettled, abs(target - light[i]))
            // A flashing dot leaves its accent for the flash's hot colour and cools back into it.
            dots.add(GyroField.Dot(light = light[i], fresh = 1.0, accent = 1 - flash, size = cell.size))
        }
        settled = unsettled < 0.001
        return GyroField(dots = dots, glow = glow, weights = shown, heat = flash)
    }

    /** A phosphor: quick to light, slower to fade. */
    private fun follow(value: Double, target: Double, dt: Double, snap: Boolean): Double {
        if (snap) return target
        return value + (target - value) * (1 - exp(-dt / (if (target > value) ATTACK else DECAY)))
    }

    private fun mix(a: Double, b: Double, t: Double): Double = a + (b - a) * t

    private fun isPauseBar(x: Int, y: Int): Boolean = abs(x) == 1 && abs(y) <= 1

    private fun isCheck(x: Int, y: Int): Boolean =
        (x == -2 && y == 0) || (x == -1 && y == 1) || (x == 0 && y == 0) || (x == 1 && y == -1) || (x == 2 && y == -2)

    companion object {
        /** One pulse, as the desktop's mark. */
        const val PERIOD = 2.4

        /** Paused and Reached have arrived by now. */
        const val ARRIVED = 1.5

        private const val RIM = 2.8
        private const val ATTACK = 0.03
        private const val DECAY = 0.12
    }
}
