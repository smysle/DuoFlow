package dev.margbug.mydouyin.tv.player

import android.content.pm.ActivityInfo
import android.content.res.Configuration
import androidx.activity.compose.LocalActivity
import androidx.annotation.OptIn
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitTouchSlopOrCancellation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import dev.margbug.mydouyin.tv.ui.theme.TvIcons
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.isPrimaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Text
import dev.margbug.mydouyin.tv.core.VideoScaleMode
import dev.margbug.mydouyin.tv.ui.PillButton
import dev.margbug.mydouyin.tv.ui.TouchScreenOrientation
import dev.margbug.mydouyin.tv.ui.formatTime
import dev.margbug.mydouyin.tv.ui.theme.LocalAccent
import kotlinx.coroutines.delay
import kotlin.math.abs
import kotlin.math.roundToLong

@OptIn(UnstableApi::class)
internal fun VideoScaleMode.playerResizeMode(): Int = when (this) {
    VideoScaleMode.FIT_CENTER, VideoScaleMode.FIT_TOP -> AspectRatioFrameLayout.RESIZE_MODE_FIT
    VideoScaleMode.CROP_ZOOM -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
    VideoScaleMode.STRETCH_FILL -> AspectRatioFrameLayout.RESIZE_MODE_FILL
}

internal fun VideoScaleMode.coverContentScale(): ContentScale = when (this) {
    VideoScaleMode.FIT_CENTER, VideoScaleMode.FIT_TOP -> ContentScale.Fit
    VideoScaleMode.CROP_ZOOM -> ContentScale.Crop
    VideoScaleMode.STRETCH_FILL -> ContentScale.FillBounds
}

internal data class TouchStageLayout(
    val mode: VideoScaleMode,
    val resizeMode: Int,
    val coverScale: ContentScale,
    val alignment: Alignment,
    val topPadding: Dp,
    val stageSize: DpSize?,
) {
    val fillsParent: Boolean get() = stageSize == null
}

/**
 * Resolves the mobile short-video stage geometry and Media3 resize mode for a user-selected
 * [VideoScaleMode] (#519).
 */
@OptIn(UnstableApi::class)
internal fun resolveTouchStageLayout(
    mode: VideoScaleMode,
    stageWidth: Dp,
    stageHeight: Dp,
    videoAspect: Float,
    topSafeInset: Dp = 0.dp,
): TouchStageLayout {
    val safeW = stageWidth.coerceAtLeast(0.dp)
    val safeH = stageHeight.coerceAtLeast(0.dp)
    val safeTop = topSafeInset.coerceIn(0.dp, safeH)
    val portrait = safeH >= safeW
    return when (mode) {
        VideoScaleMode.FIT_CENTER -> TouchStageLayout(
            mode = mode,
            resizeMode = mode.playerResizeMode(),
            coverScale = mode.coverContentScale(),
            alignment = Alignment.Center,
            topPadding = 0.dp,
            stageSize = if (safeW > 0.dp && safeH > 0.dp) fittedVideoSize(safeW, safeH, videoAspect) else null,
        )
        VideoScaleMode.FIT_TOP -> {
            val topPad = if (portrait) safeTop else 0.dp
            val availH = (safeH - topPad).coerceAtLeast(0.dp)
            TouchStageLayout(
                mode = mode,
                resizeMode = mode.playerResizeMode(),
                coverScale = mode.coverContentScale(),
                alignment = Alignment.TopCenter,
                topPadding = topPad,
                stageSize = if (safeW > 0.dp && availH > 0.dp) fittedVideoSize(safeW, availH, videoAspect) else null,
            )
        }
        VideoScaleMode.CROP_ZOOM, VideoScaleMode.STRETCH_FILL -> TouchStageLayout(
            mode = mode,
            resizeMode = mode.playerResizeMode(),
            coverScale = mode.coverContentScale(),
            alignment = Alignment.Center,
            topPadding = 0.dp,
            stageSize = null,
        )
    }
}

