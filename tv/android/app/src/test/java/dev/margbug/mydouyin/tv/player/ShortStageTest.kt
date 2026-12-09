package dev.margbug.mydouyin.tv.player

import android.content.ContextWrapper
import androidx.compose.ui.unit.dp
import androidx.media3.common.Player
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.TvSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShortStageTest {
    private fun controller() = PlaybackController(
        ContextWrapper(null),
        CoroutineScope(Dispatchers.Unconfined),
        { null },
        { TvSettings() },
        {},
    )

    private fun session(id: String, episode: Int = 0, aspect: Float = 9f / 16f) = PlaySession(
        sessionId = "s-$id-$episode",
        source = Mode.DOUYIN,
        id = id,
        streamUrl = "http://127.0.0.1/$id.mp4",
        aspectRatio = aspect,
        currentEpisodeIndex = episode,
    )

    private fun request(id: String, episode: Int = 0) = PlayRequest(Mode.DOUYIN, id, episodeIndex = episode)

    @Test
    fun stageAndPanelsStayPositiveAndUsableAcrossAllTvResolutionsAndAspects() {
        val screens = listOf(640.dp to 360.dp, 853.dp to 480.dp, 960.dp to 540.dp)
        val aspects = listOf(9f / 16f, 3f / 4f, 1f, 16f / 9f)
        for ((w, h) in screens) {
            for (aspect in aspects) {
                val layout = shortStageLayout(w, h, aspect)
                val tag = "${w.value.toInt()}x${h.value.toInt()} aspect=$aspect"
                assertTrue("$tag stage width positive", layout.stageSize.width > 0.dp)
                assertTrue("$tag stage height positive", layout.stageSize.height > 0.dp)
                assertTrue("$tag stage fits width", layout.stageSize.width <= w + 0.1.dp)
                assertTrue("$tag stage fits height", layout.stageSize.height <= h + 0.1.dp)
                assertEquals("$tag aspect preserved", aspect, layout.stageSize.width / layout.stageSize.height, 0.01f)
                assertTrue("$tag dock fits width", layout.dockMaxWidth >= 160.dp && layout.dockMaxWidth <= w - layout.edgeH * 2)
                assertTrue("$tag right panel fits screen", layout.rightPanelWidth <= w)
                val rightContent = layout.rightPanelWidth - layout.edgeH - layout.rightPanelStartPadding
                assertTrue("$tag right panel content >= 240dp (got $rightContent)", rightContent >= 240.dp - 0.1.dp)
            }
        }
    }

    @Test
    fun narrowProjectorAndStandardTvKeepExpectedStageGeometry() {
        // 720p@320dpi (640x360dp): previously maxWidth - 2*320dp collapsed stageW to 0dp (#267).
        val small = shortStageLayout(640.dp, 360.dp, 9f / 16f)
        assertEquals(202.5f, small.stageSize.width.value, 0.1f)
        assertEquals(360f, small.stageSize.height.value, 0.1f)
        assertTrue(small.rightPanelOverlapsStage)

        // Standard 1080p TV (960x540dp) with 9:16 keeps the right panel beside the video without overlap.
        val tvPortrait = shortStageLayout(960.dp, 540.dp, 9f / 16f)
        assertEquals(303.75f, tvPortrait.stageSize.width.value, 0.1f)
        assertEquals(540f, tvPortrait.stageSize.height.value, 0.1f)
        assertFalse(tvPortrait.rightPanelOverlapsStage)
        assertEquals(328.125f, tvPortrait.rightPanelWidth.value, 0.2f)

        // 3:4 on 960x540dp fills full height instead of shrinking, floating the right panel over the edge.
        val tvThreeFour = shortStageLayout(960.dp, 540.dp, 3f / 4f)
        assertEquals(405f, tvThreeFour.stageSize.width.value, 0.1f)
        assertEquals(540f, tvThreeFour.stageSize.height.value, 0.1f)
        assertTrue(tvThreeFour.rightPanelOverlapsStage)
    }

    @Test
    fun switchFlowKeepsCoverUntilNewSessionRendersFirstFrame() {
        val pb = controller()
        val card1 = MediaCard(Mode.DOUYIN, "v1", aspect = Aspect.VERTICAL, isVertical = true)
        val card2 = MediaCard(Mode.DOUYIN, "v2", aspect = Aspect.LANDSCAPE, isVertical = false)

        // Initial switch to v1 before resolve completes.
        pb.prepareSwitch(card1)
        assertTrue(pb.switching)
        assertFalse(pb.renderedFirstFrame)
        assertEquals(Aspect.VERTICAL.ratio, pb.videoAspect, 0.001f)
        assertEquals(
            ShortStageOverlay.LOADING,
            shortStageOverlay(pb.session, card1.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )

        // Stale first-frame callback while switching must not clear the cover.
        pb.onFirstFrameRendered()
        assertFalse(pb.renderedFirstFrame)

        // v1 resolves and prepares: cover stays opaque until ExoPlayer draws frame 1.
        pb.applyOpenedState(session("v1"), request("v1"), startAtSec = 0, origin = card1)
        assertFalse(pb.switching)
        assertFalse(pb.renderedFirstFrame)
        assertEquals(
            ShortStageOverlay.LOADING,
            shortStageOverlay(pb.session, card1.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )

        // v1 renders first frame: cover lifts.
        pb.onFirstFrameRendered()
        assertTrue(pb.renderedFirstFrame)
        assertEquals(
            ShortStageOverlay.NONE,
            shortStageOverlay(pb.session, card1.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )

        // User steps to v2: old video stops immediately and v2's opaque cover appears before resolve returns.
        pb.prepareSwitch(card2)
        assertTrue(pb.switching)
        assertFalse(pb.renderedFirstFrame)
        assertEquals(Aspect.LANDSCAPE.ratio, pb.videoAspect, 0.001f)
        assertEquals(
            ShortStageOverlay.LOADING,
            shortStageOverlay(pb.session, card2.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )

        // v2 resolves -> still covered until v2 renders its first frame.
        pb.applyOpenedState(session("v2", aspect = 16f / 9f), request("v2"), startAtSec = 0, origin = card2)
        assertEquals(
            ShortStageOverlay.LOADING,
            shortStageOverlay(pb.session, card2.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )
        pb.onFirstFrameRendered()
        assertEquals(
            ShortStageOverlay.NONE,
            shortStageOverlay(pb.session, card2.id, pb.switching, pb.renderedFirstFrame, pb.error != null),
        )
    }

    @Test
    fun firstFrameFallbackClearsCoverWhenPlaybackAdvancesWithoutCallback() {
        val pb = controller()
        pb.applyOpenedState(session("v1"), request("v1"), startAtSec = 5, origin = null)
        assertFalse(pb.renderedFirstFrame)

        // Not playing or buffering does not clear the cover.
        assertFalse(pb.checkFirstFrameFallback(isPlayingNow = false, playbackState = Player.STATE_READY, currentPositionMs = 5_400L))
        assertFalse(pb.checkFirstFrameFallback(isPlayingNow = true, playbackState = Player.STATE_BUFFERING, currentPositionMs = 5_400L))

        // Keyframe starts earlier than resumeAtMs (4800ms < 5000ms): anchor adjusts, then advancing >=150ms clears cover.
        assertFalse(pb.checkFirstFrameFallback(isPlayingNow = true, playbackState = Player.STATE_READY, currentPositionMs = 4_800L))
        assertFalse(pb.checkFirstFrameFallback(isPlayingNow = true, playbackState = Player.STATE_READY, currentPositionMs = 4_900L))
        assertTrue(pb.checkFirstFrameFallback(isPlayingNow = true, playbackState = Player.STATE_READY, currentPositionMs = 4_960L))
        assertTrue(pb.renderedFirstFrame)
    }

    @Test
    fun qualitySwitchOnSameVideoKeepsPictureAndFailedSwitchShowsErrorOverlay() {
        val pb = controller()
        val s1 = session("v1", episode = 0)
        pb.applyOpenedState(s1, request("v1"), startAtSec = 0, origin = null)
        pb.onFirstFrameRendered()
        assertTrue(pb.renderedFirstFrame)

        // Quality switch re-opens the same video & episode without prepareSwitch(): no cover flash.
        pb.applyOpenedState(s1.copy(sessionId = "s-v1-hq"), request("v1").copy(quality = "1080p"), startAtSec = 42, origin = null)
        assertTrue(pb.renderedFirstFrame)
        assertEquals(
            ShortStageOverlay.NONE,
            shortStageOverlay(pb.session, "v1", pb.switching, pb.renderedFirstFrame, pb.error != null),
        )

        // Failed quality switch does not clobber playing state.
        pb.failSwitch("ignored")
        assertNull(pb.error)

        // Failed video switch stops loading spinner and shows error over the cover.
        pb.prepareSwitch(MediaCard(Mode.DOUYIN, "v2", aspect = Aspect.VERTICAL, isVertical = true))
        pb.failSwitch("网络错误")
        assertFalse(pb.switching)
        assertEquals("网络错误", pb.error)
        assertEquals(
            ShortStageOverlay.ERROR,
            shortStageOverlay(pb.session, "v2", pb.switching, pb.renderedFirstFrame, pb.error != null),
        )
    }

    @Test
    fun ximalayaAudioStageTracksPlaybackStateAndLeavesVideoModesUntouched() {
        val origin = MediaCard(
            source = Mode.XIMALAYA,
            id = "12580785",
            title = "三体（全集）",
            subtitle = "有声书 · 240集",
            author = "729声工场",
            cover = "http://127.0.0.1/cover.jpg",
        )
        assertNull(audioStageInfo(session("v1"), null, "", isPlaying = true, buffering = false))

        val resolving = requireNotNull(audioStageInfo(null, origin, origin.cover, isPlaying = false, buffering = true))
        assertEquals("三体（全集）", resolving.albumTitle)
        assertEquals("主播 · 729声工场", resolving.authorLine)
        assertEquals("正在解析音频…", resolving.statusText)
        assertFalse(resolving.active)

        val xmSession = PlaySession(
            sessionId = "xm-1",
            source = Mode.XIMALAYA,
            id = "12580785",
            title = "三体（全集）",
            subtitle = "",
            author = "729声工场",
            streamUrl = "http://127.0.0.1/9002.m4a",
            episodes = listOf(
                Episode(index = 0, id = "9001", title = "第一集 科学边界"),
                Episode(index = 1, id = "9002", title = "第二集 台球"),
                Episode(index = 2, id = "9003", title = "第三集 射手与农场主"),
            ),
            currentEpisodeIndex = 1,
        )
        val playing = requireNotNull(audioStageInfo(xmSession, origin, origin.cover, isPlaying = true, buffering = false))
        assertEquals("三体（全集）", playing.albumTitle)
        assertEquals("第二集 台球", playing.episodeTitle)
        assertEquals("第 2 / 3 集", playing.episodeProgress)
        assertEquals("正在收听", playing.statusText)
        assertTrue(playing.active)

        val paused = requireNotNull(audioStageInfo(xmSession.copy(subtitle = "三体（全集）"), origin, "", isPlaying = false, buffering = false))
        assertEquals("duplicate subtitle matching album title is collapsed", "", paused.episodeTitle)
        assertEquals("已暂停", paused.statusText)
        assertFalse(paused.active)

        val buffering = requireNotNull(audioStageInfo(xmSession, origin, "", isPlaying = true, buffering = true))
        assertEquals("缓冲中…", buffering.statusText)
        assertFalse(buffering.active)
    }
}
