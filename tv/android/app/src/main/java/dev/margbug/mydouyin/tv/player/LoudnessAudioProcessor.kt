package dev.margbug.mydouyin.tv.player

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor.AudioFormat
import androidx.media3.common.audio.BaseAudioProcessor
import androidx.media3.common.util.UnstableApi
import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.tanh

@OptIn(UnstableApi::class)
internal class LoudnessAudioProcessor : BaseAudioProcessor() {
    @Volatile var targetGain = 1f

    // Stay in the PCM chain at unity so a settings change needs no sink rebuild.
    override fun onConfigure(inputAudioFormat: AudioFormat): AudioFormat = when (inputAudioFormat.encoding) {
        C.ENCODING_PCM_16BIT, C.ENCODING_PCM_FLOAT -> inputAudioFormat
        else -> AudioFormat.NOT_SET
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        // Media3 polls with EMPTY_BUFFER, which is also the initial output buffer.
        if (!inputBuffer.hasRemaining()) return

        val gain = targetGain
        val position = inputBuffer.position()
        val limit = inputBuffer.limit()
        var output = replaceOutputBuffer(limit - position)
        if (output === inputBuffer) {
            // Reusing our own previous output cleared its range. Restore it and force a distinct buffer.
            inputBuffer.limit(limit)
            inputBuffer.position(position)
            output = replaceOutputBuffer(inputBuffer.capacity() + 1)
        }
        when {
            abs(gain - 1f) < 0.01f -> output.put(inputBuffer)
            inputAudioFormat.encoding == C.ENCODING_PCM_16BIT -> {
                while (inputBuffer.hasRemaining()) {
                    val sample = inputBuffer.short * (gain / 32768f)
                    output.putShort((softLimit(sample) * 32768f).roundToInt().toShort())
                }
            }
            inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT -> {
                while (inputBuffer.hasRemaining()) output.putFloat(softLimit(inputBuffer.float * gain))
            }
            else -> output.put(inputBuffer)
        }
        output.flip()
    }

    // Same -1 dBFS knee and -0.1 dBFS asymptote as internal/media/loudness.go.
    private fun softLimit(sample: Float): Float {
        val ceiling = 0.89125f
        val knee = 0.98855f - ceiling
        val magnitude = abs(sample)
        if (magnitude <= ceiling) return sample
        val limited = ceiling + knee * tanh((magnitude - ceiling) / knee)
        return if (sample < 0f) -limited else limited
    }
}
