package dev.margbug.mydouyin.tv.ui

import android.app.Application
import android.content.Context
import android.content.ComponentCallbacks2
import android.content.SharedPreferences
import android.content.pm.ActivityInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.common.PlaybackException
import coil3.ImageLoader
import dev.margbug.mydouyin.tv.core.AddSourceRequest
import dev.margbug.mydouyin.tv.core.AuthStatus
import dev.margbug.mydouyin.tv.core.ChannelKind
import dev.margbug.mydouyin.tv.core.ChannelTab
import dev.margbug.mydouyin.tv.core.CommentPage
import dev.margbug.mydouyin.tv.core.CompanionPeer
import dev.margbug.mydouyin.tv.core.CompanionStatus
import dev.margbug.mydouyin.tv.core.CoreClient
import dev.margbug.mydouyin.tv.core.CoreEvent
import dev.margbug.mydouyin.tv.core.CoreException
import dev.margbug.mydouyin.tv.core.CoreRuntime
import dev.margbug.mydouyin.tv.core.CoreStart
import dev.margbug.mydouyin.tv.core.Detail
import dev.margbug.mydouyin.tv.core.DiskEntry
import dev.margbug.mydouyin.tv.core.Episode
import dev.margbug.mydouyin.tv.core.ErrorAction
import dev.margbug.mydouyin.tv.core.ErrorDetail
import dev.margbug.mydouyin.tv.core.FeedPage
import dev.margbug.mydouyin.tv.core.InteractAction
import dev.margbug.mydouyin.tv.core.InteractRequest
import dev.margbug.mydouyin.tv.core.LiveGroup
import dev.margbug.mydouyin.tv.core.MediaCard
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.ModeInfo
import dev.margbug.mydouyin.tv.core.NativeCrash
import dev.margbug.mydouyin.tv.core.NativeReverseBridge
import dev.margbug.mydouyin.tv.core.PairRequest
import dev.margbug.mydouyin.tv.core.PlayRequest
import dev.margbug.mydouyin.tv.core.PlaySession
import dev.margbug.mydouyin.tv.core.QrStart
import dev.margbug.mydouyin.tv.core.QualityOption
import dev.margbug.mydouyin.tv.core.ReadChapter
import dev.margbug.mydouyin.tv.core.ReadProgress
import dev.margbug.mydouyin.tv.core.SearchResponse
import dev.margbug.mydouyin.tv.core.SearchSection
import dev.margbug.mydouyin.tv.core.SuggestResponse
import dev.margbug.mydouyin.tv.core.ToastLevel
import dev.margbug.mydouyin.tv.core.TvSettings
import dev.margbug.mydouyin.tv.core.TvboxSources
import dev.margbug.mydouyin.tv.core.WebLoginSite
import dev.margbug.mydouyin.tv.core.authorAvatarUrl
import dev.margbug.mydouyin.tv.core.creatorAuthorId
import dev.margbug.mydouyin.tv.core.episodeIndex
import dev.margbug.mydouyin.tv.core.hongguoReservationOnline
import dev.margbug.mydouyin.tv.core.hongguoSubscribeItemId
import dev.margbug.mydouyin.tv.core.isDouyinShortVideo
import dev.margbug.mydouyin.tv.core.isDynamicPostCard
import dev.margbug.mydouyin.tv.core.isHongguoReservation
import dev.margbug.mydouyin.tv.core.isUserCard
import dev.margbug.mydouyin.tv.image.CoverImages
import dev.margbug.mydouyin.tv.player.PlaybackController
import dev.margbug.mydouyin.tv.remote.Effect
import dev.margbug.mydouyin.tv.remote.KeyInput
import dev.margbug.mydouyin.tv.remote.KeyPhase
import dev.margbug.mydouyin.tv.remote.LongPhase
import dev.margbug.mydouyin.tv.remote.RemoteKey
import dev.margbug.mydouyin.tv.remote.ModalKind
import dev.margbug.mydouyin.tv.remote.OpenAction
import dev.margbug.mydouyin.tv.remote.RemoteMachine
import dev.margbug.mydouyin.tv.remote.RemoteState
import dev.margbug.mydouyin.tv.remote.ShortPhase
import dev.margbug.mydouyin.tv.remote.Transition
import dev.margbug.mydouyin.tv.remote.UiIntent
import dev.margbug.mydouyin.tv.remote.openActionFor
import dev.margbug.mydouyin.tv.ui.theme.AppThemeMode
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** A value fetched from the core. */
sealed interface Load<out T> {
    data object Loading : Load<Nothing>
    data class Ready<T>(val value: T) : Load<T>
    data class Failed(val error: ErrorDetail) : Load<Nothing>
}

val <T> Load<T>.valueOrNull: T? get() = (this as? Load.Ready)?.value

sealed interface CoreUi {
    data object Starting : CoreUi
    data object Ready : CoreUi
    data class Missing(val reason: String) : CoreUi
    data class Failed(val message: String) : CoreUi
    /** The last start killed the process (#224); [report] is CoreRuntime.previousCrash's. */
    data class Crashed(val report: String) : CoreUi
}

/** Content panes reachable from the rail; a channel's own kind decides how [FEED] renders. */
enum class Page { FEED, SEARCH, HISTORY, SETTINGS, COMPANION }

data class FeedState(
    val load: Load<FeedPage> = Load.Loading,
    val filter: Map<String, String> = emptyMap(),
    val loadingMore: Boolean = false,
)

data class CommentsState(
    val sessionKey: String = "",
    val load: Load<CommentPage> = Load.Loading,
    val loadingMore: Boolean = false,
    val loadMoreError: String? = null,
)

/** Collection history uses the series ID, but comments and actions target the playing video. */
internal fun commentTargetId(session: PlaySession): String {
    if (session.source == Mode.BILI || session.source == Mode.DOUYIN) {
        val epId = session.episodes.firstOrNull { it.index == session.currentEpisodeIndex }?.id.orEmpty()
        if (session.source == Mode.DOUYIN && epId.isNotEmpty()) return epId
        if (epId.startsWith("ep") || epId.startsWith("BV", ignoreCase = true)) {
            return epId
        }
    }
    return session.id
}

internal fun commentSessionKey(session: PlaySession): String =
    "${session.sessionId}|${session.source.id}|${commentTargetId(session)}"

internal fun mergeCommentPage(base: CommentPage, next: CommentPage): CommentPage {
    val seen = base.items.mapTo(HashSet(base.items.size + next.items.size)) { it.id }
    val fresh = next.items.filter { it.id.isEmpty() || seen.add(it.id) }
    val items = if (fresh.isEmpty()) base.items else base.items + fresh
    val nextCursor = next.nextCursor
    val hasMore = next.hasMore && nextCursor.isNotEmpty() && nextCursor != base.nextCursor
    return CommentPage(items = items, nextCursor = nextCursor, hasMore = hasMore)
}

enum class ShortDrawerTab(val label: String) { EPISODES("选集"), RELATED("相关作品"), COMMENTS("评论") }

data class DetailUi(val card: MediaCard, val load: Load<Detail> = Load.Loading, val routeId: String = "", val group: Int = 0)

data class DynamicPostUi(
    val card: MediaCard,
    val selectedImageIndex: Int = 0,
    val fullscreenImage: Boolean = false,
)

/** Computes the initial episode/chapter group so DetailScreen opens on the resumed chapter's range. */
internal fun initialDetailGroup(det: Detail, routeId: String = det.resumeRouteId): Int {
    val resolvedRouteId = routeId.ifEmpty { det.routes.firstOrNull()?.id.orEmpty() }
    val episodes = (det.routes.firstOrNull { it.id == resolvedRouteId } ?: det.routes.firstOrNull())?.episodes.orEmpty()
    if (episodes.isEmpty()) return 0
    val pos = episodes.indexOfFirst { it.index == det.resumeEpisodeIndex }
    val targetIndex = if (pos >= 0) pos else det.resumeEpisodeIndex.coerceAtLeast(0)
    val maxGroup = ((episodes.size - 1) / EPISODES_PER_GROUP).coerceAtLeast(0)
    return (targetIndex / EPISODES_PER_GROUP).coerceIn(0, maxGroup)
}

data class CreatorUi(
    val source: Mode,
    val authorId: String,
    val initialName: String = "",
    val initialAvatar: String = "",
    val initialSubtitle: String = "",
    val followedOverride: Boolean? = null,
    val followBusy: Boolean = false,
) {
    val channel: String get() = "author:$authorId"
}

/** Reading position anchor within a chapter: paragraph index + character offset in normalized paragraph text. */
data class ReaderAnchor(val paragraphIndex: Int = 0, val charOffset: Int = 0)

/** The book open in the reader; [top] is the paragraph to resume at once [chapter] shows ([READER_AT_END]: its last page). */
data class ReaderUi(
    val book: MediaCard,
    val chapter: Load<ReadChapter>,
    val top: Int = 0,
    val topCharOffset: Int = 0,
    val gen: Int = 0,
)

/** In-reader chapter TOC state, preserving manual scroll offset and sort order within the same book session. */
data class ReaderTocUi(
    val bookId: String,
    val load: Load<List<Episode>> = Load.Loading,
    val reversed: Boolean = false,
    val firstVisibleIndex: Int = 0,
    val firstVisibleOffset: Int = 0,
    val hasManualScroll: Boolean = false,
)

const val READER_AT_END = -1
const val READER_FONT_MIN = 20
const val READER_FONT_MAX = 44
const val READER_FONT_DEFAULT = 28
const val READER_TOUCH_FONT_MIN = 14
const val READER_TOUCH_FONT_MAX = 36
const val READER_TOUCH_FONT_DEFAULT = 18

internal const val PREF_THEME_MODE = "themeMode"
internal const val PREF_TOUCH_ORIENTATION = "touchOrientation"
internal const val PREF_TV_PLAYER_CLOCK = "tvPlayerClock"

enum class TouchScreenOrientation(val id: String, val label: String) {
    AUTO("auto", "自动"),
    PORTRAIT("portrait", "默认竖屏"),
    LANDSCAPE("landscape", "默认横屏");

    fun baseActivityOrientation(): Int = when (this) {
        AUTO -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        PORTRAIT -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
        LANDSCAPE -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }

    companion object {
        fun fromId(id: String?): TouchScreenOrientation = entries.firstOrNull { it.id == id } ?: AUTO
        fun next(cur: TouchScreenOrientation): TouchScreenOrientation = entries[(cur.ordinal + 1) % entries.size]
    }
}

enum class TvPlayerClockMode(val id: String, val label: String) {
    OFF("off", "不显示"),
    WITH_CONTROLS("controls", "按确认键显示"),
    ALWAYS("always", "始终显示");

    companion object {
        fun fromId(id: String?): TvPlayerClockMode = entries.firstOrNull { it.id == id } ?: WITH_CONTROLS
        fun next(cur: TvPlayerClockMode): TvPlayerClockMode = entries[(cur.ordinal + 1) % entries.size]
    }
}

internal fun loadTouchOrientation(prefs: SharedPreferences): TouchScreenOrientation =
    TouchScreenOrientation.fromId(prefs.getString(PREF_TOUCH_ORIENTATION, null))

internal fun loadTvPlayerClockMode(prefs: SharedPreferences): TvPlayerClockMode =
    TvPlayerClockMode.fromId(prefs.getString(PREF_TV_PLAYER_CLOCK, null))

internal fun loadThemeMode(prefs: SharedPreferences): AppThemeMode =
    AppThemeMode.fromId(prefs.getString(PREF_THEME_MODE, null))

internal fun saveThemeMode(prefs: SharedPreferences, mode: AppThemeMode): AppThemeMode {
    prefs.edit().putString(PREF_THEME_MODE, mode.id).apply()
    return mode
}

internal const val READER_PREF_FONT_SP = "fontSp"
internal const val READER_PREF_WIDTH_PRESET = "widthPreset"
internal const val READER_PREF_MODE = "readerMode"
internal const val READER_PREF_LINE_HEIGHT = "lineHeight"
internal const val READER_PREF_PAGE_TRANSITION = "pageTransition"
internal const val READER_PREF_ANTI_MISTOUCH = "antiMistouch"
internal const val READER_PREF_AUTO_SCROLL = "autoScrollSpeed"
internal const val READER_PREF_ANCHOR_PREFIX = "anchor_"

enum class ReaderMode(val id: String, val label: String) {
    PAGED("paged", "分页"),
    SCROLL("scroll", "滚动");

    companion object {
        val DEFAULT = PAGED
        fun fromId(id: String?): ReaderMode = entries.firstOrNull { it.id == id } ?: DEFAULT
    }
}

enum class ReaderPageTransition(val id: String, val label: String) {
    NONE("none", "无"),
    SLIDE("slide", "平移");

    companion object {
        val DEFAULT = SLIDE
        fun fromId(id: String?): ReaderPageTransition = entries.firstOrNull { it.id == id } ?: DEFAULT
    }
}

enum class ReaderLineHeight(val id: String, val label: String, val multiplier: Float) {
    COMPACT("1.4", "1.4×", 1.4f),
    COMFY("1.6", "1.6×", 1.6f),
    STANDARD("1.8", "1.8×", 1.8f),
    LOOSE("2.0", "2.0×", 2.0f);

    companion object {
        val DEFAULT = STANDARD
        fun fromId(id: String?): ReaderLineHeight = entries.firstOrNull { it.id == id } ?: DEFAULT
    }
}

enum class ReaderAutoScrollSpeed(val id: String, val label: String, val dpPerSec: Float) {
    OFF("off", "关闭", 0f),
    SLOW("slow", "慢", 32f),
    MEDIUM("medium", "中", 58f),
    FAST("fast", "快", 96f);

    companion object {
        val DEFAULT = OFF
        fun fromId(id: String?): ReaderAutoScrollSpeed = entries.firstOrNull { it.id == id } ?: DEFAULT
    }
}

data class ReaderFontBounds(val minSp: Int, val maxSp: Int, val defaultSp: Int) {
    fun load(savedSp: Int?): Int = (savedSp ?: defaultSp).coerceIn(minSp, maxSp)
    fun step(currentSp: Int, delta: Int): Int = (currentSp + delta).coerceIn(minSp, maxSp)
}

fun readerFontBounds(isTv: Boolean): ReaderFontBounds =
    if (isTv) ReaderFontBounds(READER_FONT_MIN, READER_FONT_MAX, READER_FONT_DEFAULT)
    else ReaderFontBounds(READER_TOUCH_FONT_MIN, READER_TOUCH_FONT_MAX, READER_TOUCH_FONT_DEFAULT)

/** Single-side horizontal margin presets for the reader on phones/tablets and 10-foot TVs. */
enum class ReaderWidth(
    val id: String,
    val label: String,
    private val touchListPaddingDp: Int,
    private val tvListPaddingDp: Int,
) {
    WIDE("wide", "宽", touchListPaddingDp = 0, tvListPaddingDp = 8),
    MEDIUM("medium", "适中", touchListPaddingDp = 8, tvListPaddingDp = 72),
    NARROW("narrow", "窄", touchListPaddingDp = 28, tvListPaddingDp = 144);

    fun outerHorizontalPaddingDp(isTv: Boolean): Int = if (isTv) 48 else 16

    fun listHorizontalPaddingDp(isTv: Boolean): Int = if (isTv) tvListPaddingDp else touchListPaddingDp

    fun totalHorizontalPaddingDp(isTv: Boolean): Int = outerHorizontalPaddingDp(isTv) + listHorizontalPaddingDp(isTv)

    companion object {
        val DEFAULT = MEDIUM

        fun fromId(id: String?): ReaderWidth = entries.firstOrNull { it.id == id } ?: DEFAULT
    }
}

internal fun isTvDevice(context: Context): Boolean = detectIsTvDevice(context)

internal fun loadReaderFontSp(prefs: SharedPreferences, isTv: Boolean): Int {
    val bounds = readerFontBounds(isTv)
    val saved = if (prefs.contains(READER_PREF_FONT_SP)) prefs.getInt(READER_PREF_FONT_SP, bounds.defaultSp) else null
    return bounds.load(saved)
}

internal fun saveReaderFontSp(prefs: SharedPreferences, currentSp: Int, delta: Int, isTv: Boolean): Int {
    val next = readerFontBounds(isTv).step(currentSp, delta)
    prefs.edit().putInt(READER_PREF_FONT_SP, next).apply()
    return next
}

internal fun loadReaderWidth(prefs: SharedPreferences): ReaderWidth =
    ReaderWidth.fromId(prefs.getString(READER_PREF_WIDTH_PRESET, null))

internal fun saveReaderWidth(prefs: SharedPreferences, width: ReaderWidth): ReaderWidth {
    prefs.edit().putString(READER_PREF_WIDTH_PRESET, width.id).apply()
    return width
}

internal fun loadReaderMode(prefs: SharedPreferences): ReaderMode =
    ReaderMode.fromId(prefs.getString(READER_PREF_MODE, null))

internal fun saveReaderMode(prefs: SharedPreferences, mode: ReaderMode): ReaderMode {
    prefs.edit().putString(READER_PREF_MODE, mode.id).apply()
    return mode
}

internal fun loadReaderLineHeight(prefs: SharedPreferences): ReaderLineHeight =
    ReaderLineHeight.fromId(prefs.getString(READER_PREF_LINE_HEIGHT, null))

internal fun saveReaderLineHeight(prefs: SharedPreferences, lineHeight: ReaderLineHeight): ReaderLineHeight {
    prefs.edit().putString(READER_PREF_LINE_HEIGHT, lineHeight.id).apply()
    return lineHeight
}

internal fun loadReaderPageTransition(prefs: SharedPreferences): ReaderPageTransition =
    ReaderPageTransition.fromId(prefs.getString(READER_PREF_PAGE_TRANSITION, null))

internal fun saveReaderPageTransition(prefs: SharedPreferences, transition: ReaderPageTransition): ReaderPageTransition {
    prefs.edit().putString(READER_PREF_PAGE_TRANSITION, transition.id).apply()
    return transition
}

internal fun loadReaderAntiMistouch(prefs: SharedPreferences): Boolean =
    prefs.getBoolean(READER_PREF_ANTI_MISTOUCH, true)

internal fun saveReaderAntiMistouch(prefs: SharedPreferences, enabled: Boolean): Boolean {
    prefs.edit().putBoolean(READER_PREF_ANTI_MISTOUCH, enabled).apply()
    return enabled
}

