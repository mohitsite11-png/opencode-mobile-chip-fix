package ai.opencode.feature.settings.onboarding

import ai.opencode.core.tuning.AnimationTimeScale
import ai.opencode.core.tuning.TunableSpring
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RuntimeShader
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min

/**
 * A spring in duration and bounce (ω = 2π / duration, ζ = 1 − bounce), stepped at a fixed 480 Hz:
 * a new target keeps the position and velocity it has.
 */
internal class ResonanceSpring(var value: Double) {
    var velocity: Double = 0.0
    var target: Double = value

    val isAtRest: Boolean get() = value == target && velocity == 0.0

    fun step(dt: Double, spring: TunableSpring) {
        step(dt, spring.duration.value, spring.bounce.value)
    }

    fun step(dt: Double, duration: Double, bounce: Double) {
        if (isAtRest) return
        val omega = 2 * PI / max(duration, 0.02)
        val zeta = max(0.05, 1 - bounce)
        var remaining = dt
        val h = 1.0 / 480
        while (remaining > 1e-9) {
            val step = min(h, remaining)
            val acceleration = -omega * omega * (value - target) - 2 * zeta * omega * velocity
            velocity += acceleration * step
            value += velocity * step
            remaining -= step
        }
        if (abs(value - target) < 1e-4 && abs(velocity) < 1e-3) snap()
    }

    fun snap() {
        value = target
        velocity = 0.0
    }
}

/**
 * Springs the field's channels toward the scene and draws it: [ResonanceFieldCells] lights the
 * lattice, the ground shader paints behind it, the needles go in one batch of vertices, and the
 * mark shader draws over them. A plain object, used on the main thread.
 */
internal class ResonanceFieldRenderer {
    var isDark = true
    var reduceMotion = false
    var input: ResonanceFieldInput? = null

    private var state = ResonanceFieldState.idle
    private var enterPairing = -1000.0
    private var enterConnected = -1000.0
    private var enterError = -1000.0
    private val weights = arrayOf(ResonanceSpring(1.0), ResonanceSpring(0.0), ResonanceSpring(0.0), ResonanceSpring(0.0))
    private val mkX = ResonanceSpring(195.0)
    private val mkY = ResonanceSpring(262.0)
    private val vis = ResonanceSpring(0.0)
    private val bx = ResonanceSpring(2.0 * MU)
    private val by = ResonanceSpring(2.5 * MU)
    private val over = ResonanceSpring(0.0)
    private val maskRadius = ResonanceSpring(70.0)
    private val maskTop = ResonanceSpring(58.0)
    private val maskBottom = ResonanceSpring(492.0)
    private val other = ResonanceSpring(0.0)
    private val fin = ResonanceSpring(0.0)
    private val prog = ResonanceSpring(0.0)
    private val press = ResonanceSpring(0.0)
    private val theme = ResonanceSpring(1.0)
    private var dir = 1.0
    private var progress = 0.0
    private var progressChanged = 0.0
    private var markPhase = 0.0
    private var computerPhase = 0.0
    private var breathPhase = 0.0
    private var fingerX = 195.0
    private var fingerY = 400.0
    private var clock = 0.0
    private var hasStarted = false
    private var lastFrame = Double.NaN
    private var highContrast = false

    private val rippleX = DoubleArray(ResonanceFieldCells.MAX_RIPPLES)
    private val rippleY = DoubleArray(ResonanceFieldCells.MAX_RIPPLES)
    private val rippleTime = DoubleArray(ResonanceFieldCells.MAX_RIPPLES)
    private val rippleAmplitude = DoubleArray(ResonanceFieldCells.MAX_RIPPLES)
    private var rippleCount = 0
    private val wakeX = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private val wakeY = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private val wakeCos = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private val wakeSin = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private val wakeTime = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private val wakeWeight = DoubleArray(ResonanceFieldCells.MAX_WAKE)
    private var wakeCount = 0

