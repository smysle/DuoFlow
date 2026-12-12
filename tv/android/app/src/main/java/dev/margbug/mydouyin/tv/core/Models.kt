package dev.margbug.mydouyin.tv.core

import androidx.annotation.DrawableRes
import dev.margbug.mydouyin.tv.R
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/** One JSON configuration for every boundary with the Go core (verified by ContractJsonTest). */
val CoreJson = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    coerceInputValues = true
    isLenient = true
    encodeDefaults = true
}

private val EmptyExtra = JsonObject(emptyMap())

/**
 * Open, interned platform/plugin identifier shared with Go `core.Mode`.
 * Built-in modes carry compiled-in drawable icons; runtime-installed `moejs` plugins
 * have `icon == 0` and fetch metadata/icons dynamically from `/api/v1/modes`.
 */
@Serializable(with = Mode.Serializer::class)
class Mode private constructor(
    val id: String,
    val fallbackName: String,
    val fallbackLabel: String,
    val fallbackAccent: Long,
    val vertical: Boolean,
    /** The desktop's mode icon, copied from internal/app (0 for runtime-installed plugins). */
    @DrawableRes val icon: Int,
) {
    val name: String = id.uppercase()

    override fun equals(other: Any?): Boolean = (other is Mode) && id == other.id
    override fun hashCode(): Int = id.hashCode()
    override fun toString(): String = name

    object Serializer : KSerializer<Mode> {
        override val descriptor: SerialDescriptor =
            PrimitiveSerialDescriptor("dev.margbug.mydouyin.tv.core.Mode", PrimitiveKind.STRING)

        override fun serialize(encoder: Encoder, value: Mode) {
            encoder.encodeString(value.id)
        }

        override fun deserialize(decoder: Decoder): Mode {
            val raw = decoder.decodeString().trim().lowercase()
            if (raw.isEmpty()) throw SerializationException("Mode id cannot be blank")
            return of(raw)
        }
    }

    companion object {
        private val interned = ConcurrentHashMap<String, Mode>()
        private val validIdRegex = Regex("^[a-z0-9][a-z0-9_-]*$")

        private fun builtin(
            id: String,
            fallbackName: String,
            fallbackLabel: String,
            fallbackAccent: Long,
            vertical: Boolean,
            @DrawableRes icon: Int,
        ): Mode {
            val m = Mode(id, fallbackName, fallbackLabel, fallbackAccent, vertical, icon)
            interned[id] = m
            return m
        }

        val TVBOX: Mode = builtin("tvbox", "MyTV", "影视", 0xFF7C5CFF, false, R.drawable.mode_tvbox)
        val BILI: Mode = builtin("bili", "MyBili", "哔哩哔哩", 0xFFFB7299, false, R.drawable.mode_bili)
        val HONGGUO: Mode = builtin("hongguo", "MyHongguo", "红果短剧", 0xFFFF4D3D, true, R.drawable.mode_hongguo)
        val RENREN: Mode = builtin("renren", "MyRenren", "人人视频", 0xFF0A84FF, false, R.drawable.mode_renren)
        val YOUTUBE: Mode = builtin("youtube", "MyYouTube", "YouTube", 0xFFFF0033, false, R.drawable.mode_youtube)
        val DOUYIN: Mode = builtin("douyin", "MyDouyin", "抖音", 0xFFFE2C55, true, R.drawable.mode_douyin)
        val TIKTOK: Mode = builtin("tiktok", "MyTikTok", "TikTok", 0xFF25F4EE, true, R.drawable.mode_tiktok)
        val LIVE: Mode = builtin("live", "MyLive", "聚合直播", 0xFF10B981, false, R.drawable.mode_live)
        val FANQIE: Mode = builtin("fanqie", "MyFanqie", "番茄小说", 0xFFFA541C, false, R.drawable.mode_fanqie)
        val XIMALAYA: Mode = builtin("ximalaya", "MyXimalaya", "喜马拉雅", 0xFFF86442, false, R.drawable.mode_ximalaya)
        val DONGPIAN: Mode = builtin("dongpian", "MyDongpian", "懂片帝", 0xFF6366F1, false, R.drawable.mode_dongpian)

        /** Canonical built-in mode list in default order. */
        val entries: List<Mode> = listOf(
            TVBOX, BILI, HONGGUO, RENREN, YOUTUBE, DOUYIN, TIKTOK, LIVE, FANQIE, XIMALAYA, DONGPIAN,
        )

        /** Interns and returns a [Mode] for any built-in or runtime plugin [id]. */
        fun of(id: String): Mode {
            val key = id.trim().lowercase()
            require(key.isNotEmpty()) { "Mode id cannot be blank" }
            interned[key]?.let { return it }
            val defaultName = key.replaceFirstChar { it.uppercase() }
            val created = Mode(
                id = key,
                fallbackName = defaultName,
                fallbackLabel = key,
                fallbackAccent = 0xFF6366F1,
                vertical = false,
                icon = 0,
            )
            return interned.putIfAbsent(key, created) ?: created
        }

        /** Parses a non-blank mode ID (built-in or runtime plugin), returning null for empty, "all", or malformed input. */
        fun fromId(id: String): Mode? {
            val key = id.trim().lowercase()
            if (key.isEmpty() || key == "all" || !validIdRegex.matches(key)) return null
            return of(key)
        }
    }
}

