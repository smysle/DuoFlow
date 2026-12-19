import Foundation

// MARK: - Dynamic Mode Identifier

/// Wire mode identifier matching `internal/core/model.go` `Mode`.
/// Uses a struct wrapper so both built-in modes and dynamic runtime plugins decode cleanly.
public struct CoreMode: Hashable, Codable, Identifiable, Sendable {
    public let id: String

    public init(_ id: String) {
        self.id = id
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.id = try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }

    public static let tvbox = CoreMode("tvbox")
    public static let bili = CoreMode("bili")
    public static let hongguo = CoreMode("hongguo")
    public static let renren = CoreMode("renren")
    public static let youtube = CoreMode("youtube")
    public static let douyin = CoreMode("douyin")
    public static let tiktok = CoreMode("tiktok")
    public static let live = CoreMode("live")
    public static let fanqie = CoreMode("fanqie")
    public static let weread = CoreMode("weread")
    public static let ximalaya = CoreMode("ximalaya")
    public static let radio = CoreMode("radio")
    public static let dongpian = CoreMode("dongpian")

    public static let allBuiltins: [CoreMode] = [
        .tvbox, .bili, .hongguo, .renren, .youtube,
        .douyin, .tiktok, .live, .fanqie, .ximalaya, .weread, .dongpian,
    ]

    public var fallbackLabel: String {
        switch id {
        case "tvbox": return "影视"
        case "bili": return "哔哩哔哩"
        case "hongguo": return "红果短剧"
        case "renren": return "人人视频"
        case "youtube": return "YouTube"
        case "douyin": return "抖音"
        case "tiktok": return "TikTok"
        case "live": return "聚合直播"
        case "fanqie": return "番茄小说"
        case "weread": return "微信读书"
        case "ximalaya": return "喜马拉雅"
        case "radio": return "网络电台"
        case "dongpian": return "懂片帝"
        default: return id
        }
    }

    public var isShortFeedDefault: Bool {
        id == "douyin" || id == "tiktok" || id == "hongguo"
    }

    // 旧内核将同一入口标为 grid，新内核将推荐海报独立到 discover。
    func isHongguoDramaFeed(channelId: String?) -> Bool {
        self == .hongguo && channelId == "recommend"
    }

    public var isAudioMode: Bool {
        id == "ximalaya" || id == "radio"
    }

    public func isAudioMode(modeInfos: [ModeInfo]) -> Bool {
        if isAudioMode { return true }
        guard !isReaderMode else { return false }
        guard let info = modeInfos.first(where: { $0.id == self }) else { return false }
        if info.hasCapability("audio") { return true }
        if info.hasCapability("reader") { return false }
        let group = info.group
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return group == "read_listen"
    }

    public var isReaderMode: Bool {
        self == .fanqie || self == .weread
    }

    public var isBuiltinMode: Bool {
        Self.allBuiltins.contains(self)
    }

    /// True when a card in this mode should route to the vertical `ShortFeedStage` player:
    /// - Built-in vertical short-video / short-drama modes (`.douyin`, `.tiktok`, `.hongguo`) when `card.isVertical`
    /// - Dynamic or built-in plugin vertical dramas (e.g. `dongpian` `short_drama`, or plugins with `isVertical`)
    /// Never routes live rooms, books, audio modes, folders, or unreleased reservations to `ShortFeedStage`.
    public func supportsVerticalShortStage(card: MediaCard, modeInfo: ModeInfo? = nil) -> Bool {
        let isDynamicAudio = modeInfo?.hasCapability("audio") == true
            || modeInfo?.group.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "read_listen"
        guard card.isShortFeedCandidate, modeInfo?.hasCapability("reader") != true,
              !isReaderMode, !isAudioMode, !isDynamicAudio else {
            return false
        }
        if isShortFeedDefault {
            return card.isVertical
        }
        if (modeInfo?.isPlugin == true) || (modeInfo?.isVertical == true) || !isBuiltinMode {
            return card.isVertical || (modeInfo?.isVertical == true)
        }
        if id == "dongpian" {
            return card.isVertical
        }
        return false
    }
}

// MARK: - AnyCodableValue for arbitrary JSON `extra` maps

public enum AnyCodableValue: Hashable, Codable, Sendable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([AnyCodableValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: AnyCodableValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return Int(clamping: i)
        case .double(let d): return Int(exactly: d.rounded(.towardZero))
        case .string(let s): return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s):
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        default: return nil
        }
    }

    public var stringArrayValue: [String]? {
        guard case .array(let items) = self else { return nil }
        return items
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Core Lifecycle DTOs

public struct CoreStartConfig: Codable, Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var appVersion: String
    public var systemProxy: String
    public var enableRemoteWeb: Bool
    public var apiPort: Int
    public var remotePort: Int
    public var supportsAV1: Bool

    public init(
        deviceId: String,
        deviceName: String,
        appVersion: String,
        systemProxy: String = "",
        enableRemoteWeb: Bool = false,
        apiPort: Int = 0,
        remotePort: Int = 0,
        supportsAV1: Bool = false
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.systemProxy = systemProxy
        self.enableRemoteWeb = enableRemoteWeb
        self.apiPort = apiPort
        self.remotePort = remotePort
        self.supportsAV1 = supportsAV1
    }

    enum CodingKeys: String, CodingKey {
        case deviceId, deviceName, appVersion, systemProxy, enableRemoteWeb, apiPort, remotePort, supportsAV1
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        systemProxy = try c.decodeIfPresent(String.self, forKey: .systemProxy) ?? ""
        enableRemoteWeb = try c.decodeIfPresent(Bool.self, forKey: .enableRemoteWeb) ?? false
        apiPort = try c.decodeIfPresent(Int.self, forKey: .apiPort) ?? 0
        remotePort = try c.decodeIfPresent(Int.self, forKey: .remotePort) ?? 0
        supportsAV1 = try c.decodeIfPresent(Bool.self, forKey: .supportsAV1) ?? false
    }
}

public struct CoreEndpoint: Codable, Equatable, Sendable {
    public var apiBaseUrl: String
    public var mediaBaseUrl: String
    public var remoteWebUrl: String
    public var token: String
    public var error: String
    public var portsChanged: Bool
    public var sessionsInvalidated: Bool

    public init(
        apiBaseUrl: String = "",
        mediaBaseUrl: String = "",
        remoteWebUrl: String = "",
        token: String = "",
        error: String = "",
        portsChanged: Bool = false,
        sessionsInvalidated: Bool = false
    ) {
        self.apiBaseUrl = apiBaseUrl
        self.mediaBaseUrl = mediaBaseUrl
        self.remoteWebUrl = remoteWebUrl
        self.token = token
        self.error = error
        self.portsChanged = portsChanged
        self.sessionsInvalidated = sessionsInvalidated
    }

    enum CodingKeys: String, CodingKey {
        case apiBaseUrl, mediaBaseUrl, remoteWebUrl, token, error, portsChanged, sessionsInvalidated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apiBaseUrl = try c.decodeIfPresent(String.self, forKey: .apiBaseUrl) ?? ""
        mediaBaseUrl = try c.decodeIfPresent(String.self, forKey: .mediaBaseUrl) ?? ""
        remoteWebUrl = try c.decodeIfPresent(String.self, forKey: .remoteWebUrl) ?? ""
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        portsChanged = try c.decodeIfPresent(Bool.self, forKey: .portsChanged) ?? false
        sessionsInvalidated = try c.decodeIfPresent(Bool.self, forKey: .sessionsInvalidated) ?? false
    }
}

// MARK: - Error Envelope

public enum ErrorAction: String, Codable, Sendable {
    case none
    case login
    case proxy
    case companion
    case retry
}

public struct ErrorDetail: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
    public var action: ErrorAction

    public init(code: String = "", message: String = "", action: ErrorAction = .none) {
        self.code = code
        self.message = message
        self.action = action
    }

    enum CodingKeys: String, CodingKey { case code, message, action }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        action = (try? c.decodeIfPresent(ErrorAction.self, forKey: .action)) ?? .none
    }
}

public struct ErrorBody: Codable, Equatable, Sendable {
    public var error: ErrorDetail

    public init(error: ErrorDetail = ErrorDetail()) {
        self.error = error
    }
}

public struct CoreAPIError: LocalizedError, Equatable, Sendable {
    public let status: Int
    public let detail: ErrorDetail

    public init(status: Int, detail: ErrorDetail) {
        self.status = status
        self.detail = detail
    }

    public var errorDescription: String? {
        detail.message.isEmpty ? "HTTP \(status)" : detail.message
    }
}

// MARK: - Modes, Channels, Feeds & Details

public struct ModeInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: CoreMode
    public var name: String
    public var label: String
    public var group: String
    public var accentColor: String
    public var isVertical: Bool
    public var ready: Bool
    public var signedIn: Bool
    public var needsLogin: Bool
    public var needsProxy: Bool
    public var capabilities: [String]
    public var iconUrl: String
    public var isPlugin: Bool
    public var layout: String

    func hasCapability(_ name: String) -> Bool {
        capabilities.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame }
    }

    public init(
        id: CoreMode,
        name: String = "",
        label: String = "",
        group: String = "",
        accentColor: String = "#FE2C55",
        isVertical: Bool = false,
        ready: Bool = true,
        signedIn: Bool = false,
        needsLogin: Bool = false,
        needsProxy: Bool = false,
        capabilities: [String] = [],
        iconUrl: String = "",
        isPlugin: Bool = false,
        layout: String = ""
    ) {
        self.id = id
        self.name = name
        self.label = label.isEmpty ? id.fallbackLabel : label
        self.group = group
        self.accentColor = accentColor
        self.isVertical = isVertical
        self.ready = ready
        self.signedIn = signedIn
        self.needsLogin = needsLogin
        self.needsProxy = needsProxy
        self.capabilities = capabilities
        self.iconUrl = iconUrl
        self.isPlugin = isPlugin
        self.layout = layout
    }

    enum CodingKeys: String, CodingKey {
        case id, name, label, group, accentColor, isVertical, ready, signedIn, needsLogin, needsProxy, capabilities, iconUrl, isPlugin, layout
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(CoreMode.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id.fallbackLabel
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        accentColor = try c.decodeIfPresent(String.self, forKey: .accentColor) ?? "#FE2C55"
        isVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? false
        needsLogin = try c.decodeIfPresent(Bool.self, forKey: .needsLogin) ?? false
        needsProxy = try c.decodeIfPresent(Bool.self, forKey: .needsProxy) ?? false
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        iconUrl = try c.decodeIfPresent(String.self, forKey: .iconUrl) ?? ""
        isPlugin = try c.decodeIfPresent(Bool.self, forKey: .isPlugin) ?? false
        layout = try c.decodeIfPresent(String.self, forKey: .layout) ?? ""
    }
}

public struct ModesResponse: Codable, Sendable {
    public var modes: [ModeInfo]
    public init(modes: [ModeInfo] = []) { self.modes = modes }
    enum CodingKeys: String, CodingKey { case modes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modes = try c.decodeIfPresent([ModeInfo].self, forKey: .modes) ?? []
    }
}

public struct ChannelTab: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var kind: String // shelves | grid | short_feed | live | mine | sources | disk

    public init(id: String, title: String, kind: String = "grid") {
        self.id = id
        self.title = title
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey { case id, title, kind }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? id
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "grid"
    }
}