internal fun loadReaderAutoScrollSpeed(prefs: SharedPreferences): ReaderAutoScrollSpeed =
    ReaderAutoScrollSpeed.fromId(prefs.getString(READER_PREF_AUTO_SCROLL, null))

internal fun saveReaderAutoScrollSpeed(prefs: SharedPreferences, speed: ReaderAutoScrollSpeed): ReaderAutoScrollSpeed {
    prefs.edit().putString(READER_PREF_AUTO_SCROLL, speed.id).apply()
    return speed
}

internal fun saveReaderAnchor(prefs: SharedPreferences, bookId: String, itemId: String, anchor: ReaderAnchor) {
    if (bookId.isEmpty() || itemId.isEmpty()) return
    prefs.edit()
        .putString("$READER_PREF_ANCHOR_PREFIX$bookId", "$itemId|${anchor.paragraphIndex.coerceAtLeast(0)}|${anchor.charOffset.coerceAtLeast(0)}")
        .apply()
}

internal fun loadReaderCharOffset(prefs: SharedPreferences, bookId: String, itemId: String, paragraphIndex: Int): Int {
    if (bookId.isEmpty() || itemId.isEmpty()) return 0
    val raw = prefs.getString("$READER_PREF_ANCHOR_PREFIX$bookId", null) ?: return 0
    val parts = raw.split('|')
    if (parts.size != 3) return 0
    val savedItemId = parts[0]
    val savedParagraph = parts[1].toIntOrNull() ?: return 0
    val savedChar = parts[2].toIntOrNull() ?: return 0
    return if (savedItemId == itemId && savedParagraph == paragraphIndex) savedChar.coerceAtLeast(0) else 0
}

internal fun MediaCard.reservationOnly() = extra["reservationOnly"] == JsonPrimitive(true)

internal sealed interface EndOfPlaybackAction {
    data object None : EndOfPlaybackAction
    data class Episode(val index: Int) : EndOfPlaybackAction
    data class NextCard(val card: MediaCard, val seasonTransition: Boolean) : EndOfPlaybackAction
    data object ShortQueueNext : EndOfPlaybackAction
    data object ShowLastEpisodeToast : EndOfPlaybackAction
}

private fun PlaySession.nextEpisode(): Episode? {
    val pos = episodes.indexOfFirst { it.index == currentEpisodeIndex }
    return if (pos >= 0) {
        episodes.getOrNull(pos + 1)
    } else {
        episodes.firstOrNull { it.index > currentEpisodeIndex }
    }
}

private fun PlaySession.playableNextCard(): MediaCard? = nextCard?.takeIf { next ->
    !next.reservationOnly() &&
        !(next.source == source && next.id == id && next.episodeIndex == currentEpisodeIndex)
}

internal fun prefetchKey(r: PlayRequest): String =
    "${r.source.id}|${r.id}|${r.routeId}|${r.episodeIndex}|${r.episodeId}|${r.quality}"

internal fun nextPrefetchRequest(
    session: PlaySession?,
    request: PlayRequest?,
    queue: PlaybackQueue?,
    queuedRequest: (MediaCard) -> PlayRequest,
): PlayRequest? {
    if (session != null) {
        if (session.episodes.size > 1) {
            val nextEp = session.nextEpisode()
            if (nextEp != null && request != null) {
                return request.copy(episodeIndex = nextEp.index, episodeId = nextEp.id)
            }
        }
        session.playableNextCard()?.let { return queuedRequest(it) }
    }
    val next = queue?.cards?.getOrNull(queue.index + 1) ?: return null
    return queuedRequest(next)
}

internal fun nextPlaybackAfterEnd(
    session: PlaySession,
    isShortFeed: Boolean,
    autoplayNext: Boolean,
): EndOfPlaybackAction {
    val nextEp = session.nextEpisode()
    val playableNextCard = session.playableNextCard()
    if (isShortFeed) {
        if (nextEp != null) return EndOfPlaybackAction.Episode(nextEp.index)
        if (autoplayNext && playableNextCard != null) {
            return EndOfPlaybackAction.NextCard(
                card = playableNextCard,
                seasonTransition = playableNextCard.source == session.source && playableNextCard.id != session.id,
            )
        }
        return if (session.episodes.size > 1) EndOfPlaybackAction.ShowLastEpisodeToast else EndOfPlaybackAction.ShortQueueNext
    }
    if (!autoplayNext && session.routes.none { it.id == "collection" && it.active }) return EndOfPlaybackAction.None
    if (nextEp != null) return EndOfPlaybackAction.Episode(nextEp.index)
    if (playableNextCard != null) {
        return EndOfPlaybackAction.NextCard(
            card = playableNextCard,
            seasonTransition = playableNextCard.source == session.source && playableNextCard.id != session.id,
        )
    }
    return EndOfPlaybackAction.None
}

/** The feed being watched. Its queue grows as more cards load. */
data class PlaybackQueue(val cards: List<MediaCard>, val index: Int, val feedKey: String?) {
    val current: MediaCard get() = cards[index]

    fun step(delta: Int): PlaybackQueue? = (index + delta).takeIf { it in cards.indices }?.let { copy(index = it) }

    fun append(items: List<MediaCard>): PlaybackQueue {
        val action = openActionFor(current)
        val seen = cards.mapTo(HashSet(cards.size)) { "${it.source.id}:${it.id}" }
        val playable = items.filter {
            !it.reservationOnly() && !it.isUserCard && !it.isDynamicPostCard &&
                (action != OpenAction.LONG_PLAYER || openActionFor(it) == action) &&
                seen.add("${it.source.id}:${it.id}")
        }
        return copy(cards = cards + playable)
    }
}

/** Live channels the player can step through with ↑↓, CH± or the channel list. */
data class LiveList(val groups: List<Pair<String, List<MediaCard>>>, val index: Int) {
    val flat: List<MediaCard> get() = groups.flatMap { it.second }

    /** The channel [delta] away, round past either end as a TV's channels go; null with no other channel. */
    fun step(delta: Int): Int? {
        val n = flat.size
        return if (n < 2) null else ((index + delta) % n + n) % n
    }
}

enum class KeyboardLayout { T9, LETTERS }

/**
 * The search box and its remote keyboard. Both layouts type real characters into [text]; on T9 a
 * lettered key first opens [picking], its letters and digit to choose from (#305).
 */
data class SearchUi(
    val text: String = "",
    val layout: KeyboardLayout = KeyboardLayout.T9,
    val picking: String? = null,
    val suggest: SuggestResponse = SuggestResponse(),
    val submission: SearchSubmission? = null,
    /** When non-null, search is locked strictly to this single platform (#469). */
    val lockedMode: Mode? = null,
) {
    fun press(key: String): SearchUi =
        if (layout == KeyboardLayout.T9 && T9.options(key).isNotEmpty()) copy(picking = key) else copy(text = text + key, picking = null)

    fun pick(char: String) = copy(text = text + char, picking = null)
    fun cancelPick() = copy(picking = null)
    fun backspace() = copy(text = text.dropLast(1), picking = null)
    fun withText(value: String) = copy(text = value, picking = null)

    /** Switching layouts keeps what was typed: both type the same characters. */
    fun toggleLayout() = copy(layout = if (layout == KeyboardLayout.T9) KeyboardLayout.LETTERS else KeyboardLayout.T9, picking = null)

    /** The core answers a typed query without hot words; keep the last ones for [candidates]. */
    fun withSuggest(r: SuggestResponse) = copy(suggest = if (r.hot.isEmpty()) r.copy(hot = suggest.hot) else r)

    /** Words offered next to the keyboard: the source's suggestions, then recent and hot words matching [text]. */
    fun candidates(): List<String> =
        (suggest.suggestions + (suggest.recent + suggest.hot).filter { T9.matches(text, it) }).distinct()
}

data class SearchSubmission(
    val query: String,
    val mode: Mode?,
    val load: Load<SearchResponse> = Load.Loading,
    val loadingMoreKeys: Set<String> = emptySet(),
)

internal fun dedupCards(base: List<MediaCard>, extra: List<MediaCard>): List<MediaCard> {
    if (extra.isEmpty()) return base
    val seen = base.mapTo(HashSet(base.size + extra.size)) { "${it.source.id}:${it.id}" }
    val fresh = extra.filter { seen.add("${it.source.id}:${it.id}") }
    return if (fresh.isEmpty()) base else base + fresh
}

internal fun SearchSection.mergePage(next: SearchSection): SearchSection =
    copy(
        items = dedupCards(items, next.items),
        nextCursor = if (next.error.isNotEmpty() && next.nextCursor.isEmpty()) nextCursor else next.nextCursor,
        error = next.error,
        errorCode = next.errorCode,
    )

internal fun SearchResponse.mergeSectionPage(sectionKey: String, next: SearchSection): SearchResponse =
    copy(
        sections = sections.map { sec ->
            if (sec.sectionKey == sectionKey) sec.mergePage(next) else sec
        },
    )

internal fun searchQueueFeedKey(query: String, sectionKey: String): String = "search:$sectionKey|$query"

data class LoginUi(val mode: Mode, val start: Load<QrStart> = Load.Loading, val message: String = "", val retry: Boolean = false)

internal data class WebLoginUi(
    val site: WebLoginSite,
    val importing: Boolean = false,
    val error: String = "",
    val searchQuery: String? = null,
) {
    val startUrl: String
        get() = if (site == WebLoginSite.DOUYIN && !searchQuery.isNullOrBlank()) {
            "https://www.douyin.com/search/" + android.net.Uri.encode(searchQuery)
        } else site.loginUrl
}

data class PairUi(val peer: CompanionPeer, val code: String = "", val busy: Boolean = false, val error: String = "")

data class ToastUi(val message: String, val level: ToastLevel, val id: Long)

data class DiskUi(val sourceId: String, val sourceName: String, val path: List<String> = listOf("/"), val entries: Load<List<DiskEntry>> = Load.Loading)

/** A phone can open the remote's QR code only when it names the TV's LAN address, not loopback (#306). */
internal fun phoneCanReach(remoteWebUrl: String): Boolean {
    val host = remoteWebUrl.substringAfter("://", "").substringBefore('/').substringBeforeLast(':')
    return host.isNotEmpty() && host != "127.0.0.1" && host != "localhost"
}

/** Error code of MyTV calls made before any subscription is added (HTTP 409). */
const val NEED_SOURCE = "need_source"

/** [AppViewModel.restoreFocusKey] value asking the page's first card to take focus once it exists. */
const val FOCUS_FIRST = "\u0000first"

internal fun startupMode(
    lastModeId: String?,
    defaultMode: Mode,
    modes: List<ModeInfo>,
    hiddenModes: Set<Mode> = emptySet(),
): Mode {
    val available = modes.map { it.id }.filter { it !in hiddenModes }.ifEmpty { modes.map { it.id } }
    return Mode.fromId(lastModeId.orEmpty())?.takeIf { it in available }
        ?: defaultMode.takeIf { it in available }
        ?: available.firstOrNull()
        ?: Mode.TVBOX
}

internal data class ModeVisibilityUpdate(
    val settings: TvSettings,
    val fallbackActiveMode: Mode? = null,
    val blockedLastVisible: Boolean = false,
)

/**
 * Toggles [target] in [settings.hiddenModes], keeping at least one platform visible and moving
 * `defaultMode` / [activeMode] to the first remaining visible platform when hidden.
 */
internal fun toggleModeVisibility(
    settings: TvSettings,
    activeMode: Mode,
    target: Mode,
    modeInfos: List<ModeInfo> = emptyList(),
): ModeVisibilityUpdate {
    val hidden = settings.hiddenModes.toMutableList()
    if (target in hidden) {
        hidden.removeAll { it == target }
        return ModeVisibilityUpdate(settings = settings.copy(hiddenModes = hidden))
    }
    val nextHidden = (hidden + target).distinct()
    val visible = ModeGroup.visibleModes(nextHidden.toSet(), modeInfos)
    if (visible.isEmpty()) {
        return ModeVisibilityUpdate(settings = settings, blockedLastVisible = true)
    }
    val nextDefault = if (settings.defaultMode in nextHidden) visible.first() else settings.defaultMode
    val nextActive = if (activeMode in nextHidden) visible.first() else null
    return ModeVisibilityUpdate(
        settings = settings.copy(hiddenModes = nextHidden, defaultMode = nextDefault),
        fallbackActiveMode = nextActive,
    )
}

/** Builds a D-pad channel switcher list, grouping Mode.LIVE rooms by their subscription group when >1 group exists. */
internal fun liveListFor(card: MediaCard, list: List<MediaCard>): LiveList {
    val lives = list.filter { it.isLive || it.source == Mode.LIVE }
        .let { if (it.any { c -> c.source == card.source && c.id == card.id }) it else listOf(card) + it }
        .distinctBy { "${it.source.id}:${it.id}" }
    val groupNames = lives.map { it.extra["group"]?.jsonPrimitive?.contentOrNull.orEmpty() }
    val distinctNonEmpty = groupNames.filter { it.isNotEmpty() }.distinct()
    val groups = if (distinctNonEmpty.size > 1) {
        val grouped = LinkedHashMap<String, MutableList<MediaCard>>()
        lives.forEachIndexed { i, c ->
            val g = groupNames[i].ifEmpty { "其他" }
            grouped.getOrPut(g) { mutableListOf() }.add(c)
        }
        grouped.entries.map { it.key to it.value.toList() }
    } else {
        listOf("" to lives)
    }
    val flatIndex = groups.flatMap { it.second }.indexOfFirst { it.source == card.source && it.id == card.id }.coerceAtLeast(0)
    return LiveList(groups, flatIndex)
}

internal const val MAX_LIVE_AUTO_DOWNGRADES = 4
internal const val MAX_PREFETCHED = 2

/** Picks the next lower quality tier from a finest-first live quality list, or null at the lowest tier. */
internal fun nextLowerLiveQuality(qualities: List<QualityOption>): QualityOption? {
    if (qualities.size < 2) return null
    val activeIdx = qualities.indexOfFirst { it.active }
    return if (activeIdx >= 0) qualities.getOrNull(activeIdx + 1) else qualities.getOrNull(1)
}

