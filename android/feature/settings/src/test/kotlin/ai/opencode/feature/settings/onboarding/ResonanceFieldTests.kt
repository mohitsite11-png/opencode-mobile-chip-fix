package ai.opencode.feature.settings.onboarding

import ai.opencode.core.dependencies.withDependencies
import ai.opencode.core.haptics.FieldHapticEvent
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.testing.TestIsolationRule
import androidx.compose.ui.geometry.Offset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.pow
import kotlin.math.sin

class ResonanceFieldTests {
    @get:Rule val isolation = TestIsolationRule()

    private val probeA = ResonanceTouchHaptics.Probe(strength = 0.5, crest = 2)
    private val probeB = ResonanceTouchHaptics.Probe(strength = 0.5, crest = 3)

    @Test
    fun touchHapticsLandWithTheFieldsStrength() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        assertEquals(listOf(FieldHapticEvent.TouchDown(0.5)), haptics.began(Offset(10f, 10f), 1.0, probeA))
    }

    @Test
    fun touchHapticsMoveWithoutATouchIsSilent() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        assertEquals(emptyList<FieldHapticEvent>(), haptics.moved(Offset(10f, 10f), 1.0, probeA))
        assertEquals(emptyList<FieldHapticEvent>(), haptics.ended())
    }

    @Test
    fun touchHapticsDragReportsSpeedAndStrength() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        haptics.began(Offset(0f, 0f), 1.0, probeA)
        val drag = haptics.moved(Offset(3f, 4f), 1.05, probeA).single() as FieldHapticEvent.Drag
        assertEquals(100.0, drag.speed, 1e-6)
        assertEquals(0.5, drag.strength, 0.0)
    }

    @Test
    fun touchHapticsDragSpeedFloorsTheElapsedTime() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        haptics.began(Offset(0f, 0f), 1.0, probeA)
        val events = haptics.moved(Offset(3f, 4f), 1.0, probeA)
        assertEquals(5.0 * 240, (events.single() as FieldHapticEvent.Drag).speed, 1e-9)
    }

    @Test
    fun touchHapticsCrossingACrestTicksNoFasterThanTheGap() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        haptics.began(Offset(0f, 0f), 1.0, probeA)
        val first = haptics.moved(Offset(1f, 0f), 1.01, probeB)
        assertEquals(FieldHapticEvent.Crossed(0.5), first.last())
        assertEquals(2, first.size)
        val tooSoon = haptics.moved(Offset(2f, 0f), 1.02, probeA)
        assertEquals(1, tooSoon.size)
        val later = haptics.moved(Offset(3f, 0f), 1.05, probeB)
        assertEquals(FieldHapticEvent.Crossed(0.5), later.last())
        val sameCrest = haptics.moved(Offset(4f, 0f), 1.2, probeB)
        assertEquals(1, sameCrest.size)
    }

    @Test
    fun touchHapticsLiftSaysWhetherTheFingerTravelled() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        haptics.began(Offset(0f, 0f), 1.0, probeA)
        haptics.moved(Offset(10f, 0f), 1.1, probeA)
        assertEquals(listOf(FieldHapticEvent.Lift(moved = false)), haptics.ended())
        assertEquals(emptyList<FieldHapticEvent>(), haptics.ended())

        haptics.began(Offset(0f, 0f), 2.0, probeA)
        haptics.moved(Offset(15f, 0f), 2.1, probeA)
        haptics.moved(Offset(30f, 0f), 2.2, probeA)
        assertEquals(listOf(FieldHapticEvent.Lift(moved = true)), haptics.ended())
    }

    @Test
    fun touchHapticsANewTouchForgetsTheLastCrossing() {
        val haptics = ResonanceTouchHaptics(crossGap = 0.035)
        haptics.began(Offset(0f, 0f), 1.0, probeA)
        haptics.moved(Offset(1f, 0f), 1.01, probeB)
        haptics.ended()
        haptics.began(Offset(0f, 0f), 1.016, probeB)
        assertEquals(FieldHapticEvent.Crossed(0.5), haptics.moved(Offset(1f, 0f), 1.02, probeA).last())
    }

    private fun probe() = ResonanceFieldProbe(
        markX = 200.0,
        markY = 300.0,
        halfWidth = 36.0,
        halfHeight = 45.0,
        pitch = 6.0,
        phase = 0.0,
        radius = 262.0,
        top = 58.0,
        bottom = 700.0,
    )

    @Test
    fun probeIsFullOnTheMarkAndFadesWithDistance() {
        val probe = probe()
        assertEquals(1.0, probe.probe(Offset(200f, 300f)).strength, 1e-9)
        val near = probe.probe(Offset(200f, 400f)).strength
        val far = probe.probe(Offset(200f, 500f)).strength
        assertTrue(near in 0.0..1.0 && near > far)
        assertEquals(0.0, probe.probe(Offset(200f, 600f)).strength, 1e-9)
    }

    @Test
    fun probeIsSilentOutsideTheBand() {
        val probe = probe()
        assertEquals(0.0, probe.probe(Offset(200f, 50f)).strength, 0.0)
    }

    @Test
    fun probeCrestStepsOncePerWave() {
        val probe = ResonanceFieldProbe(markX = 0.0, markY = 0.0, pitch = 6.0, radius = 262.0, top = -1000.0, bottom = 1000.0)
        assertEquals(0, probe.probe(Offset(59f, 0f)).crest)
        assertEquals(1, probe.probe(Offset(61f, 0f)).crest)
        assertEquals(2, probe.probe(Offset(0f, 121f)).crest)
        probe.phase = PI
        assertEquals(0, probe.probe(Offset(31f, 0f)).crest)
        assertEquals(-1, probe.probe(Offset(29f, 0f)).crest)
    }

    @Test
    fun inputPlaysTheTouchThroughTheHapticsClient() {
        val played = mutableListOf<FieldHapticEvent>()
        val input = withDependencies({ this[HapticsClient] = HapticsClient(field = { played += it }) }) { ResonanceFieldInput() }
        input.prepare()
        input.touchBegan(Offset(10f, 10f))
        assertTrue(input.isDown)
        input.touchMoved(Offset(13f, 14f))
        input.touchEnded()
        assertFalse(input.isDown)
        assertEquals(FieldHapticEvent.Prepare, played[0])
        assertEquals(FieldHapticEvent.TouchDown(0.0), played[1])
        assertTrue(played[2] is FieldHapticEvent.Drag)
        assertEquals(FieldHapticEvent.Lift(moved = false), played.last())
    }

    @Test
    fun inputQueuesRipplesAndCombsTheDrag() {
        val input = ResonanceFieldInput()
        input.touchBegan(Offset(100f, 100f))
        assertEquals(1, input.pendingCount)
        assertEquals(ResonanceFieldInput.RIPPLE, input.pendingKind[0])
        assertEquals(0.5f, input.pendingA[0])
        input.touchMoved(Offset(105f, 100f))
        assertEquals(1, input.pendingCount)
        input.touchMoved(Offset(130f, 100f))
        assertEquals(2, input.pendingCount)
        assertEquals(ResonanceFieldInput.COMB, input.pendingKind[1])
        assertEquals(115f, input.pendingX[1])
        assertEquals(0f, input.pendingA[1])
        input.touchEnded()
        assertEquals(ResonanceFieldInput.RIPPLE, input.pendingKind[2])
        assertEquals(1f, input.pendingA[2])
        assertEquals(130f, input.pendingX[2])
    }

    @Test
    fun inputATapEndsInASmallerRipple() {
        val input = ResonanceFieldInput()
        input.touchBegan(Offset(100f, 100f))
        input.touchEnded()
        assertEquals(0.75f, input.pendingA[1])
    }

    @Test
    fun inputUnderReduceMotionLeavesNoRipples() {
        val input = ResonanceFieldInput()
        input.reduceMotion = true
        input.touchBegan(Offset(100f, 100f))
        input.touchMoved(Offset(160f, 100f))
        input.touchEnded()
        assertEquals(0, input.pendingCount)
        assertEquals(0.0, input.pressTarget, 0.0)
    }

    @Test
    fun inputATouchWakesTheField() {
        val input = ResonanceFieldInput()
        var wakes = 0
        input.wake = { wakes++ }
        input.touchBegan(Offset(1f, 1f))
        input.touchMoved(Offset(2f, 2f))
        input.touchEnded()
        assertEquals(3, wakes)
    }

    @Test
    fun springRetargetsFromWhereItIsWithItsVelocity() {
        val spring = ResonanceSpring(0.0)
        spring.target = 1.0
        spring.step(0.1, duration = 0.5, bounce = 0.0)
        val position = spring.value
        val velocity = spring.velocity
        assertTrue(position > 0 && velocity > 0)
        spring.target = 0.0
        spring.step(1.0 / 480, duration = 0.5, bounce = 0.0)
        assertTrue(spring.value > position)
        spring.step(5.0, duration = 0.5, bounce = 0.0)
        assertTrue(spring.isAtRest)
        assertEquals(0.0, spring.value, 0.0)
    }

    @Test
    fun rendererSettlesOnlyUnderReduceMotionWithTheFingerUp() {
        val input = ResonanceFieldInput()
        val renderer = ResonanceFieldRenderer()
        renderer.input = input
        val scene = ResonanceFieldScene()
        renderer.advance(scene, 0.0)
        var time = 0.0
        repeat(200) {
            time += 0.05
            renderer.advance(scene, time)
        }
        assertFalse(renderer.isSettled)
        renderer.reduceMotion = true
        repeat(200) {
            time += 0.05
            renderer.advance(scene, time)
        }
        assertTrue(renderer.isSettled)
        input.touchBegan(Offset(10f, 10f))
        assertFalse(renderer.isSettled)
    }

    @Test
    fun rendererUnderReduceMotionHoldsTime() {
        val renderer = ResonanceFieldRenderer()
        renderer.reduceMotion = true
        renderer.advance(ResonanceFieldScene(), 0.0)
        renderer.advance(ResonanceFieldScene(), 0.05)
        val cells = ResonanceFieldCells()
        renderer.prepareCells(cells)
        val phase = cells.markPhase
        renderer.advance(ResonanceFieldScene(), 0.1)
        renderer.prepareCells(cells)
        assertEquals(0f, cells.time, 0f)
        assertEquals(phase, cells.markPhase, 0f)
    }

    @Test
    fun cellsLightNothingOutsideTheMask() {
        val cells = ResonanceFieldCells()
        cells.markX = 206f
        cells.markY = 262f
        cells.compute(412f, 915f)
        assertTrue(cells.count > 0)
        for (n in 0 until cells.count) {
            val o = n * ResonanceFieldCells.STRIDE
            val y = cells.needles[o + 1]
            assertTrue(y > cells.top && y < cells.bottom)
            val alpha = cells.needles[o + 6]
            assertTrue(alpha > 0f && alpha <= 1f)
            val dx = cells.needles[o + 2]
            val dy = cells.needles[o + 3]
            assertEquals(1f, dx * dx + dy * dy, 1e-3f)
        }
    }

    @Test
    fun cellsKeepTheMarksMoatClear() {
        val cells = ResonanceFieldCells()
        cells.markX = 206f
        cells.markY = 262f
        cells.compute(412f, 915f)
        for (n in 0 until cells.count) {
            val o = n * ResonanceFieldCells.STRIDE
            val qx = abs(cells.needles[o] - 206f)
            val qy = abs(cells.needles[o + 1] - 262f)
            assertFalse(qx < 2 * 18f && qy < 2.5f * 18f)
        }
    }

    @Test
    fun frameJoinsItsNeedlesInOneStripWithFlatSeams() {
        for (dark in listOf(1f, 0f)) {
            val frame = ResonanceFieldFrame()
            frame.cells.markX = 206f
            frame.cells.markY = 262f
            frame.width = 412f
            frame.height = 915f
            frame.density = 2.625f
            frame.dark = dark
            frame.build()
            val count = frame.cells.count
            assertTrue(count > 0)
            val perNeedle = if (dark > 0f) 14 else 10
            assertEquals(count * perNeedle, frame.vertexCount)
            for (n in 0 until count) {
                val first = n * perNeedle
                val last = first + perNeedle - 1
                assertSameVertex(frame, first, first + 1)
                assertSameVertex(frame, last - 1, last)
            }
        }
    }

    private fun assertSameVertex(frame: ResonanceFieldFrame, a: Int, b: Int) {
        assertEquals(frame.verts[2 * a], frame.verts[2 * b], 0f)
        assertEquals(frame.verts[2 * a + 1], frame.verts[2 * b + 1], 0f)
        assertEquals(frame.colors[a], frame.colors[b])
    }

    @Test
    fun fieldMathTablesTrackTheExactFunctions() {
        var x = -40f
        while (x < 40f) {
            assertEquals(sin(x.toDouble()).toFloat(), FieldMath.sin(x), 2e-5f)
            x += 0.0137f
        }
        var y = 0f
        while (y < 25f) {
            assertEquals(exp(-y.toDouble()).toFloat(), FieldMath.expNeg(y), 5e-6f)
            y += 0.0131f
        }
        var p = 0f
        while (p <= 1f) {
            assertEquals(p.toDouble().pow(0.78).toFloat(), FieldMath.pow078(p), 2e-3f)
            assertEquals(p.toDouble().pow(0.6).toFloat(), FieldMath.pow060(p), 6e-3f)
            p += 0.0071f
        }
    }

    @Test
    fun fieldMathHashIsPcg() {
        assertEquals(0x07bb2fe2, FieldMath.pcg(0))
        assertTrue(FieldMath.vnoise(3.3f, -7.1f) in 0f..1f)
        assertEquals(FieldMath.hash(4, -2), FieldMath.vnoise(4f, -2f), 0f)
    }
}
