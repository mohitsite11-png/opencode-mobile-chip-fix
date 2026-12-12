package ai.opencode.feature.settings.onboarding

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.FieldHapticEvent
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.ui.OpenCodeTheme
import android.graphics.RuntimeShader
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.currentStateAsState
import kotlinx.coroutines.channels.Channel
import kotlin.math.atan2
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * The field's touch channel, one per screen: what the gesture calls on the main thread, and what
 * the renderer reads and drains each frame. Points are dp in the field view's space.
 */
class ResonanceFieldInput {
    var isDown: Boolean = false
        private set

    internal var fingerX = 195.0
        private set
    internal var fingerY = 400.0
        private set
    internal var pressTarget = 0.0
        private set

    /** Under Reduce Motion a touch leaves no ripple or wake; set by the field view. */
    internal var reduceMotion = false

    /** Wakes a field that has settled, so the finger is still followed. */
    internal var wake: (() -> Unit)? = null

    /** What the renderer's last frame left under the finger, for the haptics. */
    internal val published = ResonanceFieldProbe()

    // Ripples and wake samples waiting for the renderer to stamp them with its clock.
    internal val pendingKind = IntArray(MAX_PENDING)
    internal val pendingX = FloatArray(MAX_PENDING)
    internal val pendingY = FloatArray(MAX_PENDING)
    /** A ripple's amplitude, or a wake sample's heading (radians). */
    internal val pendingA = FloatArray(MAX_PENDING)
    /** A wake sample's strength. */
    internal val pendingB = FloatArray(MAX_PENDING)
    internal var pendingCount = 0

    private val fieldHaptic: (FieldHapticEvent) -> Unit = dependency(HapticsClient).field
    private val texture = ResonanceTouchHaptics(crossGap = ResonanceTunables.crossGap.value)
    private var hasComb = false
    private var combX = 0.0
    private var combY = 0.0
    private var combTime = 0.0
    private var dragDistance = 0.0

    /** The field is on screen: wake the haptics now rather than on the first touch. */
    fun prepare() {
        fieldHaptic(FieldHapticEvent.Prepare)
    }

    fun touchBegan(at: Offset) {
        val time = now()
        isDown = true
        fingerX = at.x.toDouble()
        fingerY = at.y.toDouble()
        pressTarget = 1.0
        hasComb = true
        combX = fingerX
        combY = fingerY
        combTime = time
        dragDistance = 0.0
        wake?.invoke()
        play(texture.began(at, time, probe(at)))
        if (reduceMotion) return
        queue(RIPPLE, at.x, at.y, 0.5f, 0f)
    }

    fun touchMoved(to: Offset) {
        if (!isDown) return
        val time = now()
        fingerX = to.x.toDouble()
        fingerY = to.y.toDouble()
        wake?.invoke()
        play(texture.moved(to, time, probe(to)))
        if (reduceMotion || !hasComb) return
        val dx = fingerX - combX
        val dy = fingerY - combY
        val distance = sqrt(dx * dx + dy * dy)
        if (distance < 11) return
        val speed = distance / max(time - combTime, 1.0 / 240)
        queue(
            COMB,
            ((fingerX + combX) / 2).toFloat(),
            ((fingerY + combY) / 2).toFloat(),
            atan2(dy, dx).toFloat(),
            min(max(speed / 420, 0.5), 1.0).toFloat(),
        )
        dragDistance += distance
        combX = fingerX
        combY = fingerY
        combTime = time
    }

    fun touchEnded() {
        if (!isDown) return
        isDown = false
        pressTarget = 0.0
        hasComb = false
        wake?.invoke()
        play(texture.ended())
        if (reduceMotion) return
        queue(RIPPLE, fingerX.toFloat(), fingerY.toFloat(), if (dragDistance > 20) 1f else 0.75f, 0f)
    }

    private fun queue(kind: Int, x: Float, y: Float, a: Float, b: Float) {
        if (pendingCount == MAX_PENDING) {
            System.arraycopy(pendingKind, 1, pendingKind, 0, MAX_PENDING - 1)
            System.arraycopy(pendingX, 1, pendingX, 0, MAX_PENDING - 1)
            System.arraycopy(pendingY, 1, pendingY, 0, MAX_PENDING - 1)
            System.arraycopy(pendingA, 1, pendingA, 0, MAX_PENDING - 1)
            System.arraycopy(pendingB, 1, pendingB, 0, MAX_PENDING - 1)
            pendingCount--
        }
        pendingKind[pendingCount] = kind
        pendingX[pendingCount] = x
        pendingY[pendingCount] = y
        pendingA[pendingCount] = a
        pendingB[pendingCount] = b
        pendingCount++
    }