@Serializable
data class ModeInfo(
    val id: Mode,
    val name: String = id.fallbackName,
    val label: String = id.fallbackLabel,
    val group: String = "",
    val accentColor: String = "",
    val isVertical: Boolean = id.vertical,
    val ready: Boolean = true,
    val signedIn: Boolean = false,
    val needsLogin: Boolean = false,
    val needsProxy: Boolean = false,
    val capabilities: List<String> = emptyList(),
    val iconUrl: String = "",
    val isPlugin: Boolean = false,
)

@Serializable
data class ModesResponse(val modes: List<ModeInfo> = emptyList())

@Serializable
enum class Aspect(val ratio: Float) {
    @SerialName("16:9") LANDSCAPE(16f / 9f),
    @SerialName("2:3") POSTER(2f / 3f),
    @SerialName("3:4") PORTRAIT(3f / 4f),
    @SerialName("9:16") VERTICAL(9f / 16f),
}

@Serializable
enum class CoverFormat { @SerialName("auto") AUTO, @SerialName("heic") HEIC }

@Serializable
data class MediaCard(
    val source: Mode,
    val id: String,
    val title: String = "",
    val subtitle: String = "",
    val author: String = "",
    val authorId: String = "",
    val cover: String = "",
    val coverFormat: CoverFormat = CoverFormat.AUTO,
    val aspect: Aspect = Aspect.LANDSCAPE,
    val badge: String = "",
    val score: String = "",
    val durationSec: Int = 0,
    val progressSec: Int = 0,
    val episode: Int = 0,
    val totalEpisodes: Int = 0,
    val ref: Long = 0,
    val isLive: Boolean = false,
    val isVertical: Boolean = false,
    /** RFC 3339 or absent: the core reads it as Go `*time.Time`, which rejects "". */
    val watchedAt: String? = null,
    val extra: JsonObject = EmptyExtra,
) {
    val isCollection: Boolean get() =
        (source == Mode.DOUYIN && id.startsWith("mix:")) ||
            (source == Mode.BILI && (id.startsWith("ugc_season:") || id.startsWith("fav_folder:")))
}

@Serializable
enum class ChannelKind {
    @SerialName("shelves") SHELVES,
    @SerialName("grid") GRID,
    @SerialName("short_feed") SHORT_FEED,
    @SerialName("live") LIVE,
    @SerialName("mine") MINE,
    @SerialName("sources") SOURCES,
    @SerialName("disk") DISK,
}

@Serializable
data class ChannelTab(val id: String, val title: String, val kind: ChannelKind = ChannelKind.SHELVES)

@Serializable
data class ChannelsResponse(val channels: List<ChannelTab> = emptyList())