public struct ChannelsResponse: Codable, Sendable {
    public var channels: [ChannelTab]
    public init(channels: [ChannelTab] = []) { self.channels = channels }
    enum CodingKeys: String, CodingKey { case channels }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channels = try c.decodeIfPresent([ChannelTab].self, forKey: .channels) ?? []
    }
}

public struct FilterOption: Codable, Equatable, Hashable, Sendable {
    public var value: String
    public var label: String

    public init(value: String = "", label: String = "") {
        self.value = value
        self.label = label.isEmpty ? value : label
    }

    enum CodingKeys: String, CodingKey { case value, label }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        let rawLabel = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        label = rawLabel.isEmpty ? value : rawLabel
    }
}

public struct FilterGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: String { key }
    public var key: String
    public var label: String
    public var options: [FilterOption]

    public init(key: String, label: String, options: [FilterOption] = []) {
        self.key = key
        self.label = label
        self.options = options
    }

    enum CodingKeys: String, CodingKey { case key, label, options }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? key
        options = try c.decodeIfPresent([FilterOption].self, forKey: .options) ?? []
    }
}

public struct MediaCard: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var source: CoreMode
    public var id: String
    public var title: String
    public var subtitle: String
    public var author: String
    public var authorId: String
    public var cover: String
    public var coverFormat: String
    public var aspect: String
    public var badge: String
    public var score: String
    public var durationSec: Int
    public var progressSec: Int
    public var episode: Int
    public var totalEpisodes: Int
    public var ref: Int64
    public var isLive: Bool
    public var isVertical: Bool
    public var watchedAt: String?
    public var extra: [String: AnyCodableValue]

    public var uniqueKey: String { "\(source.id)::\(id)::\(episode)" }
    public var episodeIndex: Int { max(0, episode - 1) }

    /// True when this card represents a browseable TVBox folder (`extra["folder"] == true`).
    public var isFolder: Bool {
        extra["folder"]?.boolValue == true
    }

    /// True when this card represents a Douyin collected mix (`mix:...`) or Bilibili collection/subscribed folder (`ugc_season:...` / `fav_folder:...`).
    public var isCollection: Bool {
        (source == .douyin && id.hasPrefix("mix:"))
            || (source == .bili && (id.hasPrefix("ugc_season:") || id.hasPrefix("fav_folder:")))
    }

    /// True when this Douyin card is eligible for the "不感兴趣" action.
    public var isDouyinDislikeEligible: Bool {
        source == .douyin
            && !id.isEmpty
            && !isLive
            && !isCollection
            && !isUserCard
            && !isFolder
            && !isReservationOnly
            && !isDynamicPostCard
            && !isRadioCard
    }

    /// True when this card is an unreleased Hongguo reservation item (`extra["reservationOnly"] == true`).
    public var isReservationOnly: Bool {
        extra["reservationOnly"]?.boolValue == true
    }

    /// True when this card came from Hongguo's 我的预约 tab (已上线 or 待上线).
    public var isHongguoReservation: Bool {
        source == .hongguo && extra["isReservation"]?.boolValue == true
    }

    /// True when a Hongguo reservation card belongs to the 已上线 list.
    public var hongguoReservationOnline: Bool {
        extra["reservationOnline"]?.boolValue == true
    }

    /// Hongguo `UserSubscribeItem.item_id` used for deleting a reservation, falling back to card id.
    public var hongguoSubscribeItemId: String {
        if let raw = extra["subscribeItemId"]?.stringValue, !raw.isEmpty {
            return raw
        }
        return id.hasPrefix("reservation:") ? String(id.dropFirst("reservation:".count)) : id
    }

    /// True when this card represents a creator/user search result (`extra["kind"] == "user"` or `"user:..."`).
    public var isUserCard: Bool {
        extra["kind"]?.stringValue == "user" || id.hasPrefix("user:")
    }

    /// Canonical creator identifier (`authorId`, or the suffix after `"user:"` on `id`).
    public var creatorAuthorId: String {
        let trimmedAuthor = authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthor.isEmpty {
            return trimmedAuthor
        }
        if id.hasPrefix("user:") {
            return String(id.dropFirst("user:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    /// True when tapping this user card can open a native creator profile (`author:<id>` feed).
    public var supportsCreatorProfile: Bool {
        isUserCard && !creatorAuthorId.isEmpty && (source == .douyin || !source.isBuiltinMode)
    }

    var creatorChannelId: String {
        let key = "author:\(creatorAuthorId)"
        guard !source.isBuiltinMode, let token = extra["authorToken"]?.stringValue,
              !token.isEmpty else { return key }
        return key + ":" + token
    }

    /// True when this card represents a non-video Bilibili dynamic post (word / draw / forward)
    /// carried in `extra` that should open the rich post viewer rather than a video detail screen.
    public var isDynamicPostCard: Bool {
        extra["kind"]?.stringValue == "dynamic" || id.hasPrefix("dyn:")
    }

    /// Parsed Bilibili dynamic post payload when `isDynamicPostCard` is true.
    public var biliDynamicPost: BiliDynamicPost? {
        guard isDynamicPostCard else { return nil }
        return BiliDynamicPost(card: self)
    }

    private var contentKind: String? {
        extra["contentKind"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public var isRadioCard: Bool { source == .radio || contentKind == "radio" }

    var isGalleryCard: Bool { contentKind == "gallery" }

    func isBook(in modes: [ModeInfo] = []) -> Bool {
        if source.isReaderMode || contentKind == "book" { return true }
        guard let info = modes.first(where: { $0.id == source }) else { return false }
        return info.hasCapability("reader") && !info.hasCapability("audio")
    }

    var isShortFeedCandidate: Bool {
        !isLive && !isCollection && !isReservationOnly && !isFolder && !isUserCard
            && !isDynamicPostCard && !isGalleryCard && !isRadioCard && !isBook()
    }

    /// True when this card refers to a standalone audio file (e.g. OpenList/WebDAV remote disk audio).
    public var isAudioFile: Bool {
        Self.hasAudioFileExtension(id) || Self.hasAudioFileExtension(title)
    }

    public static let audioFileExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus",
        "wma", "aiff", "aif", "alac", "ape", "mka", "caf",
    ]

    public static func hasAudioFileExtension(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let withoutQuery = trimmed.split(separator: "?", maxSplits: 1).first
            .flatMap { $0.split(separator: "#", maxSplits: 1).first }
            .map(String.init) ?? trimmed
        let lastComponent = withoutQuery.split(separator: "/").last.map(String.init) ?? withoutQuery
        guard let dotIndex = lastComponent.lastIndex(of: "."),
              dotIndex != lastComponent.startIndex else {
            return false
        }
        let ext = lastComponent[lastComponent.index(after: dotIndex)...].lowercased()
        return audioFileExtensions.contains(ext)
    }

    public static func aspectRatio(for aspect: String, isVertical: Bool = false) -> CGFloat {
        switch aspect {
        case "1:1": return 1.0
        case "16:9": return 16.0 / 9.0
        case "2:3": return 2.0 / 3.0
        case "3:4": return 3.0 / 4.0
        case "9:16": return 9.0 / 16.0
        default: return isVertical ? (9.0 / 16.0) : (16.0 / 9.0)
        }
    }

    public var aspectRatioValue: CGFloat {
        Self.aspectRatio(for: aspect, isVertical: isVertical)
    }

    public init(
        source: CoreMode,
        id: String,
        title: String = "",
        subtitle: String = "",
        author: String = "",
        authorId: String = "",
        cover: String = "",
        coverFormat: String = "",
        aspect: String = "16:9",
        badge: String = "",
        score: String = "",
        durationSec: Int = 0,
        progressSec: Int = 0,
        episode: Int = 0,
        totalEpisodes: Int = 0,
        ref: Int64 = 0,
        isLive: Bool = false,
        isVertical: Bool = false,
        watchedAt: String? = nil,
        extra: [String: AnyCodableValue] = [:]
    ) {
        self.source = source
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.author = author
        self.authorId = authorId
        self.cover = cover
        self.coverFormat = coverFormat
        self.aspect = aspect
        self.badge = badge
        self.score = score
        self.durationSec = durationSec
        self.progressSec = progressSec
        self.episode = episode
        self.totalEpisodes = totalEpisodes
        self.ref = ref
        self.isLive = isLive
        self.isVertical = isVertical
        self.watchedAt = watchedAt
        self.extra = extra
    }

    enum CodingKeys: String, CodingKey {
        case source, id, title, subtitle, author, authorId, cover, coverFormat, aspect, badge, score
        case durationSec, progressSec, episode, totalEpisodes, ref, isLive, isVertical, watchedAt, extra
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(CoreMode.self, forKey: .source) ?? CoreMode("")
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        authorId = try c.decodeIfPresent(String.self, forKey: .authorId) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        coverFormat = try c.decodeIfPresent(String.self, forKey: .coverFormat) ?? ""
        let decodedIsVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        isVertical = decodedIsVertical
        aspect = try c.decodeIfPresent(String.self, forKey: .aspect) ?? (decodedIsVertical ? "9:16" : "16:9")
        badge = try c.decodeIfPresent(String.self, forKey: .badge) ?? ""
        score = try c.decodeIfPresent(String.self, forKey: .score) ?? ""
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        progressSec = try c.decodeIfPresent(Int.self, forKey: .progressSec) ?? 0
        episode = try c.decodeIfPresent(Int.self, forKey: .episode) ?? 0
        totalEpisodes = try c.decodeIfPresent(Int.self, forKey: .totalEpisodes) ?? 0
        ref = try c.decodeIfPresent(Int64.self, forKey: .ref) ?? 0
        isLive = try c.decodeIfPresent(Bool.self, forKey: .isLive) ?? false
        watchedAt = try c.decodeIfPresent(String.self, forKey: .watchedAt)
        extra = try c.decodeIfPresent([String: AnyCodableValue].self, forKey: .extra) ?? [:]
    }
}

/// Parsed rich content of a Bilibili non-video dynamic post carried in `MediaCard.extra`
/// (word / draw / forward), aligned with `internal/core/mode_bili.go` `dynamicPostCard`.
public struct BiliDynamicPost: Equatable, Hashable, Sendable {
    public let dynamicId: String
    public let dynamicType: String
    public let author: String
    public let authorId: String
    public let authorAvatar: String
    public let pubTime: String
    public let postTitle: String
    public let text: String
    public let topic: String
    public let images: [String]
    public let forwardText: String
    public let origAuthor: String
    public let origAuthorId: String
    public let origAuthorAvatar: String
    public let origTitle: String
    public let origText: String
    public let origImages: [String]
    public let origBvid: String
    public let origCover: String
    public let link: String

    public init(card: MediaCard) {
        let ex = card.extra
        func trimmedField(_ key: String) -> String {
            ex[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        let rawDynamicType = trimmedField("dynamicType")
        let rawImages = ex["images"]?.stringArrayValue ?? []
        let coverTrimmed = card.cover.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedImages: [String] = {
            if !rawImages.isEmpty { return rawImages }
            if rawDynamicType != "forward", !coverTrimmed.isEmpty { return [coverTrimmed] }
            return []
        }()
        let resolvedType = rawDynamicType.isEmpty ? (resolvedImages.isEmpty ? "word" : "draw") : rawDynamicType
        let rawText = trimmedField("text")
        let rawAuthor = card.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSubtitle = card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTime: String = {
            if !rawAuthor.isEmpty {
                let authorPrefix = "\(rawAuthor) · "
                if rawSubtitle.hasPrefix(authorPrefix) {
                    return String(rawSubtitle.dropFirst(authorPrefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if rawSubtitle == rawAuthor {
                    return ""
                }
            }
            if let range = rawSubtitle.range(of: " · ", options: .backwards) {
                return String(rawSubtitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return rawSubtitle
        }()
        let rawDynamicId = trimmedField("dynamicId")
        let fallbackId = card.id.hasPrefix("dyn:") ? String(card.id.dropFirst("dyn:".count)) : card.id

        self.dynamicId = rawDynamicId.isEmpty ? fallbackId : rawDynamicId
        self.dynamicType = resolvedType
        self.author = rawAuthor
        self.authorId = card.authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorAvatar = trimmedField("authorAvatar")
        let rawPubTime = trimmedField("pubTime")
        self.pubTime = rawPubTime.isEmpty ? fallbackTime : rawPubTime
        self.postTitle = trimmedField("postTitle")
        self.text = resolvedType == "forward"
            ? rawText
            : (rawText.isEmpty ? card.title.trimmingCharacters(in: .whitespacesAndNewlines) : rawText)
        self.topic = trimmedField("topic")
        self.images = resolvedImages
        self.forwardText = trimmedField("forwardText")
        self.origAuthor = trimmedField("origAuthor")
        self.origAuthorId = trimmedField("origAuthorId")
        self.origAuthorAvatar = trimmedField("origAuthorAvatar")
        self.origTitle = trimmedField("origTitle")
        self.origText = trimmedField("origText")
        self.origImages = ex["origImages"]?.stringArrayValue ?? []
        self.origBvid = trimmedField("origBvid")
        self.origCover = trimmedField("origCover")
        self.link = trimmedField("link")
    }

    public var isForward: Bool {
        dynamicType == "forward"
    }

    public var allImages: [String] {
        if origImages.isEmpty { return images }
        if images.isEmpty { return origImages }
        var seen = Set<String>()
        var combined: [String] = []
        combined.reserveCapacity(images.count + origImages.count)
        for url in images + origImages {
            if seen.insert(url).inserted {
                combined.append(url)
            }
        }
        return combined
    }

    public var kindLabel: String {
        if isForward && !allImages.isEmpty { return "转发图文" }
        if isForward { return "转发动态" }
        if !allImages.isEmpty { return "图文动态" }
        return "文字动态"
    }

    public var hasQuotedOriginal: Bool {
        isForward && (!origAuthor.isEmpty || !origTitle.isEmpty || !origText.isEmpty || !origImages.isEmpty || !origBvid.isEmpty)
    }

    public var origVideoCard: MediaCard? {
        guard !origBvid.isEmpty else { return nil }
        return MediaCard(
            source: .bili,
            id: origBvid,
            title: origTitle.isEmpty ? "原视频" : origTitle,
            author: origAuthor,
            authorId: origAuthorId,
            cover: origCover,
            aspect: "16:9"
        )
    }

    public func cardPreviewText(fallbackTitle: String) -> String {
        if isForward {
            var parts: [String] = []
            if !forwardText.isEmpty {
                parts.append(forwardText)
            }
            let origSummary = origText.isEmpty ? origTitle : origText
            if !origSummary.isEmpty {
                parts.append(origAuthor.isEmpty ? origSummary : "@\(origAuthor)：\(origSummary)")
            }
            if !parts.isEmpty {
                return parts.joined(separator: "\n")
            }
        }
        if !text.isEmpty { return text }
        if !postTitle.isEmpty { return postTitle }
        return fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct Shelf: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var aspect: String
    public var items: [MediaCard]
    public var hasMore: Bool
    public var cursor: String

    public init(id: String, title: String, aspect: String = "16:9", items: [MediaCard] = [], hasMore: Bool = false, cursor: String = "") {
        self.id = id; self.title = title; self.aspect = aspect; self.items = items; self.hasMore = hasMore; self.cursor = cursor
    }

    enum CodingKeys: String, CodingKey { case id, title, aspect, items, hasMore, cursor }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        aspect = try c.decodeIfPresent(String.self, forKey: .aspect) ?? "16:9"
        items = try c.decodeIfPresent([MediaCard].self, forKey: .items) ?? []
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor) ?? ""
    }
}

public struct FeedPage: Codable, Equatable, Sendable {
    public var hero: MediaCard?
    public var shelves: [Shelf]
    public var items: [MediaCard]
    public var filters: [FilterGroup]
    public var nextCursor: String
    public var hasMore: Bool

    public init(
        hero: MediaCard? = nil,
        shelves: [Shelf] = [],
        items: [MediaCard] = [],
        filters: [FilterGroup] = [],
        nextCursor: String = "",
        hasMore: Bool = false
    ) {
        self.hero = hero; self.shelves = shelves; self.items = items
        self.filters = filters; self.nextCursor = nextCursor; self.hasMore = hasMore
    }

    enum CodingKeys: String, CodingKey { case hero, shelves, items, filters, nextCursor, hasMore }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hero = try c.decodeIfPresent(MediaCard.self, forKey: .hero)
        shelves = try c.decodeIfPresent([Shelf].self, forKey: .shelves) ?? []
        items = try c.decodeIfPresent([MediaCard].self, forKey: .items) ?? []
        filters = try c.decodeIfPresent([FilterGroup].self, forKey: .filters) ?? []
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor) ?? ""
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }
}

public struct Episode: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var index: Int
    public var id: String
    public var title: String
    public var ref: Int64
    public var durationSec: Int
    public var url: String
    public var extra: [String: AnyCodableValue]

    public init(index: Int, id: String, title: String = "", ref: Int64 = 0, durationSec: Int = 0, url: String = "", extra: [String: AnyCodableValue] = [:]) {
        self.index = index; self.id = id; self.title = title; self.ref = ref
        self.durationSec = durationSec; self.url = url; self.extra = extra
    }

    enum CodingKeys: String, CodingKey { case index, id, title, ref, durationSec, url, extra }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? String(index)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        ref = try c.decodeIfPresent(Int64.self, forKey: .ref) ?? 0
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        extra = try c.decodeIfPresent([String: AnyCodableValue].self, forKey: .extra) ?? [:]
    }
}

public struct Route: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var episodes: [Episode]

    public init(id: String, name: String, episodes: [Episode] = []) {
        self.id = id; self.name = name; self.episodes = episodes
    }

    enum CodingKeys: String, CodingKey { case id, name, episodes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        episodes = try c.decodeIfPresent([Episode].self, forKey: .episodes) ?? []
    }
}

public struct Detail: Codable, Equatable, Sendable {
    /// 插件图文的文字已在 description 中，只保留按顺序展示的图片地址。
    public struct PostBody: Codable, Equatable, Sendable {
        public let images: [String]

        public init(images: [String] = []) {
            self.images = images.compactMap {
                let url = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return url.isEmpty ? nil : url
            }
        }

        enum CodingKeys: String, CodingKey { case images }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(images: try c.decodeIfPresent([String].self, forKey: .images) ?? [])
        }
    }

    public var card: MediaCard
    public var description: String
    public var postBody: PostBody?
    public var tags: [String]
    public var year: String
    public var area: String
    public var actors: [String]
    public var routes: [Route]
    public var resumeRouteId: String
    public var resumeEpisodeIndex: Int
    public var resumePositionSec: Int
    public var related: [MediaCard]
    public var canCollect: Bool
    public var collected: Bool
    public var canFollow: Bool
    public var followed: Bool

    // 插件也可只返回图片，不显式标注 gallery。B 站动态沿用原有阅读入口。
    public var isGallery: Bool {
        card.isGalleryCard || (card.source != .bili && postBody?.images.isEmpty == false)
    }

    public init(
        card: MediaCard = MediaCard(source: CoreMode(""), id: ""),
        description: String = "",
        postBody: PostBody? = nil,
        tags: [String] = [],
        year: String = "",
        area: String = "",
        actors: [String] = [],
        routes: [Route] = [],
        resumeRouteId: String = "",
        resumeEpisodeIndex: Int = 0,
        resumePositionSec: Int = 0,
        related: [MediaCard] = [],
        canCollect: Bool = false,
        collected: Bool = false,
        canFollow: Bool = false,
        followed: Bool = false
    ) {
        self.card = card
        self.description = description
        self.postBody = postBody
        self.tags = tags
        self.year = year
        self.area = area
        self.actors = actors
        self.routes = routes
        self.resumeRouteId = resumeRouteId
        self.resumeEpisodeIndex = resumeEpisodeIndex
        self.resumePositionSec = resumePositionSec
        self.related = related
        self.canCollect = canCollect
        self.collected = collected
        self.canFollow = canFollow
        self.followed = followed
    }

    enum CodingKeys: String, CodingKey {
        case card, description, postBody, tags, year, area, actors, routes
        case resumeRouteId, resumeEpisodeIndex, resumePositionSec, related
        case canCollect, collected, canFollow, followed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        card = (try? c.decodeIfPresent(MediaCard.self, forKey: .card)) ?? MediaCard(source: CoreMode(""), id: "")
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        postBody = try c.decodeIfPresent(PostBody.self, forKey: .postBody)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        year = try c.decodeIfPresent(String.self, forKey: .year) ?? ""
        area = try c.decodeIfPresent(String.self, forKey: .area) ?? ""
        actors = try c.decodeIfPresent([String].self, forKey: .actors) ?? []
        routes = try c.decodeIfPresent([Route].self, forKey: .routes) ?? []
        resumeRouteId = try c.decodeIfPresent(String.self, forKey: .resumeRouteId) ?? ""
        resumeEpisodeIndex = try c.decodeIfPresent(Int.self, forKey: .resumeEpisodeIndex) ?? 0
        resumePositionSec = try c.decodeIfPresent(Int.self, forKey: .resumePositionSec) ?? 0
        related = try c.decodeIfPresent([MediaCard].self, forKey: .related) ?? []
        canCollect = try c.decodeIfPresent(Bool.self, forKey: .canCollect) ?? false
        collected = try c.decodeIfPresent(Bool.self, forKey: .collected) ?? false
        canFollow = try c.decodeIfPresent(Bool.self, forKey: .canFollow) ?? false
        followed = try c.decodeIfPresent(Bool.self, forKey: .followed) ?? false
    }
}

public struct Comment: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var author: String
    public var avatar: String
    public var text: String
    public var timeText: String
    public var likeCount: Int64
    public var replyCount: Int64
    public var replyCursor = ""
    public var images: [String] = []
    public var liked = false
    public var replyTo: String = ""
    public var location: String = ""
    public var replies: [Comment] = []

    func matches(_ query: String) -> Bool {
        query.isEmpty || [text, author, replyTo].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    public init(id: String, author: String = "", avatar: String = "", text: String = "", timeText: String = "", likeCount: Int64 = 0, replyCount: Int64 = 0) {
        self.id = id; self.author = author; self.avatar = avatar; self.text = text
        self.timeText = timeText; self.likeCount = likeCount; self.replyCount = replyCount
    }

    enum CodingKeys: String, CodingKey {
        case id, author, avatar, text, timeText, likeCount, liked, replyCount, replyCursor, replyTo, location, replies, images
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        timeText = try c.decodeIfPresent(String.self, forKey: .timeText) ?? ""
        likeCount = try c.decodeIfPresent(Int64.self, forKey: .likeCount) ?? 0
        replyCount = try c.decodeIfPresent(Int64.self, forKey: .replyCount) ?? 0
        replyCursor = try c.decodeIfPresent(String.self, forKey: .replyCursor) ?? ""
        images = try c.decodeIfPresent([String].self, forKey: .images)?.filter { !$0.isEmpty } ?? []
        liked = try c.decodeIfPresent(Bool.self, forKey: .liked) ?? false
        replyTo = try c.decodeIfPresent(String.self, forKey: .replyTo) ?? ""
        location = try c.decodeIfPresent(String.self, forKey: .location) ?? ""
        replies = try c.decodeIfPresent([Comment].self, forKey: .replies) ?? []
    }
}

public struct CommentPage: Codable, Equatable, Sendable {
    public var canPost = false
    public var total: Int64 = 0
    public var items: [Comment]
    public var nextCursor: String
    public var hasMore: Bool

    public init(items: [Comment] = [], nextCursor: String = "", hasMore: Bool = false) {
        self.items = items; self.nextCursor = nextCursor; self.hasMore = hasMore
    }

    enum CodingKeys: String, CodingKey { case items, nextCursor, hasMore, canPost, total }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canPost = try c.decodeIfPresent(Bool.self, forKey: .canPost) ?? false
        total = try c.decodeIfPresent(Int64.self, forKey: .total) ?? 0
        items = try c.decodeIfPresent([Comment].self, forKey: .items) ?? []
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor) ?? ""
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }
}

// MARK: - Playback DTOs

public struct PlayRequest: Codable, Equatable, Sendable {
    public var source: CoreMode
    public var id: String
    public var routeId: String
    public var episodeIndex: Int
    public var episodeId: String
    public var quality: String
    public var extra: [String: AnyCodableValue]
    public var keepLive: Bool?

    public init(
        source: CoreMode,
        id: String,
        routeId: String = "",
        episodeIndex: Int = 0,
        episodeId: String = "",
        quality: String = "",
        extra: [String: AnyCodableValue] = [:],
        keepLive: Bool? = nil
    ) {
        self.source = source
        self.id = id
        self.keepLive = keepLive
        self.routeId = routeId
        self.episodeIndex = episodeIndex
        self.episodeId = episodeId
        self.quality = quality
        self.extra = extra
    }
}

public struct Quality: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var active: Bool

    public init(id: String = "", label: String = "", active: Bool = false) {
        self.id = id
        self.label = label.isEmpty ? id : label
        self.active = active
    }

    enum CodingKeys: String, CodingKey { case id, label, active }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        let rawLabel = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        label = rawLabel.isEmpty ? id : rawLabel
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
    }
}

