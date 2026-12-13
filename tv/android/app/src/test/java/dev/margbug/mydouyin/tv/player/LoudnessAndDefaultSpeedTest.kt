package dev.margbug.mydouyin.tv.player

import android.content.ContextWrapper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessingPipeline
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.AudioProcessor.AudioFormat
import androidx.media3.common.util.UnstableApi
import com.google.common.collect.ImmutableList
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.TvSettings
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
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
    fun pipelineCanPollOutputBeforeFirstPcmBuffer() {
        val pipeline = AudioProcessingPipeline(ImmutableList.of(LoudnessAudioProcessor()))
        pipeline.configure(AudioFormat(48_000, 1, C.ENCODING_PCM_16BIT))
        pipeline.flush()
        assertTrue(pipeline.isOperational)
        assertFalse(pipeline.output.hasRemaining())
    }

    @Test
    fun emptyInputProducesNoOutputAtUnityOrWithGain() {
        for (gain in listOf(1f, 2f)) {
            val processor = LoudnessAudioProcessor()
            processor.targetGain = gain
            processor.configure(AudioFormat(48_000, 1, C.ENCODING_PCM_16BIT))
            processor.flush()
            processor.queueInput(AudioProcessor.EMPTY_BUFFER)
            assertFalse(processor.output.hasRemaining())
            processor.queueInput(ByteBuffer.allocateDirect(0))
            assertFalse(processor.output.hasRemaining())
        }
    }

    @Test
    fun emptyInputPreservesPendingPcm() {
        for (gain in listOf(1f, 2f)) {
            val processor = LoudnessAudioProcessor()
            processor.targetGain = gain
            processor.configure(AudioFormat(48_000, 1, C.ENCODING_PCM_16BIT))
            processor.flush()
            val input = ByteBuffer.allocateDirect(2).order(ByteOrder.nativeOrder())
            input.putShort(1000).flip()
            processor.queueInput(input)
            processor.queueInput(AudioProcessor.EMPTY_BUFFER)
            val output = processor.output
            assertEquals(2, output.remaining())
            assertEquals((1000 * gain).toInt(), output.short.toInt())
        }
    }

    @Test
    fun requeuedOutputConsumesOnlyItsRemainingSamples() {
        val processor = LoudnessAudioProcessor()
        processor.configure(AudioFormat(48_000, 1, C.ENCODING_PCM_16BIT))
        processor.flush()
        val input = ByteBuffer.allocateDirect(6).order(ByteOrder.nativeOrder())
        input.putShort(100).putShort(200).putShort(300).flip()
        processor.queueInput(input)
        val previous = processor.output
        previous.position(2)
        previous.limit(4)
        processor.queueInput(previous)
        assertEquals(4, previous.position())
        assertFalse(previous.hasRemaining())
        val output = processor.output
        assertEquals(2, output.remaining())
        assertEquals(200, output.short.toInt())
    }

    @Test
    fun unityConsumesOnlyRemainingPcmAcrossFlushAndReset() {
        val processor = LoudnessAudioProcessor()
        fun passThrough(encoding: Int) {
            processor.configure(AudioFormat(48_000, 1, encoding))
            processor.flush()
            assertFalse(processor.isEnded)
            val input = ByteBuffer.allocateDirect(12).order(ByteOrder.nativeOrder())
            input.putFloat(0f).putFloat(-0.75f).flip()
            input.position(4)
            val expected = ByteBuffer.allocate(4).order(ByteOrder.nativeOrder())
            expected.putFloat(-0.75f).flip()
            processor.queueInput(input)
            assertEquals(8, input.position())
            assertFalse(input.hasRemaining())
            assertEquals(expected, processor.output)
            processor.queueEndOfStream()
            assertTrue(processor.isEnded)
        }
        passThrough(C.ENCODING_PCM_16BIT)
        passThrough(C.ENCODING_PCM_FLOAT)
        processor.reset()
        assertFalse(processor.isActive)
        passThrough(C.ENCODING_PCM_16BIT)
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