@Serializable
data class FilterOption(val value: String, val label: String)

@Serializable
data class FilterGroup(val key: String, val label: String, val options: List<FilterOption> = emptyList())

@Serializable
data class Shelf(
    val id: String,
    val title: String,
    val aspect: Aspect = Aspect.LANDSCAPE,
    val items: List<MediaCard> = emptyList(),
    val hasMore: Boolean = false,
    val cursor: String = "",
)

@Serializable
data class FeedPage(
    val hero: MediaCard? = null,
    val shelves: List<Shelf> = emptyList(),
    val items: List<MediaCard> = emptyList(),
    val filters: List<FilterGroup> = emptyList(),
    val nextCursor: String = "",
    val hasMore: Boolean = false,
)

@Serializable
data class Episode(
    val index: Int,
    val id: String = "",
    val title: String = "",
    val ref: Long = 0,
    val durationSec: Int = 0,
    val url: String = "",
    val extra: JsonObject = EmptyExtra,
)

@Serializable
data class Route(val id: String, val name: String = "", val episodes: List<Episode> = emptyList())

/** Reads a card that may be a placeholder `{}` (contract §5 `Detail.card`) as null. */
object OptionalCardSerializer : KSerializer<MediaCard?> {
    override val descriptor = JsonObject.serializer().descriptor
    override fun deserialize(decoder: Decoder): MediaCard? {
        val obj = (decoder as JsonDecoder).decodeJsonElement() as? JsonObject ?: return null
        if ("source" !in obj || "id" !in obj) return null
        return runCatching { decoder.json.decodeFromJsonElement(MediaCard.serializer(), obj) }.getOrNull()
    }
    override fun serialize(encoder: Encoder, value: MediaCard?) {
        val json = (encoder as JsonEncoder).json
        encoder.encodeJsonElement(value?.let { json.encodeToJsonElement(MediaCard.serializer(), it) } ?: JsonObject(emptyMap()))
    }
}

@Serializable
data class Detail(
    @Serializable(with = OptionalCardSerializer::class)
    val card: MediaCard? = null,
    val description: String = "",
    val tags: List<String> = emptyList(),
    val year: String = "",
    val area: String = "",
    val actors: List<String> = emptyList(),
    val routes: List<Route> = emptyList(),
    val resumeRouteId: String = "",
    val resumeEpisodeIndex: Int = 0,
    val resumePositionSec: Int = 0,
    val related: List<MediaCard> = emptyList(),
    val canCollect: Boolean = false,
    val collected: Boolean = false,
    val canFollow: Boolean = false,
    val followed: Boolean = false,
)

@Serializable
data class PlayRequest(
    val source: Mode,
    val id: String,
    val routeId: String = "",
    val episodeIndex: Int = 0,
    val episodeId: String = "",
    val quality: String = "",
    val extra: JsonObject = EmptyExtra,
)

enum class StreamType { HLS, DASH, PROGRESSIVE }

@Serializable
data class QualityOption(val id: String, val label: String = id, val active: Boolean = false)

@Serializable
data class RouteOption(val id: String, val name: String = id, val active: Boolean = false)

@Serializable
enum class SubtitleFormat { @SerialName("vtt") VTT, @SerialName("srt") SRT }

@Serializable
data class SubtitleTrack(
    val id: String,
    val label: String = id,
    val lang: String = "",
    val url: String = "",
    val format: SubtitleFormat = SubtitleFormat.VTT,
    val bilingual: Boolean = false,
)

@Serializable
enum class DanmakuMode { @SerialName("vod") VOD, @SerialName("live") LIVE, @SerialName("none") NONE }

@Serializable
data class DanmakuInfo(
    val supported: Boolean = false,
    val mode: DanmakuMode = DanmakuMode.NONE,
    val endpoint: String = "",
    val wsEndpoint: String = "",
)

@Serializable
data class PlayActions(
    val canLike: Boolean = false,
    val liked: Boolean = false,
    val canCollect: Boolean = false,
    val collected: Boolean = false,
    val canFollow: Boolean = false,
    val followed: Boolean = false,
    val likeCount: Long = 0,
    val commentCount: Long = 0,
)