    private val frames = arrayOf(ResonanceFieldFrame(), ResonanceFieldFrame())
    private var shown = frames[0]
    private var worker: ResonanceFieldWorker? = null
    private val needlePaint = Paint()
    private val groundPaint = Paint()
    private val markPaint = Paint()

    /**
     * Reduce Motion stops time; a field whose springs have settled and whose finger is up draws
     * only when the scene changes. Without it the field breathes and never settles.
     */
    val isSettled: Boolean
        get() {
            if (!hasStarted || !reduceMotion || input?.isDown == true) return false
            for (weight in weights) if (!weight.isAtRest) return false
            return mkX.isAtRest && mkY.isAtRest && vis.isAtRest && bx.isAtRest && by.isAtRest &&
                over.isAtRest && maskRadius.isAtRest && maskTop.isAtRest && maskBottom.isAtRest &&
                other.isAtRest && fin.isAtRest && prog.isAtRest && press.isAtRest && theme.isAtRest
        }

    fun resetClock() {
        lastFrame = Double.NaN
    }

    /** Applies the scene and steps the simulation to [now] (seconds). */
    fun advance(scene: ResonanceFieldScene, now: Double) {
        apply(scene)
        val input = input
        if (input != null) {
            fingerX = input.fingerX
            fingerY = input.fingerY
            press.target = input.pressTarget
            drainTouches(input)
        }
        if (!hasStarted) {
            hasStarted = true
            lastFrame = now
            theme.snap()
            return
        }
        val last = if (lastFrame.isNaN()) now else lastFrame
        val dt = AnimationTimeScale.shared.scaledDelta(min(0.05, max(now - last, 0.0)))
        lastFrame = now
        clock += dt
        update(dt, if (reduceMotion) 0.0 else 1.0)
    }

    private fun apply(scene: ResonanceFieldScene) {
        mkX.target = scene.mark.x.toDouble()
        mkY.target = scene.mark.y.toDouble()
        maskRadius.target = scene.radius.toDouble()
        maskTop.target = scene.maskTop.toDouble()
        maskBottom.target = scene.maskBottom.toDouble()
        val live = scene.isLive
        vis.target = if (live) 0.0 else 1.0
        over.target = if (live) 1.0 else 0.0
        bx.target = if (live) 56.0 else 2.0 * MU
        by.target = if (live) 56.0 else 2.5 * MU
        fin.target = if (live) 124.0 else 0.0
        dir = if (live) -1.0 else 1.0
        other.target = if (scene.showsComputer) 1.0 else 0.0
        theme.target = if (isDark) 1.0 else 0.0
        highContrast = scene.highContrast
        if (scene.state != state) {
            state = scene.state
            for (index in weights.indices) weights[index].target = if (index == state.ordinal) 1.0 else 0.0
            when (state) {
                ResonanceFieldState.idle -> Unit
                ResonanceFieldState.pairing -> enterPairing = clock
                ResonanceFieldState.connected -> enterConnected = clock
                ResonanceFieldState.error -> enterError = clock
            }
        }
        if (scene.progress != progress) {
            progress = scene.progress
            progressChanged = clock
        }
    }

