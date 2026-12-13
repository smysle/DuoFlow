package dev.margbug.mydouyin.tv.player

import android.app.ActivityManager
import android.content.Context
import android.os.SystemClock
import android.util.Log
import androidx.annotation.OptIn
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import dev.margbug.mydouyin.tv.core.Aspect
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreJson
import dev.margbug.mydouyin.tv.core.DanmakuItem
import dev.margbug.mydouyin.tv.core.DanmakuMode
import dev.margbug.mydouyin.tv.core.DanmakuPage
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.ProgressReport
import dev.margbug.mydouyin.tv.core.StreamType
import dev.margbug.mydouyin.tv.core.SubtitleTrack
import dev.margbug.mydouyin.tv.core.TvSettings
import dev.margbug.mydouyin.tv.core.isDouyinShortVideo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import okhttp3.WebSocket
import okhttp3.WebSocketListener

/**
 * Owns the single ExoPlayer. TV SoCs allow one or two hardware decoders, so [suspend] (Activity
 * onStop) releases the player and its MediaCodecs outright, and [resume] (onStart) rebuilds it at
 * the saved position without the user noticing.
 */
@OptIn(UnstableApi::class)
class PlaybackController(
    private val context: Context,
    private val scope: CoroutineScope,
    private val client: () -> CoreClient?,
    private val settings: () -> TvSettings,
    /** Playback reached the end (or the outro to skip): the owner picks what plays next. */
    private val onEnded: () -> Unit,
    /** Live stream hit a playback error: return true if the owner took over recovery (downgrade/reconnect). */
    private val onLiveError: (PlaybackException) -> Boolean = { false },
    /** Live stream suffered chronic buffering stalls after rendering frames: return true if the owner downgraded. */
    private val onLiveStall: () -> Boolean = { false },
    private val clockMs: () -> Long = { SystemClock.uptimeMillis() },
) {
    var player: ExoPlayer? by mutableStateOf(null)
        private set
    var session: PlaySession? by mutableStateOf(null)
        private set
    var request: PlayRequest? by mutableStateOf(null)
        private set
    var isPlaying by mutableStateOf(false)
        private set
    var buffering by mutableStateOf(false)
        private set
    /** True between starting a video/episode switch and [open] receiving the resolved session (#265). */
    var switching by mutableStateOf(false)
        private set
    /** True once the active session has rendered its first video frame, or playback has advanced past it (#265). */
    var renderedFirstFrame by mutableStateOf(false)
        private set
    /**
     * True during an in-series episode handoff after a frame of that series has rendered (#492).
     * Holds the previous episode's frame on the surface without flashing the series poster cover.
     */
    var preserveSeriesFrame by mutableStateOf(false)
        private set
    var error: String? by mutableStateOf(null)
        private set
    /** A manual pick lasts for this title, including episode and quality changes. */
    private var speedOverride by mutableStateOf<Float?>(null)
    val speed: Float
        get() = if (session?.isLive == true) 1f else speedOverride ?: normalizeDefaultSpeed(settings().defaultSpeed)
    /** A held 2× (long press, held →) plays over [speed] and hands back to it on release. */
    var boosted by mutableStateOf(false)
        private set
    internal val rate: Float get() = if (boosted) BOOST_SPEED else speed
    private var placeholderAspect by mutableFloatStateOf(16f / 9f)
    internal var measuredAspect by mutableStateOf<Float?>(null)
        private set
    val videoAspect: Float get() = measuredAspect ?: placeholderAspect
    internal var manualLandscape by mutableStateOf<Boolean?>(null)
    var cues: CueTrack? by mutableStateOf(null)
        private set
    var subtitleId: String? by mutableStateOf(null)
        private set

    val danmaku = DanmakuScheduler()
    private var resumeAtMs = 0L
    private var resumePlaying = true
    private var firstFrameAnchorMs = 0L
    private var progressJob: Job? = null
    private var firstFrameJob: Job? = null
    private var liveSocket: WebSocket? = null
    private val loadedSegments = HashSet<Int>()
    private var endedFired = false
    /** True while paused by the sleep timer, so [suspend] tears down instead of keeping audio alive. */
    private var pausedForSleep = false
    /** True while [MainActivity.onStop] left pure-audio Ximalaya playback running in the background. */
    private var suspendedInBackground = false
    private var audioServiceRunning = false
    private var lastAudioNotifTitle = ""
    private var lastAudioNotifSubtitle = ""
    private var lastAudioNotifPlaying = false
    /** Core session ID that has not yet been torn down with `DELETE /api/v1/play/{id}` (#468). */
    private var activeCoreSessionId: String? = null
    private val liveStallTracker = LiveStallTracker()
    private var behindLiveWindowRecoveries = 0
    private var lastBehindLiveWindowAtMs = Long.MIN_VALUE

    private val serviceBridge = object : AudioPlaybackService.ControlBridge {
        override fun togglePlayPause() = this@PlaybackController.togglePlayPause()
        override fun stopFromNotification() = this@PlaybackController.stopFromNotification()
    }

    private val listener = object : Player.Listener {
        override fun onIsPlayingChanged(playing: Boolean) {
            if (!switching) isPlaying = playing
            syncAudioService()
        }
        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (!switching && !playWhenReady) isPlaying = false
            syncAudioService()
        }
        override fun onPlaybackStateChanged(state: Int) {
            if (switching) return
            buffering = state == Player.STATE_BUFFERING
            if (state == Player.STATE_ENDED) fireEnded()
            checkLiveStall(state, player?.playWhenReady == true)
            syncAudioService()
        }
        override fun onRenderedFirstFrame() {
            onFirstFrameRendered()
        }
        override fun onPlayerError(e: PlaybackException) {
            handlePlayerError(e)
        }
        override fun onVideoSizeChanged(size: VideoSize) = onVideoSize(size)
    }

    /** The card the user opened; its author id and badge go into progress reports. */
    private var origin: MediaCard? = null

    /** Stops the current stream at once while the next video or episode is being resolved (#265). */
    fun prepareSwitch(targetCard: MediaCard? = null) {
        val keepAudioService = audioServiceRunning &&
            session?.source == Mode.XIMALAYA &&
            (targetCard == null || targetCard.source == Mode.XIMALAYA)
        if (!switching && !endedFired) reportProgress(flush = true)
        progressJob?.cancel()
        firstFrameJob?.cancel()
        firstFrameJob = null
        closeLive()
        closeCoreSession()
        danmaku.clear()
        loadedSegments.clear()
        switching = true
        pausedForSleep = false
        renderedFirstFrame = false
        preserveSeriesFrame = false
        buffering = true
        error = null
        endedFired = false
        resetLiveRecovery()
        placeholderAspect = targetCard?.let { expectedAspectFor(it) } ?: videoAspect
        // A queued card can repeat the same video ID. Restore orientation before it resolves.
        if (targetCard != null && session?.isDouyinShortVideo == true) manualLandscape = null
        measuredAspect = null
        player?.let { p ->
            p.playWhenReady = false
            p.stop()
            p.clearMediaItems()
        }
        isPlaying = false
        if (!keepAudioService) stopAudioService()
    }

    /** True when switching episodes within the currently visible multi-episode video series (#492). */
    internal fun canSeamlessEpisodeSwitch(): Boolean {
        val s = session ?: return false
        return s.episodes.size > 1 &&
            s.source != Mode.XIMALAYA &&
            (renderedFirstFrame || preserveSeriesFrame)
    }

    /**
     * Stop loading and decoding while keeping the surface and last series frame (#492).
     */
    fun prepareEpisodeSwitch() {
        if (!canSeamlessEpisodeSwitch()) {
            prepareSwitch()
            return
        }
        if (!switching && !endedFired) reportProgress(flush = true)
        progressJob?.cancel()
        firstFrameJob?.cancel()
        firstFrameJob = null
        closeLive()
        danmaku.clear()
        loadedSegments.clear()
        switching = true
        preserveSeriesFrame = true
        pausedForSleep = false
        renderedFirstFrame = false
        buffering = true
        error = null
        endedFired = false
        resetLiveRecovery()
        player?.let { p ->
            p.playWhenReady = false
            if (p.isCommandAvailable(Player.COMMAND_STOP)) p.stop()
        }
        closeCoreSession()
        isPlaying = false
    }

    /** Ends a pending switch when resolving the next stream fails, keeping the error visible on stage. */
    fun failSwitch(message: String) {
        if (!switching) return
        switching = false
        buffering = false
        error = message
        stopAudioService()
    }

    /** Starts [session]. [startAtSec] overrides the session's resume point (handoff, route/quality switch). */
    fun open(session: PlaySession, request: PlayRequest, startAtSec: Int? = null, origin: MediaCard? = null) {
        if (!switching && !endedFired) reportProgress(flush = true)
        applyOpenedState(session, request, startAtSec, origin)
        val p = player ?: build()
        prepare(p, session)
        loadOverlays(session)
        startProgressLoop()
        if (!renderedFirstFrame) startFirstFrameFallback(session.sessionId)
        syncAudioService()
    }

    internal fun applyOpenedState(session: PlaySession, request: PlayRequest, startAtSec: Int? = null, origin: MediaCard? = null) {
        val previous = this.session
        val previousCoreId = activeCoreSessionId
        val nextCoreId = session.sessionId.takeIf { it.isNotBlank() }
        activeCoreSessionId = nextCoreId
        if (previousCoreId != null && previousCoreId != nextCoreId) {
            closeCoreSession(previousCoreId)
        }
        val sameItem = previous != null &&
            previous.source == session.source &&
            previous.id == session.id
        val sameEpisode = sameItem && previous.currentEpisodeIndex == session.currentEpisodeIndex
        val keepRendered = !switching &&
            renderedFirstFrame &&
            sameEpisode &&
            (!session.isLive || previous.streamUrl == session.streamUrl)
        val keepSeriesFrame = sameItem &&
            previous.episodes.size > 1 &&
            session.episodes.size > 1 &&
            session.source != Mode.XIMALAYA &&
            !keepRendered &&
            (renderedFirstFrame || preserveSeriesFrame)
        if (!sameItem || session.isLive) {
            speedOverride = null
            boosted = false
        }
        if (!sameEpisode) manualLandscape = null
        measuredAspect = null
        this.session = session
        this.request = request
        if (origin != null && origin.source == session.source && origin.id == session.id) this.origin = origin
        else if (this.origin?.id != session.id) this.origin = null
        switching = false
        pausedForSleep = false
        renderedFirstFrame = keepRendered
        preserveSeriesFrame = keepSeriesFrame
        error = null
        endedFired = false
        behindLiveWindowRecoveries = 0
        lastBehindLiveWindowAtMs = Long.MIN_VALUE
        liveStallTracker.reset(clearCooldown = !sameItem)
        placeholderAspect = session.aspectRatio.takeIf { it > 0f }
            ?: this.origin?.let { expectedAspectFor(it) }
            ?: if (session.isVertical) Aspect.VERTICAL.ratio else Aspect.LANDSCAPE.ratio
        var start = if (session.isLive) 0 else (startAtSec ?: session.resumePositionSec)
        if (!session.isLive && settings().skipIntroOutro && session.skipIntroSec > 0 && start < session.skipIntroSec) start = session.skipIntroSec
        resumeAtMs = start * 1000L
        firstFrameAnchorMs = resumeAtMs
        resumePlaying = true
    }

    fun close() {
        if (!switching) reportProgress(flush = true)
        progressJob?.cancel()
        firstFrameJob?.cancel()
        firstFrameJob = null
        closeLive()
        closeCoreSession()
        stopAudioService()
        AudioPlaybackService.detach(serviceBridge)
        player?.release()
        player = null
        session = null
        measuredAspect = null
        manualLandscape = null
        request = null
        origin = null
        switching = false
        pausedForSleep = false
        suspendedInBackground = false
        renderedFirstFrame = false
        preserveSeriesFrame = false
        firstFrameAnchorMs = 0L
        isPlaying = false
        buffering = false
        error = null
        cues = null
        danmaku.clear()
        speedOverride = null
        boosted = false
        resetLiveRecovery()
    }

    internal fun resetLiveRecovery() {
        behindLiveWindowRecoveries = 0
        lastBehindLiveWindowAtMs = Long.MIN_VALUE
        liveStallTracker.reset(clearCooldown = true)
    }

    internal val diagnostics = PlaybackDiagnostics { session }
    private var recoveredSessionId: String? = null

    private fun onVodCodecOrFreezeError(s: PlaySession, reason: String): Boolean {
        val p = player ?: return false
        if (s.isLive || s.source == Mode.XIMALAYA || recoveredSessionId == s.sessionId) return false
        recoveredSessionId = s.sessionId
        buffering = true
        error = null
        // Finish dispatching Media3's error/idle callbacks before releasing the old player.
        scope.launch(Dispatchers.Main) {
            if (switching || player !== p || session?.sessionId != s.sessionId) return@launch
            resumeAtMs = p.currentPosition.coerceAtLeast(0)
            resumePlaying = p.playWhenReady
            diagnostics.record("codec_recovery $reason @${resumeAtMs}ms")
            p.removeListener(listener)
            p.release()
            player = null
            resume()
        }
        return true
    }

    internal fun handlePlayerError(e: PlaybackException) {
        if (switching) return
        player?.let(diagnostics::sample)
        diagnostics.record(e)
        val s = session
        if (s != null && !s.isLive) {
            when (e.errorCode) {
                PlaybackException.ERROR_CODE_DECODING_FAILED,
                PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
                PlaybackException.ERROR_CODE_DECODING_RESOURCES_RECLAIMED ->
                    if (onVodCodecOrFreezeError(s, e.errorCodeName)) return
            }
        }
        if (s?.isLive == true) {
            if (e.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW) {
                val now = clockMs()
                if (lastBehindLiveWindowAtMs != Long.MIN_VALUE && now - lastBehindLiveWindowAtMs > BEHIND_LIVE_WINDOW_RESET_MS) {
                    behindLiveWindowRecoveries = 0
                }
                if (behindLiveWindowRecoveries < MAX_BEHIND_LIVE_WINDOW_RECOVERIES) {
                    behindLiveWindowRecoveries++
                    diagnostics.record("live_recovery ${e.errorCodeName}")
                    lastBehindLiveWindowAtMs = now
                    error = null
                    buffering = true
                    player?.let { p ->
                        p.seekToDefaultPosition()
                        p.prepare()
                        p.play()
                    }
                    syncAudioService()
                    return
                }
            }
            if (onLiveError(e)) {
                diagnostics.record("live_recovery ${e.errorCodeName}")
                error = null
                buffering = true
                syncAudioService()
                return
            }
        }
        error = "播放失败：${e.errorCodeName}"
        syncAudioService()
    }

    internal fun checkLiveStall(playbackState: Int, playWhenReady: Boolean, nowMs: Long = clockMs()): Boolean {
        val triggered = liveStallTracker.observe(
            state = playbackState,
            isLive = session?.isLive == true,
            playWhenReady = playWhenReady,
            switching = switching,
            hasRenderedFirstFrame = renderedFirstFrame,
            nowMs = nowMs,
        )
        if (!triggered) return false
        return onLiveStall()
    }

    /** Pure-audio Ximalaya uses no hardware video decoder, so it stays alive across onStop (#463). */
    internal fun shouldKeepAliveOnSuspend(): Boolean =
        session?.source == Mode.XIMALAYA &&
            player != null &&
            error == null &&
            !pausedForSleep

    /** Activity onStop: free video decoders, or keep pure-audio Ximalaya running in the background. */
    fun suspend() {
        val p = player
        if (shouldKeepAliveOnSuspend()) {
            suspendedInBackground = true
            if (p != null) {
                resumeAtMs = p.currentPosition
                resumePlaying = p.playWhenReady
                if (!switching) reportProgress(flush = true)
            }
            syncAudioService()
            return
        }
        suspendedInBackground = false
        stopAudioService()
        if (p != null) {
            resumeAtMs = p.currentPosition
            resumePlaying = p.playWhenReady
            if (!switching) reportProgress(flush = true)
            p.release()
            player = null
            renderedFirstFrame = false
            preserveSeriesFrame = false
        }
        progressJob?.cancel()
        firstFrameJob?.cancel()
        firstFrameJob = null
        closeLive()
        closeCoreSession()
    }

    /**
     * When [suspend] tore down the core's PlayScope on `onStop`, returning to the foreground needs
     * a fresh `POST /api/v1/play` rather than re-preparing the closed session's stream URL.
     */
    internal fun reopenRequestAfterSuspend(): Pair<PlayRequest, Int?>? {
        val s = session ?: return null
        val r = request ?: return null
        if (player != null || activeCoreSessionId != null) return null
        val startAtSec = if (s.isLive) null else (resumeAtMs / 1000).toInt()
        return r to startAtSec
    }

    /** Activity onStart: rebuild the player if a session was torn down, or keep background audio running. */
    fun resume() {
        suspendedInBackground = false
        val s = session ?: return
        if (player != null) {
            syncAudioService()
            return
        }
        renderedFirstFrame = false
        preserveSeriesFrame = false
        firstFrameAnchorMs = resumeAtMs
        prepare(build(), s)
        if (s.danmaku.mode == DanmakuMode.LIVE) openLiveDanmaku(s)
        startProgressLoop()
        startFirstFrameFallback(s.sessionId)
        syncAudioService()
    }

    internal fun onVideoSize(size: VideoSize) {
        if (switching || session == null) return
        resolveMeasuredVideoAspect(size, session)?.let { measuredAspect = it }
    }

    internal fun onFirstFrameRendered() {
        if (switching || session == null) return
        // Two consecutive items can have identical dimensions and no size-change callback.
        if (measuredAspect == null) player?.videoSize?.let(::onVideoSize)
        renderedFirstFrame = true
        preserveSeriesFrame = false
        firstFrameJob?.cancel()
        firstFrameJob = null
    }

    internal fun checkFirstFrameFallback(isPlayingNow: Boolean, playbackState: Int, currentPositionMs: Long): Boolean {
        if (renderedFirstFrame || switching || session == null) return renderedFirstFrame
        if (!isPlayingNow || playbackState != Player.STATE_READY) return false
        if (currentPositionMs < firstFrameAnchorMs) firstFrameAnchorMs = currentPositionMs
        if (currentPositionMs - firstFrameAnchorMs >= FIRST_FRAME_FALLBACK_ADVANCE_MS) {
            onFirstFrameRendered()
            return true
        }
        return false
    }

    /** Reflects a like/collect/follow result in the open session. */
    fun updateActions(actions: dev.margbug.mydouyin.tv.core.PlayActions) {
        session = session?.copy(actions = actions)
    }

    fun togglePlayPause() {
        val p = player ?: return
        val next = !p.playWhenReady
        if (next) pausedForSleep = false
        p.playWhenReady = next
        if (!next) {
            isPlaying = false
            if (!switching && !endedFired) reportProgress(flush = true)
        }
        syncAudioService()
    }

    fun playWhenReady(playing: Boolean) {
        if (playing) pausedForSleep = false
        player?.playWhenReady = playing
        if (!playing) {
            isPlaying = false
            if (!switching && !endedFired) reportProgress(flush = true)
        }
        syncAudioService()
    }

    /** Pauses playback for the sleep timer and prevents lifecycle resume from restarting audio. */
    fun pauseForSleep() {
        pausedForSleep = true
        resumePlaying = false
        boosted = false
        player?.let {
            it.setPlaybackSpeed(speed)
            it.playWhenReady = false
        }
        isPlaying = false
        if (!switching && !endedFired) reportProgress(flush = true)
        stopAudioService()
    }

    /** Resumes playback if a stream was paused mid-play by the sleep timer (not after episode end). */
    fun resumeFromSleep() {
        if (session == null || endedFired) return
        pausedForSleep = false
        resumePlaying = true
        player?.playWhenReady = true
        syncAudioService()
    }

    /** Handles the Stop button in [AudioPlaybackService]'s notification. */
    internal fun stopFromNotification() {
        val p = player
        resumePlaying = false
        boosted = false
        isPlaying = false
        buffering = false
        if (p != null) {
            resumeAtMs = p.currentPosition
            if (!switching) reportProgress(flush = true)
            p.playWhenReady = false
            if (suspendedInBackground) {
                p.release()
                player = null
                renderedFirstFrame = false
                preserveSeriesFrame = false
                progressJob?.cancel()
                firstFrameJob?.cancel()
                firstFrameJob = null
                closeLive()
                closeCoreSession()
            }
        }
        stopAudioService()
    }

    internal fun shouldRunAudioService(): Boolean {
        val s = session ?: return false
        if (s.source != Mode.XIMALAYA || error != null || pausedForSleep) return false
        if (switching) return audioServiceRunning
        val p = player ?: return false
        if (endedFired) return false
        return isPlaying || (p.playWhenReady && p.playbackState != Player.STATE_ENDED && p.playbackState != Player.STATE_IDLE)
    }

    private fun syncAudioService() {
        val s = session
        if (s == null || !shouldRunAudioService()) {
            stopAudioService()
            return
        }
        if (switching && audioServiceRunning) return
        val title = s.title.ifBlank { origin?.title.orEmpty() }.ifBlank { "喜马拉雅" }
        val subtitle = s.subtitle.ifBlank { s.author }.ifBlank { origin?.author.orEmpty() }.ifBlank { "正在后台播放" }
        val playing = isPlaying || (player?.playWhenReady == true && !switching)
        if (audioServiceRunning &&
            title == lastAudioNotifTitle &&
            subtitle == lastAudioNotifSubtitle &&
            playing == lastAudioNotifPlaying
        ) {
            return
        }
        AudioPlaybackService.attach(serviceBridge)
        if (AudioPlaybackService.startOrUpdate(context, title, subtitle, playing)) {
            audioServiceRunning = true
            lastAudioNotifTitle = title
            lastAudioNotifSubtitle = subtitle
            lastAudioNotifPlaying = playing
        }
    }

    private fun stopAudioService() {
        if (!audioServiceRunning) return
        audioServiceRunning = false
        lastAudioNotifTitle = ""
        lastAudioNotifSubtitle = ""
        lastAudioNotifPlaying = false
        AudioPlaybackService.stop(context)
    }

    fun seekBy(seconds: Int) {
        val p = player ?: return
        val dur = p.duration.takeIf { it != C.TIME_UNSET } ?: Long.MAX_VALUE
        p.seekTo((p.currentPosition + seconds * 1000L).coerceIn(0, dur))
    }

    fun seekTo(positionMs: Long) {
        if (session?.isLive != false) return
        val duration = durationMs()
        if (duration > 0) player?.seekTo(positionMs.coerceIn(0, duration))
    }

    fun setPlaybackSpeed(value: Float) {
        if (session?.isLive == true) return
        speedOverride = value
        player?.setPlaybackSpeed(rate)
    }

    fun boost(on: Boolean) {
        boosted = on && session?.isLive != true
        player?.setPlaybackSpeed(rate)
    }

    fun positionMs(): Long = player?.currentPosition ?: resumeAtMs
    fun durationMs(): Long = player?.duration?.takeIf { it != C.TIME_UNSET && it > 0 } ?: ((session?.durationSec ?: 0) * 1000L)

    fun selectSubtitle(track: SubtitleTrack?) {
        subtitleId = track?.id
        cues = null
        if (track == null) return
        scope.launch {
            val text = runCatching { client()?.subtitleText(track.url) }.getOrNull() ?: return@launch
            if (subtitleId == track.id) cues = CueTrack(SubtitleParser.parse(text), track.bilingual)
        }
    }

    private var loudnessProcessor: LoudnessAudioProcessor? = null

    private fun buildRenderersFactory() = object : DefaultRenderersFactory(context) {
        override fun buildAudioSink(context: Context, enableFloatOutput: Boolean, enablePlaybackParams: Boolean): DefaultAudioSink {
            // A previous player can still reset its sink after release times out.
            val processor = LoudnessAudioProcessor()
            loudnessProcessor = processor
            return DefaultAudioSink.Builder(context)
                .setAudioProcessors(arrayOf(processor))
                .build()
        }
    }.setEnableDecoderFallback(true)

    private fun syncAudioGain(s: PlaySession, prefs: TvSettings) {
        loudnessProcessor?.targetGain = if (prefs.loudnessNorm && !s.isLive && s.volumeGain > 0f) s.volumeGain else 1f
    }

    private fun build(): ExoPlayer {
        val renderers = buildRenderersFactory()
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val load = DefaultLoadControl.Builder()
            // Interleaved audio can fill the byte target before the video track can resume.
            .setBufferDurationsMs(15_000, 30_000, 1_000, 2_000)
            .setTargetBufferBytes(targetBufferBytes(am?.isLowRamDevice == true))
            .setPrioritizeTimeOverSizeThresholds(true)
            .build()
        return ExoPlayer.Builder(context, renderers)
            .setLoadControl(load)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), true)
            .setHandleAudioBecomingNoisy(true)
            .setSeekBackIncrementMs(10_000)
            .setSeekForwardIncrementMs(10_000)
            .build()
            .also {
                it.addListener(listener)
                it.addAnalyticsListener(diagnostics)
                it.videoScalingMode = C.VIDEO_SCALING_MODE_SCALE_TO_FIT
                player = it
            }
    }

    private fun prepare(p: ExoPlayer, s: PlaySession) {
        syncAudioGain(s, settings())
        p.setWakeMode(if (s.source == Mode.XIMALAYA) C.WAKE_MODE_NETWORK else C.WAKE_MODE_NONE)
        if (s.isLive) p.setMediaSource(mediaSource(s)) else p.setMediaSource(mediaSource(s), resumeAtMs)
        p.setPlaybackSpeed(rate)
        p.playWhenReady = resumePlaying
        p.prepare()
    }

    private fun mediaSource(s: PlaySession): MediaSource {
        // Streams come from the core's loopback media server: its client skips the system proxy.
        val core = checkNotNull(client()) { "core stopped" }
        val http = OkHttpDataSource.Factory(core.http).setDefaultRequestProperties(s.headers)
        val item = MediaItem.Builder().setUri(s.streamUrl).apply {
            when (s.streamKind) {
                StreamType.HLS -> setMimeType(MimeTypes.APPLICATION_M3U8)
                StreamType.DASH -> setMimeType(MimeTypes.APPLICATION_MPD)
                StreamType.PROGRESSIVE -> Unit
            }
            if (s.isLive) setLiveConfiguration(MediaItem.LiveConfiguration.Builder().setTargetOffsetMs(4_000).build())
        }.build()
        val video = when (s.streamKind) {
            StreamType.HLS -> HlsMediaSource.Factory(http).setAllowChunklessPreparation(true).createMediaSource(item)
            StreamType.DASH -> DashMediaSource.Factory(http).createMediaSource(item)
            StreamType.PROGRESSIVE -> ProgressiveMediaSource.Factory(http).createMediaSource(item)
        }
        if (s.audioUrl.isEmpty()) return video
        val audio = ProgressiveMediaSource.Factory(http).createMediaSource(MediaItem.fromUri(s.audioUrl))
        return MergingMediaSource(true, video, audio)
    }

    private fun loadOverlays(s: PlaySession) {
        danmaku.clear()
        loadedSegments.clear()
        closeLive()
        val prefs = settings()
        danmaku.density = prefs.danmakuDensity
        if (s.danmaku.supported && prefs.danmakuEnabled) {
            when (s.danmaku.mode) {
                DanmakuMode.VOD -> loadSegmentFor(resumeAtMs)
                DanmakuMode.LIVE -> openLiveDanmaku(s)
                DanmakuMode.NONE -> Unit
            }
        }
        val track = if (prefs.subtitlesEnabled) {
            s.subtitles.firstOrNull { it.bilingual == prefs.subtitlesBilingual } ?: s.subtitles.firstOrNull()
        } else {
            null
        }
        selectSubtitle(track)
    }

    /** VOD danmaku come in 6-minute segments (`seg` = position / 360 s). */
    private fun loadSegmentFor(positionMs: Long) {
        val s = session ?: return
        val seg = (positionMs / SEGMENT_MS).toInt()
        for (i in seg..seg + 1) {
            if (!loadedSegments.add(i)) continue
            scope.launch {
                val items = runCatching { client()?.danmaku(s.danmaku.endpoint, i) }.getOrNull() ?: run {
                    loadedSegments.remove(i)
                    return@launch
                }
                if (session?.sessionId == s.sessionId) danmaku.add(items)
            }
        }
    }

    private fun openLiveDanmaku(s: PlaySession) {
        val c = client() ?: return
        if (s.danmaku.wsEndpoint.isEmpty() || !settings().danmakuEnabled) return
        liveSocket = runCatching {
            c.danmakuSocket(s.danmaku.wsEndpoint, object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    val items = parseLiveFrame(text)
                    if (items.isEmpty()) return
                    scope.launch(Dispatchers.Main) {
                        val now = SystemClock.uptimeMillis()
                        items.forEach { danmaku.pushLive(it, now) }
                    }
                }
            })
        }.getOrNull()
    }

    private fun closeLive() {
        liveSocket?.cancel()
        liveSocket = null
    }

    private fun closeCoreSession(sessionId: String? = activeCoreSessionId) {
        val id = sessionId?.takeIf { it.isNotBlank() } ?: return
        if (id == activeCoreSessionId) activeCoreSessionId = null
        val c = client() ?: return
        scope.launch {
            runCatching { c.closePlay(id) }.onFailure { Log.w("Playback", "closePlay($id) failed: ${it.message}") }
        }
    }

    private fun startFirstFrameFallback(sessionId: String) {
        firstFrameJob?.cancel()
        firstFrameJob = scope.launch(Dispatchers.Main.immediate) {
            while (isActive && !renderedFirstFrame && session?.sessionId == sessionId) {
                delay(FIRST_FRAME_POLL_MS)
                val p = player ?: continue
                if (session?.sessionId != sessionId) break
                if (checkFirstFrameFallback(p.isPlaying, p.playbackState, p.currentPosition)) break
            }
        }
    }

    private fun startProgressLoop() {
        progressJob?.cancel()
        progressJob = scope.launch(Dispatchers.Main.immediate) {
            launch {
                snapshotFlow { settings() }.collect { prefs ->
                    val s = session ?: return@collect
                    syncAudioGain(s, prefs)
                    val p = player ?: return@collect
                    if (p.playbackParameters.speed != rate) p.setPlaybackSpeed(rate)
                }
            }
            var ticks = 0
            val freeze = VodFreezeTracker()
            while (isActive) {
                delay(1_000)
                val p = player ?: continue
                val s = session ?: continue
                if (s.danmaku.mode == DanmakuMode.VOD && s.danmaku.supported) loadSegmentFor(p.currentPosition)
                diagnostics.sample(p)
                if (s.isLive) {
                    if (checkLiveStall(p.playbackState, p.playWhenReady)) diagnostics.record("live_stall_recovery")
                } else if (s.source != Mode.XIMALAYA && error == null) {
                    val frames = if (p.isPlaying && p.audioFormat != null && p.videoFormat != null) {
                        p.videoDecoderCounters?.run {
                            ensureUpdated()
                            renderedOutputBufferCount
                        }
                    } else null
                    if (freeze.observe(clockMs(), p.currentPosition, frames)) {
                        diagnostics.record("video_freeze")
                        if (!onVodCodecOrFreezeError(s, "video_freeze")) {
                            p.pause()
                            error = "播放失败：视频画面冻结"
                        }
                        continue
                    }
                }
                // Skip the outro: treat reaching it like the end.
                val dur = durationMs()
                if (!s.isLive && settings().skipIntroOutro && s.skipOutroSec > 0 && dur > 0 &&
                    p.currentPosition >= dur - s.skipOutroSec * 1000L
                ) fireEnded()
                if (++ticks % 15 == 0 && p.isPlaying) reportProgress()
            }
        }
    }

    private fun fireEnded() {
        if (endedFired) return
        endedFired = true
        reportProgress(finished = true, flush = true)
        onEnded()
        syncAudioService()
    }

    private fun reportProgress(finished: Boolean = false, flush: Boolean = false) {
        val s = session ?: return
        val r = request ?: return
        if (s.isLive) return
        val c = client() ?: return
        val pos = (positionMs() / 1000).toInt()
        val dur = (durationMs() / 1000).toInt()
        val base = origin ?: MediaCard(source = s.source, id = s.id)
        val card = base.copy(
            title = s.title.ifEmpty { base.title },
            subtitle = s.subtitle.ifEmpty { base.subtitle },
            author = s.author.ifEmpty { base.author },
            cover = s.cover.ifEmpty { base.cover },
            isLive = s.isLive,
            isVertical = s.isVertical || base.isVertical,
            durationSec = dur,
            progressSec = pos,
            episode = if (s.episodes.isNotEmpty()) s.currentEpisodeIndex + 1 else base.episode,
            totalEpisodes = s.episodes.size.takeIf { it > 0 } ?: base.totalEpisodes,
        )
        val report = ProgressReport(
            sessionId = s.sessionId,
            source = s.source,
            id = s.id,
            episodeIndex = r.episodeIndex.takeIf { s.episodes.isEmpty() } ?: s.currentEpisodeIndex,
            ref = s.episodes.firstOrNull { it.index == s.currentEpisodeIndex }?.ref ?: 0,
            positionSec = pos,
            durationSec = dur,
            finished = finished,
            flush = flush,
            card = card,
        )
        scope.launch {
            runCatching { c.reportProgress(report) }.onFailure { Log.w("Playback", "progress report failed: ${it.message}") }
        }
    }

    companion object {
        const val SEGMENT_MS = 360_000L
        const val BOOST_SPEED = 2f
        const val FIRST_FRAME_POLL_MS = 100L
        const val FIRST_FRAME_FALLBACK_ADVANCE_MS = 150L
        const val LOW_RAM_TARGET_BUFFER_BYTES = 16 * 1024 * 1024
        const val DEFAULT_TARGET_BUFFER_BYTES = 32 * 1024 * 1024
        const val MAX_BEHIND_LIVE_WINDOW_RECOVERIES = 3
        const val BEHIND_LIVE_WINDOW_RESET_MS = 30_000L

        internal fun targetBufferBytes(isLowRamDevice: Boolean): Int =
            if (isLowRamDevice) LOW_RAM_TARGET_BUFFER_BYTES else DEFAULT_TARGET_BUFFER_BYTES

        /** The rates the speed pickers offer. */
        val SPEEDS = listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f)

        internal fun normalizeDefaultSpeed(value: Float): Float = if (value in SPEEDS) value else 1f

        /** Best-guess stage aspect while a card is resolving, before the stream reports its dimensions. */
        internal fun expectedAspectFor(card: MediaCard): Float =
            if (card.isVertical && card.aspect == Aspect.LANDSCAPE) Aspect.VERTICAL.ratio else card.aspect.ratio

        /** A live frame is one danmaku object or a `{items:[...]}` batch. */
        fun parseLiveFrame(text: String): List<DanmakuItem> =
            runCatching { listOf(CoreJson.decodeFromString(DanmakuItem.serializer(), text)) }.getOrNull()
                ?: runCatching { CoreJson.decodeFromString(DanmakuPage.serializer(), text).items }.getOrDefault(emptyList())
    }
}