@OptIn(UnstableApi::class)
@Composable
internal fun TouchPlayerSurface(
    pb: PlaybackController,
    modifier: Modifier,
    scale: VideoScaleMode = VideoScaleMode.FIT_CENTER,
    keepContentOnReset: Boolean = false,
) {
    val targetResizeMode = scale.playerResizeMode()
    AndroidView(
        factory = { context -> PlayerView(context).apply {
            useController = false
            resizeMode = targetResizeMode
            setShutterBackgroundColor(android.graphics.Color.TRANSPARENT)
            setKeepContentOnPlayerReset(keepContentOnReset)
            setEnableComposeSurfaceSyncWorkaround(true)
        } },
        modifier = modifier,
        onRelease = { it.player = null },
        update = { view ->
            if (view.resizeMode != targetResizeMode) view.resizeMode = targetResizeMode
            view.setKeepContentOnPlayerReset(keepContentOnReset)
            if (view.player !== pb.player) view.player = pb.player
        },
    )
}

internal const val TOUCH_STATUS_BAR_SCRIM_TAG = "touch_status_bar_scrim"

/**
 * Whether the subtle top status-bar legibility scrim should render when touch player controls are
 * hidden. In portrait the status bar stays visible over video; in landscape it is hidden (#568).
 */
internal fun shouldShowTouchStatusBarScrim(landscape: Boolean): Boolean = !landscape

internal fun touchPlayerOrientation(
    smallestWidthDp: Int,
    measuredAspect: Float?,
    manualLandscape: Boolean?,
    original: Int,
    autoLandscape: Boolean = true,
    orientationPref: TouchScreenOrientation = TouchScreenOrientation.AUTO,
): Int? = when {
    manualLandscape == true -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    manualLandscape == false -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
    orientationPref != TouchScreenOrientation.AUTO -> orientationPref.baseActivityOrientation()
    !autoLandscape || smallestWidthDp !in 1..599 -> original
    measuredAspect == null -> null // Keep the current orientation while resolving the next item.
    measuredAspect > 1f -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    else -> original
}

