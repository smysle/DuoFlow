package dev.margbug.mydouyin.tv.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import org.junit.Assert.assertTrue
import org.junit.Test

/** The focused item reads from 2–3 m on a dark TV in every mode (#311). */
class FocusStyleTest {
    private fun contrast(a: Color, b: Color): Float {
        val (hi, lo) = listOf(a.luminance(), b.luminance()).sortedDescending()
        return (hi + 0.05f) / (lo + 0.05f)
    }

    /** The ring sits on the dark UI past a gap: a mode's accent (MyTV violet 4.8:1, 红果 red 6.4:1) fails this. */
    @Test
    fun focusRingStandsOutFromTheDarkUi() {
        for (bg in listOf(TvColors.ground, TvColors.surface, TvColors.surfaceHigh)) {
            val c = contrast(TvColors.focusRing, bg)
            assertTrue("focus ring on $bg: $c:1", c >= 7f)
        }
    }

    /** Around a focused tab or episode that is also selected, the ring still reads in every mode. */
    @Test
    fun focusRingStandsOutFromEverySelectedTint() {
        for (mode in Mode.entries) {
            val tint = Color(mode.fallbackAccent).copy(alpha = 0.5f).compositeOver(TvColors.ground)
            val c = contrast(TvColors.focusRing, tint)
            assertTrue("focus ring on ${mode.name}'s selected tint: $c:1", c >= 4.5f)
        }
    }

    @Test
    fun focusedFillIsLighterThanEveryRestingSurface() {
        for (bg in listOf(TvColors.ground, TvColors.surface, TvColors.surfaceHigh)) {
            val c = contrast(TvColors.focusFill, bg)
            assertTrue("focus fill on $bg: $c:1", c >= 1.5f)
        }
    }
}