class AppViewModel internal constructor(
    app: Application,
    sleepScope: CoroutineScope? = null,
    sleepClockMs: () -> Long = SystemClock::elapsedRealtime,
) : AndroidViewModel(app) {
    constructor(app: Application) : this(app, null, SystemClock::elapsedRealtime)

    var core by mutableStateOf<CoreUi>(CoreUi.Starting)
        private set
    var client: CoreClient? = null
        private set
    var imageLoader by mutableStateOf<ImageLoader?>(null)
        private set
    var remoteWebUrl by mutableStateOf("")
        private set
    private var bridge: NativeReverseBridge? = null

    // --- remote control ---
    var remote by mutableStateOf<RemoteState>(RemoteState.BrowseRail)
        private set
    private val _focus = MutableSharedFlow<Effect>(extraBufferCapacity = 8)
    /** [Effect.FocusRail] / [Effect.FocusContent] for the composition to act on. */
    val focusEffects: SharedFlow<Effect> = _focus
    private val _injectKeys = MutableSharedFlow<String>(extraBufferCapacity = 8)
    /** Phone-remote keys (`remote.key`) the activity replays as real key events. */
    val injectKeys: SharedFlow<String> = _injectKeys
    private val _exit = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    val exitRequests: SharedFlow<Unit> = _exit
    private var lastBackAt = 0L

    // --- browsing ---
    private val modePreferences = app.getSharedPreferences("browsing", Context.MODE_PRIVATE)
    private var channelsJob: Job? = null

    var themeMode by mutableStateOf(loadThemeMode(modePreferences))
        private set

    fun chooseThemeMode(mode: AppThemeMode) {
        themeMode = saveThemeMode(modePreferences, mode)
    }

    fun cycleThemeMode() {
        chooseThemeMode(AppThemeMode.next(themeMode))
    }

    var touchOrientation by mutableStateOf(loadTouchOrientation(modePreferences))
        private set

    fun chooseTouchOrientation(orientation: TouchScreenOrientation) {
        modePreferences.edit().putString(PREF_TOUCH_ORIENTATION, orientation.id).apply()
        touchOrientation = orientation
    }

    fun cycleTouchOrientation() = chooseTouchOrientation(TouchScreenOrientation.next(touchOrientation))

    var tvPlayerClockMode by mutableStateOf(loadTvPlayerClockMode(modePreferences))
        private set

    fun chooseTvPlayerClockMode(mode: TvPlayerClockMode) {
        modePreferences.edit().putString(PREF_TV_PLAYER_CLOCK, mode.id).apply()
        tvPlayerClockMode = mode
    }

    fun cycleTvPlayerClockMode() = chooseTvPlayerClockMode(TvPlayerClockMode.next(tvPlayerClockMode))

    var modes by mutableStateOf(Mode.entries.map { ModeInfo(it) })
        private set
    var mode by mutableStateOf(Mode.TVBOX)
        private set
    private var groupMemory by mutableStateOf(
        ModeGroupMemory.decode(modePreferences.all["groupModes"] as? String),
    )
    var channels by mutableStateOf<Load<List<ChannelTab>>>(Load.Loading)
        private set
    var channelId by mutableStateOf<String?>(null)
        private set
    var page by mutableStateOf(Page.FEED)
        private set
    val feeds = mutableStateMapOf<String, FeedState>()
    var hero by mutableStateOf<MediaCard?>(null)
        private set
    private var heroJob: Job? = null
    /**
     * Key of the card to refocus when it is composed again ([FOCUS_FIRST]: the first card of the
     * page, for a page that is still loading). Cleared by the card that takes focus or by any key.
     */
    var restoreFocusKey by mutableStateOf<String?>(null)
    var detail by mutableStateOf<DetailUi?>(null)
        private set
    var dynamicPost by mutableStateOf<DynamicPostUi?>(null)
        private set
    var creator by mutableStateOf<CreatorUi?>(null)
        private set

    // --- playback ---
    var settings by mutableStateOf(TvSettings())
        private set
    val playback = PlaybackController(
        app,
        viewModelScope,
        { client },
        { settings },
        ::onPlaybackEnded,
        ::onLivePlayerError,
        ::onLivePlayerStall,
    )
    val sleepTimer = SleepTimerController(sleepScope ?: viewModelScope, sleepClockMs, ::onSleepTimerExpired)
    var playbackQueue by mutableStateOf<PlaybackQueue?>(null)
        private set
    var liveList by mutableStateOf<LiveList?>(null)
        private set
    private val livePreferredQualityBySource = HashMap<Mode, String>()
    private var liveRecoveryRoomKey = ""
    private var liveAutoDowngradeCount = 0
    private var liveFreshReconnectAttempted = false
    private var resolveJob: Job? = null
    private val douyinRecommendations = listOf("recommend", "picks").associateBy { feedKey(Mode.DOUYIN, it) }
    private val pendingDislikes = mutableSetOf<String>()
    private val prefetched = LinkedHashMap<String, PlaySession>()
    private val prefetchInFlight = mutableMapOf<String, Deferred<PlaySession>>()
    var comments by mutableStateOf<CommentsState?>(null)
        private set
    private var commentsJob: Job? = null
    var shortDrawerTab by mutableStateOf(ShortDrawerTab.EPISODES)
        private set
    var relatedWorks by mutableStateOf<Load<List<MediaCard>>?>(null)
        private set
    private var relatedWorksForId: String? = null
    private var relatedWorksJob: Job? = null

    // --- other panes ---
    var search by mutableStateOf(SearchUi())
        private set
    private var searchReturnPage: Page? = null
    private var searchReturnFocusKey: String? = null
    internal var diagnosticsOpen by mutableStateOf(false)
        private set

    fun openDiagnostics() { diagnosticsOpen = true }
    fun closeDiagnostics() { diagnosticsOpen = false }

    internal var settingsCategory by mutableStateOf(SettingsCategory.GENERAL)
    internal var pendingSettingsCategoryFocus by mutableStateOf<SettingsCategory?>(null)
    internal var focusedTarget by mutableStateOf<FocusedTarget>(FocusedTarget.Rail())
        private set
    var history by mutableStateOf<Load<List<MediaCard>>>(Load.Loading)
        private set
    var auth by mutableStateOf(AuthStatus())
        private set
    var login by mutableStateOf<LoginUi?>(null)
        private set
    private var loginJob: Job? = null
    internal var webLogin by mutableStateOf<WebLoginUi?>(null)
        private set
    var companion by mutableStateOf(CompanionStatus())
        private set
    var peers by mutableStateOf<Load<List<CompanionPeer>>?>(null)
        private set
    var pairing by mutableStateOf<PairUi?>(null)
        private set
    var companionManualOpen by mutableStateOf(false)
        private set
    var sources by mutableStateOf<Load<TvboxSources>>(Load.Loading)
        private set
    var disk by mutableStateOf<DiskUi?>(null)
        private set
    var liveGroups by mutableStateOf<Load<List<LiveGroup>>>(Load.Loading)
        private set
    var toast by mutableStateOf<ToastUi?>(null)
        private set
    internal var cloudSyncClockMs: () -> Long = { SystemClock.elapsedRealtime() }
    private var lastHongguoCloudSyncMs: Long = Long.MIN_VALUE
    private var hongguoCloudSyncJob: Job? = null

    init {
        viewModelScope.launch { ApkInstall.events.collect(::onInstallEvent) }
        val app = getApplication<Application>()
        // Starting again would only crash again: show why, and start on 重试.
        val dataDir = CoreRuntime.dataDir(app)
        val device = CoreRuntime.deviceLine(app)
        val crash = CoreRuntime.previousCrash(dataDir, device, nativeLines = null)
        if (crash == null) {
            startCore()
        } else {
            core = CoreUi.Crashed(crash)
            viewModelScope.launch {
                val native = NativeCrash.readCrashBuffer()
                if (core is CoreUi.Crashed) CoreRuntime.previousCrash(dataDir, device, native)?.let { core = CoreUi.Crashed(it) }
            }
        }
    }

    fun startCore() {
        core = CoreUi.Starting
        viewModelScope.launch {
            val app = getApplication<Application>()
            when (val r = CoreRuntime.start(app, NativeReverseBridge.currentProxy(app))) {
                is CoreStart.LibraryMissing -> core = CoreUi.Missing(r.reason)
                is CoreStart.Failed -> core = CoreUi.Failed(r.message)
                is CoreStart.Ready -> {
                    val c = CoreClient(r.endpoint)
                    client = c
                    imageLoader = CoverImages.loader(app, c)
                    remoteWebUrl = r.endpoint.remoteWebUrl
                    bridge = NativeReverseBridge(app, c, viewModelScope).also { it.start() }
                    core = CoreUi.Ready
                    launch { c.events(onConnected = { viewModelScope.launch { refreshCompanion() } }).collect(::onEvent) }
                    settings = runCatching { c.settings() }.getOrDefault(TvSettings())
                    loadModes()
                    val lastModeId = modePreferences.all["lastMode"] as? String
                    selectMode(startupMode(lastModeId, settings.defaultMode, modes, settings.hiddenModes.toSet()))
                    refreshHistory()
                    syncHongguoCloud(force = true)
                    launch { refreshCompanion() }
                    refreshRemoteUrl()
                }
            }
        }
    }

    fun coverUrl(card: MediaCard): String {
        val c = client ?: return card.cover
        return if (card.cover.isBlank()) "" else c.imageUrl(card.cover, card.source)
    }

    fun imageUrl(raw: String, source: Mode = mode): String {
        val c = client ?: return raw
        return if (raw.isBlank()) "" else c.imageUrl(raw, source)
    }

    fun sessionCoverUrl(session: PlaySession?): String {
        val raw = session?.cover?.takeIf { it.isNotBlank() }
            ?: playOrigin?.takeIf { session == null || (it.source == session.source && it.id == session.id) }?.cover.orEmpty()
                .ifBlank {
                    val detCard = detail?.load?.valueOrNull?.card ?: detail?.card
                    detCard?.takeIf { session == null || (it.source == session.source && it.id == session.id) }?.cover.orEmpty()
                }
        if (raw.isBlank()) return ""
        val src = session?.source ?: playOrigin?.source ?: mode
        return client?.imageUrl(raw, src) ?: raw
    }

    // ---------------------------------------------------------------- remote control

    var playerInputTick by mutableIntStateOf(0)
        private set

    fun showPlayerChrome() {
        playerInputTick++
    }

    /** Feeds one key into the state machine; false hands it to Compose focus. */
    fun onKey(input: KeyInput): Boolean {
        if (restoreFocusKey == FOCUS_FIRST) restoreFocusKey = null
        if (sleepTimer.state.isExpired) {
            if (input.key == RemoteKey.BACK && input.phase == KeyPhase.DOWN) {
                dismissSleepExpired()
                return true
            }
            return false
        }
        if (diagnosticsOpen) {
            if (input.key == RemoteKey.BACK && input.phase == KeyPhase.DOWN) {
                closeDiagnostics()
                return true
            }
            return false
        }
        if (webLogin != null) {
            if (input.key == RemoteKey.BACK && input.phase == KeyPhase.DOWN) {
                closeWebLogin()
                return true
            }
            return false
        }
        val activeDynamic = dynamicPost
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.DYNAMIC_POST && activeDynamic != null && activeDynamic.fullscreenImage) {
            if (input.phase == KeyPhase.DOWN) {
                val total = parseDynamicPost(activeDynamic.card).allImages.size
                when (input.key) {
                    RemoteKey.BACK, RemoteKey.OK -> {
                        setDynamicPostFullscreen(false)
                        return true
                    }
                    RemoteKey.LEFT, RemoteKey.PREVIOUS -> {
                        if (total > 1) stepDynamicPostImage(-1, total)
                        return true
                    }
                    RemoteKey.RIGHT, RemoteKey.NEXT -> {
                        if (total > 1) stepDynamicPostImage(+1, total)
                        return true
                    }
                    else -> Unit
                }
            }
            return false
        }
        if (input.key == RemoteKey.BACK && input.phase == KeyPhase.DOWN && remote == RemoteState.BrowseContent && backInsidePage()) return true
        val longLive = remote as? RemoteState.LongPlayer
        if (longLive != null && longLive.live && longLive.phase == LongPhase.Playing && playback.error != null && input.key == RemoteKey.OK) {
            if (input.phase == KeyPhase.DOWN && input.repeat == 0) reconnectLive()
            return true
        }
        if (remote is RemoteState.LongPlayer || remote is RemoteState.ShortFeed) showPlayerChrome()
        return apply(RemoteMachine.onKey(remote, input))
    }

    /** Back inside a pane with its own depth (disk folders, the pairing pad, the T9 letter picker, single-mode search) steps back there first. */
    private fun backInsidePage(): Boolean = when {
        page == Page.COMPANION && pairing != null -> { cancelPairing(); true }
        page == Page.COMPANION && companionManualOpen -> { closeCompanionManual(); true }
        page == Page.SEARCH && search.picking != null -> { cancelPick(); true }
        page == Page.SEARCH && search.lockedMode != null -> exitModeSearch()
        page == Page.FEED && currentChannel()?.kind == ChannelKind.DISK && disk != null -> diskUp()
        else -> false
    }

    /** Number keys on remotes that have them: the pairing code, else the T9 keyboard. */
    fun onDigit(digit: String): Boolean = when {
        page == Page.COMPANION && pairing != null -> { pairDigit(digit); true }
        page == Page.SEARCH && remote == RemoteState.BrowseContent -> { pressKey(digit); true }
        else -> false
    }

    fun intent(intent: UiIntent) {
        if (intent == UiIntent.FocusedRail && focusedTarget !is FocusedTarget.Rail) {
            focusedTarget = FocusedTarget.Rail()
        }
        apply(RemoteMachine.onIntent(remote, intent))
    }

    private fun apply(t: Transition): Boolean {
        val prev = remote
        remote = t.state
        if (prev is RemoteState.Modal && prev.kind == ModalKind.DYNAMIC_POST &&
            (t.state as? RemoteState.Modal)?.kind != ModalKind.DYNAMIC_POST
        ) {
            dynamicPost = null
        }
        if (prev is RemoteState.Modal &&
            (prev.kind == ModalKind.CONTEXT_MENU || prev.kind == ModalKind.DYNAMIC_POST) &&
            t.state == RemoteState.BrowseContent && restoreFocusKey == null
        ) {
            val card = focusedTarget as? FocusedTarget.Card
            if (card != null && card.fromPage == page) {
                restoreFocusKey = card.focusKey
            }
        }
        t.effects.forEach(::run)
        return t.consumed
    }

    private fun run(effect: Effect) {
        when (effect) {
            Effect.FocusRail -> _focus.tryEmit(effect)
            Effect.FocusContent -> {
                if (restoreFocusKey == null) restoreFocusKey = FOCUS_FIRST
                _focus.tryEmit(effect)
            }
            Effect.RequestExit -> {
                val now = SystemClock.uptimeMillis()
                if (now - lastBackAt < 2_000) _exit.tryEmit(Unit) else showToast("再按一次返回键退出")
                lastBackAt = now
            }
            Effect.ClosePlayer -> {
                resolveJob?.cancel()
                relatedWorksJob?.cancel()
                playback.close()
                playbackQueue = null
                liveList = null
                livePreferredQualityBySource.clear()
                resetLiveRecoveryState()
                resetComments()
                relatedWorks = null
                relatedWorksForId = null
                shortDrawerTab = ShortDrawerTab.EPISODES
                playOrigin = null
                clearPrefetched()
            }
            Effect.TogglePlayPause -> playback.togglePlayPause()
            is Effect.SetPlaying -> playback.playWhenReady(effect.playing)
            is Effect.SeekBy -> playback.seekBy(effect.seconds)
            is Effect.Boost -> playback.boost(effect.on)
            is Effect.FeedStep -> shortStep(effect.delta)
            is Effect.VideoStep -> videoStep(effect.delta)
            is Effect.ChannelStep -> liveStep(effect.delta)
            is Effect.PageStep -> turnPage(effect.delta)
            Effect.CloseReader -> closeReader()
        }
    }

    // ---------------------------------------------------------------- events

    private fun onEvent(event: CoreEvent) {
        when (event) {
            is CoreEvent.RemoteSearch -> {
                leaveOverlays()
                val targetMode = Mode.fromId(event.mode)?.takeIf { it !in hiddenModes }
                if (targetMode != null && targetMode != mode) chooseMode(targetMode)
                searchReturnPage = null
                searchReturnFocusKey = null
                search = search.copy(lockedMode = null)
                setSearchText(event.query.trim())
                showPage(Page.SEARCH)
                submitSearch(event.query, allSources = event.mode == "all")
                _focus.tryEmit(Effect.FocusContent)
            }
            is CoreEvent.RemoteOpen -> {
                leaveOverlays()
                openCard(MediaCard(source = event.source, id = event.id, isLive = event.source == Mode.LIVE, extra = buildJsonObject { if (event.url.isNotEmpty()) put("url", event.url) }))
            }
            is CoreEvent.SourceAdded -> {
                showToast("手机已添加片源：${event.name.ifEmpty { event.kind }}")
                refreshSources()
                feeds.keys.filter { it.startsWith("${Mode.TVBOX.id}/") }.forEach(feeds::remove)
                if (mode == Mode.TVBOX) loadChannels(Mode.TVBOX)
            }
            is CoreEvent.ProxyUpdated -> showToast(if (event.proxyUrl.isEmpty()) "已关闭代理" else "代理已更新：${event.proxyUrl}")
            is CoreEvent.RemoteKeyPressed -> _injectKeys.tryEmit(event.key)
            is CoreEvent.Handoff -> {
                leaveOverlays()
                val label = if (event.card.source == Mode.LIVE) "正在播放直播：${event.card.title}" else "已从电脑接力：${event.card.title}"
                showToast(label)
                if (event.card.isLive || event.card.source == Mode.LIVE) {
                    val candidates = feeds.values.flatMap { it.load.valueOrNull?.items.orEmpty() }.filter { it.source == event.card.source }
                    liveList = liveListFor(event.card, candidates)
                }
                // `episode` here is the 0-based index (internal/companion Handoff); the card's is 1-based.
                val req = PlayRequest(event.card.source, event.card.id, episodeIndex = event.episode, extra = event.card.extra)
                playOrigin = event.card
                play(req, live = event.card.isLive || event.card.source == Mode.LIVE, startAtSec = event.positionSec)
            }
            is CoreEvent.CompanionChanged -> {
                companion = companion.copy(paired = event.paired, online = event.online, peerName = event.peerName)
                if (page == Page.COMPANION) viewModelScope.launch { refreshCompanion() }
            }
            is CoreEvent.AuthUpdated -> {
                modes = modes.map { if (it.id == event.mode) it.copy(signedIn = event.signedIn, needsLogin = !event.signedIn && it.needsLogin) else it }
                if (event.signedIn) showToast("${event.mode.fallbackLabel} 已登录 ${event.account}")
                if (login?.mode == event.mode && event.signedIn) closeLogin()
                if (phoneRemoteLoginMode == event.mode && event.signedIn) closeModal()
                viewModelScope.launch { refreshAuth() }
                invalidateMode(event.mode)
            }
            is CoreEvent.Toast -> showToast(event.message, event.level)
            is CoreEvent.Unknown -> Unit
        }
    }

    /** A phone action takes over the screen: drop players, details and modals first. */
    /** MyTV has no subscription yet (`need_source`): go to its source manager, or the phone remote. */
    fun openSources() {
        leaveOverlays()
        val tab = channels.valueOrNull?.firstOrNull { it.kind == ChannelKind.SOURCES }
        if (mode == Mode.TVBOX && tab != null) {
            selectChannel(tab)
            run(Effect.FocusContent)
        } else {
            openPhoneRemote()
        }
    }

    private fun leaveOverlays() {
        sleepTimer.dismissExpired()
        when (remote) {
            is RemoteState.LongPlayer, is RemoteState.ShortFeed -> intent(UiIntent.ClosePlayer)
            is RemoteState.Reader -> intent(UiIntent.CloseReader)
            else -> Unit
        }
        if (remote is RemoteState.Modal) intent(UiIntent.CloseModal)
        closeWebLogin()
        closeCompanionManual()
        if (remote == RemoteState.DetailSheet || remote == RemoteState.CreatorSheet || remote is RemoteState.ModePicker || remote is RemoteState.Browse) remote = RemoteState.BrowseContent
    }

    fun showToast(message: String, level: ToastLevel = ToastLevel.INFO) {
        val t = ToastUi(message, level, SystemClock.uptimeMillis())
        toast = t
        viewModelScope.launch {
            delay(3_000)
            if (toast?.id == t.id) toast = null
        }
    }

    private fun showError(e: Throwable) {
        val detail = (e as? CoreException)?.detail
        val hint = when (detail?.action) {
            ErrorAction.LOGIN -> "（到 设置 → 平台与账号 扫码登录）"
            ErrorAction.PROXY -> if (detail.code == "youtube_verification") "" else "（需要代理：手机扫码助手里填写）"
            ErrorAction.COMPANION -> "（需要桌面伴侣在线）"
            else -> if (detail?.code == NEED_SOURCE) "（MyTV → 片源，或用手机扫码助手粘贴订阅）" else ""
        }
        showToast((detail?.message ?: e.message ?: "出错了") + hint, ToastLevel.ERROR)
    }

    private fun errorOf(e: Throwable): ErrorDetail =
        (e as? CoreException)?.detail ?: ErrorDetail(code = "io", message = e.message ?: "网络错误", action = ErrorAction.RETRY)

    // ---------------------------------------------------------------- modes & feeds

    private suspend fun loadModes() {
        val c = client ?: return
        runCatching { c.modes() }.onSuccess { list -> if (list.isNotEmpty()) modes = list }
    }

    val hiddenModes: Set<Mode> get() = settings.hiddenModes.toSet()

    fun modeInfo(m: Mode = mode): ModeInfo = modes.firstOrNull { it.id == m } ?: ModeInfo(m)

    fun primaryMode(group: ModeGroup): Mode = groupMemory.primaryMode(group, mode, hiddenModes, modes)

    fun chooseMode(m: Mode) {
        if (modes.none { it.id == m } || m in hiddenModes) return
        groupMemory = groupMemory.remember(m, modes)
        modePreferences.edit()
            .putString("lastMode", m.id)
            .putString("groupModes", groupMemory.encode())
            .apply()
        selectMode(m)
    }

    /** Switches active mode without leaving the current pane (e.g. when hiding the active mode in Settings). */
    private fun switchActiveModeInBackground(m: Mode) {
        if (modes.none { it.id == m }) return
        groupMemory = groupMemory.remember(m, modes)
        modePreferences.edit()
            .putString("lastMode", m.id)
            .putString("groupModes", groupMemory.encode())
            .apply()
        if (m != mode) {
            searchJob?.cancel()
            suggestJob?.cancel()
            searchReturnPage = null
            searchReturnFocusKey = null
            search = search.copy(suggest = SuggestResponse(), submission = null, lockedMode = null)
            mode = m
            hero = null
            channelId = null
            loadChannels(m)
        }
    }

    fun selectMode(m: Mode) {
        groupMemory = groupMemory.remember(m)
        if (m != mode) {
            searchJob?.cancel()
            suggestJob?.cancel()
            searchReturnPage = null
            searchReturnFocusKey = null
            search = search.copy(suggest = SuggestResponse(), submission = null, lockedMode = null)
        }
        if (m != mode || channels !is Load.Ready) {
            mode = m
            hero = null
            channelId = null
            loadChannels(m)
        }
        if (focusedTarget is FocusedTarget.Card) focusedTarget = FocusedTarget.ContentOther
        page = Page.FEED
    }

    private fun loadChannels(m: Mode) {
        val c = client ?: return
        channelsJob?.cancel()
        channels = Load.Loading
        channelsJob = viewModelScope.launch {
            val result = runCatching { c.channels(m) }
            ensureActive()
            channels = result.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) })
            val list = channels.valueOrNull.orEmpty()
            if (channelId == null || list.none { it.id == channelId }) list.firstOrNull()?.let { selectChannel(it, showFeed = false) }
        }
    }

    fun currentChannel(): ChannelTab? = channels.valueOrNull?.firstOrNull { it.id == channelId }

    fun selectChannel(tab: ChannelTab, showFeed: Boolean = true) {
        channelId = tab.id
        if (showFeed) {
            searchReturnPage = null
            searchReturnFocusKey = null
            if (search.lockedMode != null) search = search.copy(lockedMode = null)
            page = Page.FEED
        }
        if (focusedTarget is FocusedTarget.Card) focusedTarget = FocusedTarget.ContentOther
        hero = null
        when (tab.kind) {
            ChannelKind.SOURCES -> refreshSources()
            ChannelKind.DISK -> refreshSources()
            ChannelKind.LIVE -> if (mode == Mode.TVBOX) refreshLiveGroups() else ensureFeed(mode, tab.id)
            else -> ensureFeed(mode, tab.id)
        }
    }

    fun showPage(p: Page) {
        if (p != Page.SEARCH) {
            searchReturnPage = null
            searchReturnFocusKey = null
            if (search.lockedMode != null) search = search.copy(lockedMode = null)
        }
        if (focusedTarget is FocusedTarget.Card && (focusedTarget as FocusedTarget.Card).fromPage != p) {
            focusedTarget = FocusedTarget.ContentOther
        }
        page = p
        when (p) {
            Page.HISTORY -> refreshHistory()
            Page.SETTINGS -> {
                viewModelScope.launch { refreshAuth() }
                if (update == UpdateUi.Idle) checkUpdate()
            }
            Page.COMPANION -> viewModelScope.launch { refreshCompanion() }
            Page.SEARCH -> if (search.suggest.hot.isEmpty()) loadSuggest()
            Page.FEED -> Unit
        }
    }

    internal fun openSettingsCategory(category: SettingsCategory) {
        settingsCategory = category
        pendingSettingsCategoryFocus = category
        restoreFocusKey = null
        showPage(Page.SETTINGS)
        if (remote !is RemoteState.Browse) {
            leaveOverlays()
        }
        remote = RemoteState.BrowseContent
    }

    fun feedKey(m: Mode, channel: String) = "${m.id}/$channel"

    private fun ensureFeed(m: Mode, channel: String) {
        val key = feedKey(m, channel)
        val st = feeds[key]
        if (st == null || st.load is Load.Failed || (m == Mode.HONGGUO && channel == "track") || (m == Mode.FANQIE && channel == "shelf")) {
            loadFeed(m, channel, st?.filter ?: emptyMap())
        }
    }

    fun reloadFeed() {
        val ch = channelId ?: return
        loadFeed(mode, ch, feeds[feedKey(mode, ch)]?.filter ?: emptyMap())
    }

    fun setFilter(key: String, value: String) {
        val ch = channelId ?: return
        val old = feeds[feedKey(mode, ch)]?.filter ?: emptyMap()
        loadFeed(mode, ch, old + (key to value))
    }

    private fun loadFeed(m: Mode, channel: String, filter: Map<String, String>) {
        val c = client ?: return
        val key = feedKey(m, channel)
        val pending = FeedState(Load.Loading, filter)
        if (feeds[key] == pending) return
        feeds[key] = pending
        viewModelScope.launch {
            val r = runCatching { c.feed(m, channel, "", filter) }
            if (feeds[key] === pending) {
                feeds[key] = FeedState(r.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }), filter)
            }
        }
    }

    /** Appends the next page for a grid or short feed, if its current request still owns the feed. */
    fun loadMore(m: Mode, channel: String) {
        val c = client ?: return
        val key = feedKey(m, channel)
        val st = feeds[key] ?: return
        val pageNow = st.load.valueOrNull ?: return
        if (!pageNow.hasMore || st.loadingMore) return
        val pending = st.copy(loadingMore = true)
        feeds[key] = pending
        viewModelScope.launch {
            val next = runCatching { c.feed(m, channel, pageNow.nextCursor, st.filter) }.getOrNull()
            val current = feeds[key] ?: return@launch
            val base = current.load.valueOrNull ?: return@launch
            // A dislike can remove cards while this one-use cursor is in flight.
            val additions = if (current === pending) {
                next?.items.orEmpty()
            } else {
                if (key !in douyinRecommendations || !current.loadingMore || base.nextCursor != pageNow.nextCursor) return@launch
                // Exclude repeats of the removed cards even if this page predates the write.
                dedupCards(pageNow.items, next?.items.orEmpty()).drop(pageNow.items.size)
            }
            val merged = if (next == null) base else base.copy(
                items = dedupCards(base.items, additions),
                nextCursor = next.nextCursor,
                hasMore = next.hasMore,
            )
            feeds[key] = st.copy(load = Load.Ready(merged))
            playbackQueue?.let { q -> if (q.feedKey == key && additions.isNotEmpty()) playbackQueue = q.append(additions) }
        }
    }

    private fun invalidateMode(m: Mode) {
        feeds.keys.filter { it.startsWith("${m.id}/") }.forEach(feeds::remove)
        if (m == Mode.FANQIE) {
            feeds.remove(feedKey(Mode.HONGGUO, "track"))
            if (mode == Mode.HONGGUO && page == Page.FEED && channelId == "track") {
                ensureFeed(Mode.HONGGUO, "track")
            }
        }
        if (m == mode && page == Page.FEED) channelId?.let { ensureFeed(m, it) }
    }

    private fun invalidateAllModes() {
        feeds.clear()
        if (page == Page.FEED) channelId?.let { ensureFeed(mode, it) }
    }

    /** Card focus drives the hero header after 400 ms and tracks the active card for MENU actions (#466). */
    fun onCardFocused(
        card: MediaCard,
        focusKey: String,
        list: List<MediaCard> = listOf(card),
        feedKey: String? = null,
    ) {
        restoreFocusKey = null
        lastFocusKey = focusKey
        focusedTarget = FocusedTarget.Card(
            card = card,
            list = list,
            feedKey = feedKey,
            focusKey = focusKey,
            fromPage = page,
        )
        heroJob?.cancel()
        heroJob = viewModelScope.launch {
            delay(dev.margbug.mydouyin.tv.ui.theme.TvDims.HERO_DEBOUNCE_MS)
            hero = card
        }
    }

    internal fun onRailItemFocused(item: RailFocusItem) {
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.CONTEXT_MENU) return
        focusedTarget = FocusedTarget.Rail(item)
    }

    internal fun onNonCardContentFocused() {
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.CONTEXT_MENU) return
        focusedTarget = FocusedTarget.ContentOther
    }

    /** Focuses [card] and opens its context menu (used by touch long-press on reservation/history cards). */
    fun openCardMenu(card: MediaCard, focusKey: String, list: List<MediaCard>, feedKey: String?) {
        intent(UiIntent.FocusedContent)
        onCardFocused(card, focusKey, list, feedKey)
        onKey(KeyInput(RemoteKey.MENU, KeyPhase.DOWN))
    }

    private var lastFocusKey: String? = null

    // ---------------------------------------------------------------- opening things

    /** OK on a card. [list] is its row or grid, used for adjacent videos or live channels. */
    fun openCard(card: MediaCard, list: List<MediaCard> = listOf(card), feedKey: String? = null) {
        if (card.reservationOnly()) {
            showToast("这部短剧还未上线")
            return
        }
        restoreFocusKey = lastFocusKey
        when (openActionFor(card)) {
            OpenAction.DYNAMIC_POST -> openDynamicPost(card)
            OpenAction.CREATOR -> openCreator(card)
            OpenAction.DETAIL -> openDetail(card)
            OpenAction.LONG_PLAYER -> {
                val cards = list.filter { openActionFor(it) == OpenAction.LONG_PLAYER }.ifEmpty { listOf(card) }
                playbackQueue = PlaybackQueue(cards, cards.indexOf(card).coerceAtLeast(0), feedKey)
                playOrigin = card
                play(requestFor(card), live = false)
            }
            OpenAction.LIVE_PLAYER -> {
                liveList = liveListFor(card, list)
                playOrigin = card
                play(requestFor(card), live = true)
            }
            OpenAction.SHORT_FEED -> {
                val cards = list.filterNot { it.reservationOnly() || it.isUserCard || it.isDynamicPostCard }.ifEmpty { listOf(card) }
                playbackQueue = PlaybackQueue(cards, cards.indexOf(card).coerceAtLeast(0), feedKey)
                intent(UiIntent.PlayShort)
                playQueuedCard()
            }
        }
    }

    private fun requestFor(card: MediaCard) = PlayRequest(card.source, card.id, episodeIndex = card.episodeIndex, extra = card.extra)

    internal var playOrigin by mutableStateOf<MediaCard?>(null)
        private set

    fun openDetail(card: MediaCard) {
        detail = DetailUi(card)
        intent(UiIntent.OpenDetail)
        fetchDetail(card)
    }

    fun openDynamicPost(card: MediaCard) {
        dynamicPost = DynamicPostUi(card)
        intent(UiIntent.OpenModal(ModalKind.DYNAMIC_POST))
    }

    fun selectDynamicPostImage(index: Int, total: Int) {
        val cur = dynamicPost ?: return
        if (total <= 0) return
        dynamicPost = cur.copy(selectedImageIndex = index.coerceIn(0, total - 1))
    }

    fun stepDynamicPostImage(delta: Int, total: Int) {
        val cur = dynamicPost ?: return
        if (total <= 1) return
        val next = (cur.selectedImageIndex + delta).coerceIn(0, total - 1)
        if (next != cur.selectedImageIndex) {
            dynamicPost = cur.copy(selectedImageIndex = next)
        }
    }

    fun setDynamicPostFullscreen(fullscreen: Boolean) {
        val cur = dynamicPost ?: return
        if (cur.fullscreenImage != fullscreen) {
            dynamicPost = cur.copy(fullscreenImage = fullscreen)
        }
    }

    fun closeDynamicPost() {
        dynamicPost = null
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.DYNAMIC_POST) {
            intent(UiIntent.CloseModal)
        }
    }

    fun openDynamicLinkedVideo(bvid: String, title: String = "", cover: String = "") {
        val id = bvid.trim()
        if (id.isEmpty()) return
        closeDynamicPost()
        openCard(MediaCard(source = Mode.BILI, id = id, title = title, cover = cover))
    }

    fun openCreator(
        source: Mode,
        authorId: String,
        name: String = "",
        avatar: String = "",
        subtitle: String = "",
        followed: Boolean? = null,
    ) {
        val id = authorId.trim()
        if (id.isEmpty()) {
            showToast("暂无法打开该作者主页")
            return
        }
        val ui = CreatorUi(
            source = source,
            authorId = id,
            initialName = name,
            initialAvatar = avatar,
            initialSubtitle = subtitle,
            followedOverride = followed,
        )
        creator = ui
        intent(UiIntent.OpenCreator)
        ensureFeed(source, ui.channel)
    }

    /** Plays [card] immediately from a context menu action, bypassing the detail sheet when possible. */
    fun playCardImmediately(card: MediaCard, list: List<MediaCard> = listOf(card), feedKey: String? = null) {
        if (card.reservationOnly()) {
            showToast("这部短剧还未上线")
            return
        }
        restoreFocusKey = lastFocusKey
        when {
            card.isUserCard -> openCreator(card)
            card.source == Mode.FANQIE -> openReader(card)
            openActionFor(card) == OpenAction.DETAIL -> {
                playOrigin = card
                play(requestFor(card), live = card.isLive)
            }
            else -> openCard(card, list, feedKey)
        }
    }

    /** Opens the detail sheet for the item currently playing in ShortFeed or LongPlayer (#466). */
    fun openCurrentPlayerDetail() {
        val card = currentPlayerCard() ?: return
        openDetail(card)
    }

    internal fun currentPlayerCard(): MediaCard? {
        val origin = playbackQueue?.current ?: playOrigin
        val s = playback.session
        return when {
            origin != null && (s == null || (origin.source == s.source && origin.id == s.id)) -> origin
            s != null -> MediaCard(
                source = s.source,
                id = s.id,
                title = s.title,
                subtitle = s.subtitle,
                author = s.author,
                authorId = s.authorId,
                cover = s.cover,
                isLive = s.isLive,
                isVertical = s.isVertical,
                totalEpisodes = s.episodes.size,
            )
            else -> origin
        }
    }

    /** Closes any active context menu/player and opens ModePickerOverlay (#466). */
    fun openModePickerFromContextMenu() {
        intent(UiIntent.OpenModePicker)
    }

    /** Dismisses ContextMenuModal without emitting a conflicting focus restore before navigating away. */
    internal fun dismissContextMenuForAction() {
        val m = remote as? RemoteState.Modal ?: return
        if (m.kind == ModalKind.CONTEXT_MENU) {
            remote = m.returnTo
        }
    }

    /** Refreshes the active browse/history/search/creator list (#466). */
    fun refreshCurrentBrowseList() {
        when {
            remote == RemoteState.DetailSheet -> detail?.card?.let(::fetchDetail)
            remote == RemoteState.CreatorSheet -> reloadCreator()
            page == Page.HISTORY -> refreshHistory()
            page == Page.SEARCH -> if (search.submission != null) retrySearch() else loadSuggest(immediate = true)
            page == Page.COMPANION -> viewModelScope.launch { refreshCompanion() }
            page == Page.FEED -> when (val tab = currentChannel()) {
                null -> loadChannels(mode)
                else -> when (tab.kind) {
                    ChannelKind.SOURCES -> refreshSources()
                    ChannelKind.DISK -> if (disk != null) listDisk() else refreshSources()
                    ChannelKind.LIVE -> if (mode == Mode.TVBOX) refreshLiveGroups() else reloadFeed()
                    else -> reloadFeed()
                }
            }
            else -> Unit
        }
    }

    fun openCreator(card: MediaCard) {
        openCreator(
            source = card.source,
            authorId = card.creatorAuthorId,
            name = if (card.isUserCard) card.title.ifEmpty { card.author } else card.author.ifEmpty { card.title },
            avatar = card.authorAvatarUrl,
            subtitle = if (card.isUserCard) card.subtitle else "",
            followed = card.extra["followed"]?.jsonPrimitive?.booleanOrNull,
        )
    }

    fun openCurrentPlayerCreator() {
        val s = playback.session
        val card = playbackQueue?.current ?: playOrigin
        val source = s?.source ?: card?.source ?: return
        val authorId = s?.let(::authorIdOf).orEmpty().ifEmpty { card?.creatorAuthorId.orEmpty() }
        val name = s?.author?.ifEmpty { null } ?: card?.author.orEmpty()
        val avatar = s?.authorAvatar?.ifEmpty { null } ?: card?.authorAvatarUrl.orEmpty()
        openCreator(source, authorId, name, avatar, followed = s?.actions?.followed)
    }

    fun reloadCreator() {
        val ui = creator ?: return
        loadFeed(ui.source, ui.channel, emptyMap())
    }

    fun toggleCreatorFollow() {
        val ui = creator ?: return
        if (ui.followBusy) return
        val c = client ?: return
        val key = feedKey(ui.source, ui.channel)
        val heroFollowed = feeds[key]?.load?.valueOrNull?.hero?.extra?.get("followed")?.jsonPrimitive?.booleanOrNull
        val currentlyFollowed = ui.followedOverride ?: heroFollowed ?: false
        val target = !currentlyFollowed
        creator = ui.copy(followBusy = true)
        viewModelScope.launch {
            runCatching { c.interact(InteractRequest(ui.source, "user:${ui.authorId}", InteractAction.FOLLOW, target, ui.authorId)) }
                .onSuccess { a ->
                    if (creator?.authorId == ui.authorId && creator?.source == ui.source) {
                        creator = creator?.copy(followedOverride = a.followed, followBusy = false)
                    }
                    feeds[key]?.let { st ->
                        val page = st.load.valueOrNull
                        val hero = page?.hero
                        if (hero != null) {
                            val nextExtra = buildJsonObject {
                                hero.extra.forEach { (k, v) -> put(k, v) }
                                put("followed", a.followed)
                            }
                            feeds[key] = st.copy(load = Load.Ready(page.copy(hero = hero.copy(extra = nextExtra))))
                        }
                    }
                    if (ui.source == Mode.DOUYIN) {
                        feeds.remove(feedKey(Mode.DOUYIN, "mine"))
                    }
                    showToast(actionToast(ui.source, InteractAction.FOLLOW, a))
                }
                .onFailure { e ->
                    if (creator?.authorId == ui.authorId && creator?.source == ui.source) {
                        creator = creator?.copy(followBusy = false)
                    }
                    showError(e)
                }
        }
    }

    private fun fetchDetail(card: MediaCard) {
        val c = client ?: return
        viewModelScope.launch {
            val r = runCatching { c.detail(card) }
            val d = detail ?: return@launch
            if (d.card != card) return@launch
            detail = r.fold(
                { det ->
                    val routeId = det.resumeRouteId.ifEmpty { det.routes.firstOrNull()?.id.orEmpty() }
                    d.copy(load = Load.Ready(det), routeId = routeId, group = initialDetailGroup(det, routeId))
                },
                { d.copy(load = Load.Failed(errorOf(it))) },
            )
        }
    }

    fun selectRoute(routeId: String) { detail = detail?.copy(routeId = routeId, group = 0) }
    fun selectEpisodeGroup(group: Int) { detail = detail?.copy(group = group) }

    fun playFromDetail(episodeIndex: Int, resume: Boolean) {
        val d = detail ?: return
        val det = d.load.valueOrNull ?: return
        val route = det.routes.firstOrNull { it.id == d.routeId } ?: det.routes.firstOrNull()
        val ep = route?.episodes?.firstOrNull { it.index == episodeIndex }
        val card = det.card ?: d.card
        if (card.source == Mode.FANQIE) return openReader(card, if (resume) "" else ep?.id.orEmpty())
        playOrigin = card
        val req = PlayRequest(card.source, card.id, routeId = route?.id.orEmpty(), episodeIndex = episodeIndex, episodeId = ep?.id.orEmpty(), extra = card.extra)
        play(req, live = card.isLive, startAtSec = if (resume) det.resumePositionSec else 0)
    }

    fun toggleDetailAction(action: InteractAction) {
        val d = detail ?: return
        val det = d.load.valueOrNull ?: return
        val card = det.card ?: d.card
        val target = when (action) {
            InteractAction.COLLECT -> !det.collected
            InteractAction.FOLLOW -> !det.followed
            else -> true
        }
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.interact(InteractRequest(card.source, card.id, action, target, card.authorId)) }
                .onSuccess { a ->
                    detail = detail?.copy(load = Load.Ready(det.copy(collected = a.collected, followed = a.followed)))
                    if (card.source == Mode.FANQIE || card.source == Mode.XIMALAYA) invalidateMode(card.source)
                }
                .onFailure(::showError)
        }
    }

    /** Resolves [request] and opens it; the player layer shows right away with a spinner. */
    fun play(request: PlayRequest, live: Boolean, startAtSec: Int? = null) {
        if (remote !is RemoteState.LongPlayer) intent(UiIntent.PlayLong(live))
        resolve(request, startAtSec)
    }

    private fun resolve(request: PlayRequest, startAtSec: Int? = null, beforeOpen: (() -> Unit)? = null) {
        val c = client ?: return
        resolveJob?.cancel()
        resolveJob = viewModelScope.launch {
            val key = prefetchKey(request)
            var pending = prefetched.remove(key)
            try {
                if (pending == null) {
                    // Removing a flight transfers its sole close/open responsibility to this job.
                    val flight = prefetchInFlight.remove(key)
                    if (flight != null) {
                        pending = withContext(NonCancellable) { flight.await() }
                    } else {
                        // Capture the result before dispatching back to a possibly cancelled UI job.
                        withContext(Dispatchers.IO) { pending = c.play(request) }
                    }
                }
                ensureActive()
            } catch (e: CancellationException) {
                pending?.let { closeCorePlayAsync(it.sessionId) }
                throw e
            } catch (e: Exception) {
                ensureActive()
                val code = if (e is CoreException) "HTTP_${e.status}" else e.javaClass.simpleName
                playback.diagnostics.record("play_resolve $code")
                showError(e)
                playback.failSwitch(errorOf(e).message)
                if (playback.session == null) intent(UiIntent.ClosePlayer)
                return@launch
            }
            if (remote is RemoteState.ShortFeed) beforeOpen?.invoke()
            onSessionResolved(checkNotNull(pending), request, startAtSec)
        }
    }

    private fun onSessionResolved(s: PlaySession, request: PlayRequest, startAtSec: Int?) {
        if (remote is RemoteState.LongPlayer || remote is RemoteState.ShortFeed) {
            playback.open(s, request, startAtSec, playOrigin)
            resetComments()
            if (remote is RemoteState.ShortFeed) {
                if (relatedWorksForId != s.id) {
                    relatedWorksJob?.cancel()
                    relatedWorks = null
                    relatedWorksForId = null
                    shortDrawerTab = if (s.episodes.size > 1) ShortDrawerTab.EPISODES else ShortDrawerTab.COMMENTS
                }
                if (s.source == Mode.HONGGUO && relatedWorksForId != s.id) {
                    loadRelatedWorks()
                }
                prefetchNext()
            }
        } else {
            closeCorePlayAsync(s.sessionId)
        }
    }

    fun switchQuality(id: String) {
        val r = playback.request ?: return
        val isLive = playback.session?.isLive == true
        if (isLive) {
            livePreferredQualityBySource[r.source] = id
            resetLiveRecoveryState()
        }
        val resumeSec = if (isLive) null else (playback.positionMs() / 1000).toInt()
        resolve(r.copy(quality = id), resumeSec)
    }

    fun switchRoute(id: String) {
        val r = playback.request ?: return
        val resumeSec = if (playback.session?.isLive == true) null else (playback.positionMs() / 1000).toInt()
        resolve(r.copy(routeId = id), resumeSec)
    }

    fun playEpisode(index: Int) {
        val s = playback.session ?: return
        val r = playback.request ?: return
        val ep = s.episodes.firstOrNull { it.index == index } ?: return
        val req = r.copy(episodeIndex = ep.index, episodeId = ep.id)
        val cached = prefetched.remove(prefetchKey(req))
        if (cached != null) {
            resolveJob?.cancel()
            onSessionResolved(cached, req, startAtSec = 0)
            return
        }
        if (playback.canSeamlessEpisodeSwitch()) {
            playback.prepareEpisodeSwitch()
        } else {
            playback.prepareSwitch()
        }
        resolve(req, 0)
    }

    private fun episodeStep(delta: Int) {
        val s = playback.session ?: return
        val pos = s.episodes.indexOfFirst { it.index == s.currentEpisodeIndex }
        val next = s.episodes.getOrNull(pos + delta)
        if (next == null) {
            showToast(if (delta > 0) "已经是最后一集" else "已经是第一集")
            return
        }
        playEpisode(next.index)
    }

    fun selectSleepTimer(preset: SleepTimerPreset) {
        val wasActive = sleepTimer.state.isActive
        sleepTimer.select(preset)
        if (preset != SleepTimerPreset.OFF || wasActive) {
            showToast(sleepTimerSelectedToast(preset))
        }
    }

    fun openSleepTimerModal() {
        val st = remote
        if (st is RemoteState.ShortFeed && st.phase != ShortPhase.FEED_PLAYING) {
            intent(UiIntent.PickedFromList)
        }
        if ((remote as? RemoteState.Modal)?.kind != ModalKind.SLEEP_TIMER) {
            intent(UiIntent.OpenModal(ModalKind.SLEEP_TIMER))
        }
    }

    fun dismissSleepExpired() {
        if (!sleepTimer.state.isExpired) return
        sleepTimer.dismissExpired()
        when (remote) {
            is RemoteState.LongPlayer, is RemoteState.ShortFeed -> {
                val reopen = playback.reopenRequestAfterSuspend()
                if (reopen != null) resolve(reopen.first, reopen.second) else playback.resumeFromSleep()
            }
            RemoteState.BrowseRail -> run(Effect.FocusRail)
            RemoteState.BrowseContent -> run(Effect.FocusContent)
            else -> Unit
        }
    }

    fun exitForSleep() {
        sleepTimer.clear()
        resolveJob?.cancel()
        clearPrefetched()
        playback.close()
        _exit.tryEmit(Unit)
    }

    private fun onSleepTimerExpired() {
        resolveJob?.cancel()
        playback.pauseForSleep()
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.SLEEP_TIMER) {
            intent(UiIntent.CloseModal)
        }
    }

    internal fun onPlaybackEnded() {
        if (sleepTimer.state.isExpired) {
            playback.pauseForSleep()
            return
        }
        if (sleepTimer.onMediaEnded()) return
        val s = playback.session ?: return
        val inShortFeed = remote is RemoteState.ShortFeed
        when (val action = nextPlaybackAfterEnd(s, isShortFeed = inShortFeed, autoplayNext = settings.autoplayNext)) {
            EndOfPlaybackAction.None -> Unit
            is EndOfPlaybackAction.Episode -> playEpisode(action.index)
            is EndOfPlaybackAction.NextCard -> advanceToNextCard(s, action.card, inShortFeed, action.seasonTransition)
            EndOfPlaybackAction.ShortQueueNext -> stepQueue(+1)
            EndOfPlaybackAction.ShowLastEpisodeToast -> showToast("已经是最后一集")
        }
    }

    private fun advanceToNextCard(previous: PlaySession, next: MediaCard, inShortFeed: Boolean, seasonTransition: Boolean) {
        syncDetailForSeriesSwitch(previous, next)
        if (seasonTransition && next.source == Mode.HONGGUO) {
            val label = next.badge.ifBlank { next.title }.ifBlank { "下一季" }
            showToast("已自动连播下一季：$label")
        }
        if (inShortFeed) {
            val existing = playbackQueue?.cards.orEmpty()
            val idx = existing.indexOfFirst { it.source == next.source && it.id == next.id }
            playbackQueue = if (idx >= 0) playbackQueue?.copy(index = idx) else PlaybackQueue(listOf(next), 0, null)
            playOrigin = next
            if (next.id != previous.id) {
                shortDrawerTab = ShortDrawerTab.EPISODES
                relatedWorksJob?.cancel()
                relatedWorks = null
                relatedWorksForId = null
                resetComments()
            }
            playback.prepareSwitch(next)
            resolve(queuedRequestFor(next), startAtSec = 0)
            return
        }
        playOrigin = next
        playback.prepareSwitch(next)
        play(queuedRequestFor(next), live = next.isLive, startAtSec = 0)
    }

    private fun syncDetailForSeriesSwitch(previous: PlaySession?, next: MediaCard) {
        val currentDetail = detail ?: return
        val detailCard = currentDetail.load.valueOrNull?.card ?: currentDetail.card
        val matchesPrevious = previous != null && detailCard.source == previous.source && detailCard.id == previous.id
        if (matchesPrevious && (detailCard.source != next.source || detailCard.id != next.id)) {
            detail = DetailUi(next)
            fetchDetail(next)
        }
    }

    // --- vertical feed ---

    private fun playQueuedCard() {
        val q = playbackQueue ?: return
        playOrigin = q.current
        playback.prepareSwitch(q.current)
        resolve(queuedRequestFor(q.current))
    }

    /** A quality picked while playing a queue carries to the next card from the same source. */
    private fun queuedRequestFor(card: MediaCard): PlayRequest {
        val now = playback.request
        return requestFor(card).copy(quality = now?.quality?.takeIf { now.source == card.source }.orEmpty())
    }

    /** ↑/↓ in the vertical stage: a drama steps episodes, a feed steps videos. */
    private fun shortStep(delta: Int) {
        val s = playback.session
        if (s != null && s.episodes.size > 1) {
            episodeStep(delta)
            return
        }
        stepQueue(delta)
    }

    private fun videoStep(delta: Int) {
        val session = playback.session ?: return
        if (session.episodes.size > 1) episodeStep(delta) else stepQueue(delta)
    }

    private fun stepQueue(delta: Int) {
        val now = playbackQueue ?: return
        val q = now.step(delta)
        if (q != null) {
            playbackQueue = q
            playQueuedCard()
        }
        // Near the end, and at it too: a page that brought nothing playable (图文 are left out) or had not come
        // yet left ↓ only saying 没有更多了, with the list stuck at a card or two (#267).
        if (q != null || delta > 0) loadMoreNearEnd(q ?: now)
        if (q == null) {
            val key = now.feedKey
            val more = delta > 0 && key != null && if (key.startsWith("search:")) {
                hasMoreSearchForFeedKey(key)
            } else {
                feeds[key]?.load?.valueOrNull?.hasMore == true
            }
            showToast(if (delta < 0) "已经是第一个" else if (more) "正在加载更多…" else "没有更多了")
        }
    }

    private fun loadMoreNearEnd(queue: PlaybackQueue) {
        val key = queue.feedKey ?: return
        if (queue.index < queue.cards.size - 3) return
        if (key.startsWith("search:")) {
            loadMoreSearchByFeedKey(key)
        } else {
            val (m, ch) = key.split('/', limit = 2)
            Mode.fromId(m)?.let { loadMore(it, ch) }
        }
    }

    private fun nextPrefetchRequest(): PlayRequest? =
        nextPrefetchRequest(playback.session, playback.request, playbackQueue, ::queuedRequestFor)

    /** Resolves the next episode, season, or feed card in the background so advance starts at once. */
    private fun prefetchNext() {
        val req = nextPrefetchRequest() ?: return
        val key = prefetchKey(req)
        if (key in prefetched || key in prefetchInFlight) return
        val c = client ?: return
        val flight = viewModelScope.async(start = CoroutineStart.LAZY) {
            val result = runCatching { c.play(req) }
            if (prefetchInFlight[key] === coroutineContext[Job]) {
                prefetchInFlight.remove(key)
                result.onSuccess { s ->
                    if (remote is RemoteState.ShortFeed && nextPrefetchRequest()?.let(::prefetchKey) == key) {
                        storePrefetched(key, s)
                    } else {
                        closeCorePlayAsync(s.sessionId)
                    }
                }
            }
            result.getOrThrow()
        }
        prefetchInFlight[key] = flight
        flight.start()
    }

    private fun storePrefetched(key: String, session: PlaySession) {
        prefetched.remove(key)?.let { previous ->
            if (previous.sessionId != session.sessionId) closeCorePlayAsync(previous.sessionId)
        }
        prefetched[key] = session
        while (prefetched.size > MAX_PREFETCHED) {
            val iterator = prefetched.entries.iterator()
            if (!iterator.hasNext()) break
            val evicted = iterator.next().value
            iterator.remove()
            closeCorePlayAsync(evicted.sessionId)
        }
    }

    private fun closeCorePlayAsync(sessionId: String) {
        if (sessionId.isBlank()) return
        val c = client ?: return
        viewModelScope.launch { runCatching { c.closePlay(sessionId) } }
    }

    private fun clearPrefetched() {
        val flights = prefetchInFlight.values.toList()
        prefetchInFlight.clear()
        flights.forEach { flight ->
            viewModelScope.launch { runCatching { flight.await() }.onSuccess { closeCorePlayAsync(it.sessionId) } }
        }
        val unused = prefetched.values.map { it.sessionId }
        prefetched.clear()
        unused.forEach(::closeCorePlayAsync)
    }

    private fun resetComments() {
        commentsJob?.cancel()
        commentsJob = null
        comments = null
    }

    fun loadComments(force: Boolean = false) {
        val s = playback.session ?: return
        val c = client ?: return
        val targetId = commentTargetId(s)
        val key = commentSessionKey(s)
        val cur = comments
        if (!force && cur != null && cur.sessionKey == key && (cur.load is Load.Ready || cur.load == Load.Loading)) {
            return
        }
        commentsJob?.cancel()
        val pending = CommentsState(sessionKey = key, load = Load.Loading)
        comments = pending
        commentsJob = viewModelScope.launch {
            val result = runCatching { c.comments(s.source, targetId, "") }
            ensureActive()
            if (comments !== pending) return@launch
            comments = pending.copy(load = result.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }))
        }
    }

    fun loadMoreComments() {
        val s = playback.session ?: return
        val c = client ?: return
        val cur = comments ?: return
        val targetId = commentTargetId(s)
        val key = commentSessionKey(s)
        if (cur.sessionKey != key) return
        val pageNow = cur.load.valueOrNull ?: return
        if (!pageNow.hasMore || pageNow.nextCursor.isEmpty() || cur.loadingMore) return
        val pending = cur.copy(loadingMore = true, loadMoreError = null)
        comments = pending
        commentsJob = viewModelScope.launch {
            val result = runCatching { c.comments(s.source, targetId, pageNow.nextCursor) }
            ensureActive()
            if (comments !== pending) return@launch
            comments = result.fold(
                onSuccess = { next ->
                    pending.copy(load = Load.Ready(mergeCommentPage(pageNow, next)), loadingMore = false, loadMoreError = null)
                },
                onFailure = { err ->
                    pending.copy(loadingMore = false, loadMoreError = errorOf(err).message)
                },
            )
        }
    }

    fun selectShortDrawerTab(tab: ShortDrawerTab) {
        shortDrawerTab = tab
        when (tab) {
            ShortDrawerTab.RELATED -> loadRelatedWorks()
            ShortDrawerTab.COMMENTS -> if (comments == null || comments?.load is Load.Failed) loadComments()
            ShortDrawerTab.EPISODES -> Unit
        }
    }

    fun openShortDrawer(tab: ShortDrawerTab) {
        val st = remote as? RemoteState.ShortFeed ?: return
        selectShortDrawerTab(tab)
        if (st.phase == ShortPhase.SIDE_DRAWER) return
        if (st.phase != ShortPhase.FEED_PLAYING) intent(UiIntent.PickedFromList)
        onKey(KeyInput(RemoteKey.RIGHT, KeyPhase.UP))
    }

    fun openRelatedWorksDrawer() = openShortDrawer(ShortDrawerTab.RELATED)

    fun loadRelatedWorks(force: Boolean = false) {
        val s = playback.session ?: return
        if (!force && relatedWorksForId == s.id && (relatedWorks is Load.Ready || relatedWorks == Load.Loading)) return
        val cachedDetail = detail?.load?.valueOrNull
        val cachedCard = cachedDetail?.card ?: detail?.card
        if (!force && cachedDetail != null && cachedCard?.source == s.source && cachedCard.id == s.id) {
            relatedWorksForId = s.id
            relatedWorks = Load.Ready(cachedDetail.related)
            return
        }
        val c = client ?: return
        relatedWorksJob?.cancel()
        relatedWorksForId = s.id
        relatedWorks = Load.Loading
        relatedWorksJob = viewModelScope.launch {
            val res = runCatching { c.detail(MediaCard(source = s.source, id = s.id)) }
            ensureActive()
            if (relatedWorksForId != s.id) return@launch
            relatedWorks = res.fold({ Load.Ready(it.related) }, { Load.Failed(errorOf(it)) })
        }
    }

    /** Switches the active vertical drama player straight to a related version/season card (#399). */
    fun playRelatedCard(card: MediaCard) {
        if (card.reservationOnly()) {
            showToast("这部短剧还未上线")
            return
        }
        syncDetailForSeriesSwitch(playback.session, card)
        val existing = playbackQueue?.cards.orEmpty()
        val idx = existing.indexOfFirst { it.source == card.source && it.id == card.id }
        playbackQueue = if (idx >= 0) playbackQueue?.copy(index = idx) else PlaybackQueue(listOf(card), 0, null)
        playOrigin = card
        shortDrawerTab = ShortDrawerTab.EPISODES
        relatedWorksJob?.cancel()
        relatedWorks = null
        relatedWorksForId = null
        resetComments()
        intent(UiIntent.PickedFromList)
        playback.prepareSwitch(card)
        resolve(queuedRequestFor(card))
    }

    fun refreshDouyinRecommend(showConfirmation: Boolean = true) {
        val c = client ?: return
        if (remote !is RemoteState.ShortFeed || playback.switching) return
        val channel = douyinRecommendations[playbackQueue?.feedKey]
            ?: if (playback.session?.source == Mode.DOUYIN) "recommend" else return
        val key = feedKey(Mode.DOUYIN, channel)
        val filter = feeds[key]?.filter.orEmpty()
        clearPrefetched()
        resolveJob?.cancel()
        resolveJob = viewModelScope.launch {
            val page = runCatching { c.feed(Mode.DOUYIN, channel, filter = filter) }.getOrElse {
                ensureActive()
                showError(it)
                return@launch
            }
            ensureActive()
            if (remote !is RemoteState.ShortFeed) return@launch
            val visible = if (pendingDislikes.isEmpty()) page else page.copy(items = page.items.filterNot { it.id in pendingDislikes })
            val cards = visible.items.filter { openActionFor(it) == OpenAction.SHORT_FEED }
            val first = cards.firstOrNull() ?: return@launch showToast("暂无新推荐")
            // Keep the current player and queue until both the page and its first stream are ready.
            resolve(queuedRequestFor(first)) {
                feeds[key] = FeedState(Load.Ready(visible), filter)
                playbackQueue = PlaybackQueue(cards, 0, key)
                playOrigin = first
                playback.prepareSwitch(first)
                if (showConfirmation) showToast("已刷新推荐")
            }
        }
    }

    fun dislikeDouyinVideo(target: MediaCard? = null) {
        val c = client ?: return
        val session = playback.session
        val card = target ?: run {
            if (remote !is RemoteState.ShortFeed || session?.isDouyinShortVideo != true || playback.switching) return
            playbackQueue?.current?.takeIf { it.id == session.id }
                ?: MediaCard(session.source, session.id, authorId = authorIdOf(session))
        }
        if (card.source != Mode.DOUYIN || openActionFor(card) != OpenAction.SHORT_FEED || !pendingDislikes.add(card.id)) return
        if (remote is RemoteState.ShortFeed && session?.id == card.id && !playback.switching) resolveJob?.cancel()
        val removed = mutableMapOf<String, Pair<FeedState, FeedState>>()
        for (key in douyinRecommendations.keys) {
            val state = feeds[key] ?: continue
            val page = state.load.valueOrNull ?: continue
            val items = page.items.filterNot { it.id == card.id }
            if (items.size == page.items.size) continue
            val updated = state.copy(load = Load.Ready(page.copy(items = items)))
            removed[key] = state to updated
            feeds[key] = updated
        }
        viewModelScope.launch {
            val request = InteractRequest(Mode.DOUYIN, card.id, InteractAction.DISLIKE, true, card.authorId)
            val result = runCatching { c.interact(request) }
            pendingDislikes.remove(card.id)
            val actions = result.getOrElse { error ->
                removed.forEach { (key, states) ->
                    val (original, updated) = states
                    if (feeds[key] === updated) feeds[key] = original
                }
                showError(error)
                return@launch
            }
            showToast(actionToast(card.source, request.action, actions))
            if (remote !is RemoteState.ShortFeed || playback.session?.source != Mode.DOUYIN) return@launch
            val queue = playbackQueue
            val remaining = queue?.cards.orEmpty().filterNot { it.id == card.id }
            if (queue != null && queue.current.id != card.id) {
                // The viewer swiped to another video while the local write was pending.
                if (queue.feedKey in douyinRecommendations && remaining.size != queue.cards.size) {
                    playbackQueue = queue.copy(cards = remaining, index = remaining.indexOf(queue.current))
                }
                return@launch
            }
            if (playback.session?.id != card.id || playback.switching) return@launch
            if (queue == null || remaining.isEmpty()) {
                refreshDouyinRecommend(showConfirmation = false)
                playbackQueue = null
                return@launch
            }
            val next = queue.copy(cards = remaining, index = queue.index.coerceAtMost(remaining.lastIndex))
            playbackQueue = next
            playQueuedCard()
            loadMoreNearEnd(next)
        }
    }

    fun interact(action: InteractAction) {
        val s = playback.session ?: return
        val c = client ?: return
        val current = s.actions
        val target = when (action) {
            InteractAction.LIKE -> !current.liked
            InteractAction.COLLECT -> !current.collected
            InteractAction.FOLLOW -> !current.followed
            else -> true
        }
        viewModelScope.launch {
            val videoId = if (s.routes.any { it.id == "collection" && it.active }) commentTargetId(s) else s.id
            runCatching { c.interact(InteractRequest(s.source, videoId, action, target, authorIdOf(s))) }
                .onSuccess { a ->
                    if (playback.session?.sessionId == s.sessionId) playback.updateActions(a)
                    detail?.load?.valueOrNull?.let { det ->
                        val detCard = det.card ?: detail?.card
                        if (detCard?.source == s.source && detCard.id == s.id) {
                            detail = detail?.copy(load = Load.Ready(det.copy(collected = a.collected, followed = a.followed)))
                        }
                    }
                    if (s.source == Mode.LIVE && action == InteractAction.FOLLOW) {
                        invalidateMode(Mode.LIVE)
                        if (mode == Mode.LIVE) loadChannels(Mode.LIVE)
                    }
                    if (s.source == Mode.XIMALAYA && action == InteractAction.COLLECT) {
                        invalidateMode(Mode.XIMALAYA)
                    }
                    if (s.source == Mode.DOUYIN && (action == InteractAction.FOLLOW || action == InteractAction.LIKE || action == InteractAction.COLLECT)) {
                        feeds.remove(feedKey(Mode.DOUYIN, "mine"))
                    }
                    showToast(actionToast(s.source, action, a))
                }
                .onFailure(::showError)
        }
    }

    internal fun authorIdOf(s: PlaySession): String =
        s.authorId.ifEmpty {
            playbackQueue?.current?.takeIf { it.id == s.id }?.creatorAuthorId
                ?: playOrigin?.takeIf { it.source == s.source && it.id == s.id }?.creatorAuthorId
                ?: ""
        }

    private fun actionToast(source: Mode, action: InteractAction, a: dev.margbug.mydouyin.tv.core.PlayActions) = when (action) {
        InteractAction.LIKE -> if (a.liked) "已点赞" else "已取消点赞"
        InteractAction.COLLECT -> if (source == Mode.XIMALAYA) {
            if (a.collected) "已订阅" else "已取消订阅"
        } else {
            if (a.collected) "已收藏" else "已取消收藏"
        }
        InteractAction.FOLLOW -> if (a.followed) "已关注" else "已取消关注"
        InteractAction.COIN -> "已投币"
        InteractAction.TRIPLE -> "三连成功"
        InteractAction.DISLIKE -> "已标记不感兴趣"
    }

    // --- live ---

    internal fun liveRequestFor(card: MediaCard): PlayRequest {
        val preferred = livePreferredQualityBySource[card.source]
            ?: playback.request?.takeIf { playback.session?.isLive == true && it.source == card.source }?.quality
        return requestFor(card).copy(quality = preferred.orEmpty())
    }

    private fun resetLiveRecoveryState() {
        liveRecoveryRoomKey = ""
        liveAutoDowngradeCount = 0
        liveFreshReconnectAttempted = false
    }

    private fun ensureLiveRecoveryRoom(session: PlaySession) {
        val key = "${session.source.id}|${session.id}"
        if (liveRecoveryRoomKey != key) {
            liveRecoveryRoomKey = key
            liveAutoDowngradeCount = 0
            liveFreshReconnectAttempted = false
        }
    }

    internal fun onLivePlayerError(e: PlaybackException): Boolean {
        val s = playback.session ?: return false
        val r = playback.request ?: return false
        if (!s.isLive) return false
        ensureLiveRecoveryRoom(s)
        val next = nextLowerLiveQuality(s.qualities)
        if (next != null && liveAutoDowngradeCount < MAX_LIVE_AUTO_DOWNGRADES) {
            liveAutoDowngradeCount++
            showToast("直播流中断，已自动切换至${next.label}")
            playback.prepareSwitch(playOrigin)
            resolve(r.copy(quality = next.id), startAtSec = null)
            return true
        }
        if (!liveFreshReconnectAttempted) {
            liveFreshReconnectAttempted = true
            showToast("直播连接中断，正在自动重连…")
            playback.prepareSwitch(playOrigin)
            resolve(r, startAtSec = null)
            return true
        }
        return false
    }

    internal fun onLivePlayerStall(): Boolean {
        val s = playback.session ?: return false
        val r = playback.request ?: return false
        if (!s.isLive) return false
        ensureLiveRecoveryRoom(s)
        val next = nextLowerLiveQuality(s.qualities) ?: return false
        if (liveAutoDowngradeCount >= MAX_LIVE_AUTO_DOWNGRADES) return false
        liveAutoDowngradeCount++
        showToast("网络卡顿，已自动降低画质至${next.label}")
        resolve(r.copy(quality = next.id), startAtSec = null)
        return true
    }

    fun reconnectLive() {
        val r = playback.request ?: return
        resetLiveRecoveryState()
        playback.prepareSwitch(playOrigin)
        showToast("正在刷新重连直播…")
        resolve(r, startAtSec = null)
    }

    fun playLiveChannel(index: Int) {
        val l = liveList ?: return
        val card = l.flat.getOrNull(index) ?: return
        liveList = l.copy(index = index)
        playOrigin = card
        resetLiveRecoveryState()
        playback.resetLiveRecovery()
        resolve(liveRequestFor(card))
    }

    /** ↑↓, CH± or a swipe on live (#352): the channel's name shows at once, before its stream resolves. */
    private fun liveStep(delta: Int) {
        val l = liveList ?: return
        val i = l.step(delta) ?: return showToast("没有别的直播可以切换")
        val card = l.flat[i]
        showToast("${i + 1}/${l.flat.size}  " + listOf(card.author, card.title).filter { it.isNotEmpty() }.joinToString(" · "))
        playLiveChannel(i)
    }

    /** MyTV live channels become cards so every live source shares one player path. */
    fun playTvboxLive(groups: List<LiveGroup>, groupIndex: Int, channelIndex: Int) {
        val asCards = groups.map { g ->
            g.name to g.channels.map { ch ->
                // The channel id is a full MyTV id (`live:` prefix); the core resolves its URLs.
                MediaCard(source = Mode.TVBOX, id = ch.id, title = ch.name, cover = ch.logo, isLive = true)
            }
        }
        val flatIndex = asCards.take(groupIndex).sumOf { it.second.size } + channelIndex
        liveList = LiveList(asCards, flatIndex)
        restoreFocusKey = lastFocusKey
        playOrigin = asCards[groupIndex].second[channelIndex]
        play(requestFor(asCards[groupIndex].second[channelIndex]), live = true)
    }

    // ---------------------------------------------------------------- search

    /** Opens the top-left global search pane (unlocked, supports all-sources aggregation). */
    fun openGlobalSearch() {
        searchReturnPage = null
        searchReturnFocusKey = null
        if (search.lockedMode != null) {
            searchJob?.cancel()
            suggestJob?.cancel()
            search = search.copy(lockedMode = null, submission = null, suggest = SuggestResponse())
        }
        showPage(Page.SEARCH)
    }

    /**
     * Opens search strictly locked to [targetMode] from the right-pane header or context menu (#469).
     * Pressing Back returns cleanly to [returnPage] instead of jumping to the left rail.
     */
    fun openModeSearch(
        targetMode: Mode = mode,
        returnPage: Page = if (page == Page.SEARCH) (searchReturnPage ?: Page.FEED) else page,
    ) {
        if (!modeSupportsSearch(targetMode, modeInfo(targetMode))) return
        if (remote !is RemoteState.Browse) {
            leaveOverlays()
        }
        searchJob?.cancel()
        suggestJob?.cancel()
        val restoreKey = if (returnPage == Page.FEED || returnPage == Page.HISTORY) {
            (focusedTarget as? FocusedTarget.Card)?.takeIf { it.fromPage == returnPage }?.focusKey ?: lastFocusKey
        } else {
            null
        }
        searchReturnPage = returnPage
        searchReturnFocusKey = restoreKey
        search = SearchUi(layout = search.layout, lockedMode = targetMode)
        focusedTarget = FocusedTarget.ContentOther
        restoreFocusKey = null
        page = Page.SEARCH
        if (remote != RemoteState.BrowseContent) {
            remote = RemoteState.BrowseContent
        }
        loadSuggest(immediate = true)
    }

    /** Exits locked single-mode search and returns focus to the browse pane it came from (#469). */
    fun exitModeSearch(): Boolean {
        if (page != Page.SEARCH || search.lockedMode == null) return false
        searchJob?.cancel()
        suggestJob?.cancel()
        val dest = searchReturnPage ?: Page.FEED
        val restore = searchReturnFocusKey
        searchReturnPage = null
        searchReturnFocusKey = null
        search = search.copy(lockedMode = null)
        page = dest
        restoreFocusKey = restore ?: FOCUS_FIRST
        _focus.tryEmit(Effect.FocusContent)
        return true
    }

    /** An on-screen key or a remote's number key: types it, or opens its T9 letter picker. */
    fun pressKey(key: String) = edit(search.press(key))
    fun pickLetter(char: String) = edit(search.pick(char))
    fun cancelPick() = edit(search.cancelPick())
    fun backspace() = edit(search.backspace())
    fun setSearchText(text: String) = edit(search.withText(text))
    fun clearInput() = setSearchText("")
    fun toggleKeyboard() = edit(search.toggleLayout())

    private fun edit(next: SearchUi) {
        val typed = next.text != search.text
        if (!typed) {
            search = next
            return
        }
        searchJob?.cancel()
        search = next.copy(submission = null)
        loadSuggest()
    }

    private var suggestJob: Job? = null
    private var searchJob: Job? = null

    private fun loadSuggest(immediate: Boolean = false) {
        val c = client ?: return
        val q = search.text
        val targetMode = search.lockedMode ?: mode
        suggestJob?.cancel()
        suggestJob = viewModelScope.launch {
            if (!immediate) delay(250)
            runCatching { c.suggest(q, targetMode) }.onSuccess {
                ensureActive()
                if ((search.lockedMode ?: mode) == targetMode) {
                    search = search.withSuggest(it)
                }
            }
        }
    }

    fun submitSearch(query: String, allSources: Boolean = false) {
        val q = query.trim()
        if (q.isEmpty()) return
        val targetMode = search.lockedMode ?: if (allSources) null else mode
        runSearch(SearchSubmission(q, targetMode))
    }

    fun retrySearch() {
        search.submission?.let { runSearch(SearchSubmission(it.query, it.mode)) }
    }

    private fun runSearch(submission: SearchSubmission) {
        val c = client ?: return
        val current = search.submission
        if (current?.load == Load.Loading && current.query == submission.query && current.mode == submission.mode) return
        suggestJob?.cancel()
        searchJob?.cancel()
        search = search.copy(submission = submission)
        searchJob = viewModelScope.launch {
            val result = runCatching { c.search(submission.query, submission.mode) }
            ensureActive()
            val load = result.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) })
            val recent = (listOf(submission.query) + search.suggest.recent).distinct().take(20)
            search = search.copy(submission = submission.copy(load = load), suggest = search.suggest.copy(recent = recent))
        }
    }

    /** Appends the next page for a search section using its [SearchSection.nextCursor]. */
    fun loadMoreSearch(section: SearchSection, retry: Boolean = false) {
        val c = client ?: return
        val sub = search.submission ?: return
        val ready = sub.load.valueOrNull ?: return
        val key = section.sectionKey
        val latest = ready.sections.firstOrNull { it.sectionKey == key } ?: return
        if (latest.nextCursor.isEmpty() || latest.nextCursor != section.nextCursor || key in sub.loadingMoreKeys) return
        if (latest.error.isNotEmpty() && !retry) return
        val owner = searchJob
        search = search.copy(submission = sub.copy(loadingMoreKeys = sub.loadingMoreKeys + key))
        val query = sub.query
        val mode = sub.mode
        val cursor = latest.nextCursor
        viewModelScope.launch {
            val result = runCatching { c.search(query, latest.source, cursor) }
            val curSub = search.submission ?: return@launch
            if (owner !== searchJob || curSub.query != query || curSub.mode != mode) return@launch
            val curReady = curSub.load.valueOrNull
            val nextKeys = curSub.loadingMoreKeys - key
            if (curReady == null) {
                search = search.copy(submission = curSub.copy(loadingMoreKeys = nextKeys))
                return@launch
            }
            val sections = result.getOrNull()?.sections.orEmpty()
            val nextSection = sections.firstOrNull { it.sectionKey == key }
                ?: sections.singleOrNull()?.takeIf { it.source == latest.source && (it.error.isNotEmpty() || latest.kind.isEmpty()) }
                ?: latest.copy(items = emptyList(), error = result.exceptionOrNull()?.let { errorOf(it).message } ?: "未收到下一页，请重试", errorCode = "")
            val merged = curReady.mergeSectionPage(key, nextSection)
            search = search.copy(submission = curSub.copy(load = Load.Ready(merged), loadingMoreKeys = nextKeys))
            val qKey = searchQueueFeedKey(query, key)
            playbackQueue?.let { q -> if (q.feedKey == qKey) playbackQueue = q.append(nextSection.items) }
        }
    }

    private fun loadMoreSearchByFeedKey(feedKey: String) {
        val sub = search.submission ?: return
        val ready = sub.load.valueOrNull ?: return
        val section = ready.sections.firstOrNull { searchQueueFeedKey(sub.query, it.sectionKey) == feedKey } ?: return
        loadMoreSearch(section)
    }

    private fun hasMoreSearchForFeedKey(feedKey: String): Boolean {
        val sub = search.submission ?: return false
        val ready = sub.load.valueOrNull ?: return false
        return ready.sections.firstOrNull { searchQueueFeedKey(sub.query, it.sectionKey) == feedKey }?.nextCursor?.isNotEmpty() == true
    }

    fun deleteRecent(query: String) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.deleteRecent(query) }.onSuccess { loadSuggest() }.onFailure(::showError)
        }
    }

    // ---------------------------------------------------------------- history

    fun refreshHistory() {
        val c = client ?: return
        viewModelScope.launch { history = runCatching { c.history() }.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }) }
    }

    /**
     * Pulls Hongguo cloud history into the local core store when signed in,
     * then refreshes unified history and the active 追剧 tab (#505 D-3 / D-4).
     */
    internal fun syncHongguoCloud(force: Boolean = false) {
        val c = client ?: return
        if (hongguoCloudSyncJob?.isActive == true) return
        val now = cloudSyncClockMs()
        if (!force && lastHongguoCloudSyncMs != Long.MIN_VALUE && now - lastHongguoCloudSyncMs < HONGGUO_CLOUD_SYNC_DEBOUNCE_MS) return
        lastHongguoCloudSyncMs = now
        hongguoCloudSyncJob = viewModelScope.launch {
            val status = runCatching { c.authStatus() }.getOrNull() ?: return@launch
            if (status.modes[Mode.HONGGUO.id]?.signedIn != true) return@launch
            val synced = runCatching { c.syncHongguo() }.isSuccess
            if (!synced) return@launch
            refreshHistory()
            if (page == Page.FEED && mode == Mode.HONGGUO && channelId == "track") {
                val key = feedKey(Mode.HONGGUO, "track")
                loadFeed(Mode.HONGGUO, "track", feeds[key]?.filter ?: emptyMap())
            }
        }
    }

    fun deleteHongguoReservation(card: MediaCard) {
        if (!card.isHongguoReservation) return
        val c = client ?: return
        val online = card.hongguoReservationOnline
        val itemId = card.hongguoSubscribeItemId
        viewModelScope.launch {
            runCatching { c.deleteHongguoReservation(itemId = itemId, seriesId = card.id, online = online) }
                .onSuccess {
                    val key = feedKey(Mode.HONGGUO, "track")
                    feeds[key]?.let { st ->
                        val ready = st.load.valueOrNull
                        if (ready != null && st.filter["track"] == "reservations") {
                            feeds[key] = st.copy(
                                load = Load.Ready(
                                    ready.copy(
                                        items = ready.items.filterNot {
                                            it.id == card.id || it.hongguoSubscribeItemId == itemId
                                        },
                                    ),
                                ),
                            )
                        }
                    }
                    showToast(if (online) "已从「已上线」移除「${card.title}」" else "已取消预约「${card.title}」")
                }
                .onFailure(::showError)
        }
    }

    fun deleteHistory(card: MediaCard) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.deleteHistory(card.source, card.id) }
                .onSuccess {
                    history = history.valueOrNull?.let { list -> Load.Ready(list.filterNot { it.source == card.source && it.id == card.id }) } ?: history
                    if (card.source == Mode.HONGGUO) {
                        val key = feedKey(Mode.HONGGUO, "track")
                        feeds[key]?.let { st ->
                            val ready = st.load.valueOrNull
                            if (ready != null && st.filter["track"] == "recent") {
                                feeds[key] = st.copy(
                                    load = Load.Ready(ready.copy(items = ready.items.filterNot { it.id == card.id })),
                                )
                            }
                        }
                    }
                    showToast("已删除「${card.title}」的观看记录")
                }
                .onFailure(::showError)
        }
    }

    // ---------------------------------------------------------------- app update (#304)

    var update by mutableStateOf<UpdateUi>(UpdateUi.Idle)
        private set
    private var updateJob: Job? = null

    fun checkUpdate() {
        val c = client ?: return
        if (update is UpdateUi.Checking || update is UpdateUi.Downloading) return
        update = UpdateUi.Checking
        updateJob?.cancel()
        updateJob = viewModelScope.launch {
            update = runCatching { c.checkUpdate(Build.SUPPORTED_ABIS.toList()) }
                .fold(::checked) { UpdateUi.Failed("检查失败：" + errorOf(it).message) }
        }
    }

    /** Downloads the found release's APK, following the core's progress, then opens the installer. */
    fun downloadUpdate() {
        val c = client ?: return
        val u = update.release ?: return
        if (update is UpdateUi.Downloading) return
        update = UpdateUi.Downloading(u, 0, 0)
        updateJob?.cancel()
        updateJob = viewModelScope.launch {
            var d = runCatching { c.startUpdateDownload(u.asset) }
                .getOrElse { update = UpdateUi.Failed("下载失败：" + errorOf(it).message, u); return@launch }
            while (true) {
                update = downloadStep(u, d)
                if (d.state != "downloading") break
                delay(500)
                d = runCatching { c.updateDownload() }
                    .getOrElse { update = UpdateUi.Failed("下载失败：" + errorOf(it).message, u); return@launch }
            }
            installUpdate()
        }
    }

    fun cancelUpdate() {
        val c = client ?: return
        val u = update.release ?: return
        updateJob?.cancel()
        update = UpdateUi.Found(u)
        viewModelScope.launch { runCatching { c.cancelUpdateDownload() } }
    }

    /** Opens the system installer on the checked APK, or asks for the permission Android 8 wants first. */
    fun installUpdate(force: Boolean = false) {
        val r = update as? UpdateUi.Ready ?: return
        if (r.installing) return
        val app = getApplication<Application>()
        val allowed = ApkInstall.allowed(app)
        if (!force && !allowed && !r.permissionAttempted) {
            update = r.copy(needsPermission = true, installing = false)
            return
        }
        update = r.copy(needsPermission = !allowed, installing = true)
        updateJob?.cancel()
        updateJob = viewModelScope.launch {
            val result = runCatching { withContext(Dispatchers.IO) { ApkInstall.start(app, File(r.path)) } }
                .getOrElse { t ->
                    if (t is CancellationException) throw t
                    ApkInstallResult.Failed(t.message ?: "启动安装失败")
                }
            val cur = update as? UpdateUi.Ready ?: return@launch
            update = when (result) {
                ApkInstallResult.SessionCommitted -> cur
                ApkInstallResult.StartedFallback -> cur.copy(installing = false)
                is ApkInstallResult.Failed -> UpdateUi.Failed(result.message, cur.update)
            }
        }
    }

    private fun onInstallEvent(event: ApkInstallEvent) {
        val (next, notice) = applyInstallEvent(update, event)
        update = next
        if (notice != null) showToast(notice)
    }

    fun allowInstalls() {
        val ready = update as? UpdateUi.Ready
        if (ApkInstall.openPermissionSettings(getApplication())) {
            if (ready != null) update = ready.copy(permissionAttempted = true)
            return
        }
        if (ready != null) {
            update = ready.copy(permissionAttempted = true)
            showToast("打不开系统权限页，正在尝试直接调用安装器…")
            installUpdate(force = true)
        } else {
            showToast("请在系统设置 → 安全里允许 MyDouyin 安装未知应用")
        }
    }

    /** Back from background or system install-permission page (#505 D-3). */
    fun onResumed() {
        (update as? UpdateUi.Ready)?.let { r ->
            when {
                r.needsPermission && ApkInstall.allowed(getApplication()) -> installUpdate()
                r.installing && updateJob?.isActive != true -> update = r.copy(installing = false)
            }
        }
        syncHongguoCloud(force = false)
    }

    // ---------------------------------------------------------------- settings & accounts

    fun updateSettings(transform: (TvSettings) -> TvSettings) {
        val c = client ?: return
        val prev = settings
        val next = transform(prev)
        settings = next
        viewModelScope.launch {
            runCatching { c.saveSettings(next) }
                .onSuccess { applySavedSettings(prev, it) }
                .onFailure {
                    if (settings == next) settings = prev
                    showError(it)
                }
        }
    }

    private fun applySavedSettings(prev: TvSettings, saved: TvSettings) {
        settings = saved
        if (prev.hideDouyinPicks != saved.hideDouyinPicks) {
            if (saved.hideDouyinPicks) {
                feeds.remove(feedKey(Mode.DOUYIN, "picks"))
            }
            if (mode == Mode.DOUYIN) {
                if (saved.hideDouyinPicks && channelId == "picks") {
                    val fallback = channels.valueOrNull?.firstOrNull { it.id == "recommend" }
                    if (fallback != null) selectChannel(fallback, showFeed = false) else channelId = "recommend"
                }
                loadChannels(Mode.DOUYIN)
            }
        }
    }

    fun toggleModeVisibility(target: Mode) {
        val update = toggleModeVisibility(settings, mode, target, modes)
        if (update.blockedLastVisible) {
            showToast("至少保留一个启用的平台", ToastLevel.WARN)
            return
        }
        updateSettings { update.settings }
        update.fallbackActiveMode?.let(::switchActiveModeInBackground)
    }

    private suspend fun refreshAuth() {
        val c = client ?: return
        runCatching { c.authStatus() }.onSuccess { auth = it }
    }

    fun isSignedIn(m: Mode = mode): Boolean = auth.modes[m.id]?.signedIn ?: modeInfo(m).signedIn

    fun accountName(m: Mode = mode): String = auth.modes[m.id]?.account.orEmpty()

    fun startLogin(m: Mode = mode, preferWeb: Boolean = false, searchQuery: String? = null) {
        val c = client ?: return
        if (webLogin?.importing == true) return
        val site = if (preferWeb) WebLoginSite.forMode(m) else null
        if (site != null) {
            closeLogin()
            webLogin = WebLoginUi(site, searchQuery = searchQuery)
            return
        }
        if (!modeSupportsQrLogin(m, modeInfo(m))) {
            closeWebLogin()
            closeLogin()
            openPhoneRemote(m)
            return
        }

        closeWebLogin()
        closeLogin()
        login = LoginUi(m)
        intent(UiIntent.OpenModal(ModalKind.LOGIN))
        loginJob = viewModelScope.launch {
            val start = runCatching { c.qrStart(m) }.getOrElse {
                if (it is CancellationException) throw it
                login = login?.copy(start = Load.Failed(errorOf(it)))
                return@launch
            }
            var code = start
            val hasCode = code.qrUrl.isNotEmpty() || code.verificationUrl.isNotEmpty()
            login = login?.copy(
                start = Load.Ready(code),
                message = if (hasCode) "等待扫码…" else "正在获取二维码…",
            )
            val deadline = SystemClock.uptimeMillis() + start.expiresInSec * 1000L
            var interval = start.pollIntervalSec.coerceAtLeast(2) * 1_000L
            var consecutiveErrors = 0
            while (SystemClock.uptimeMillis() < deadline) {
                delay(interval)
                if (SystemClock.uptimeMillis() >= deadline) break
                val poll = runCatching { c.qrPoll(m, start.sessionId) }.getOrElse {
                    if (it is CancellationException) throw it
                    consecutiveErrors++
                    val errMsg = errorOf(it).message
                    if (consecutiveErrors >= 3) {
                        login = login?.copy(message = "二维码获取失败：$errMsg", retry = true)
                        return@launch
                    }
                    login = login?.copy(message = "获取二维码重试中（$consecutiveErrors/3）：$errMsg")
                    continue
                }
                consecutiveErrors = 0
                if (poll.slowDown) interval += 5_000
                if (poll.qrUrl.isNotEmpty()) code = code.copy(qrUrl = poll.qrUrl)
                val readyCode = code.qrUrl.isNotEmpty() || code.verificationUrl.isNotEmpty()
                val label = poll.message.ifEmpty {
                    if (!readyCode && poll.status == "waiting") "正在获取二维码…" else pollLabel(poll.status)
                }
                login = login?.copy(start = Load.Ready(code), message = label, retry = poll.dead)
                if (poll.done) {
                    showToast("${modeInfo(m).label} 登录成功 ${poll.account}")
                    refreshAuth()
                    loadModes()
                    invalidateMode(m)
                    closeLogin()
                    return@launch
                }
                if (poll.dead) return@launch
            }
            login = login?.copy(message = "二维码已过期", retry = true)
        }
    }

    private fun pollLabel(status: String) = when (status) {
        "scanned" -> "已扫码，请在手机上确认"
        "waiting" -> "等待扫码…"
        else -> status
    }

    fun closeLogin() {
        loginJob?.cancel()
        login = null
        if ((remote as? RemoteState.Modal)?.kind == ModalKind.LOGIN) intent(UiIntent.CloseModal)
    }

    internal fun closeWebLogin() {
        if (webLogin?.importing != true) webLogin = null
    }

    internal fun finishWebLogin(cookieHeader: String?) {
        val current = webLogin ?: return
        val c = client ?: return
        if (current.importing) return
        val cookies = current.site.cookiesForImport(cookieHeader)
        if (cookies == null) {
            webLogin = current.copy(error = "尚未检测到登录。请先在网页中完成登录和验证。")
            return
        }

        val m = current.site.mode
        webLogin = current.copy(importing = true, error = "")
        viewModelScope.launch {
            val result = runCatching { c.importAuth(m, cookies) }.getOrElse {
                if (it is CancellationException) throw it
                webLogin = current.copy(error = "无法导入登录状态，请确认已在网页中登录后重试。")
                return@launch
            }
            if (!result.signedIn) {
                webLogin = current.copy(error = "登录状态未生效，请在网页中重新登录。")
                return@launch
            }

            webLogin = null
            auth = auth.copy(modes = auth.modes + (m.id to result))
            modes = modes.map { if (it.id == m) it.copy(signedIn = true, needsLogin = false) else it }
            refreshAuth()
            loadModes()
            invalidateMode(m)
        }
    }

    var accountMode by mutableStateOf(Mode.YOUTUBE)
        private set

    fun openAccount(m: Mode) {
        accountMode = m
        intent(UiIntent.OpenModal(ModalKind.LOGOUT))
    }

    fun logout(m: Mode) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.logout(m) }.onSuccess {
                if ((remote as? RemoteState.Modal)?.kind == ModalKind.LOGOUT) closeModal()
                showToast("已退出 ${m.fallbackLabel}")
                refreshAuth()
                loadModes()
                invalidateMode(m)
            }.onFailure(::showError)
        }
    }

    var phoneRemoteLoginMode by mutableStateOf<Mode?>(null)
        private set

    fun openPhoneRemote(loginMode: Mode? = null) {
        phoneRemoteLoginMode = loginMode
        intent(UiIntent.OpenModal(ModalKind.PHONE_REMOTE))
        refreshRemoteUrl()
    }

    /** The core finds the TV's LAN address again: Wi-Fi may have come up or changed since it started (#306). */
    fun refreshRemoteUrl() {
        val c = client ?: return
        viewModelScope.launch { runCatching { c.health() }.onSuccess { if (it.remoteWebUrl.isNotEmpty()) remoteWebUrl = it.remoteWebUrl } }
    }
    fun closeModal() {
        phoneRemoteLoginMode = null
        dynamicPost = null
        intent(UiIntent.CloseModal)
    }

    // ---------------------------------------------------------------- companion

    internal suspend fun refreshCompanion() {
        val c = client ?: return
        runCatching { c.companionStatus() }.onSuccess { companion = it }
    }

    /** mDNS needs a multicast lock on Android, held only while the core searches. */
    fun discoverCompanions() {
        val c = client ?: return
        peers = Load.Loading
        viewModelScope.launch {
            val appContext = getApplication<Application>().applicationContext
            val wifi = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            val lock = runCatching { wifi?.createMulticastLock("mydouyin-companion")?.apply { setReferenceCounted(false); acquire() } }.getOrNull()
            try {
                peers = runCatching { c.discoverCompanions() }.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) })
            } finally {
                runCatching { lock?.release() }
            }
        }
    }

    fun beginPairing(peer: CompanionPeer) {
        companionManualOpen = false
        pairing = PairUi(peer)
    }
    fun cancelPairing() { pairing = null }
    fun toggleCompanionManual() { companionManualOpen = !companionManualOpen }
    fun closeCompanionManual() { companionManualOpen = false }

    fun pairDigit(d: String) {
        val p = pairing ?: return
        if (p.busy) return
        val code = when (d) {
            "⌫" -> p.code.dropLast(1)
            else -> (p.code + d).take(6)
        }
        pairing = p.copy(code = code, error = "")
        if (code.length == 6) submitPairing()
    }

    private fun submitPairing() {
        val p = pairing ?: return
        val c = client ?: return
        pairing = p.copy(busy = true)
        viewModelScope.launch {
            runCatching { c.pair(PairRequest(p.peer.host, p.peer.port, p.code)) }
                .onSuccess { r ->
                    if (r.paired) {
                        pairing = null
                        showToast("已与「${r.peerName}」配对，正在同步…")
                        runCatching { c.companionSync() }
                        refreshCompanion()
                        refreshAuth()
                        loadModes()
                        invalidateAllModes()
                        refreshSources()
                        val prevSettings = settings
                        runCatching { c.settings() }.onSuccess { applySavedSettings(prevSettings, it) }
                    } else {
                        pairing = p.copy(code = "", busy = false, error = "配对码不对，请看电脑上的 6 位数字")
                    }
                }
                .onFailure { pairing = p.copy(code = "", busy = false, error = errorOf(it).message) }
        }
    }

    fun syncCompanion() {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.companionSync() }.onSuccess {
                showToast("已同步桌面配置、登录与观看记录")
                refreshCompanion()
                refreshAuth()
                loadModes()
                invalidateAllModes()
                refreshSources()
                val prevSettings = settings
                runCatching { c.settings() }.onSuccess { applySavedSettings(prevSettings, it) }
            }.onFailure(::showError)
        }
    }

    fun activateCompanion(peerId: String, fallbackName: String = "") {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.activateCompanion(peerId) }.onSuccess { res ->
                val name = res.peerName.ifEmpty { fallbackName.ifEmpty { res.peerId } }
                val msg = if (res.appliedSnapshot && !res.online) {
                    "已切换至 ${name}（离线配置已生效）"
                } else {
                    "已切换至 $name"
                }
                showToast(msg)
                refreshCompanion()
                refreshAuth()
                loadModes()
                invalidateAllModes()
                refreshSources()
                val prevSettings = settings
                runCatching { c.settings() }.onSuccess { applySavedSettings(prevSettings, it) }
            }.onFailure(::showError)
        }
    }

    fun removeSavedCompanion(peerId: String) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.removeSavedCompanion(peerId) }.onSuccess {
                showToast("已移除该客厅伴侣记录")
                refreshCompanion()
            }.onFailure(::showError)
        }
    }

    fun unpairCompanion() {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.unpair() }.onSuccess { showToast("已断开当前客厅伴侣连接"); refreshCompanion() }.onFailure(::showError)
        }
    }

    // ---------------------------------------------------------------- MyFanqie reader

    private val isTv: Boolean = isTvDevice(app)
    var reader by mutableStateOf<ReaderUi?>(null)
        private set
    var readerToc by mutableStateOf<ReaderTocUi?>(null)
        private set
    private val readerPrefs = app.getSharedPreferences("reader", Context.MODE_PRIVATE)
    var readerFontSp by mutableIntStateOf(loadReaderFontSp(readerPrefs, isTv))
        private set
    var readerWidth by mutableStateOf(loadReaderWidth(readerPrefs))
        private set
    var readerMode by mutableStateOf(loadReaderMode(readerPrefs))
        private set
    var readerLineHeight by mutableStateOf(loadReaderLineHeight(readerPrefs))
        private set
    var readerPageTransition by mutableStateOf(loadReaderPageTransition(readerPrefs))
        private set
    var readerAntiMistouch by mutableStateOf(loadReaderAntiMistouch(readerPrefs))
        private set
    var readerAutoScrollSpeed by mutableStateOf(loadReaderAutoScrollSpeed(readerPrefs))
        private set
    private val _readerPages = MutableSharedFlow<Int>(extraBufferCapacity = 8)
    /** Page turns for the reader to step; at a chapter's end it calls [turnChapter]. */
    val readerPages: SharedFlow<Int> = _readerPages
    /** Live reading anchor `(paragraphIndex, charOffset)` preserved across typography/mode changes. */
    var readerAnchor by mutableStateOf(ReaderAnchor())
        private set
    private var readerSaveJob: Job? = null
    private var readerNext: ReadChapter? = null

    /** Opens [book] at [itemId], or where it was left when empty. */
    fun openReader(book: MediaCard, itemId: String = "") {
        if (readerToc?.bookId != book.id) readerToc = null
        intent(UiIntent.OpenReader)
        loadChapter(book, itemId, atEnd = false)
    }

    private fun loadChapter(book: MediaCard, itemId: String, atEnd: Boolean) {
        val c = client ?: return
        val gen = (reader?.gen ?: 0) + 1
        val ready = readerNext?.takeIf { itemId.isNotEmpty() && it.itemId == itemId }
        readerNext = null
        if (ready != null) return showChapter(book, ready, atEnd, gen)
        reader = ReaderUi(book, Load.Loading, gen = gen)
        viewModelScope.launch {
            val r = runCatching { c.readChapter(book.id, itemId) }
            if (reader?.gen != gen) return@launch
            r.fold({ showChapter(book, it, atEnd, gen) }, { reader = ReaderUi(book, Load.Failed(errorOf(it)), gen = gen) })
        }
    }

    private fun showChapter(book: MediaCard, ch: ReadChapter, atEnd: Boolean, gen: Int) {
        val startParagraph = if (atEnd) ch.paragraphs.lastIndex.coerceAtLeast(0) else ch.paragraph
        val startChar = if (atEnd) 0 else loadReaderCharOffset(readerPrefs, book.id, ch.itemId, startParagraph)
        readerAnchor = ReaderAnchor(startParagraph, startChar)
        reader = ReaderUi(
            book = book,
            chapter = Load.Ready(ch),
            top = if (atEnd) READER_AT_END else startParagraph,
            topCharOffset = startChar,
            gen = gen,
        )
        saveReading()
        if (ch.nextId.isEmpty()) return
        val c = client ?: return
        viewModelScope.launch {
            val next = runCatching { c.readChapter(book.id, ch.nextId) }.getOrNull()
            if (reader?.gen == gen) readerNext = next
        }
    }

    /** A page turn from the remote or a tap; a chapter that failed to load loads again. */
    fun turnPage(delta: Int) {
        val r = reader ?: return
        when (r.chapter) {
            is Load.Ready -> _readerPages.tryEmit(delta)
            is Load.Failed -> loadChapter(r.book, "", atEnd = false)
            Load.Loading -> Unit
        }
    }

    /** Past either end of a chapter: the next one from its top, the previous from its last page. */
    fun turnChapter(delta: Int, atEnd: Boolean = delta < 0) {
        val r = reader ?: return
        val ch = r.chapter.valueOrNull ?: return
        val id = if (delta > 0) ch.nextId else ch.prevId
        if (id.isEmpty()) return showToast(if (delta > 0) "已经是最后一章了" else "已经是第一章了")
        loadChapter(r.book, id, atEnd)
    }

    /** Opens the in-reader vertical TOC drawer without closing the reader (#481). */
    fun openReaderToc() {
        val book = reader?.book ?: return
        intent(UiIntent.OpenReaderToc)
        val existing = readerToc
        if (existing != null && existing.bookId == book.id && existing.load is Load.Ready) return
        val cachedEpisodes = detail?.takeIf { it.card.id == book.id }
            ?.load?.valueOrNull
            ?.routes?.firstOrNull()?.episodes
        if (!cachedEpisodes.isNullOrEmpty()) {
            readerToc = ReaderTocUi(bookId = book.id, load = Load.Ready(cachedEpisodes))
            return
        }
        fetchReaderToc(book)
    }

    fun reloadReaderToc() {
        val book = reader?.book ?: return
        fetchReaderToc(book)
    }

    private fun fetchReaderToc(book: MediaCard) {
        val c = client ?: return
        val prev = readerToc?.takeIf { it.bookId == book.id }
        readerToc = (prev ?: ReaderTocUi(bookId = book.id)).copy(load = Load.Loading)
        viewModelScope.launch {
            val r = runCatching { c.detail(book.copy(source = Mode.FANQIE)) }
            if (reader?.book?.id != book.id) return@launch
            val cur = readerToc?.takeIf { it.bookId == book.id } ?: ReaderTocUi(bookId = book.id)
            readerToc = r.fold(
                { det -> cur.copy(load = Load.Ready(det.routes.firstOrNull()?.episodes.orEmpty())) },
                { cur.copy(load = Load.Failed(errorOf(it))) },
            )
        }
    }

    fun toggleReaderTocOrder() {
        val cur = readerToc ?: return
        readerToc = cur.copy(reversed = !cur.reversed, hasManualScroll = false, firstVisibleIndex = 0, firstVisibleOffset = 0)
    }

    fun onReaderTocScrolled(firstVisibleIndex: Int, firstVisibleOffset: Int) {
        val cur = readerToc ?: return
        if (cur.hasManualScroll && cur.firstVisibleIndex == firstVisibleIndex && cur.firstVisibleOffset == firstVisibleOffset) return
        readerToc = cur.copy(
            firstVisibleIndex = firstVisibleIndex.coerceAtLeast(0),
            firstVisibleOffset = firstVisibleOffset.coerceAtLeast(0),
            hasManualScroll = true,
        )
    }

    fun resetReaderTocScroll() {
        val cur = readerToc ?: return
        readerToc = cur.copy(hasManualScroll = false)
    }

    fun openReaderChapter(itemId: String) {
        val r = reader ?: return
        intent(UiIntent.CloseReaderToc)
        if (itemId.isEmpty() || itemId == r.chapter.valueOrNull?.itemId) return
        loadChapter(r.book, itemId, atEnd = false)
    }

    /** 目录 in the reader's panel: opens the in-reader vertical TOC drawer. */
    fun readerContents() = openReaderToc()

    /** The reader settled on [paragraph] + [charOffset]; saved once it rests 1.5 s. */
    fun onReaderAt(paragraph: Int, charOffset: Int = 0) {
        val next = ReaderAnchor(paragraph.coerceAtLeast(0), charOffset.coerceAtLeast(0))
        if (next == readerAnchor) return
        readerAnchor = next
        readerSaveJob?.cancel()
        readerSaveJob = viewModelScope.launch {
            delay(1_500)
            saveReading()
        }
    }

    private fun saveReading(): Job? {
        readerSaveJob?.cancel()
        val ch = reader?.chapter?.valueOrNull ?: return null
        val anchor = readerAnchor
        saveReaderAnchor(readerPrefs, ch.bookId, ch.itemId, anchor)
        val c = client ?: return null
        val p = ReadProgress(ch.bookId, ch.itemId, anchor.paragraphIndex)
        return viewModelScope.launch { runCatching { c.saveReadProgress(p) } }
    }

    fun setReaderFont(delta: Int) {
        readerFontSp = saveReaderFontSp(readerPrefs, readerFontSp, delta, isTv)
    }

    fun selectReaderWidth(width: ReaderWidth) {
        readerWidth = saveReaderWidth(readerPrefs, width)
    }

    fun selectReaderMode(mode: ReaderMode) {
        readerMode = saveReaderMode(readerPrefs, mode)
    }

    fun selectReaderLineHeight(lineHeight: ReaderLineHeight) {
        readerLineHeight = saveReaderLineHeight(readerPrefs, lineHeight)
    }

    fun selectReaderPageTransition(transition: ReaderPageTransition) {
        readerPageTransition = saveReaderPageTransition(readerPrefs, transition)
    }

    fun selectReaderAntiMistouch(enabled: Boolean) {
        readerAntiMistouch = saveReaderAntiMistouch(readerPrefs, enabled)
    }

    fun selectReaderAutoScrollSpeed(speed: ReaderAutoScrollSpeed) {
        readerAutoScrollSpeed = saveReaderAutoScrollSpeed(readerPrefs, speed)
    }

    /** Leaving the reader: once the place is saved, the detail page and the shelves show it. */
    private fun closeReader() {
        val book = reader?.book
        val saved = saveReading()
        reader = null
        readerToc = null
        readerNext = null
        viewModelScope.launch {
            saved?.join()
            invalidateMode(Mode.FANQIE)
            refreshHistory()
            val d = detail
            if (book != null && d != null && d.card.id == book.id) fetchDetail(d.card)
        }
    }

    // ---------------------------------------------------------------- MyTV sources, disks, live

    fun refreshSources() {
        val c = client ?: return
        viewModelScope.launch { sources = runCatching { c.tvboxSources() }.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }) }
    }

    fun addSource(
        kind: String,
        name: String,
        url: String,
        userAgent: String = "",
        onError: (String) -> Unit = ::showErrorMessage,
        onDone: () -> Unit = {},
    ) {
        val c = client ?: return
        val cleanUrl = url.trim()
        if (cleanUrl.isEmpty()) {
            onError("请填写片源地址")
            return
        }
        viewModelScope.launch {
            runCatching {
                c.addSource(
                    AddSourceRequest(
                        kind = kind,
                        name = name.trim(),
                        url = cleanUrl,
                        userAgent = userAgent.trim(),
                    ),
                )
            }.onSuccess { res ->
                showToast("已添加 ${res.name.ifEmpty { cleanUrl }}")
                refreshSources()
                invalidateMode(Mode.TVBOX)
                if (kind == "sub") loadChannels(Mode.TVBOX)
                if (kind == "live") refreshLiveGroups()
                onDone()
            }.onFailure { err ->
                val detail = errorOf(err)
                onError(detail.message)
                showToast(detail.message, ToastLevel.ERROR)
            }
        }
    }

    private fun showErrorMessage(message: String) {
        if (message.isNotEmpty()) showToast(message, ToastLevel.ERROR)
    }

    fun activateSource(id: String) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.activateSource(id) }.onSuccess {
                showToast("已切换片源")
                refreshSources()
                invalidateMode(Mode.TVBOX)
                loadChannels(Mode.TVBOX)
            }.onFailure(::showError)
        }
    }

    fun deleteSource(id: String, kind: String) {
        val c = client ?: return
        viewModelScope.launch {
            runCatching { c.deleteSource(id, kind) }.onSuccess { showToast("已删除"); refreshSources() }.onFailure(::showError)
        }
    }

    fun openDisk(sourceId: String, name: String) {
        disk = DiskUi(sourceId, name)
        listDisk()
    }

    fun diskEnter(entry: DiskEntry) {
        val d = disk ?: return
        if (entry.isDir) {
            disk = d.copy(path = d.path + entry.path, entries = Load.Loading)
            listDisk()
        } else if (entry.isVideo && entry.id.isNotEmpty()) {
            restoreFocusKey = lastFocusKey
            playOrigin = MediaCard(source = Mode.TVBOX, id = entry.id, title = entry.name, cover = entry.cover)
            play(PlayRequest(Mode.TVBOX, entry.id), live = false)
        }
    }

    /** Back inside the disk browser goes up one folder; false at the root. */
    fun diskUp(): Boolean {
        val d = disk ?: return false
        if (d.path.size <= 1) {
            disk = null
            return true
        }
        disk = d.copy(path = d.path.dropLast(1), entries = Load.Loading)
        listDisk()
        return true
    }

    private fun listDisk() {
        val d = disk ?: return
        val c = client ?: return
        viewModelScope.launch {
            val r = runCatching { c.diskList(d.sourceId, d.path.last()) }
            if (disk?.path == d.path) disk = disk?.copy(entries = r.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }))
        }
    }

    fun refreshLiveGroups() {
        val c = client ?: return
        viewModelScope.launch { liveGroups = runCatching { c.liveGroups() }.fold({ Load.Ready(it) }, { Load.Failed(errorOf(it)) }) }
    }

    // ---------------------------------------------------------------- lifecycle

    fun onStart() {
        val reopen = playback.reopenRequestAfterSuspend()
        if (reopen != null) {
            if (!sleepTimer.state.isExpired) resolve(reopen.first, reopen.second)
        } else {
            playback.resume()
        }
    }
    fun onStop() = playback.suspend()

    fun trimMemory(level: Int) {
        CoreRuntime.trimMemory(level)
        val plan = planMemoryTrim(level)
        if (plan.clearPrefetched) clearPrefetched()
        when (plan.imageCache) {
            ImageTrimAction.NONE -> Unit
            ImageTrimAction.HALF -> imageLoader?.memoryCache?.let { mc -> mc.trimToSize(mc.size / 2) }
            ImageTrimAction.CLEAR -> imageLoader?.memoryCache?.clear()
        }
        if (plan.evictInactiveModes || plan.evictInactiveChannels) {
            val activeKey = channelId?.let { feedKey(mode, it) }
            val evict = feedKeysToEvict(
                keys = feeds.keys,
                activeMode = mode,
                activeFeedKey = activeKey,
                playingFeedKey = playbackQueue?.feedKey,
                evictInactiveChannels = plan.evictInactiveChannels,
            )
            evict.forEach(feeds::remove)
        }
    }

    override fun onCleared() {
        hongguoCloudSyncJob?.cancel()
        sleepTimer.clear()
        playback.close()
        bridge?.stop()
        CoreRuntime.stop()
    }

    companion object {
        internal const val HONGGUO_CLOUD_SYNC_DEBOUNCE_MS = 45_000L
    }
}