    private fun update(dt: Double, calm: Double) {
        for (weight in weights) weight.step(dt, ResonanceTunables.blend)
        press.step(dt, ResonanceTunables.press)
        other.step(dt, ResonanceTunables.glide)
        fin.step(dt, ResonanceTunables.glide)
        prog.target = progressTarget()
        prog.step(dt, ResonanceTunables.lock)
        mkX.step(dt, ResonanceTunables.glide)
        mkY.step(dt, ResonanceTunables.glide)
        vis.step(dt, ResonanceTunables.glide)
        bx.step(dt, ResonanceTunables.glide)
        by.step(dt, ResonanceTunables.glide)
        over.step(dt, ResonanceTunables.glide)
        maskRadius.step(dt, ResonanceTunables.glide)
        maskTop.step(dt, ResonanceTunables.glide)
        maskBottom.step(dt, ResonanceTunables.glide)
        theme.step(dt, ResonanceTunables.glide)

        val wi = max(weights[0].value, 0.0)
        val wp = max(weights[1].value, 0.0)
        val lock = lock()
        val omega = (1.25 * wi + 3.3 * wp + 0.2) * dir * calm
        markPhase = (markPhase + omega * dt) % (TAU * 100)
        computerPhase += omega * (1 + 0.26 * (1 - lock)) * dt
        var gap = (markPhase - computerPhase) % TAU
        if (gap > PI) gap -= TAU else if (gap < -PI) gap += TAU
        computerPhase += gap * min(1.0, 4 * lock * lock * dt)
        breathPhase = (breathPhase + 1.05 * calm * dt) % TAU

        var kept = 0
        for (index in 0 until rippleCount) {
            if (clock - rippleTime[index] >= 4.5) continue
            copyRipple(index, kept)
            kept++
        }
        rippleCount = kept
        kept = 0
        for (index in 0 until wakeCount) {
            if (clock - wakeTime[index] >= 5) continue
            copyWake(index, kept)
            kept++
        }
        wakeCount = kept
    }

    private fun lock(): Double {
        val p = prog.value.coerceIn(0.0, 1.0)
        return p * p * (3 - 2 * p)
    }

    /** While pairing waits, the lock creeps toward its next step so the field never sits still between them. */
    private fun progressTarget(): Double {
        if (progress <= 0 || progress >= 1) return progress
        val creep = ResonanceTunables.progressCreep.value * (1 - exp(-(clock - progressChanged) / 2.5))
        return min(1.0, progress + creep)
    }

    private fun drainTouches(input: ResonanceFieldInput) {
        for (index in 0 until input.pendingCount) {
            val x = input.pendingX[index].toDouble()
            val y = input.pendingY[index].toDouble()
            if (input.pendingKind[index] == ResonanceFieldInput.RIPPLE) {
                if (rippleCount == ResonanceFieldCells.MAX_RIPPLES) {
                    for (k in 1 until rippleCount) copyRipple(k, k - 1)
                    rippleCount--
                }
                rippleX[rippleCount] = x
                rippleY[rippleCount] = y
                rippleTime[rippleCount] = clock
                rippleAmplitude[rippleCount] = input.pendingA[index].toDouble()
                rippleCount++
            } else {
                if (wakeCount == ResonanceFieldCells.MAX_WAKE) {
                    for (k in 1 until wakeCount) copyWake(k, k - 1)
                    wakeCount--
                }
                val angle = input.pendingA[index].toDouble()
                wakeX[wakeCount] = x
                wakeY[wakeCount] = y
                wakeCos[wakeCount] = kotlin.math.cos(2 * angle)
                wakeSin[wakeCount] = kotlin.math.sin(2 * angle)
                wakeTime[wakeCount] = clock
                wakeWeight[wakeCount] = input.pendingB[index].toDouble()
                wakeCount++
            }
        }
        input.pendingCount = 0
    }

    private fun copyRipple(from: Int, to: Int) {
        rippleX[to] = rippleX[from]
        rippleY[to] = rippleY[from]
        rippleTime[to] = rippleTime[from]
        rippleAmplitude[to] = rippleAmplitude[from]
    }

    private fun copyWake(from: Int, to: Int) {
        wakeX[to] = wakeX[from]
        wakeY[to] = wakeY[from]
        wakeCos[to] = wakeCos[from]
        wakeSin[to] = wakeSin[from]
        wakeTime[to] = wakeTime[from]
        wakeWeight[to] = wakeWeight[from]
    }