    private fun probe(point: Offset): ResonanceTouchHaptics.Probe =
        if (published.isSet) published.probe(point) else ResonanceTouchHaptics.Probe(strength = 0.0, crest = 0)

    private fun play(events: List<FieldHapticEvent>) {
        for (event in events) fieldHaptic(event)
    }

    private fun now(): Double = System.nanoTime() / 1e9

    internal companion object {
        const val RIPPLE = 0
        const val COMB = 1
        const val MAX_PENDING = 32
    }
}

/**
 * The field's feel under a finger, as a pure value the input owns: a soft landing, a texture that
 * follows the drag, a fine grain for every wave crest it crosses, and a release when it lifts.
 */
internal class ResonanceTouchHaptics(private val crossGap: Double) {
    /** What the field was doing under the finger on the last frame. */
    data class Probe(
        /** 0 … 1: how lit the needles are there. */
        val strength: Double,
        /** Which of the mark's waves is under the finger. */
        val crest: Int,
    )

    private var hasLast = false
    private var lastX = 0.0
    private var lastY = 0.0
    private var lastTime = 0.0
    private var path = 0.0
    private var crest: Int? = null
    private var lastCrossed = Double.NEGATIVE_INFINITY

    fun began(at: Offset, time: Double, probe: Probe): List<FieldHapticEvent> {
        hasLast = true
        lastX = at.x.toDouble()
        lastY = at.y.toDouble()
        lastTime = time
        path = 0.0
        crest = probe.crest
        lastCrossed = Double.NEGATIVE_INFINITY
        return listOf(FieldHapticEvent.TouchDown(probe.strength))
    }

    fun moved(to: Offset, time: Double, probe: Probe): List<FieldHapticEvent> {
        if (!hasLast) return emptyList()
        val dx = to.x - lastX
        val dy = to.y - lastY
        val distance = sqrt(dx * dx + dy * dy)
        path += distance
        val elapsed = max(time - lastTime, 1.0 / 240)
        val drag = FieldHapticEvent.Drag(speed = distance / elapsed, strength = probe.strength)
        var events: List<FieldHapticEvent> = listOf(drag)
        if (crest != probe.crest && time - lastCrossed >= crossGap) {
            events = listOf(drag, FieldHapticEvent.Crossed(probe.strength))
            lastCrossed = time
        }
        crest = probe.crest
        lastX = to.x.toDouble()
        lastY = to.y.toDouble()
        lastTime = time
        return events
    }

    fun ended(): List<FieldHapticEvent> {
        if (!hasLast) return emptyList()
        hasLast = false
        crest = null
        return listOf(FieldHapticEvent.Lift(moved = path > 20))
    }
}

/**
 * What the renderer's last frame left under a finger, in the field's dp: the mark, its source,
 * the wave's phase and where the field is allowed. Strength and crest use the cell pass's own
 * maths, so the feel follows the picture. Mutable so the renderer can publish it every frame.
 */
internal class ResonanceFieldProbe(
    var markX: Double = 0.0,
    var markY: Double = 0.0,
    /** The source's half extents: the mark's own, or the viewfinder's. */
    var halfWidth: Double = 0.0,
    var halfHeight: Double = 0.0,
    /** The lattice pitch (dp): one wave every ten of them. */
    var pitch: Double = 0.0,
    /** The mark's wave phase (radians). */
    var phase: Double = 0.0,
    var radius: Double = 0.0,
    var top: Double = 0.0,
    var bottom: Double = 0.0,
) {
    var isSet = false

    fun probe(at: Offset): ResonanceTouchHaptics.Probe {
        val x = at.x - markX
        val y = at.y - markY
        val distance = shell(x, y)
        val turns = (2 * Math.PI / (10 * max(pitch, 0.01)) * distance - phase) / (2 * Math.PI)
        val crest = if (turns.isFinite()) floor(turns).toInt() else 0
        val r = sqrt(x * x + y * y)
        val edge = smoothstep(0.4 * max(radius, 0.01), max(radius, 0.01), r)
        var strength = ((1 / (1 + max(distance, 0.0) / 230)) * (1 - edge)).coerceIn(0.0, 1.0)
        if (at.y < top || at.y > bottom) strength = 0.0
        return ResonanceTouchHaptics.Probe(strength = strength, crest = crest)
    }

    /** Distance from the source: superellipses close in that hug it, relaxing into circles far out. */
    private fun shell(x: Double, y: Double): Double {
        val bx = halfWidth
        val by = halfHeight
        if (bx <= 0 || by <= 0) return sqrt(x * x + y * y)
        val ax = kotlin.math.abs(x) / bx
        val ay = kotlin.math.abs(y) / by
        val superellipse = ((ax * ax * ax + ay * ay * ay).pow(1.0 / 3) - 1) * min(bx, by)
        val circle = sqrt(x * x + y * y) - 0.54 * (bx + by)
        return superellipse + (circle - superellipse) * smoothstep(-14.0, 40.0, circle)
    }

    private fun smoothstep(edge0: Double, edge1: Double, value: Double): Double {
        val t = ((value - edge0) / (edge1 - edge0)).coerceIn(0.0, 1.0)
        return t * t * (3 - 2 * t)
    }
}