public struct RouteRef: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var active: Bool

    public init(id: String = "", name: String = "", active: Bool = false) {
        self.id = id
        self.name = name.isEmpty ? id : name
        self.active = active
    }

    enum CodingKeys: String, CodingKey { case id, name, active }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        name = rawName.isEmpty ? id : rawName
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
    }
}

public struct SubtitleTrack: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var lang: String
    public var url: String
    public var format: String
    public var bilingual: Bool

    public init(id: String, label: String = "", lang: String = "", url: String = "", format: String = "vtt", bilingual: Bool = false) {
        self.id = id; self.label = label; self.lang = lang; self.url = url; self.format = format; self.bilingual = bilingual
    }

    enum CodingKeys: String, CodingKey { case id, label, lang, url, format, bilingual }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        lang = try c.decodeIfPresent(String.self, forKey: .lang) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? "vtt"
        bilingual = try c.decodeIfPresent(Bool.self, forKey: .bilingual) ?? false
    }
}

public struct DanmakuInfo: Codable, Equatable, Sendable {
    public var supported: Bool
    public var mode: String // vod | live
    public var endpoint: String
    public var wsEndpoint: String

    public init(supported: Bool = false, mode: String = "", endpoint: String = "", wsEndpoint: String = "") {
        self.supported = supported; self.mode = mode; self.endpoint = endpoint; self.wsEndpoint = wsEndpoint
    }