/** Modes that support platform search (built-ins plus plugins declaring search / ai_search or open capabilities). */
internal fun modeSupportsSearch(mode: Mode, info: ModeInfo? = null): Boolean {
    if (info?.isPlugin == true || mode !in Mode.entries) {
        val caps = info?.capabilities.orEmpty()
        return caps.isEmpty() || caps.any { it.equals("search", ignoreCase = true) || it.equals("ai_search", ignoreCase = true) }
    }
    return true
}

internal fun modeSearchButtonLabel(info: ModeInfo): String = "搜索${info.label}"

/** Modes with a direct QR / device-code login flow on TV; others use phone cookie import or companion sync. */
internal fun modeSupportsQrLogin(mode: Mode, info: ModeInfo? = null): Boolean {
    if (mode == Mode.TVBOX || mode == Mode.LIVE || mode == Mode.TIKTOK || mode == Mode.FANQIE || mode == Mode.DONGPIAN) {
        return false
    }
    if (info?.isPlugin == true || mode !in Mode.entries) {
        return info?.capabilities?.any { it.equals("qr_auth", ignoreCase = true) } == true
    }
    return true
}

internal enum class ImageTrimAction { NONE, HALF, CLEAR }

internal data class MemoryTrimPlan(
    val imageCache: ImageTrimAction,
    val clearPrefetched: Boolean,
    val evictInactiveModes: Boolean,
    val evictInactiveChannels: Boolean,
)