    /** What the frame leaves under the finger, for the touch channel's haptics. */
    private fun publishProbe() {
        val probe = input?.published ?: return
        probe.markX = mkX.value
        probe.markY = mkY.value
        probe.halfWidth = bx.value
        probe.halfHeight = by.value
        probe.pitch = PITCH
        probe.phase = markPhase
        probe.radius = maskRadius.value
        probe.top = maskTop.value
        probe.bottom = maskBottom.value
        probe.isSet = true
    }

    /** Fills the cell pass's uniforms from the springs. */
    fun prepareCells(c: ResonanceFieldCells) {
        val calm = if (reduceMotion) 0.0 else 1.0
        c.time = (clock * calm).toFloat()
        c.markX = mkX.value.toFloat()
        c.markY = mkY.value.toFloat()
        c.wi = weights[0].value.toFloat()
        c.wp = weights[1].value.toFloat()
        c.wc = weights[2].value.toFloat()
        c.we = weights[3].value.toFloat()
        c.sincePairing = min(clock - enterPairing, 1000.0).toFloat()
        c.sinceConnected = min(clock - enterConnected, 1000.0).toFloat()
        c.sinceError = min(clock - enterError, 1000.0).toFloat()
        c.markPhase = markPhase.toFloat()
        c.computerPhase = (computerPhase % (TAU * 100)).toFloat()
        c.breathPhase = breathPhase.toFloat()
        c.lock = lock().toFloat()
        c.halfX = bx.value.toFloat()
        c.halfY = by.value.toFloat()
        c.computerX = (mkX.value + 176).toFloat()
        c.computerY = (mkY.value - 396).toFloat()
        c.computer = other.value.coerceIn(0.0, 1.0).toFloat()
        c.radius = maskRadius.value.toFloat()
        c.top = maskTop.value.toFloat()
        c.bottom = maskBottom.value.toFloat()
        c.fingerX = fingerX.toFloat()
        c.fingerY = fingerY.toFloat()
        c.press = max(press.value, 0.0).toFloat()
        c.viewfinder = max(fin.value, 0.0).toFloat()
        c.highContrast = if (highContrast) 1f else 0f
        for (index in 0 until rippleCount) {
            c.rippleX[index] = rippleX[index].toFloat()
            c.rippleY[index] = rippleY[index].toFloat()
            c.rippleAge[index] = (clock - rippleTime[index]).toFloat()
            c.rippleAmplitude[index] = rippleAmplitude[index].toFloat()
        }
        c.rippleCount = rippleCount
        for (index in 0 until wakeCount) {
            val age = clock - wakeTime[index]
            val weight = wakeWeight[index] * min(1.0, age / 0.08) * exp(-age / 1.1)
            c.wakeX[index] = wakeX[index].toFloat()
            c.wakeY[index] = wakeY[index].toFloat()
            c.wakeC[index] = (wakeCos[index] * weight).toFloat()
            c.wakeS[index] = (wakeSin[index] * weight).toFloat()
        }
        c.wakeCount = wakeCount
    }

    /** Fills [frame] with this moment's uniforms, for a [width] × [height] dp field. */
    fun prepare(frame: ResonanceFieldFrame, width: Float, height: Float, density: Float) {
        prepareCells(frame.cells)
        frame.width = width
        frame.height = height
        frame.density = density
        frame.dark = theme.value.coerceIn(0.0, 1.0).toFloat()
        frame.over = over.value.coerceIn(0.0, 1.0).toFloat()
        frame.visible = vis.value.coerceIn(0.0, 1.0).toFloat()
    }