/**
 * Tracks live buffering stalls after initial frames have rendered and triggers a one-step
 * quality downgrade when buffering lasts >= 12 s continuously or >= 3 separate stalls occur
 * within a 25 s rolling window, with a cooldown to prevent cascading downgrades.
 */
internal class LiveStallTracker(
    private val continuousBufferingMs: Long = CONTINUOUS_BUFFERING_MS,
    private val stallWindowMs: Long = STALL_WINDOW_MS,
    private val stallCountThreshold: Int = STALL_COUNT_THRESHOLD,
    private val cooldownMs: Long = COOLDOWN_MS,
) {
    private var bufferingStartedAtMs: Long? = null
    private val stallTimestampsMs = ArrayDeque<Long>()
    private var lastTriggerAtMs: Long = Long.MIN_VALUE

    fun reset(clearCooldown: Boolean = true) {
        bufferingStartedAtMs = null
        stallTimestampsMs.clear()
        if (clearCooldown) lastTriggerAtMs = Long.MIN_VALUE
    }

    fun observe(
        state: Int,
        isLive: Boolean,
        playWhenReady: Boolean,
        switching: Boolean,
        hasRenderedFirstFrame: Boolean,
        nowMs: Long,
    ): Boolean {
        if (!isLive || !playWhenReady || switching || !hasRenderedFirstFrame) {
            bufferingStartedAtMs = null
            return false
        }
        if (state != Player.STATE_BUFFERING) {
            bufferingStartedAtMs = null
            return false
        }
        if (bufferingStartedAtMs == null) {
            bufferingStartedAtMs = nowMs
            while (stallTimestampsMs.isNotEmpty() && nowMs - stallTimestampsMs.first() > stallWindowMs) {
                stallTimestampsMs.removeFirst()
            }
            stallTimestampsMs.addLast(nowMs)
        }
        if (lastTriggerAtMs != Long.MIN_VALUE && nowMs - lastTriggerAtMs < cooldownMs) {
            return false
        }
        val continuousElapsed = nowMs - (bufferingStartedAtMs ?: nowMs)
        if (continuousElapsed >= continuousBufferingMs || stallTimestampsMs.size >= stallCountThreshold) {
            lastTriggerAtMs = nowMs
            bufferingStartedAtMs = null
            stallTimestampsMs.clear()
            return true
        }
        return false
    }

    companion object {
        const val CONTINUOUS_BUFFERING_MS = 12_000L
        const val STALL_WINDOW_MS = 25_000L
        const val STALL_COUNT_THRESHOLD = 3
        const val COOLDOWN_MS = 20_000L
    }
}