    enum CodingKeys: String, CodingKey { case supported, mode, endpoint, wsEndpoint }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? ""
        wsEndpoint = try c.decodeIfPresent(String.self, forKey: .wsEndpoint) ?? ""
    }
}

public struct PlayActions: Codable, Equatable, Sendable {
    public var canLike: Bool
    public var liked: Bool
    public var canCollect: Bool
    public var collected: Bool
    public var canFollow: Bool
    public var followed: Bool
    public var likeCount: Int64
    public var favoriteCount: Int64
    public var commentCount: Int64

    public init(
        canLike: Bool = false, liked: Bool = false,
        canCollect: Bool = false, collected: Bool = false,
        canFollow: Bool = false, followed: Bool = false,
        likeCount: Int64 = 0, favoriteCount: Int64 = 0, commentCount: Int64 = 0
    ) {
        self.canLike = canLike; self.liked = liked
        self.canCollect = canCollect; self.collected = collected
        self.canFollow = canFollow; self.followed = followed
        self.likeCount = likeCount
        self.favoriteCount = favoriteCount
        self.commentCount = commentCount
    }

    enum CodingKeys: String, CodingKey {
        case canLike, liked, canCollect, collected, canFollow, followed, likeCount, favoriteCount, commentCount
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canLike = try c.decodeIfPresent(Bool.self, forKey: .canLike) ?? false
        liked = try c.decodeIfPresent(Bool.self, forKey: .liked) ?? false
        canCollect = try c.decodeIfPresent(Bool.self, forKey: .canCollect) ?? false
        collected = try c.decodeIfPresent(Bool.self, forKey: .collected) ?? false
        canFollow = try c.decodeIfPresent(Bool.self, forKey: .canFollow) ?? false
        followed = try c.decodeIfPresent(Bool.self, forKey: .followed) ?? false
        likeCount = try c.decodeIfPresent(Int64.self, forKey: .likeCount) ?? 0
        favoriteCount = try c.decodeIfPresent(Int64.self, forKey: .favoriteCount) ?? 0
        commentCount = try c.decodeIfPresent(Int64.self, forKey: .commentCount) ?? 0
    }
}

public struct DramaInfo: Codable, Equatable, Sendable {
    public let seasonNumber: Int?
    public let seasonCount: Int?
    public let score: String?

    var seasonLabel: String? {
        guard let seasonNumber, let seasonCount, seasonCount > 1, (1...seasonCount).contains(seasonNumber) else { return nil }
        return "第\(seasonNumber)/\(seasonCount)季"
    }
}

public struct PlaySession: Codable, Equatable, Sendable {
    public var sessionId: String
    public var source: CoreMode
    public var id: String
    public var title: String
    public var subtitle: String
    public var author: String
    public var authorId: String
    public var authorAvatar: String
    public var cover: String
    public var isLive: Bool
    public var isVertical: Bool
    public var aspectRatio: Double
    public var streamUrl: String
    public var streamType: String
    public var headers: [String: String]
    public var audioUrl: String
    public var volumeGain: Double
    public var durationSec: Int
    public var resumePositionSec: Int
    public var skipIntroSec: Int
    public var skipOutroSec: Int
    public var qualities: [Quality]
    public var routes: [RouteRef]
    public var episodes: [Episode]
    public var currentEpisodeIndex: Int
    public var subtitles: [SubtitleTrack]
    public var danmaku: DanmakuInfo
    public var actions: PlayActions
    public var nextCard: MediaCard?
    public var drama: DramaInfo?

    public init(
        sessionId: String = "",
        source: CoreMode,
        id: String,
        title: String = "",
        subtitle: String = "",
        author: String = "",
        authorId: String = "",
        authorAvatar: String = "",
        cover: String = "",
        isLive: Bool = false,
        isVertical: Bool = false,
        aspectRatio: Double = 0,
        streamUrl: String = "",
        streamType: String = "progressive",
        headers: [String: String] = [:],
        audioUrl: String = "",
        volumeGain: Double = 1.0,
        durationSec: Int = 0,
        resumePositionSec: Int = 0,
        skipIntroSec: Int = 0,
        skipOutroSec: Int = 0,
        qualities: [Quality] = [],
        routes: [RouteRef] = [],
        episodes: [Episode] = [],
        currentEpisodeIndex: Int = 0,
        subtitles: [SubtitleTrack] = [],
        danmaku: DanmakuInfo = DanmakuInfo(),
        actions: PlayActions = PlayActions(),
        nextCard: MediaCard? = nil,
        drama: DramaInfo? = nil
    ) {
        self.sessionId = sessionId; self.source = source; self.id = id
        self.title = title; self.subtitle = subtitle; self.author = author
        self.authorId = authorId; self.authorAvatar = authorAvatar; self.cover = cover
        self.isLive = isLive; self.isVertical = isVertical; self.aspectRatio = aspectRatio
        self.streamUrl = streamUrl; self.streamType = streamType; self.headers = headers
        self.audioUrl = audioUrl; self.volumeGain = volumeGain; self.durationSec = durationSec
        self.resumePositionSec = resumePositionSec; self.skipIntroSec = skipIntroSec
        self.skipOutroSec = skipOutroSec; self.qualities = qualities; self.routes = routes
        self.episodes = episodes; self.currentEpisodeIndex = currentEpisodeIndex
        self.subtitles = subtitles; self.danmaku = danmaku; self.actions = actions; self.nextCard = nextCard
        self.drama = drama
    }

    enum CodingKeys: String, CodingKey {
        case sessionId, source, id, title, subtitle, author, authorId, authorAvatar, cover, isLive, isVertical, aspectRatio
        case streamUrl, streamType, headers, audioUrl, volumeGain, durationSec, resumePositionSec
        case skipIntroSec, skipOutroSec, qualities, routes, episodes, currentEpisodeIndex
        case subtitles, danmaku, actions, nextCard, drama
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        source = try c.decode(CoreMode.self, forKey: .source)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        authorId = try c.decodeIfPresent(String.self, forKey: .authorId) ?? ""
        authorAvatar = try c.decodeIfPresent(String.self, forKey: .authorAvatar) ?? ""
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        isLive = try c.decodeIfPresent(Bool.self, forKey: .isLive) ?? false
        isVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        aspectRatio = try c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? 0
        streamUrl = try c.decodeIfPresent(String.self, forKey: .streamUrl) ?? ""
        streamType = try c.decodeIfPresent(String.self, forKey: .streamType) ?? "progressive"
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        audioUrl = try c.decodeIfPresent(String.self, forKey: .audioUrl) ?? ""
        let decodedGain = try c.decodeIfPresent(Double.self, forKey: .volumeGain) ?? 1.0
        volumeGain = decodedGain > 0 ? decodedGain : 1.0
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        resumePositionSec = try c.decodeIfPresent(Int.self, forKey: .resumePositionSec) ?? 0
        skipIntroSec = try c.decodeIfPresent(Int.self, forKey: .skipIntroSec) ?? 0
        skipOutroSec = try c.decodeIfPresent(Int.self, forKey: .skipOutroSec) ?? 0
        qualities = try c.decodeIfPresent([Quality].self, forKey: .qualities) ?? []
        routes = try c.decodeIfPresent([RouteRef].self, forKey: .routes) ?? []
        episodes = try c.decodeIfPresent([Episode].self, forKey: .episodes) ?? []
        currentEpisodeIndex = try c.decodeIfPresent(Int.self, forKey: .currentEpisodeIndex) ?? 0
        subtitles = try c.decodeIfPresent([SubtitleTrack].self, forKey: .subtitles) ?? []
        danmaku = try c.decodeIfPresent(DanmakuInfo.self, forKey: .danmaku) ?? DanmakuInfo()
        actions = try c.decodeIfPresent(PlayActions.self, forKey: .actions) ?? PlayActions()
        nextCard = try c.decodeIfPresent(MediaCard.self, forKey: .nextCard)
        drama = try c.decodeIfPresent(DramaInfo.self, forKey: .drama)
    }