@Serializable
data class PlaySession(
    val sessionId: String,
    val source: Mode,
    val id: String,
    val title: String = "",
    val subtitle: String = "",
    val author: String = "",
    val authorId: String = "",
    val authorAvatar: String = "",
    val cover: String = "",
    val isLive: Boolean = false,
    val isVertical: Boolean = false,
    val aspectRatio: Float = 16f / 9f,
    val streamUrl: String,
    /** "hls" in the contract example; anything else falls back to the URL's extension. */
    val streamType: String = "",
    val headers: Map<String, String> = emptyMap(),
    val audioUrl: String = "",
    val volumeGain: Float = 1f,
    val durationSec: Int = 0,
    val resumePositionSec: Int = 0,
    val skipIntroSec: Int = 0,
    val skipOutroSec: Int = 0,
    val qualities: List<QualityOption> = emptyList(),
    val routes: List<RouteOption> = emptyList(),
    val episodes: List<Episode> = emptyList(),
    val currentEpisodeIndex: Int = 0,
    val subtitles: List<SubtitleTrack> = emptyList(),
    val danmaku: DanmakuInfo = DanmakuInfo(),
    val actions: PlayActions = PlayActions(),
    val nextCard: MediaCard? = null,
) {
    val streamKind: StreamType
        get() = when (streamType.lowercase()) {
            "hls", "m3u8" -> StreamType.HLS
            "dash", "mpd" -> StreamType.DASH
            "mp4", "progressive", "flv", "mkv", "ts", "m4a", "mp3", "aac" -> StreamType.PROGRESSIVE
            else -> {
                val path = streamUrl.substringBefore('?').lowercase()
                when {
                    path.endsWith(".m3u8") -> StreamType.HLS
                    path.endsWith(".mpd") -> StreamType.DASH
                    else -> StreamType.PROGRESSIVE
                }
            }
        }
}

/**
 * Body of `POST /api/v1/play/progress` (internal/core ProgressReport). [card] is what the hub
 * stores for "继续观看": without its title and cover the history row is blank.
 */
@Serializable
data class ProgressReport(
    val sessionId: String,
    val source: Mode,
    val id: String,
    val episodeIndex: Int = 0,
    val ref: Long = 0,
    val positionSec: Int,
    val durationSec: Int,
    val finished: Boolean = false,
    val flush: Boolean = false,
    val card: MediaCard,
)

internal val PlaySession.isDouyinShortVideo: Boolean
    get() = source == Mode.DOUYIN && !isLive && episodes.size <= 1 && !id.startsWith("mix:")

@Serializable
enum class InteractAction {
    @SerialName("like") LIKE,
    @SerialName("dislike") DISLIKE,
    @SerialName("collect") COLLECT,
    @SerialName("follow") FOLLOW,
    @SerialName("coin") COIN,
    @SerialName("triple") TRIPLE,
}

@Serializable
data class InteractRequest(
    val source: Mode,
    val id: String,
    val action: InteractAction,
    val on: Boolean = true,
    val authorId: String = "",
)

@Serializable
data class Comment(
    val id: String,
    val author: String = "",
    val avatar: String = "",
    val text: String = "",
    val timeText: String = "",
    val likeCount: Long = 0,
    val replyCount: Long = 0,
)

@Serializable
data class CommentPage(val items: List<Comment> = emptyList(), val nextCursor: String = "", val hasMore: Boolean = false)

@Serializable
data class SearchSection(
    val source: Mode,
    val kind: String = "",
    val label: String = source.fallbackLabel,
    val items: List<MediaCard> = emptyList(),
    val error: String = "",
    val nextCursor: String = "",
    val errorCode: String = "",
) {
    /** Stable key within a SearchResponse when a mode returns multiple categorized sections. */
    val sectionKey: String get() = if (kind.isEmpty()) source.id else "${source.id}:$kind"
}

