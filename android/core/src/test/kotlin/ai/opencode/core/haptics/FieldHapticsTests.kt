package ai.opencode.core.haptics

import org.junit.Assert.assertEquals
import org.junit.Test

class FieldHapticsTests {
    private var now = 0L
    private val played = mutableListOf<Pair<FieldGrain.Kind, Int>>()
    private val haptics = LiveFieldHaptics(grain = { kind, level -> played += kind to level }, nanoTime = { now })

    @Test
    fun prepareAndDragNeverPlay() {
        haptics.play(FieldHapticEvent.Prepare)
        repeat(50) {
            now += 8_000_000
            haptics.play(FieldHapticEvent.Drag(speed = 2000.0, strength = 1.0))
        }
        assertEquals(emptyList<Pair<FieldGrain.Kind, Int>>(), played)
    }

    @Test
    fun touchDownIsASoftTickScaledByStrength() {
        haptics.play(FieldHapticEvent.TouchDown(0.0))
        haptics.play(FieldHapticEvent.TouchDown(1.0))
        assertEquals(listOf(FieldGrain.Kind.low to 4, FieldGrain.Kind.low to 8), played)
    }

    @Test
    fun crossingsTickNoFasterThanTheGap() {
        haptics.play(FieldHapticEvent.TouchDown(0.5))
        now += 40_000_000
        haptics.play(FieldHapticEvent.Crossed(0.5))
        now += 45_000_000
        haptics.play(FieldHapticEvent.Crossed(1.0))
        now += 40_000_000
        haptics.play(FieldHapticEvent.Crossed(1.0))
        assertEquals(listOf(FieldGrain.Kind.low to 6, FieldGrain.Kind.fine to 6), played)
    }

    @Test
    fun liftTicksOnlyAfterADrag() {
        haptics.play(FieldHapticEvent.Lift(moved = false))
        haptics.play(FieldHapticEvent.Lift(moved = true))
        assertEquals(listOf(FieldGrain.Kind.low to 5), played)
    }

    @Test
    fun grainLevelsSpanZeroToOne() {
        assertEquals(0, FieldGrain.level(-1.0))
        assertEquals(FieldGrain.LEVELS - 1, FieldGrain.level(2.0))
        assertEquals(0f, FieldGrain.scale(0))
        assertEquals(1f, FieldGrain.scale(FieldGrain.LEVELS - 1))
    }

    @Test
    fun testValueIsInert() {
        HapticsClient.testValue.field(FieldHapticEvent.TouchDown(1.0))
    }
}