    /// True when this session is a standalone Douyin short video (not live, not multi-episode, not a mix).
    public var isDouyinShortVideo: Bool {
        source == .douyin && !isLive && episodes.count <= 1 && !id.hasPrefix("mix:")
    }

    /// True when playing from a Douyin/Bilibili collection route (`id == "collection"` and active).
    public var isCollectionSession: Bool {
        routes.contains(where: { $0.id == "collection" && $0.active })
    }

    /// Optional Douyin mix route (`mix:...`) offered on single short-feed videos for opt-in binge playback.
    public var douyinMixRoute: RouteRef? {
        routes.first(where: { source == .douyin && $0.id.hasPrefix("mix:") })
    }

    /// Target video ID for comments and collection-item interactions (history uses the series ID while comments/actions target the active video).
    public var commentTargetId: String {
        if source == .bili || source == .douyin {
            let epId = episodes.first(where: { $0.index == currentEpisodeIndex })?.id ?? ""
            if source == .douyin && !epId.isEmpty {
                return epId
            }
            if epId.hasPrefix("ep") || epId.lowercased().hasPrefix("bv") {
                return epId
            }
        }
        return id
    }
}

public struct ProgressReport: Codable, Equatable, Sendable {
    public var sessionId: String
    public var source: CoreMode
    public var id: String
    public var episodeIndex: Int
    public var episodeId: String?
    public var ref: Int64
    public var positionSec: Int
    public var durationSec: Int
    public var finished: Bool
    public var flush: Bool
    public var card: MediaCard

    public init(
        sessionId: String, source: CoreMode, id: String, episodeIndex: Int,
        episodeId: String? = nil, ref: Int64, positionSec: Int, durationSec: Int, finished: Bool,
        flush: Bool = false, card: MediaCard
    ) {
        self.sessionId = sessionId; self.source = source; self.id = id
        self.episodeId = episodeId
        self.episodeIndex = episodeIndex; self.ref = ref; self.positionSec = positionSec
        self.durationSec = durationSec; self.finished = finished; self.flush = flush; self.card = card
    }

    enum CodingKeys: String, CodingKey {
        case sessionId, source, id, episodeIndex, episodeId, ref, positionSec, durationSec, finished, flush, card
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        source = try c.decode(CoreMode.self, forKey: .source)
        id = try c.decode(String.self, forKey: .id)
        episodeIndex = try c.decodeIfPresent(Int.self, forKey: .episodeIndex) ?? 0
        episodeId = try c.decodeIfPresent(String.self, forKey: .episodeId)
        ref = try c.decodeIfPresent(Int64.self, forKey: .ref) ?? 0
        positionSec = try c.decodeIfPresent(Int.self, forKey: .positionSec) ?? 0
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        finished = try c.decodeIfPresent(Bool.self, forKey: .finished) ?? false
        flush = try c.decodeIfPresent(Bool.self, forKey: .flush) ?? false
        card = (try? c.decodeIfPresent(MediaCard.self, forKey: .card)) ?? MediaCard(source: source, id: id)
    }
}

public enum InteractAction: String, Codable, Sendable {
    case like, dislike, collect, follow, coin, triple
}

public struct InteractRequest: Codable, Equatable, Sendable {
    public var source: CoreMode
    public var id: String
    public var authorId: String
    public var action: InteractAction
    public var on: Bool

    public init(source: CoreMode, id: String, action: InteractAction, on: Bool = true, authorId: String = "") {
        self.source = source; self.id = id; self.action = action; self.on = on; self.authorId = authorId
    }
}

public struct DanmakuItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var timeSec: Double
    public var text: String
    public var color: String
    public var mode: Int // 1 scroll, 4 bottom, 5 top
    public var size: Int

    public init(id: String = UUID().uuidString, timeSec: Double = 0, text: String, color: String = "#FFFFFF", mode: Int = 1, size: Int = 25) {
        self.id = id; self.timeSec = timeSec; self.text = text; self.color = color; self.mode = mode; self.size = size
    }

    enum CodingKeys: String, CodingKey { case timeSec, text, color, mode, size }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID().uuidString
        timeSec = try c.decodeIfPresent(Double.self, forKey: .timeSec) ?? 0
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        if let colorStr = try? c.decode(String.self, forKey: .color) {
            color = colorStr
        } else if let colorInt = try? c.decode(Int.self, forKey: .color) {
            color = String(format: "#%06X", colorInt & 0xFFFFFF)
        } else {
            color = "#FFFFFF"
        }
        if let modeInt = try? c.decode(Int.self, forKey: .mode) {
            mode = modeInt
        } else if let modeStr = try? c.decode(String.self, forKey: .mode) {
            switch modeStr.lowercased() {
            case "top", "5": mode = 5
            case "bottom", "4": mode = 4
            default: mode = Int(modeStr) ?? 1
            }
        } else {
            mode = 1
        }
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 25
    }
}

public struct DanmakuPage: Codable, Sendable {
    public var items: [DanmakuItem]
    public init(items: [DanmakuItem] = []) { self.items = items }
    enum CodingKeys: String, CodingKey { case items }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([DanmakuItem].self, forKey: .items) ?? []
    }
}

// MARK: - Search, History, TVBox, Fanqie, Auth, Settings, Companion

public struct SearchSection: Codable, Equatable, Identifiable, Sendable {
    public var id: String { kind.isEmpty ? source.id : "\(source.id):\(kind)" }
    public var source: CoreMode
    public var kind: String
    public var label: String
    public var items: [MediaCard]
    public var error: String
    public var errorCode: String
    public var nextCursor: String

    public init(
        source: CoreMode,
        kind: String = "",
        label: String = "",
        items: [MediaCard] = [],
        error: String = "",
        errorCode: String = "",
        nextCursor: String = ""
    ) {
        self.source = source
        self.kind = kind
        self.label = label.isEmpty ? source.fallbackLabel : label
        self.items = items
        self.error = error
        self.errorCode = errorCode
        self.nextCursor = nextCursor
    }

    enum CodingKeys: String, CodingKey { case source, kind, label, items, error, errorCode, nextCursor }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(CoreMode.self, forKey: .source)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? source.fallbackLabel
        items = try c.decodeIfPresent([MediaCard].self, forKey: .items) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode) ?? ""
        nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor) ?? ""
    }
}

public struct SearchResponse: Codable, Equatable, Sendable {
    public var sections: [SearchSection]
    public init(sections: [SearchSection] = []) { self.sections = sections }
    enum CodingKeys: String, CodingKey { case sections }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sections = try c.decodeIfPresent([SearchSection].self, forKey: .sections) ?? []
    }
}

public struct SuggestResponse: Codable, Equatable, Sendable {
    public var suggestions: [String]
    public var hot: [String]
    public var recent: [String]
    public init(suggestions: [String] = [], hot: [String] = [], recent: [String] = []) {
        self.suggestions = suggestions; self.hot = hot; self.recent = recent
    }
    enum CodingKeys: String, CodingKey { case suggestions, hot, recent }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        suggestions = try c.decodeIfPresent([String].self, forKey: .suggestions) ?? []
        hot = try c.decodeIfPresent([String].self, forKey: .hot) ?? []
        recent = try c.decodeIfPresent([String].self, forKey: .recent) ?? []
    }
}

public struct HistoryResponse: Codable, Sendable {
    public var items: [MediaCard]
    public var modes: [CoreMode]

    public init(items: [MediaCard] = [], modes: [CoreMode]? = nil) {
        self.items = items
        var seen = Set<CoreMode>()
        self.modes = (modes ?? items.map(\.source)).filter { seen.insert($0).inserted }
    }

    enum CodingKeys: String, CodingKey { case items, modes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            items: c.decodeIfPresent([MediaCard].self, forKey: .items) ?? [],
            modes: c.decodeIfPresent([CoreMode].self, forKey: .modes)
        )
    }
}

public struct LiveFollowResult: Decodable, Sendable {
    public let card: MediaCard
    public let added: Bool
}

public enum FollowBackup: CaseIterable, Sendable {
    case live, hongguo

    var mode: CoreMode { self == .live ? .live : .hongguo }
    var title: String { self == .live ? "直播订阅" : "红果追剧" }
    var fileStem: String { self == .live ? "MyLive-follows" : "MyHongguo-track" }
    var path: [String] { self == .live ? ["live", "follows", "backup"] : ["hongguo", "backup"] }
}

public struct BackupImportResult: Decodable, Sendable {
    public let added: Int
    public let updated: Int
    public let skipped: Int
}

public struct SourceEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var url: String
    public var kind: String
    public var userAgent: String
    public var active: Bool
    public var fromSub: Bool
    public var username: String
    public var rootPath: String

    enum CodingKeys: String, CodingKey { case id, name, url, kind, userAgent, active, fromSub, username, rootPath }

    public init(
        id: String,
        name: String = "",
        url: String = "",
        kind: String = "",
        userAgent: String = "",
        active: Bool = false,
        fromSub: Bool = false,
        username: String = "",
        rootPath: String = ""
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.kind = kind
        self.userAgent = userAgent
        self.active = active
        self.fromSub = fromSub
        self.username = username
        self.rootPath = rootPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent) ?? ""
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
        fromSub = try c.decodeIfPresent(Bool.self, forKey: .fromSub) ?? false
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath) ?? ""
    }
}

public struct TvboxSite: Codable, Equatable, Identifiable, Sendable {
    public var id: String { key }
    public var key: String
    public var name: String
    public var type: String
    public var searchable: Bool
    public var active: Bool

    public init(
        key: String = "",
        name: String = "",
        type: String = "",
        searchable: Bool = false,
        active: Bool = false
    ) {
        self.key = key
        self.name = name.isEmpty ? key : name
        self.type = type
        self.searchable = searchable
        self.active = active
    }

    enum CodingKeys: String, CodingKey { case key, name, type, searchable, active }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        let rawName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        name = rawName.isEmpty ? key : rawName
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        searchable = try c.decodeIfPresent(Bool.self, forKey: .searchable) ?? false
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
    }
}

public struct TvboxSources: Codable, Equatable, Sendable {
    public var subscriptions: [SourceEntry]
    public var disks: [SourceEntry]
    public var lives: [SourceEntry]
    public var activeSubId: String
    public var tmdbKey: String
    public var skippedType3: [String]
    public var sites: [TvboxSite]
    public var engineUrl: String
    public var filterAds: Bool

    public init(
        subscriptions: [SourceEntry] = [],
        disks: [SourceEntry] = [],
        lives: [SourceEntry] = [],
        activeSubId: String = "",
        tmdbKey: String = "",
        skippedType3: [String] = [],
        sites: [TvboxSite] = [],
        engineUrl: String = "",
        filterAds: Bool = true
    ) {
        self.subscriptions = subscriptions
        self.disks = disks
        self.lives = lives
        self.activeSubId = activeSubId
        self.tmdbKey = tmdbKey
        self.skippedType3 = skippedType3
        self.sites = sites
        self.engineUrl = engineUrl
        self.filterAds = filterAds
    }