@Serializable
data class SearchResponse(val sections: List<SearchSection> = emptyList())

@Serializable
data class SuggestResponse(
    val suggestions: List<String> = emptyList(),
    val hot: List<String> = emptyList(),
    val recent: List<String> = emptyList(),
)

/**
 * One danmaku. `mode` and `color` arrive as Bilibili-style numbers (1/4/5, 16777215)
 * or as words/hex strings; the lenient decoder keeps both as text and [DanmakuItem] reads either.
 */
@Serializable
data class DanmakuItem(
    val timeSec: Double = 0.0,
    val text: String,
    val color: String = "",
    val mode: String = "",
    val size: Int = 25,
)

/** The 1-based episode number a card carries (0 = none) as the 0-based index [PlayRequest] wants. */
val MediaCard.episodeIndex: Int get() = (episode - 1).coerceAtLeast(0)

/** True when this card represents a creator/user profile (e.g. Douyin user search). */
val MediaCard.isUserCard: Boolean
    get() = extra["kind"]?.jsonPrimitive?.contentOrNull == "user" || id.startsWith("user:")

/** True when this card represents a non-video dynamic post (picture, text, or forwarded post). */
val MediaCard.isDynamicPostCard: Boolean
    get() = extra["kind"]?.jsonPrimitive?.contentOrNull == "dynamic" || id.startsWith("dyn:")

/** Creator identifier (`sec_uid` for Douyin) carried by a video, live, or user card. */
val MediaCard.creatorAuthorId: String
    get() = authorId.ifEmpty { if (id.startsWith("user:")) id.removePrefix("user:") else "" }

/** Proxied avatar URL carried by a user card or a video card's extra metadata. */
val MediaCard.authorAvatarUrl: String
    get() = if (isUserCard) cover else extra["authorAvatar"]?.jsonPrimitive?.contentOrNull.orEmpty()

/** True when this card came from Hongguo's 我的预约 tab (已上线 or 待上线). */
val MediaCard.isHongguoReservation: Boolean
    get() = source == Mode.HONGGUO && extra["isReservation"]?.jsonPrimitive?.booleanOrNull == true

/** True when a Hongguo reservation card belongs to the 已上线 list. */
val MediaCard.hongguoReservationOnline: Boolean
    get() = extra["reservationOnline"]?.jsonPrimitive?.booleanOrNull == true