@Composable
internal fun TouchPlayerHeader(
    pb: PlaybackController,
    title: String,
    visible: Boolean,
    modifier: Modifier,
    autoLandscape: Boolean = true,
    orientationPref: TouchScreenOrientation = TouchScreenOrientation.AUTO,
    onBack: () -> Unit,
) {
    val activity = LocalActivity.current
    val config = LocalConfiguration.current
    var original by remember(activity) { mutableStateOf<Int?>(null) }
    val currentPref by rememberUpdatedState(orientationPref)
    DisposableEffect(activity) {
        // Returning to AUTO must not retain a fixed orientation captured on entry.
        val autoOrientation = when (orientationPref) {
            TouchScreenOrientation.AUTO -> activity?.requestedOrientation
            else -> TouchScreenOrientation.AUTO.baseActivityOrientation()
        }
        original = autoOrientation
        onDispose {
            val restore = if (currentPref == TouchScreenOrientation.AUTO) autoOrientation else currentPref.baseActivityOrientation()
            if (activity != null && restore != null && activity.requestedOrientation != restore) {
                activity.requestedOrientation = restore
            }
        }
    }
    val target = original?.let {
        touchPlayerOrientation(
            config.smallestScreenWidthDp, pb.measuredAspect, pb.manualLandscape, it, autoLandscape, orientationPref,
        )
    }
    LaunchedEffect(activity, target) {
        if (activity != null && target != null && activity.requestedOrientation != target) {
            activity.requestedOrientation = target
        }
    }
    val landscape = config.orientation == Configuration.ORIENTATION_LANDSCAPE
    if (!visible) {
        if (shouldShowTouchStatusBarScrim(landscape)) {
            Box(
                modifier.fillMaxWidth()
                    .testTag(TOUCH_STATUS_BAR_SCRIM_TAG)
                    .background(Brush.verticalGradient(listOf(Color(0x40000000), Color.Transparent)))
                    .windowInsetsPadding(WindowInsets.statusBars.only(WindowInsetsSides.Top))
                    .height(12.dp),
            )
        }
        return
    }
    Row(
        modifier.fillMaxWidth()
            .background(Brush.verticalGradient(listOf(Color(0xA6000000), Color(0x4D000000), Color.Transparent)))
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
            .padding(horizontal = 16.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        PillButton("‹ 返回", onBack)
        Box(Modifier.weight(1f)) {
            if (title.isNotEmpty()) {
                Text(title, style = MaterialTheme.typography.titleMedium, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        if (activity != null) {
            PillButton(if (landscape) "竖屏" else "横屏", {
                pb.manualLandscape = !landscape
            })
        }
    }
}

internal const val SHORT_SEEK_STEP_SEC = 10

internal fun shortSeekTarget(positionMs: Long, durationMs: Long, deltaSec: Int): Long =
    (positionMs + deltaSec * 1000L).coerceIn(0L, durationMs.coerceAtLeast(0L))

internal fun touchSeekPosition(fraction: Float, durationMs: Long): Long =
    (fraction.coerceIn(0f, 1f).toDouble() * durationMs.coerceAtLeast(0)).roundToLong()

/** Where a press [x] px across a seek bar [width] px wide lands, its track [inset] px in from each end. */
internal fun seekBarPosition(x: Float, width: Float, inset: Float, durationMs: Long): Long =
    touchSeekPosition((x - inset) / (width - 2 * inset).coerceAtLeast(1f), durationMs)

/**
 * A seek bar under a finger or a pointer (#365): a press anywhere jumps there, and a drag follows
 * it. [onPreview] gets where the press is until it lifts, then null; [onSeek] gets where it lifted.
 * The press is taken even with no duration to seek in, so it never reaches the picture behind; a
 * mouse's other buttons pass through, as [dev.margbug.mydouyin.tv.ui.tvPointerClick] lets them.
 */
@Composable
internal fun Modifier.seekBarInput(durationMs: Long, inset: Dp, onPreview: (Long?) -> Unit, onSeek: (Long) -> Unit): Modifier {
    val preview by rememberUpdatedState(onPreview)
    val seek by rememberUpdatedState(onSeek)
    return pointerInput(durationMs) {
        awaitEachGesture {
            val down = awaitFirstDown()
            if (down.type == PointerType.Mouse && !currentEvent.buttons.isPrimaryPressed) return@awaitEachGesture
            down.consume()
            if (durationMs <= 0) return@awaitEachGesture
            fun positionAt(x: Float) = seekBarPosition(x, size.width.toFloat(), inset.toPx(), durationMs)
            var at = positionAt(down.position.x)
            preview(at)
            try {
                if (horizontalDrag(down.id) { change ->
                        at = positionAt(change.position.x)
                        preview(at)
                        change.consume()
                    }
                ) seek(at)
            } finally {
                preview(null)
            }
        }
    }
}

@Composable
internal fun TouchSeekBar(positionMs: Long, durationMs: Long, preview: MutableState<Long?>, onSeek: (Long) -> Unit) {
    var previewMs by preview
    val displayMs = previewMs ?: positionMs
    val fraction = (displayMs.toFloat() / durationMs.coerceAtLeast(1)).coerceIn(0f, 1f)
    val accent = LocalAccent.current
    Canvas(
        Modifier.fillMaxWidth().height(48.dp)
            .semantics {
                contentDescription = "播放进度"
                progressBarRangeInfo = ProgressBarRangeInfo(fraction, 0f..1f)
                if (durationMs > 0) setProgress {
                    onSeek(touchSeekPosition(it, durationMs))
                    true
                }
            }
            .seekBarInput(durationMs, 8.dp, { previewMs = it }, onSeek),
    ) {
        val inset = 8.dp.toPx()
        val start = Offset(inset, center.y)
        val end = Offset(size.width - inset, center.y)
        val thumb = Offset(inset + (end.x - inset) * fraction, center.y)
        drawLine(Color(0x66FFFFFF), start, end, 4.dp.toPx(), StrokeCap.Round)
        drawLine(accent, start, thumb, 4.dp.toPx(), StrokeCap.Round)
        drawCircle(accent, 7.dp.toPx(), thumb)
    }
    Text("${formatTime(displayMs / 1000)} / ${formatTime(durationMs / 1000)}", style = MaterialTheme.typography.labelLarge, color = Color.White)
}

/** Compact single-row seek bar + inline timestamp for the mobile short-feed controls. */
@Composable
internal fun TouchShortSeekBar(positionMs: Long, durationMs: Long, preview: MutableState<Long?>, onSeek: (Long) -> Unit, modifier: Modifier = Modifier) {
    var previewMs by preview
    val displayMs = previewMs ?: positionMs
    val fraction = (displayMs.toFloat() / durationMs.coerceAtLeast(1)).coerceIn(0f, 1f)
    val accent = LocalAccent.current
    val dragging = previewMs != null
    Row(
        modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Canvas(
            Modifier.weight(1f).height(36.dp)
                .semantics {
                    contentDescription = "播放进度"
                    progressBarRangeInfo = ProgressBarRangeInfo(fraction, 0f..1f)
                    if (durationMs > 0) setProgress {
                        onSeek(touchSeekPosition(it, durationMs))
                        true
                    }
                }
                .seekBarInput(durationMs, 8.dp, { previewMs = it }, onSeek),
        ) {
            val inset = 8.dp.toPx()
            val stroke = (if (dragging) 5.dp else 3.dp).toPx()
            val thumbRadius = (if (dragging) 8.dp else 6.dp).toPx()
            val start = Offset(inset, center.y)
            val end = Offset(size.width - inset, center.y)
            val thumb = Offset(inset + (end.x - inset) * fraction, center.y)
            drawLine(Color(0x66FFFFFF), start, end, stroke, StrokeCap.Round)
            drawLine(accent, start, thumb, stroke, StrokeCap.Round)
            drawCircle(accent, thumbRadius, thumb)
        }
        Text(
            "${formatTime(displayMs / 1000)} / ${formatTime(durationMs / 1000)}",
            style = MaterialTheme.typography.labelMedium,
            color = if (dragging) accent else Color.White,
            maxLines = 1,
        )
    }
}

/** Non-interactive Douyin-style bottom progress hairline shown while short-feed controls are hidden. */
@Composable
internal fun AmbientProgressBar(positionMs: Long, durationMs: Long, modifier: Modifier = Modifier) {
    val fraction = (positionMs.toFloat() / durationMs.coerceAtLeast(1)).coerceIn(0f, 1f)
    val accent = LocalAccent.current
    Canvas(
        modifier.fillMaxWidth().height(2.5.dp)
            .semantics {
                contentDescription = "播放进度条"
                progressBarRangeInfo = ProgressBarRangeInfo(fraction, 0f..1f)
            },
    ) {
        drawRect(Color(0x38FFFFFF))
        drawRect(accent, size = Size(size.width * fraction, size.height))
    }
}

/**
 * The touch players' lock against stray touches (#164). Locked, a tap on the picture only brings the
 * lock icon up; the icon unlocks. The state lives in the player screen, so leaving it unlocks.
 */
internal enum class TouchLock {
    OPEN, LOCKED, LOCKED_ICON;

    val locked get() = this != OPEN
    fun screenTapped() = if (locked) LOCKED_ICON else OPEN
    fun iconTapped() = if (locked) OPEN else LOCKED_ICON
    fun iconTimedOut() = if (this == LOCKED_ICON) LOCKED else this

    companion object {
        const val ICON_MS = 3_000L
    }
}

/**
 * The lock button, shown with the player's controls. Locked, a layer over the whole player takes every
 * touch (taps, double taps, long presses, swipes) and only shows the icon for [TouchLock.ICON_MS].
 */
@Composable
internal fun BoxScope.TouchLockLayer(lock: TouchLock, controlsShown: Boolean, onChange: (TouchLock) -> Unit) {
    val current by rememberUpdatedState(lock)
    val change by rememberUpdatedState(onChange)
    var taps by remember { mutableIntStateOf(0) }
    if (lock.locked) {
        Box(Modifier.matchParentSize().pointerInput(Unit) {
            detectTapGestures {
                taps++
                change(current.screenTapped())
            }
        })
    }
    LaunchedEffect(lock, taps) {
        if (lock == TouchLock.LOCKED_ICON) {
            delay(TouchLock.ICON_MS)
            change(current.iconTimedOut())
        }
    }
    if (lock == TouchLock.LOCKED_ICON || (lock == TouchLock.OPEN && controlsShown)) {
        Row(
            Modifier.align(Alignment.CenterStart)
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Start))
                .padding(start = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Box(
                Modifier.size(48.dp).clip(CircleShape).background(Color(0x99000000))
                    .clickable { change(current.iconTapped()) }
                    .semantics { contentDescription = if (lock.locked) "解锁屏幕" else "锁定屏幕" },
                contentAlignment = Alignment.Center,
            ) {
                Image(
                    if (lock.locked) TvIcons.Lock else TvIcons.LockOpen, null,
                    colorFilter = ColorFilter.tint(Color.White), modifier = Modifier.size(24.dp),
                )
            }
            if (lock.locked) {
                Text(
                    "已锁屏，点锁头解锁", style = MaterialTheme.typography.labelLarge, color = Color.White,
                    modifier = Modifier.background(Color(0x99000000), RoundedCornerShape(16.dp)).padding(horizontal = 12.dp, vertical = 6.dp),
                )
            }
        }
    }
}

/** A swipe up of [thresholdPx] or more is the next item (+1), down the one before (-1). */
internal fun swipeStep(dragPx: Float, thresholdPx: Float): Int? = when {
    dragPx <= -thresholdPx -> 1
    dragPx >= thresholdPx -> -1
    else -> null
}

internal fun stageSeekTarget(startMs: Long, durationMs: Long, width: Int, dx: Float): Long {
    val spanMs = minOf(durationMs, 60_000L)
    return (startMs + (dx / width.coerceAtLeast(1) * spanMs).roundToLong()).coerceIn(0L, durationMs)
}

private data class SeekPreview(val startMs: Long, val targetMs: Long, val durationMs: Long)

@Composable
internal fun BoxScope.TouchStageGestures(
    pb: PlaybackController,
    shortFeed: Boolean,
    live: Boolean,
    onTap: () -> Unit,
    onStep: (Int) -> Unit,
    onSeek: (Long) -> Unit = pb::seekTo,
) {
    val sessionId = pb.session?.sessionId
    val tap by rememberUpdatedState(onTap)
    val step by rememberUpdatedState(onStep)
    val seek by rememberUpdatedState(onSeek)
    var preview by remember(sessionId) { mutableStateOf<SeekPreview?>(null) }
    val gestures = Modifier.matchParentSize().pointerInput(pb, sessionId, live, pb.switching) {
        awaitEachGesture {
            // The tap detector takes down. Claim movement only once, on the first axis past slop.
            val down = awaitFirstDown(requireUnconsumed = false)
            val first = awaitTouchSlopOrCancellation(down.id) { change, _ -> change.consume() }
                ?: return@awaitEachGesture
            val delta = first.position - down.position
            if (abs(delta.y) >= abs(delta.x)) {
                if (!shortFeed && !live) return@awaitEachGesture
                var dy = delta.y
                val released = drag(first.id) {
                    dy = it.position.y - down.position.y
                    it.consume()
                }
                if (released) swipeStep(dy, 40.dp.toPx())?.let(step)
                return@awaitEachGesture
            }
            if (live || pb.switching || pb.session?.isLive != false) return@awaitEachGesture
            val duration = pb.durationMs()
            if (duration <= 0) return@awaitEachGesture
            val start = pb.positionMs()
            fun previewAt(dx: Float) = SeekPreview(start, stageSeekTarget(start, duration, size.width, dx), duration)
            preview = previewAt(delta.x)
            try {
                val released = drag(first.id) {
                    preview = previewAt(it.position.x - down.position.x)
                    it.consume()
                }
                if (released && pb.session?.sessionId == sessionId && !pb.switching) preview?.let { seek(it.targetMs) }
            } finally {
                preview = null
            }
        }
    }.pointerInput(pb, sessionId) {
        var boosted = false
        detectTapGestures(
            onTap = { tap() },
            onDoubleTap = if (shortFeed) null else ({ pb.togglePlayPause() }),
            onLongPress = if (shortFeed && sessionId != null) {
                {
                    boosted = true
                    pb.boost(true)
                }
            } else null,
            onPress = {
                try {
                    tryAwaitRelease()
                } finally {
                    if (boosted) {
                        boosted = false
                        pb.boost(false)
                    }
                }
            },
        )
    }
    Box(gestures, contentAlignment = Alignment.Center) {
        preview?.let {
            val seconds = ((it.targetMs - it.startMs) / 1000.0).roundToLong()
            val offset = if (seconds > 0) "+$seconds" else seconds.toString()
            Text(
                "${formatTime(it.targetMs / 1000)} / ${formatTime(it.durationMs / 1000)} (${offset}s)",
                style = MaterialTheme.typography.titleMedium, color = Color.White,
                modifier = Modifier.background(Color(0xFF202026), RoundedCornerShape(24.dp))
                    .padding(horizontal = 20.dp, vertical = 12.dp),
            )
        }
    }
}
