package dev.margbug.mydouyin.tv.remote

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyRepeatFilterTest {
    private val menu = 82
    private val left = 21
    private val filter = KeyRepeatFilter(50)

    /**
     * One press as the activity sees it: a DOWN, then the UP [gap] ms later. Returns whether both
     * reached the state machine.
     */
    private fun press(code: Int, downAt: Long, gap: Long = 2): Boolean {
        val downDropped = filter.dropDown(code, downAt)
        val upDropped = filter.dropUp(code, downAt + gap)
        return !downDropped && !upDropped
    }

    /** The MiTV 4 sends two pairs for one short press, about 3 ms apart (#112). */
    @Test
    fun secondPairOfOneMenuPressIsDropped() {
        assertTrue("first pair reaches the machine", press(menu, 1000))
        assertTrue("second pair is the same press", filter.dropDown(menu, 1005))
        assertTrue("its UP is dropped with it", filter.dropUp(menu, 1007))
    }

    /** After a dropped repeat the next press works again: the dock can be opened a second time. */
    @Test
    fun aLaterPressAfterADroppedRepeatIsKept() {
        press(menu, 1000)
        filter.dropDown(menu, 1005)
        filter.dropUp(menu, 1007)
        assertTrue(press(menu, 2000))
    }

    /** A deliberate second press comes after the window and is not merged into the first. */
    @Test
    fun aSecondPressAfterTheWindowIsKept() {
        assertTrue(press(menu, 1000))
        assertTrue(press(menu, 1000 + 2 + 51))
    }

    /** Only the same key is a repeat: MENU then OK is two different presses. */
    @Test
    fun aDifferentKeyIsNotARepeat() {
        assertTrue(press(menu, 1000))
        assertTrue(press(left, 1005))
    }

    /** A held key keeps its auto-repeats: seeking with a held ← must keep stepping. */
    @Test
    fun heldKeyRepeatsAreKept() {
        assertFalse(filter.dropDown(left, 1000))
        assertFalse("an auto-repeat DOWN is not a new press", filter.dropDown(left, 1400))
        assertFalse(filter.dropUp(left, 1600))
    }
}