/** Hongguo UserSubscribeItem.item_id used for deleting a reservation, falling back to card id. */
val MediaCard.hongguoSubscribeItemId: String
    get() = extra["subscribeItemId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }
        ?: id.removePrefix("reservation:")

@Serializable
data class DanmakuPage(val items: List<DanmakuItem> = emptyList())

@Serializable
data class HistoryResponse(val items: List<MediaCard> = emptyList())

@Serializable
data class SourceEntry(
    val id: String,
    val name: String = "",
    val url: String = "",
    val kind: String = "",
    val userAgent: String = "",
    val active: Boolean = false,
    val fromSub: Boolean = false,
)

@Serializable
data class AddSourceRequest(
    val kind: String,
    val name: String = "",
    val url: String,
    val userAgent: String = "",
)

@Serializable
data class AddSourceResult(
    val id: String = "",
    val kind: String = "",
    val name: String = "",
)

@Serializable
data class TvboxSources(
    val subscriptions: List<SourceEntry> = emptyList(),
    val disks: List<SourceEntry> = emptyList(),
    val lives: List<SourceEntry> = emptyList(),
    val activeSubId: String = "",
    val tmdbKey: String = "",
    /** Type-3 (JAR) sites skipped because no desktop engine is paired. */
    val skippedType3: List<String> = emptyList(),
)

/** [id] is a playable MyTV id (`remote:<disk>` + path): play it as `PlayRequest(tvbox, id)`. */
@Serializable
data class DiskEntry(
    val id: String = "",
    val cover: String = "",
    val name: String,
    val path: String,
    val isDir: Boolean = false,
    val size: Long = 0,
    val isVideo: Boolean = false,
    val url: String = "",
)

@Serializable
data class DiskListing(val entries: List<DiskEntry> = emptyList())

@Serializable
data class LiveChannel(
    val id: String,
    val name: String,
    val logo: String = "",
    val urls: List<String> = emptyList(),
    val group: String = "",
)

@Serializable
data class LiveGroup(val name: String, val channels: List<LiveChannel> = emptyList())

@Serializable
data class LiveGroups(val groups: List<LiveGroup> = emptyList())

/** GET /api/v1/fanqie/chapter: one chapter as paragraphs; [paragraph] is where to resume in it. */
@Serializable
data class ReadChapter(
    val bookId: String,
    val bookTitle: String = "",
    val itemId: String,
    val title: String = "",
    val index: Int = 0,
    val total: Int = 0,
    val prevId: String = "",
    val nextId: String = "",
    val paragraphs: List<String> = emptyList(),
    val paragraph: Int = 0,
    val locked: Boolean = false,
    val notice: String = "",
)

@Serializable
data class ReadProgress(val bookId: String, val itemId: String, val paragraph: Int)

@Serializable
data class AuthModeStatus(val signedIn: Boolean = false, val account: String = "", val needsLogin: Boolean = false)

@Serializable
data class AuthStatus(val modes: Map<String, AuthModeStatus> = emptyMap())

@Serializable
data class QrStart(
    val sessionId: String,
    val qrUrl: String = "",
    val userCode: String = "",
    val verificationUrl: String = "",
    val expiresInSec: Int = 180,
    val pollIntervalSec: Int = 2,
    val hint: String = "",
)

@Serializable
data class QrPoll(
    val status: String = "waiting",
    val account: String = "",
    val message: String = "",
    val qrUrl: String = "",
    val slowDown: Boolean = false,
) {
    val done: Boolean get() = status == "confirmed" || status == "success" || status == "ok"
    val dead: Boolean get() = status == "expired" || status == "failed" || status == "canceled"
}

@Serializable
enum class VideoScaleMode(val id: String, val label: String) {
    @SerialName("fit_center") FIT_CENTER("fit_center", "自适应居中"),
    @SerialName("fit_top") FIT_TOP("fit_top", "置顶自适应"),
    @SerialName("crop_zoom") CROP_ZOOM("crop_zoom", "铺满裁剪"),
    @SerialName("stretch_fill") STRETCH_FILL("stretch_fill", "拉伸填满"),
    ;

    companion object {
        val DEFAULT: VideoScaleMode = FIT_CENTER
    }
}

/**
 * TV settings (internal/core Settings). `PUT /api/v1/settings` replaces the whole object, so every
 * field the core has must round-trip here, including ones the TV never edits ([theme], [danmakuBlock]).
 */
@Serializable
data class TvSettings(
    val theme: String = "dark",
    @SerialName("oledBlack") val oledPureBlack: Boolean = false,
    val shortVideoScale: VideoScaleMode = VideoScaleMode.FIT_CENTER,
    val proxyUrl: String = "",
    val tvboxUseProxy: Boolean = false,
    val skipLive: Boolean = false,
    val hideDouyinPicks: Boolean = false,
    @SerialName("autoNext") val autoplayNext: Boolean = true,
    @SerialName("danmaku") val danmakuEnabled: Boolean = true,
    val danmakuDensity: Float = 0.6f,
    @SerialName("danmakuSize") val danmakuFontScale: Float = 1.0f,
    val danmakuOpacity: Float = 0.85f,
    val danmakuArea: Float = 0.35f,
    val danmakuBlock: List<String> = emptyList(),
    @SerialName("subtitles") val subtitlesEnabled: Boolean = true,
    @SerialName("subtitleBilingual") val subtitlesBilingual: Boolean = true,
    @SerialName("subtitleSize") val subtitleFontScale: Float = 1.0f,
    val skipIntroOutro: Boolean = true,
    val loudnessNorm: Boolean = true,
    val defaultSpeed: Float = 1f,
    val tiktokRegion: String = "US",
    val defaultMode: Mode = Mode.TVBOX,
    /** The definition Douyin and TikTok videos play in unless picked in the player; "" is 智能. */
    val preferredQuality: String = "",
    /** Platforms hidden by the user; always leaves at least one platform visible. */
    val hiddenModes: List<Mode> = emptyList(),
    /** When true, future platforms not yet in [knownModes] default to hidden. */
    val newModesDisabled: Boolean = false,
    /** Platforms this installation has already seen, paired with [newModesDisabled]. */
    val knownModes: List<Mode> = emptyList(),
)

@Serializable
data class Health(
    val ok: Boolean = false,
    val version: String = "",
    val remoteWebUrl: String = "",
    val companionOnline: Boolean = false,
)

/** `GET /api/v1/update`: the newest release and the APK that upgrades this install in place (#304). */
@Serializable
data class TvUpdate(
    val current: String = "",
    val latest: String = "",
    val newer: Boolean = false,
    val notes: String = "",
    /** Empty when the release has no APK this box runs. */
    val asset: String = "",
)

/** `/api/v1/update/download`: [state] is "", "downloading", "ready" (the APK at [path] matched its SHA-256) or "failed". */
@Serializable
data class TvDownload(
    val state: String = "",
    val asset: String = "",
    val done: Long = 0,
    val total: Long = 0,
    val path: String = "",
    val error: String = "",
)

@Serializable
data class CompanionPeer(
    val id: String = "",
    val name: String = "",
    val host: String,
    val port: Int,
    @SerialName("ver") val version: String = "",
)

@Serializable
data class CompanionPeers(val peers: List<CompanionPeer> = emptyList())

@Serializable
data class PairRequest(val host: String, val port: Int, val code: String)

@Serializable
data class PairResult(val paired: Boolean = false, val peerId: String = "", val peerName: String = "")

@Serializable
data class SavedCompanion(
    val peerId: String = "",
    val peerName: String = "",
    val host: String = "",
    val port: Int = 0,
    val version: String = "",
    val active: Boolean = false,
    val online: Boolean = false,
    val capabilities: List<String> = emptyList(),
    val lastSyncAt: String = "",
    val hasSnapshot: Boolean = false,
    val snapshotFiles: Int = 0,
)

@Serializable
data class CompanionStatus(
    val paired: Boolean = false,
    val online: Boolean = false,
    val peerId: String = "",
    val peerName: String = "",
    val host: String = "",
    val port: Int = 0,
    val capabilities: List<String> = emptyList(),
    val lastSyncAt: String = "",
    val saved: List<SavedCompanion> = emptyList(),
)

@Serializable
data class ActivateCompanionRequest(val peerId: String)

@Serializable
data class ActivateCompanionResult(
    val ok: Boolean = false,
    val peerId: String = "",
    val peerName: String = "",
    val online: Boolean = false,
    val appliedSnapshot: Boolean = false,
    val lastSyncAt: String = "",
)

@Serializable
data class ProxyUpdate(val proxyUrl: String)

@Serializable
data class ErrorDetail(val code: String = "", val message: String = "", val action: ErrorAction = ErrorAction.NONE)

@Serializable
data class ErrorBody(val error: ErrorDetail = ErrorDetail())

@Serializable
enum class ErrorAction {
    @SerialName("none") NONE,
    @SerialName("login") LOGIN,
    @SerialName("proxy") PROXY,
    @SerialName("companion") COMPANION,
    @SerialName("retry") RETRY,
}

/** `startCore` input (contract §3). */
@Serializable
data class CoreStartConfig(
    val deviceId: String,
    val deviceName: String,
    val appVersion: String,
    val systemProxy: String = "",
    val enableRemoteWeb: Boolean = true,
    val apiPort: Int = 0,
    val remotePort: Int = 0,
)

/** `startCore` output (contract §3). */
@Serializable
data class CoreEndpoint(
    val apiBaseUrl: String = "",
    val mediaBaseUrl: String = "",
    val remoteWebUrl: String = "",
    val token: String = "",
    val error: String = "",
)
