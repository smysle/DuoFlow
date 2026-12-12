package dev.margbug.mydouyin.tv.player

import android.content.ContextWrapper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor.AudioFormat
import androidx.media3.common.util.UnstableApi
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.TvSettings
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Test

@OptIn(UnstableApi::class)
class LoudnessAndDefaultSpeedTest {
    private var prefs = TvSettings(defaultSpeed = 1.25f)
    private val playback = PlaybackController(
        ContextWrapper(null), CoroutineScope(Dispatchers.Unconfined), { null }, { prefs }, {},
    )

    private fun open(id: String, episode: Int = 0, live: Boolean = false, quality: String = "") {
        val source = if (live) Mode.LIVE else Mode.HONGGUO
        playback.applyOpenedState(
            PlaySession(
                "$id-$episode-$quality", source, id, isLive = live,
                streamUrl = "https://example.org/media", currentEpisodeIndex = episode,
            ),
            PlayRequest(source, id, episodeIndex = episode, quality = quality),
        )
    }

    @Test
    fun manualSpeedSurvivesEpisodeAndQualityChangesUntilAnotherShowOrClose() {
        open("first")
        assertEquals(1.25f, playback.rate)
        prefs = prefs.copy(defaultSpeed = 1.5f)
        assertEquals(1.5f, playback.rate)
        playback.setPlaybackSpeed(0.75f)
        prefs = prefs.copy(defaultSpeed = 2f)
        assertEquals(0.75f, playback.rate)
        open("first", episode = 1)
        assertEquals(0.75f, playback.rate)
        open("first", episode = 1, quality = "1080P")
        assertEquals(0.75f, playback.rate)
        open("second")
        assertEquals(2f, playback.rate)
        playback.setPlaybackSpeed(0.5f)
        playback.close()
        assertEquals(2f, playback.rate)
    }

    @Test
    fun liveAlwaysRunsAtNormalSpeedAndInvalidDefaultsFallBackToNormal() {
        open("video")
        playback.boost(true)
        open("room", live = true)
        assertEquals(1f, playback.rate)
        playback.setPlaybackSpeed(1.5f)
        playback.boost(true)
        assertEquals(1f, playback.rate)
        open("video")
        assertEquals(1.25f, playback.rate)
        prefs = prefs.copy(defaultSpeed = 1.75f)
        open("other")
        assertEquals(1f, playback.rate)
    }

    @Test
    fun pcm16AttenuatesBoostsAndBypassesWithoutReconfiguring() {
        val processor = LoudnessAudioProcessor()
        processor.configure(AudioFormat(48_000, 1, C.ENCODING_PCM_16BIT))
        processor.flush()
        fun samples(gain: Float, vararg values: Int): List<Int> {
            processor.targetGain = gain
            val input = ByteBuffer.allocateDirect(values.size * 2).order(ByteOrder.nativeOrder())
            for (value in values) input.putShort(value.toShort())
            input.flip()
            processor.queueInput(input)
            val output = processor.output
            return List(output.remaining() / 2) { output.short.toInt() }
        }
        assertEquals(listOf(6000, -6000), samples(0.5f, 12000, -12000))
        assertEquals(listOf(24000, -24000), samples(2f, 12000, -12000))
        assertEquals(listOf(29984, -29984, 32393, -32393), samples(2f, 15000, -15000, 32767, -32768))
        assertEquals(listOf(32767, -32768), samples(1.005f, 32767, -32768))
    }

    @Test
    fun floatPcmLimitsPeaksAtMaximumBoost() {
        val processor = LoudnessAudioProcessor()
        processor.configure(AudioFormat(48_000, 2, C.ENCODING_PCM_FLOAT))
        processor.flush()
        processor.targetGain = 2.81838f
        val input = ByteBuffer.allocateDirect(8).order(ByteOrder.nativeOrder())
        input.putFloat(0.1f).putFloat(-1f).flip()
        processor.queueInput(input)
        val output = processor.output
        assertEquals(0.281838f, output.float, 0.00001f)
        assertEquals(-0.98855f, output.float, 0.00001f)
    }
}