    /**
     * Steps to [now] and draws a [width] × [height] px field at [density] px per dp. While the
     * field moves, the lattice for the next frame is lit on a worker thread as this one draws, so
     * the needles, mark and ground show one frame together, a frame behind the springs. Under
     * Reduce Motion, on the first frame and on a resize it's lit here instead.
     */
    fun draw(
        canvas: Canvas,
        ground: RuntimeShader,
        mark: RuntimeShader,
        scene: ResonanceFieldScene,
        now: Double,
        width: Float,
        height: Float,
        density: Float,
    ) {
        if (density <= 0f || width <= density || height <= density) return
        advance(scene, now)
        publishProbe()
        val w = width / density
        val h = height / density

        val built = worker?.take()
        if (built != null) shown = built
        val spare = if (shown === frames[0]) frames[1] else frames[0]
        val current = shown
        val synchronous = reduceMotion || !current.hasContent || current.width != w || current.height != h || current.density != density
        if (synchronous) {
            val worker = worker
            if (worker == null || worker.isIdle) {
                prepare(spare, w, h, density)
                spare.build()
                shown = spare
            }
        } else {
            val worker = worker ?: ResonanceFieldWorker().also {
                it.start()
                worker = it
            }
            if (worker.isIdle) {
                prepare(spare, w, h, density)
                worker.submit(spare)
            }
        }
        val frame = shown
        if (frame.hasContent) drawFrame(canvas, frame, ground, mark, width, height)
    }

    /** Stops the worker thread. */
    fun release() {
        worker?.shutdown()
        worker = null
    }

    private fun drawFrame(canvas: Canvas, frame: ResonanceFieldFrame, ground: RuntimeShader, mark: RuntimeShader, width: Float, height: Float) {
        val c = frame.cells
        val k = frame.density
        val dark = frame.dark
        val wc = ResonanceFieldCells.sat(c.wc)
        val we = ResonanceFieldCells.sat(c.we)
        if (frame.over < 1f) {
            ground.setFloatUniform("k", k)
            ground.setFloatUniform("mc", c.markX, c.markY)
            ground.setFloatUniform("dark", dark)
            ground.setFloatUniform("wc", wc)
            ground.setFloatUniform("we", we)
            ground.setFloatUniform("vis", frame.visible)
            ground.setFloatUniform("ground", 1f - frame.over)
            ground.setFloatUniform("paper", frame.paperR, frame.paperG, frame.paperB)
            ground.setFloatUniform("ember", frame.emberR, frame.emberG, frame.emberB)
            groundPaint.shader = ground
            canvas.drawRect(0f, 0f, width, height, groundPaint)
        }

        if (frame.vertexCount > 0) {
            canvas.drawVertices(
                Canvas.VertexMode.TRIANGLE_STRIP,
                frame.vertexCount * 2,
                frame.verts,
                0,
                null,
                0,
                frame.colors,
                0,
                null,
                0,
                0,
                needlePaint,
            )
        }

        val markAlpha = frame.visible * (1f - frame.over)
        if (markAlpha > 0.002f) {
            mark.setFloatUniform("k", k)
            mark.setFloatUniform("mc", c.markX, c.markY)
            mark.setFloatUniform("mu", MU.toFloat())
            mark.setFloatUniform("dark", dark)
            mark.setFloatUniform("wp", ResonanceFieldCells.sat(c.wp))
            mark.setFloatUniform("wc", wc)
            mark.setFloatUniform("we", we)
            mark.setFloatUniform("vis", 1f)
            mark.setFloatUniform("tc", c.sinceConnected)
            mark.setFloatUniform("te", c.sinceError)
            mark.setFloatUniform("phase", c.markPhase)
            mark.setFloatUniform("breath", c.breathPhase)
            mark.setFloatUniform("alpha", markAlpha)
            mark.setFloatUniform("ember", frame.emberR, frame.emberG, frame.emberB)
            markPaint.shader = mark
            val cx = c.markX * k
            val cy = c.markY * k
            val reachX = (2f * MU.toFloat() + MARK_GLOW) * k
            val reachY = (2.5f * MU.toFloat() + MARK_GLOW) * k
            canvas.drawRect(cx - reachX, cy - reachY, cx + reachX, cy + reachY, markPaint)
        }
    }

    companion object {
        private const val TAU = 2 * PI
        const val MU = ResonanceGeometry.MARK_UNIT.toDouble()
        const val PITCH = MU / 3
        private const val MARK_GLOW = 150f
    }
}
