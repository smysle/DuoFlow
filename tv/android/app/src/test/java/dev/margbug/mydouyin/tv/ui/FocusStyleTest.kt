package dev.margbug.mydouyin.tv.ui

import android.content.res.Configuration
import android.view.KeyEvent
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.isTvPromotionKey
import dev.margbug.mydouyin.tv.ui.theme.TvColors
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The focused item reads from 2–3 m on a dark TV in every mode (#311, #489). */
class FocusStyleTest {
    private fun contrast(a: Color, b: Color): Float {
        val (hi, lo) = listOf(a.luminance(), b.luminance()).sortedDescending()
        return (hi + 0.05f) / (lo + 0.05f)
    }

    /** The ring sits on the dark UI: a mode's accent (MyTV violet 4.8:1, 红果 red 6.4:1) fails this. */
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
            assertTrue("focus fill on $bg: $c:1", c >= 2.0f)
        }
    }

    @Test
    fun whiteTextReadsClearlyOnFocusFill() {
        val c = contrast(TvColors.text, TvColors.focusFill)
        assertTrue("white text on focusFill: $c:1", c >= 7.0f)
    }

    @Test
    fun focusedPillInvertsWithHighContrast() {
        for (bg in listOf(TvColors.ground, TvColors.surface, TvColors.surfaceHigh)) {
            val pillVsBg = contrast(TvColors.focusPillFill, bg)
            assertTrue("focused pill fill on $bg: $pillVsBg:1", pillVsBg >= 10f)
        }
        val textOnPill = contrast(TvColors.focusPillText, TvColors.focusPillFill)
        assertTrue("focused pill text on pill fill: $textOnPill:1", textOnPill >= 14f)
    }

    /** Android 5.1 (API 22) AOSP boxes often claim UI_MODE_TYPE_NORMAL + FEATURE_TOUCHSCREEN (#489). */
    @Test
    fun detectIsTvDeviceCatchesApi22LegacyBoxes() {
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = true,
                hasLeanback = false,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv.legacy",
                versionName = "0.3.3-tv",
            ),
        )
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = true,
                hasLeanback = false,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv-api22",
            ),
        )
    }

    @Test
    fun detectIsTvDeviceRecognizesTvFeaturesAndDistinguishesPhones() {
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_TELEVISION,
                hasTouchscreen = true,
                hasLeanback = false,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv",
            ),
        )
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = true,
                hasLeanback = true,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv",
            ),
        )
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = true,
                hasLeanback = false,
                hasTelevisionFeature = true,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv",
            ),
        )
        assertTrue(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = false,
                hasLeanback = false,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv",
            ),
        )
        assertFalse(
            detectIsTvDevice(
                uiModeType = Configuration.UI_MODE_TYPE_NORMAL,
                hasTouchscreen = true,
                hasLeanback = false,
                hasTelevisionFeature = false,
                packageName = "dev.margbug.mydouyin.tv",
                versionName = "0.3.3-tv",
            ),
        )
    }

    @Test
    fun tvPromotionKeysPromoteOnlyOnRemoteNavigationKeys() {
        for (code in listOf(
            KeyEvent.KEYCODE_DPAD_UP,
            KeyEvent.KEYCODE_DPAD_DOWN,
            KeyEvent.KEYCODE_DPAD_LEFT,
            KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.KEYCODE_DPAD_CENTER,
            KeyEvent.KEYCODE_MENU,
            KeyEvent.KEYCODE_CAPTIONS,
            KeyEvent.KEYCODE_CHANNEL_UP,
            KeyEvent.KEYCODE_CHANNEL_DOWN,
        )) {
            assertTrue("expected keyCode $code to promote TV mode", isTvPromotionKey(code))
        }
        for (code in listOf(
            KeyEvent.KEYCODE_BACK,
            KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            KeyEvent.KEYCODE_A,
        )) {
            assertFalse("keyCode $code must not falsely promote TV mode", isTvPromotionKey(code))
        }
    }
}