    enum CodingKeys: String, CodingKey {
        case subscriptions, disks, lives, activeSubId, tmdbKey, skippedType3, sites, engineUrl, filterAds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subscriptions = try c.decodeIfPresent([SourceEntry].self, forKey: .subscriptions) ?? []
        disks = try c.decodeIfPresent([SourceEntry].self, forKey: .disks) ?? []
        lives = try c.decodeIfPresent([SourceEntry].self, forKey: .lives) ?? []
        activeSubId = try c.decodeIfPresent(String.self, forKey: .activeSubId) ?? ""
        tmdbKey = try c.decodeIfPresent(String.self, forKey: .tmdbKey) ?? ""
        skippedType3 = try c.decodeIfPresent([String].self, forKey: .skippedType3) ?? []
        sites = try c.decodeIfPresent([TvboxSite].self, forKey: .sites) ?? []
        engineUrl = try c.decodeIfPresent(String.self, forKey: .engineUrl) ?? ""
        filterAds = try c.decodeIfPresent(Bool.self, forKey: .filterAds) ?? true
    }
}

public struct TVSourceInput: Codable, Equatable, Sendable {
    public var kind: String // sub | disk | live | tmdb
    public var name: String
    public var url: String
    public var userAgent: String
    public var type: String // openlist | webdav
    public var username: String
    public var password: String
    public var token: String

    public init(
        kind: String,
        name: String = "",
        url: String,
        userAgent: String = "",
        type: String = "",
        username: String = "",
        password: String = "",
        token: String = ""
    ) {
        self.kind = kind
        self.name = name
        self.url = url
        self.userAgent = userAgent
        self.type = type
        self.username = username
        self.password = password
        self.token = token
    }
}

public struct TVSourceAdded: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var name: String

    public init(id: String = "", kind: String = "", name: String = "") {
        self.id = id
        self.kind = kind
        self.name = name
    }

    enum CodingKeys: String, CodingKey { case id, kind, name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    }
}

public struct DiskEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var cover: String
    public var name: String
    public var path: String
    public var isDir: Bool
    public var size: Int64
    public var isVideo: Bool
    public var url: String

    /// True when this remote disk file has a recognized audio file extension.
    public var isAudioFile: Bool {
        !isDir && (MediaCard.hasAudioFileExtension(path) || MediaCard.hasAudioFileExtension(name))
    }

    enum CodingKeys: String, CodingKey { case id, cover, name, path, isDir, size, isVideo, url }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? path
        let rawId = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        id = rawId.isEmpty ? path : rawId
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        isDir = try c.decodeIfPresent(Bool.self, forKey: .isDir) ?? false
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
    }
}

public struct DiskListing: Codable, Sendable {
    public var entries: [DiskEntry]
    enum CodingKeys: String, CodingKey { case entries }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decodeIfPresent([DiskEntry].self, forKey: .entries) ?? []
    }
}

public struct LiveChannel: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var logo: String
    public var urls: [String]
    public var group: String
    enum CodingKeys: String, CodingKey { case id, name, logo, urls, group }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        logo = try c.decodeIfPresent(String.self, forKey: .logo) ?? ""
        urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
    }
}

public struct LiveGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var channels: [LiveChannel]
    enum CodingKeys: String, CodingKey { case name, channels }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        channels = try c.decodeIfPresent([LiveChannel].self, forKey: .channels) ?? []
    }
}

public struct LiveGroupsResponse: Codable, Sendable {
    public var groups: [LiveGroup]
    enum CodingKeys: String, CodingKey { case groups }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groups = try c.decodeIfPresent([LiveGroup].self, forKey: .groups) ?? []
    }
}

public struct ReadImage: Codable, Equatable, Sendable {
    public let index: Int
    public let url: String
    public let ratio: Double?

    var heightToWidth: CGFloat {
        guard let ratio, ratio.isFinite, ratio > 0 else { return 4.0 / 3.0 }
        return CGFloat(min(6, max(0.1, ratio)))
    }
}

public struct ReadChapter: Codable, Equatable, Sendable {
    public var bookId: String
    public var bookTitle: String
    public var itemId: String
    public var title: String
    public var index: Int
    public var total: Int
    public var prevId: String
    public var nextId: String
    public var paragraphs: [String]
    public private(set) var images: [ReadImage]
    private var imageOffsets: [Int: Int] = [:]

    func image(at paragraph: Int) -> ReadImage? {
        imageOffsets[paragraph].map { images[$0] }
    }

    public var paragraph: Int
    public var progressAt: Int64
    public var locked: Bool
    public var notice: String

    enum CodingKeys: String, CodingKey {
        case bookId, bookTitle, itemId, title, index, total, prevId, nextId, paragraphs, images, paragraph, progressAt, locked, notice
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookId = try c.decode(String.self, forKey: .bookId)
        bookTitle = try c.decodeIfPresent(String.self, forKey: .bookTitle) ?? ""
        itemId = try c.decode(String.self, forKey: .itemId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        total = try c.decodeIfPresent(Int.self, forKey: .total) ?? 0
        prevId = try c.decodeIfPresent(String.self, forKey: .prevId) ?? ""
        nextId = try c.decodeIfPresent(String.self, forKey: .nextId) ?? ""
        paragraphs = try c.decodeIfPresent([String].self, forKey: .paragraphs) ?? []
        images = []
        for image in try c.decodeIfPresent([ReadImage].self, forKey: .images) ?? [] {
            guard paragraphs.indices.contains(image.index), imageOffsets[image.index] == nil,
                  paragraphs[image.index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !image.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            imageOffsets[image.index] = images.count
            images.append(image)
        }
        paragraph = try c.decodeIfPresent(Int.self, forKey: .paragraph) ?? 0
        progressAt = try c.decodeIfPresent(Int64.self, forKey: .progressAt) ?? 0
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        notice = try c.decodeIfPresent(String.self, forKey: .notice) ?? ""
    }
}

public struct ReadProgress: Codable, Equatable, Sendable {
    public var bookId: String
    public var itemId: String
    public var paragraph: Int
    public init(bookId: String, itemId: String, paragraph: Int) {
        self.bookId = bookId; self.itemId = itemId; self.paragraph = paragraph
    }
}

public struct AuthModeStatus: Codable, Equatable, Sendable {
    public var signedIn: Bool
    public var account: String
    public var accountId: String
    public var canQr: Bool
    public var canImport: Bool
    public var needsLogin: Bool?

    public init(
        signedIn: Bool = false,
        account: String = "",
        accountId: String = "",
        canQr: Bool = false,
        canImport: Bool = false,
        needsLogin: Bool? = nil
    ) {
        self.signedIn = signedIn
        self.account = account
        self.accountId = accountId
        self.canQr = canQr
        self.canImport = canImport
        self.needsLogin = needsLogin
    }

    enum CodingKeys: String, CodingKey { case signedIn, account, accountId, canQr, canImport, needsLogin }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? false
        account = try c.decodeIfPresent(String.self, forKey: .account) ?? ""
        accountId = try c.decodeIfPresent(String.self, forKey: .accountId) ?? ""
        canQr = try c.decodeIfPresent(Bool.self, forKey: .canQr) ?? false
        canImport = try c.decodeIfPresent(Bool.self, forKey: .canImport) ?? false
        needsLogin = try c.decodeIfPresent(Bool.self, forKey: .needsLogin)
    }
}

public struct AuthStatus: Codable, Equatable, Sendable {
    public var modes: [String: AuthModeStatus]
    public init(modes: [String: AuthModeStatus] = [:]) { self.modes = modes }
    enum CodingKeys: String, CodingKey { case modes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modes = try c.decodeIfPresent([String: AuthModeStatus].self, forKey: .modes) ?? [:]
    }
}

public struct WebAuthCookie: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    public var domain: String?
    public var path: String?

    public init(name: String, value: String, domain: String? = nil, path: String? = nil) {
        self.name = name; self.value = value; self.domain = domain; self.path = path
    }
}

public struct QRStart: Codable, Equatable, Sendable {
    public var sessionId: String
    public var qrUrl: String
    public var userCode: String
    public var verificationUrl: String
    public var expiresInSec: Int
    public var pollIntervalSec: Int
    public var hint: String

    enum CodingKeys: String, CodingKey {
        case sessionId, qrUrl, userCode, verificationUrl, expiresInSec, pollIntervalSec, hint
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        qrUrl = try c.decodeIfPresent(String.self, forKey: .qrUrl) ?? ""
        userCode = try c.decodeIfPresent(String.self, forKey: .userCode) ?? ""
        verificationUrl = try c.decodeIfPresent(String.self, forKey: .verificationUrl) ?? ""
        expiresInSec = try c.decodeIfPresent(Int.self, forKey: .expiresInSec) ?? 180
        pollIntervalSec = try c.decodeIfPresent(Int.self, forKey: .pollIntervalSec) ?? 2
        hint = try c.decodeIfPresent(String.self, forKey: .hint) ?? ""
    }
}

public struct QRPoll: Codable, Equatable, Sendable {
    public var status: String
    public var account: String
    public var message: String
    public var qrUrl: String
    public var slowDown: Bool

    public var isDone: Bool { status == "confirmed" || status == "success" || status == "ok" }
    public var isDead: Bool { status == "expired" || status == "failed" || status == "canceled" }

    enum CodingKeys: String, CodingKey { case status, account, message, qrUrl, slowDown }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "waiting"
        account = try c.decodeIfPresent(String.self, forKey: .account) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        qrUrl = try c.decodeIfPresent(String.self, forKey: .qrUrl) ?? ""
        slowDown = try c.decodeIfPresent(Bool.self, forKey: .slowDown) ?? false
    }
}

/// Single-source-of-truth slider and clamping bounds shared by `SettingsView`,
/// `LongPlayerStage`, `ShortFeedStage`, and `DanmakuOverlay`.
public enum DuoPlaybackLimits {
    public static let danmakuDensity: ClosedRange<Double> = 0.2...2.0
    public static let danmakuSize: ClosedRange<Double> = 0.7...1.8
    public static let danmakuOpacity: ClosedRange<Double> = 0.2...1.0
    public static let danmakuArea: ClosedRange<Double> = 0.2...1.0
    public static let subtitleSize: ClosedRange<Double> = 0.7...1.8
    public static let playbackSpeeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]

    public static func normalizeDefaultSpeed(_ value: Double) -> Double {
        playbackSpeeds.first(where: { abs($0 - value) < 0.001 }) ?? 1.0
    }

    /// Formats a playback speed cleanly without rounding away quarter steps (e.g. `1×`, `1.25×`, `0.75×`, `1.5×`).
    public static func formatSpeed(_ speed: Double) -> String {
        let hundredths = Int((speed * 100.0).rounded())
        if hundredths % 100 == 0 {
            return "\(hundredths / 100)×"
        } else if hundredths % 10 == 0 {
            return String(format: "%.1f×", Double(hundredths) / 100.0)
        } else {
            return String(format: "%.2f×", Double(hundredths) / 100.0)
        }
    }

    public static func formatSpeed(_ speed: Float) -> String {
        formatSpeed(Double(speed))
    }

    public static let danmakuAreaChoices: [(value: Double, label: String)] = [
        (0.25, "顶部 1/4"),
        (0.35, "顶部 1/3"),
        (0.50, "上半屏"),
        (0.75, "四分之三"),
        (1.00, "全屏"),
    ]

    public static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Selectable short-video display scale modes matching Go `Settings.ShortVideoScale` (#519).
public enum VideoScaleMode: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case fitCenter = "fit_center"
    case fitTop = "fit_top"
    case cropZoom = "crop_zoom"
    case stretchFill = "stretch_fill"

    public static let `default`: VideoScaleMode = .fitCenter

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fitCenter: return "自适应居中"
        case .fitTop: return "置顶自适应"
        case .cropZoom: return "铺满裁剪"
        case .stretchFill: return "拉伸填满"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = VideoScaleMode(rawValue: raw) ?? .default
    }

    public func nextMode() -> VideoScaleMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .default }
        return all[(idx + 1) % all.count]
    }
}