/**
 * Maps Android `ComponentCallbacks2` levels to concrete cache drops. Note that foreground pressure
 * constants (`TRIM_MEMORY_RUNNING_LOW = 10`, `TRIM_MEMORY_RUNNING_CRITICAL = 15`) sit numerically
 * below `TRIM_MEMORY_UI_HIDDEN = 20`, so a plain `>= UI_HIDDEN` check misses foreground OOM pressure.
 */
@Suppress("DEPRECATION")
internal fun planMemoryTrim(level: Int): MemoryTrimPlan = when {
    level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL -> MemoryTrimPlan(
        imageCache = ImageTrimAction.CLEAR,
        clearPrefetched = true,
        evictInactiveModes = true,
        evictInactiveChannels = true,
    )
    level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW -> MemoryTrimPlan(
        imageCache = ImageTrimAction.HALF,
        clearPrefetched = true,
        evictInactiveModes = true,
        evictInactiveChannels = false,
    )
    else -> MemoryTrimPlan(
        imageCache = ImageTrimAction.NONE,
        clearPrefetched = false,
        evictInactiveModes = false,
        evictInactiveChannels = false,
    )
}

internal fun feedKeysToEvict(
    keys: Set<String>,
    activeMode: Mode,
    activeFeedKey: String?,
    playingFeedKey: String?,
    evictInactiveChannels: Boolean,
): List<String> {
    val activePrefix = "${activeMode.id}/"
    return keys.filter { key ->
        if (key == activeFeedKey || key == playingFeedKey) {
            false
        } else if (evictInactiveChannels) {
            true
        } else {
            !key.startsWith(activePrefix)
        }
    }
}