/**
 * The Resonance onboarding's field: a lattice of needles that breathe around the OpenCode mark
 * and answer a finger. The scene is a coarse target; the renderer springs its own channels
 * toward it every frame, so a change mid-flight retargets with the velocity it has. Paused while
 * the screen isn't resumed; under Reduce Motion time stops and drawing stops once settled, while
 * a touch still wakes it. Over the camera only the needles draw.
 */
@Composable
fun ResonanceFieldView(scene: ResonanceFieldScene, input: ResonanceFieldInput, modifier: Modifier = Modifier) {
    val reduceMotion = rememberReduceMotion()
    val isDark = OpenCodeTheme.colors.isDark
    val renderer = remember { ResonanceFieldRenderer() }
    val currentScene by rememberUpdatedState(scene)
    val currentDark by rememberUpdatedState(isDark)
    // The latest frame's time (ns), written by the loop and read only while drawing.
    val frameNanos = remember { mutableLongStateOf(0L) }
    val wake = remember { Channel<Unit>(Channel.CONFLATED) }
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateAsState()
    val resumed = lifecycle.isAtLeast(Lifecycle.State.RESUMED)

    SideEffect {
        renderer.input = input
        renderer.reduceMotion = reduceMotion
        input.reduceMotion = reduceMotion
        if (input.wake == null) input.wake = { wake.trySend(Unit) }
    }
    LaunchedEffect(scene, isDark, reduceMotion) { wake.trySend(Unit) }
    DisposableEffect(renderer) { onDispose { renderer.release() } }
    LaunchedEffect(resumed) {
        if (!resumed) return@LaunchedEffect
        renderer.resetClock()
        val onFrame: (Long) -> Unit = { nanos -> frameNanos.longValue = nanos }
        while (true) {
            if (renderer.isSettled) {
                wake.receive()
                renderer.resetClock()
            }
            withFrameNanos(onFrame)
        }
    }

    Spacer(
        modifier
            .fillMaxSize()
            .clearAndSetSemantics { }
            .drawWithCache {
                val ground = RuntimeShader(ResonanceGroundShaderSource)
                val mark = RuntimeShader(ResonanceMarkShaderSource)
                onDrawBehind {
                    val nanos = frameNanos.longValue
                    renderer.isDark = currentDark
                    renderer.draw(
                        drawContext.canvas.nativeCanvas,
                        ground,
                        mark,
                        currentScene,
                        if (nanos == 0L) System.nanoTime() / 1e9 else nanos / 1e9,
                        size.width,
                        size.height,
                        density,
                    )
                }
            },
    )
}

/**
 * Sends a finger on this element to the field: a drag from its first point. Positions are in
 * this element's space, so attach it to an element that covers the field from its origin. A touch
 * another element takes ends here.
 */
fun Modifier.resonanceFieldTouches(input: ResonanceFieldInput): Modifier = pointerInput(input) {
    awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = true)
        val scale = density
        input.touchBegan(down.position / scale)
        try {
            while (true) {
                val event = awaitPointerEvent()
                val change = event.changes.firstOrNull { it.id == down.id } ?: break
                if (!change.pressed || change.isConsumed) break
                if (change.positionChanged()) input.touchMoved(change.position / scale)
            }
        } finally {
            input.touchEnded()
        }
    }
}