public struct CoreSettings: Codable, Equatable, Sendable {
    public var theme: String
    public var oledBlack: Bool
    public var shortVideoScale: VideoScaleMode
    public var proxyUrl: String
    public var tvboxUseProxy: Bool
    public var skipLive: Bool
    public var hiddenDouyinChannels: [String]
    public var hideDouyinPicks: Bool {
        get { hiddenDouyinChannels.contains("picks") }
        set {
            if newValue && !hideDouyinPicks { hiddenDouyinChannels.append("picks") }
            if !newValue { hiddenDouyinChannels.removeAll { $0 == "picks" } }
        }
    }
    public var autoNext: Bool
    public var doubleTapLike: Bool
    public var danmaku: Bool
    public var danmakuDensity: Double
    public var danmakuSize: Double
    public var danmakuOpacity: Double
    public var danmakuArea: Double
    public var danmakuBlock: [String]
    public var subtitles: Bool
    public var subtitleBilingual: Bool
    public var subtitleSize: Double
    public var skipIntroOutro: Bool
    public var loudnessNorm: Bool
    public var defaultSpeed: Double
    public var tiktokRegion: String
    public var defaultMode: CoreMode
    public var preferredQuality: String
    public var hiddenModes: [CoreMode]
    public var newModesDisabled: Bool
    public var knownModes: [CoreMode]

    public init(
        theme: String = "dark",
        oledBlack: Bool = false,
        shortVideoScale: VideoScaleMode = .fitCenter,
        proxyUrl: String = "",
        tvboxUseProxy: Bool = false,
        skipLive: Bool = false,
        hideDouyinPicks: Bool = false,
        autoNext: Bool = true,
        doubleTapLike: Bool = true,
        danmaku: Bool = true,
        danmakuDensity: Double = 1.0,
        danmakuSize: Double = 1.0,
        danmakuOpacity: Double = 0.85,
        danmakuArea: Double = 0.35,
        danmakuBlock: [String] = [],
        subtitles: Bool = true,
        subtitleBilingual: Bool = true,
        subtitleSize: Double = 1.0,
        skipIntroOutro: Bool = true,
        loudnessNorm: Bool = true,
        defaultSpeed: Double = 1.0,
        tiktokRegion: String = "US",
        defaultMode: CoreMode = .tvbox,
        preferredQuality: String = "",
        hiddenModes: [CoreMode] = [],
        newModesDisabled: Bool = false,
        knownModes: [CoreMode] = []
    ) {
        self.theme = theme; self.oledBlack = oledBlack; self.shortVideoScale = shortVideoScale
        self.proxyUrl = proxyUrl; self.tvboxUseProxy = tvboxUseProxy
        self.skipLive = skipLive
        self.hiddenDouyinChannels = hideDouyinPicks ? ["picks"] : []
        self.autoNext = autoNext; self.danmaku = danmaku
        self.doubleTapLike = doubleTapLike
        self.danmakuDensity = danmakuDensity; self.danmakuSize = danmakuSize
        self.danmakuOpacity = danmakuOpacity; self.danmakuArea = danmakuArea
        self.danmakuBlock = danmakuBlock; self.subtitles = subtitles
        self.subtitleBilingual = subtitleBilingual; self.subtitleSize = subtitleSize
        self.skipIntroOutro = skipIntroOutro; self.loudnessNorm = loudnessNorm
        self.defaultSpeed = DuoPlaybackLimits.normalizeDefaultSpeed(defaultSpeed); self.tiktokRegion = tiktokRegion
        self.defaultMode = defaultMode; self.preferredQuality = preferredQuality
        self.hiddenModes = hiddenModes; self.newModesDisabled = newModesDisabled
        self.knownModes = knownModes
    }

    enum CodingKeys: String, CodingKey {
        case theme, oledBlack, shortVideoScale, proxyUrl, tvboxUseProxy, skipLive, hiddenDouyinChannels, autoNext, doubleTapLike, danmaku
        case danmakuDensity, danmakuSize, danmakuOpacity, danmakuArea, danmakuBlock
        case subtitles, subtitleBilingual, subtitleSize, skipIntroOutro, loudnessNorm, defaultSpeed
        case tiktokRegion, defaultMode, preferredQuality, hiddenModes, newModesDisabled, knownModes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? "dark"
        oledBlack = try c.decodeIfPresent(Bool.self, forKey: .oledBlack) ?? false
        shortVideoScale = try c.decodeIfPresent(VideoScaleMode.self, forKey: .shortVideoScale) ?? .fitCenter
        proxyUrl = try c.decodeIfPresent(String.self, forKey: .proxyUrl) ?? ""
        tvboxUseProxy = try c.decodeIfPresent(Bool.self, forKey: .tvboxUseProxy) ?? false
        skipLive = try c.decodeIfPresent(Bool.self, forKey: .skipLive) ?? false
        if let channels = try c.decodeIfPresent([String].self, forKey: .hiddenDouyinChannels) {
            hiddenDouyinChannels = channels
        } else {
            enum LegacyKey: String, CodingKey { case hideDouyinPicks }
            let legacy = try decoder.container(keyedBy: LegacyKey.self)
            let hidden = try legacy.decodeIfPresent(Bool.self, forKey: .hideDouyinPicks) ?? false
            hiddenDouyinChannels = hidden ? ["picks"] : []
        }
        autoNext = try c.decodeIfPresent(Bool.self, forKey: .autoNext) ?? true
        doubleTapLike = try c.decodeIfPresent(Bool.self, forKey: .doubleTapLike) ?? true
        danmaku = try c.decodeIfPresent(Bool.self, forKey: .danmaku) ?? true
        danmakuDensity = try c.decodeIfPresent(Double.self, forKey: .danmakuDensity) ?? 1.0
        danmakuSize = try c.decodeIfPresent(Double.self, forKey: .danmakuSize) ?? 1.0
        danmakuOpacity = try c.decodeIfPresent(Double.self, forKey: .danmakuOpacity) ?? 0.85
        danmakuArea = try c.decodeIfPresent(Double.self, forKey: .danmakuArea) ?? 0.35
        danmakuBlock = try c.decodeIfPresent([String].self, forKey: .danmakuBlock) ?? []
        subtitles = try c.decodeIfPresent(Bool.self, forKey: .subtitles) ?? true
        subtitleBilingual = try c.decodeIfPresent(Bool.self, forKey: .subtitleBilingual) ?? true
        subtitleSize = try c.decodeIfPresent(Double.self, forKey: .subtitleSize) ?? 1.0
        skipIntroOutro = try c.decodeIfPresent(Bool.self, forKey: .skipIntroOutro) ?? true
        loudnessNorm = try c.decodeIfPresent(Bool.self, forKey: .loudnessNorm) ?? true
        let decodedSpeed = try c.decodeIfPresent(Double.self, forKey: .defaultSpeed) ?? 1.0
        defaultSpeed = DuoPlaybackLimits.normalizeDefaultSpeed(decodedSpeed)
        tiktokRegion = try c.decodeIfPresent(String.self, forKey: .tiktokRegion) ?? "US"
        defaultMode = try c.decodeIfPresent(CoreMode.self, forKey: .defaultMode) ?? .tvbox
        preferredQuality = try c.decodeIfPresent(String.self, forKey: .preferredQuality) ?? ""
        hiddenModes = try c.decodeIfPresent([CoreMode].self, forKey: .hiddenModes) ?? []
        newModesDisabled = try c.decodeIfPresent(Bool.self, forKey: .newModesDisabled) ?? false
        knownModes = try c.decodeIfPresent([CoreMode].self, forKey: .knownModes) ?? []
    }
}

public struct HealthStatus: Codable, Equatable, Sendable {
    public var ok: Bool
    public var version: String
    public var remoteWebUrl: String
    public var companionOnline: Bool

    enum CodingKeys: String, CodingKey { case ok, version, remoteWebUrl, companionOnline }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        remoteWebUrl = try c.decodeIfPresent(String.self, forKey: .remoteWebUrl) ?? ""
        companionOnline = try c.decodeIfPresent(Bool.self, forKey: .companionOnline) ?? false
    }
}

public struct CompanionPeer: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var port: Int
    public var version: String

    public init(id: String = "", name: String = "", host: String, port: Int, version: String = "") {
        self.id = id.isEmpty ? "\(host):\(port)" : id
        self.name = name.isEmpty ? host : name
        self.host = host; self.port = port; self.version = version
    }

    enum CodingKeys: String, CodingKey { case id, name, host, port, version = "ver" }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 43220
        let rawId = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        id = rawId.isEmpty ? "\(host):\(port)" : rawId
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? host
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    }
}

public struct CompanionPeersResponse: Codable, Sendable {
    public var peers: [CompanionPeer]
    enum CodingKeys: String, CodingKey { case peers }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peers = try c.decodeIfPresent([CompanionPeer].self, forKey: .peers) ?? []
    }
}

public struct PairRequest: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var code: String
    public init(host: String, port: Int, code: String) { self.host = host; self.port = port; self.code = code }
}

public struct PairResult: Codable, Equatable, Sendable {
    public var paired: Bool
    public var peerId: String
    public var peerName: String
    enum CodingKeys: String, CodingKey { case paired, peerId, peerName }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paired = try c.decodeIfPresent(Bool.self, forKey: .paired) ?? false
        peerId = try c.decodeIfPresent(String.self, forKey: .peerId) ?? ""
        peerName = try c.decodeIfPresent(String.self, forKey: .peerName) ?? ""
    }
}

public struct SavedCompanion: Codable, Equatable, Identifiable, Sendable {
    public var id: String { peerId.isEmpty ? "\(host):\(port)" : peerId }
    public var peerId: String
    public var peerName: String
    public var host: String
    public var port: Int
    public var version: String
    public var active: Bool
    public var online: Bool
    public var capabilities: [String]
    public var lastSyncAt: String
    public var hasSnapshot: Bool
    public var snapshotFiles: Int

    public init(
        peerId: String = "",
        peerName: String = "",
        host: String = "",
        port: Int = 0,
        version: String = "",
        active: Bool = false,
        online: Bool = false,
        capabilities: [String] = [],
        lastSyncAt: String = "",
        hasSnapshot: Bool = false,
        snapshotFiles: Int = 0
    ) {
        self.peerId = peerId
        self.peerName = peerName
        self.host = host
        self.port = port
        self.version = version
        self.active = active
        self.online = online
        self.capabilities = capabilities
        self.lastSyncAt = lastSyncAt
        self.hasSnapshot = hasSnapshot
        self.snapshotFiles = snapshotFiles
    }

    enum CodingKeys: String, CodingKey {
        case peerId, peerName, host, port, version, active, online, capabilities, lastSyncAt, hasSnapshot, snapshotFiles
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peerId = try c.decodeIfPresent(String.self, forKey: .peerId) ?? ""
        peerName = try c.decodeIfPresent(String.self, forKey: .peerName) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 0
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        lastSyncAt = try c.decodeIfPresent(String.self, forKey: .lastSyncAt) ?? ""
        hasSnapshot = try c.decodeIfPresent(Bool.self, forKey: .hasSnapshot) ?? false
        snapshotFiles = try c.decodeIfPresent(Int.self, forKey: .snapshotFiles) ?? 0
    }
}

public struct CompanionStatus: Codable, Equatable, Sendable {
    public var paired: Bool
    public var online: Bool
    public var peerId: String
    public var peerName: String
    public var host: String
    public var port: Int
    public var capabilities: [String]
    public var lastSyncAt: String
    public var saved: [SavedCompanion]

    public init(
        paired: Bool = false,
        online: Bool = false,
        peerId: String = "",
        peerName: String = "",
        host: String = "",
        port: Int = 0,
        capabilities: [String] = [],
        lastSyncAt: String = "",
        saved: [SavedCompanion] = []
    ) {
        self.paired = paired
        self.online = online
        self.peerId = peerId
        self.peerName = peerName
        self.host = host
        self.port = port
        self.capabilities = capabilities
        self.lastSyncAt = lastSyncAt
        self.saved = saved
    }

    enum CodingKeys: String, CodingKey {
        case paired, online, peerId, peerName, host, port, capabilities, lastSyncAt, saved
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paired = try c.decodeIfPresent(Bool.self, forKey: .paired) ?? false
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        peerId = try c.decodeIfPresent(String.self, forKey: .peerId) ?? ""
        peerName = try c.decodeIfPresent(String.self, forKey: .peerName) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 0
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        lastSyncAt = try c.decodeIfPresent(String.self, forKey: .lastSyncAt) ?? ""
        saved = try c.decodeIfPresent([SavedCompanion].self, forKey: .saved) ?? []
    }
}

public struct ActivateCompanionRequest: Codable, Equatable, Sendable {
    public var peerId: String

    public init(peerId: String) {
        self.peerId = peerId
    }
}

public struct ActivateCompanionResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var peerId: String
    public var peerName: String
    public var online: Bool
    public var appliedSnapshot: Bool
    public var lastSyncAt: String

    public init(
        ok: Bool = false,
        peerId: String = "",
        peerName: String = "",
        online: Bool = false,
        appliedSnapshot: Bool = false,
        lastSyncAt: String = ""
    ) {
        self.ok = ok
        self.peerId = peerId
        self.peerName = peerName
        self.online = online
        self.appliedSnapshot = appliedSnapshot
        self.lastSyncAt = lastSyncAt
    }

    enum CodingKeys: String, CodingKey {
        case ok, peerId, peerName, online, appliedSnapshot, lastSyncAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        peerId = try c.decodeIfPresent(String.self, forKey: .peerId) ?? ""
        peerName = try c.decodeIfPresent(String.self, forKey: .peerName) ?? ""
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        appliedSnapshot = try c.decodeIfPresent(Bool.self, forKey: .appliedSnapshot) ?? false
        lastSyncAt = try c.decodeIfPresent(String.self, forKey: .lastSyncAt) ?? ""
    }
}

// MARK: - Plugin Management DTOs (/api/v1/plugins)

/// Installed or built-in plugin metadata returned by `GET /api/v1/plugins` & `POST /api/v1/plugins`.
public struct PluginInfo: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var label: String
    public var version: String
    public var group: String
    public var accentColor: String
    public var isVertical: Bool
    public var builtin: Bool
    public var capabilities: [String]
    public var iconUrl: String

    public init(
        id: String = "",
        name: String = "",
        label: String = "",
        version: String = "",
        group: String = "",
        accentColor: String = "#FE2C55",
        isVertical: Bool = false,
        builtin: Bool = false,
        capabilities: [String] = [],
        iconUrl: String = ""
    ) {
        self.id = id
        self.name = name
        self.label = label.isEmpty ? (name.isEmpty ? id : name) : label
        self.version = version
        self.group = group
        self.accentColor = accentColor
        self.isVertical = isVertical
        self.builtin = builtin
        self.capabilities = capabilities
        self.iconUrl = iconUrl
    }

    enum CodingKeys: String, CodingKey {
        case id, name, label, version, group, accentColor, isVertical, builtin, capabilities, iconUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let rawLabel = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        label = rawLabel.isEmpty ? (name.isEmpty ? id : name) : rawLabel
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        accentColor = try c.decodeIfPresent(String.self, forKey: .accentColor) ?? "#FE2C55"
        isVertical = try c.decodeIfPresent(Bool.self, forKey: .isVertical) ?? false
        builtin = try c.decodeIfPresent(Bool.self, forKey: .builtin) ?? false
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        iconUrl = try c.decodeIfPresent(String.self, forKey: .iconUrl) ?? ""
    }
}

public struct PluginsResponse: Codable, Equatable, Sendable {
    public var plugins: [PluginInfo]

    public init(plugins: [PluginInfo] = []) {
        self.plugins = plugins
    }

    enum CodingKeys: String, CodingKey { case plugins }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        plugins = try c.decodeIfPresent([PluginInfo].self, forKey: .plugins) ?? []
    }
}

/// Response wrapper for `POST /api/v1/plugins` (`{"ok": true, "plugin": PluginInfo}`).
public struct PluginInstallResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var plugin: PluginInfo

    public init(ok: Bool = true, plugin: PluginInfo = PluginInfo()) {
        self.ok = ok
        self.plugin = plugin
    }

    enum CodingKeys: String, CodingKey { case ok, plugin }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        plugin = try c.decodeIfPresent(PluginInfo.self, forKey: .plugin) ?? PluginInfo()
    }
}

/// Request payload for `POST /api/v1/plugins/{id}/verify`.
public struct PluginVerifyRequest: Codable, Equatable, Sendable {
    public var probeNetwork: Bool

    public init(probeNetwork: Bool = false) {
        self.probeNetwork = probeNetwork
    }
}

public struct PluginVerifyStep: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var ok: Bool
    public var durationMs: Int64
    public var detail: String
    public var error: String

    public init(
        name: String = "",
        ok: Bool = false,
        durationMs: Int64 = 0,
        detail: String = "",
        error: String = ""
    ) {
        self.name = name
        self.ok = ok
        self.durationMs = durationMs
        self.detail = detail
        self.error = error
    }

    enum CodingKeys: String, CodingKey { case name, ok, durationMs, detail, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

/// Response from `POST /api/v1/plugins/{id}/verify`, matching `plugin.VerifyReport`.
public struct PluginVerifyReport: Codable, Equatable, Sendable {
    public var pluginId: String
    public var ok: Bool
    public var steps: [PluginVerifyStep]

    public init(pluginId: String = "", ok: Bool = false, steps: [PluginVerifyStep] = []) {
        self.pluginId = pluginId
        self.ok = ok
        self.steps = steps
    }

    enum CodingKeys: String, CodingKey { case pluginId, ok, steps }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pluginId = try c.decodeIfPresent(String.self, forKey: .pluginId) ?? ""
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        steps = try c.decodeIfPresent([PluginVerifyStep].self, forKey: .steps) ?? []
    }
}

// MARK: - Core WebSocket Events (WS /api/v1/events)

public struct CompanionHandoffPayload: Codable, Equatable, Sendable {
    public var card: MediaCard
    public var positionSec: Int
    public var episode: Int

    public init(card: MediaCard, positionSec: Int = 0, episode: Int = 0) {
        self.card = card
        self.positionSec = positionSec
        self.episode = episode
    }

    func readerItemId(in detail: Detail) -> String? {
        // 接力章号从 0 开始，空 ID 在阅读器中表示继续本地进度。
        guard episode >= 0,
              let chapter = detail.routes.first?.episodes.first(where: { $0.index == episode }),
              !chapter.id.isEmpty else { return nil }
        return chapter.id
    }

    enum CodingKeys: String, CodingKey { case card, positionSec, episode }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        card = try c.decode(MediaCard.self, forKey: .card)
        positionSec = try c.decodeIfPresent(Int.self, forKey: .positionSec) ?? 0
        episode = try c.decodeIfPresent(Int.self, forKey: .episode) ?? 0
    }
}

public enum CoreEvent: Equatable, Sendable {
    case remoteSearch(query: String, mode: CoreMode?)
    case remoteOpen(source: CoreMode?, id: String, url: String)
    case remoteSourceAdded(kind: String, name: String)
    case remoteProxyUpdated(proxyUrl: String)
    case remoteKey(key: String)
    case companionHandoff(CompanionHandoffPayload)
    case companionStatus(paired: Bool, online: Bool, peerName: String)
    case downloadUpdated(jobId: String, title: String, status: String)
    case authUpdated(mode: CoreMode, signedIn: Bool, account: String)
    case toast(message: String, level: String = "info")
    case unknown(type: String)

    public static func parse(_ jsonData: Data) -> CoreEvent {
        struct RawEvent: Decodable {
            let type: String
            let payload: [String: AnyCodableValue]?
        }
        guard let raw = try? JSONDecoder().decode(RawEvent.self, from: jsonData) else {
            return .unknown(type: "")
        }
        let p = raw.payload ?? [:]
        switch raw.type {
        case "remote.search":
            let q = p["query"]?.stringValue ?? p["q"]?.stringValue ?? ""
            let rawMode = p["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let m: CoreMode? = (rawMode.isEmpty || rawMode.lowercased() == "all") ? nil : CoreMode(rawMode)
            return .remoteSearch(query: q, mode: m)
        case "remote.open":
            let rawSource = p["source"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let source: CoreMode? = rawSource.isEmpty ? nil : CoreMode(rawSource)
            return .remoteOpen(
                source: source,
                id: p["id"]?.stringValue ?? "",
                url: p["url"]?.stringValue ?? ""
            )
        case "remote.source_added":
            return .remoteSourceAdded(kind: p["kind"]?.stringValue ?? "", name: p["name"]?.stringValue ?? "")
        case "remote.proxy_updated":
            return .remoteProxyUpdated(proxyUrl: p["proxyUrl"]?.stringValue ?? "")
        case "remote.key":
            return .remoteKey(key: p["key"]?.stringValue ?? "")
        case "companion.handoff":
            if let payloadObj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
               let inner = payloadObj["payload"],
               let innerData = try? JSONSerialization.data(withJSONObject: inner),
               let handoff = try? JSONDecoder().decode(CompanionHandoffPayload.self, from: innerData) {
                return .companionHandoff(handoff)
            }
            return .unknown(type: raw.type)
        case "companion.status":
            let paired = (p["paired"] == .bool(true))
            let online = (p["online"] == .bool(true))
            let peerName = p["peerName"]?.stringValue ?? ""
            return .companionStatus(paired: paired, online: online, peerName: peerName)
        case "download.updated":
            guard let jobId = p["jobId"]?.stringValue, !jobId.isEmpty,
                  let status = p["status"]?.stringValue else { return .unknown(type: raw.type) }
            return .downloadUpdated(jobId: jobId, title: p["title"]?.stringValue ?? "", status: status)
        case "auth.updated":
            let mode = CoreMode(p["mode"]?.stringValue ?? "")
            let signedIn = (p["signedIn"] == .bool(true))
            let account = p["account"]?.stringValue ?? ""
            return .authUpdated(mode: mode, signedIn: signedIn, account: account)
        case "toast":
            let message = p["message"]?.stringValue ?? p["text"]?.stringValue ?? ""
            let rawLevel = p["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .toast(message: message, level: rawLevel.isEmpty ? "info" : rawLevel)
        default:
            return .unknown(type: raw.type)
        }
    }
}
