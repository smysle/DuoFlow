import Foundation
import Network
import UIKit

// MARK: - Core Runtime Crash Report

public struct CoreCrashReport: Equatable, Sendable {
    public let stage: String
    public let crashLog: String
    public let stderrTail: String

    public init(stage: String, crashLog: String, stderrTail: String) {
        self.stage = stage
        self.crashLog = crashLog
        self.stderrTail = stderrTail
    }
}

// MARK: - Shared Proxy & Host Matching Utilities

public enum DuoNetworkProxyHelper {
    /// Builds a `Network.ProxyConfiguration` for `http://`, `https://`, or `socks5://`
    /// (including `socks5h://` and `socks://`) proxy URLs, handling optional credentials and
    /// IPv4, IPv6, and hostname targets cleanly.
    public static func makeProxyConfiguration(from rawURL: String) -> ProxyConfiguration? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: normalized),
              let rawHost = components.host else {
            return nil
        }
        let host = stripIPv6Brackets(rawHost.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !host.isEmpty else { return nil }

        let scheme = (components.scheme ?? "http").lowercased()
        let defaultPort: Int
        switch scheme {
        case "https":
            defaultPort = 443
        case "socks5", "socks5h", "socks":
            defaultPort = 1080
        case "http":
            defaultPort = 80
        default:
            return nil
        }

        let portValue = components.port ?? defaultPort
        guard portValue > 0, portValue <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            return nil
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let config: ProxyConfiguration
        switch scheme {
        case "socks5", "socks5h", "socks":
            config = ProxyConfiguration(socksv5Proxy: endpoint)
        case "https":
            config = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
        case "http":
            config = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        default:
            return nil
        }

        if let user = components.user, !user.isEmpty {
            config.applyCredential(username: user, password: components.password ?? "")
        }
        return config
    }

    /// Returns `true` when `host` equals `suffix` or is a subdomain of `suffix`,
    /// ignoring case, surrounding whitespace/dots, and IPv6 brackets.
    public static func hostMatches(_ host: String, suffix: String) -> Bool {
        let normalizedHost = stripIPv6Brackets(
            host.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n")).lowercased()
        )
        let normalizedSuffix = stripIPv6Brackets(
            suffix.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n")).lowercased()
        )
        guard !normalizedHost.isEmpty, !normalizedSuffix.isEmpty else { return false }
        return normalizedHost == normalizedSuffix || normalizedHost.hasSuffix("." + normalizedSuffix)
    }

    /// Returns `true` when `host` matches any suffix in `suffixes`.
    public static func hostMatches(_ host: String, suffixes: [String]) -> Bool {
        suffixes.contains { hostMatches(host, suffix: $0) }
    }

    private static func stripIPv6Brackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}

// MARK: - Core HTTP/WS API Client Contract

public protocol CoreClientProtocol: AnyObject, Sendable {
    var endpoint: CoreEndpoint { get }
    func updateEndpoint(_ newEndpoint: CoreEndpoint)
    func imageProxyURL(for rawURL: String, source: CoreMode) -> URL?

    // Health & Modes
    func health() async throws -> HealthStatus
    func modes() async throws -> [ModeInfo]
    func channels(mode: CoreMode) async throws -> [ChannelTab]
    func feed(mode: CoreMode, channel: String, cursor: String, filter: [String: String]) async throws -> FeedPage
    func detail(card: MediaCard) async throws -> Detail
    func comments(mode: CoreMode, id: String, cursor: String) async throws -> CommentPage
    func downloads() async throws -> [DownloadItem]
    func enqueueDownload(_ request: DownloadRequest) async throws -> DownloadItem
    func updateDownload(jobId: String, action: DownloadAction) async throws
    func submitComment(mode: CoreMode, submission: CommentSubmission) async throws -> Comment
    func likeComment(mode: CoreMode, id: String, commentId: String, like: Bool) async throws -> Bool
    func emotePackages(mode: CoreMode) async throws -> [EmotePackage]
    func commentReplies(mode: CoreMode, id: String, replyId: String, cursor: String) async throws -> CommentPage

    // Search
    func search(query: String, mode: CoreMode?, cursor: String) async throws -> SearchResponse
    func suggest(query: String, mode: CoreMode) async throws -> SuggestResponse
    func deleteRecent(query: String) async throws

    // Playback & Danmaku & Subtitles
    func play(request: PlayRequest) async throws -> PlaySession
    func closePlay(sessionId: String) async throws
    func reportProgress(_ report: ProgressReport) async throws
    func interact(_ request: InteractRequest) async throws -> PlayActions
    func danmaku(endpoint: String, segment: Int) async throws -> [DanmakuItem]
    func subtitleText(url: String) async throws -> String
    func openDanmakuStream(wsEndpoint: String) -> AsyncStream<DanmakuItem>

    // History
    func history(limit: Int) async throws -> [MediaCard]
    func historyPage(limit: Int, mode: CoreMode?) async throws -> HistoryResponse
    func deleteHistory(source: CoreMode, id: String) async throws
    func clearAllHistory() async throws

    // TVBox / Disk / Live
    func tvboxSources() async throws -> TvboxSources
    func addTVBoxSource(_ input: TVSourceInput) async throws -> TVSourceAdded
    func deleteTVBoxSource(id: String, kind: String) async throws
    func activateTVBoxSource(id: String) async throws
    func diskList(sourceId: String, path: String) async throws -> [DiskEntry]
    func liveGroups() async throws -> [LiveGroup]
    func followLive(input: String) async throws -> LiveFollowResult
    func exportBackup(_ backup: FollowBackup) async throws -> Data
    func importBackup(_ backup: FollowBackup, data: Data) async throws -> BackupImportResult

    // Fanqie Reader
    func readChapter(mode: CoreMode, bookId: String, itemId: String) async throws -> ReadChapter
    func saveReadProgress(_ progress: ReadProgress, mode: CoreMode) async throws

    // Hongguo Cloud Sync & Reservations
    func deleteHongguoReservation(itemId: String, seriesId: String, online: Bool) async throws
    func syncHongguo() async throws

    // Auth
    func authStatus() async throws -> AuthStatus
    func qrStart(mode: CoreMode) async throws -> QRStart
    func qrPoll(mode: CoreMode, sessionId: String) async throws -> QRPoll
    func importAuth(mode: CoreMode, cookies: [WebAuthCookie]) async throws -> AuthModeStatus
    func importAuthRaw(mode: CoreMode, rawBody: Data, contentType: String) async throws -> AuthModeStatus
    func logout(mode: CoreMode) async throws

    // Plugins
    func plugins() async throws -> [PluginInfo]
    func installPlugin(bundleJSON: Data) async throws -> PluginInfo
    func deletePlugin(id: String) async throws
    func verifyPlugin(id: String, probeNetwork: Bool) async throws -> PluginVerifyReport

    // Settings & Native
    func settings() async throws -> CoreSettings
    func saveSettings(_ settings: CoreSettings) async throws -> CoreSettings
    func reportProxy(_ proxyURL: String) async throws

    // Companion
    func discoverCompanions() async throws -> [CompanionPeer]
    func pair(_ request: PairRequest) async throws -> PairResult
    func companionStatus() async throws -> CompanionStatus
    func companionSync() async throws
    func unpair() async throws
    func activateCompanion(peerId: String) async throws -> ActivateCompanionResult
    func removeSavedCompanion(peerId: String) async throws

    // Live Event Stream
    func eventStream(onConnected: @escaping @Sendable () -> Void) -> AsyncStream<CoreEvent>
}

public extension CoreClientProtocol {
    func historyPage(limit: Int, mode: CoreMode?) async throws -> HistoryResponse {
        var page = HistoryResponse(items: try await history(limit: limit))
        if let mode { page.items.removeAll { $0.source != mode } }
        return page
    }


    /// Formats arbitrary pasted credentials (JSON cookie array/object, `k=v;`, Netscape `cookies.txt`,
    /// cURL snippet, Renren token, or Live platform+cookie payload) for `POST /api/v1/auth/{mode}/import`.
    func importAuthPayload(
        mode: CoreMode,
        text: String,
        livePlatform: String? = nil
    ) async throws -> AuthModeStatus {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawData = Data(trimmed.utf8)
        let isJSONContainer: Bool = {
            guard let first = trimmed.first, first == "[" || first == "{" else { return false }
            return (try? JSONSerialization.jsonObject(with: rawData)) != nil
        }()
        let isJSONString: Bool = {
            guard trimmed.first == "\"" else { return false }
            return (try? JSONDecoder().decode(String.self, from: rawData)) != nil
        }()

        if mode == .renren {
            if isJSONContainer || isJSONString {
                return try await importAuthRaw(mode: mode, rawBody: rawData, contentType: "application/json; charset=utf-8")
            }
            let body = try JSONEncoder().encode(["token": trimmed])
            return try await importAuthRaw(mode: mode, rawBody: body, contentType: "application/json; charset=utf-8")
        }

        if mode == .live,
           let platform = livePlatform?.trimmingCharacters(in: .whitespacesAndNewlines),
           !platform.isEmpty {
            if isJSONContainer, let parsed = try? JSONSerialization.jsonObject(with: rawData) {
                if let dict = parsed as? [String: Any], dict["platform"] != nil {
                    return try await importAuthRaw(mode: mode, rawBody: rawData, contentType: "application/json; charset=utf-8")
                }
                let wrapped: [String: Any] = ["platform": platform, "cookies": parsed]
                let body = try JSONSerialization.data(withJSONObject: wrapped)
                return try await importAuthRaw(mode: mode, rawBody: body, contentType: "application/json; charset=utf-8")
            }
            let body = try JSONEncoder().encode(["platform": platform, "cookie": trimmed])
            return try await importAuthRaw(mode: mode, rawBody: body, contentType: "application/json; charset=utf-8")
        }

        if mode == .bili {
            if isJSONContainer || isJSONString {
                return try await importAuthRaw(mode: mode, rawBody: rawData, contentType: "application/json; charset=utf-8")
            }
            let body = try JSONEncoder().encode(trimmed)
            return try await importAuthRaw(mode: mode, rawBody: body, contentType: "application/json; charset=utf-8")
        }

        let contentType = (isJSONContainer || isJSONString)
            ? "application/json; charset=utf-8"
            : "text/plain; charset=utf-8"
        return try await importAuthRaw(mode: mode, rawBody: rawData, contentType: contentType)
    }
}

// MARK: - Authenticated Image Loader Contract

@MainActor
public protocol CoverImageLoaderProtocol: AnyObject {
    func loadImage(rawURL: String, source: CoreMode) async -> UIImage?
    func loadImage(rawURL: String, source: CoreMode, maxPixelSize: CGFloat?) async -> UIImage?
    func trimMemory()
}

public extension CoverImageLoaderProtocol {
    func loadImage(rawURL: String, source: CoreMode, maxPixelSize: CGFloat?) async -> UIImage? {
        await loadImage(rawURL: rawURL, source: source)
    }
}

// MARK: - Interactive WebView Login Site Registry

public struct WebLoginSite: Identifiable, Hashable, Sendable {
    public var id: String { mode.id }
    public let mode: CoreMode
    public let title: String
    public let loginURL: URL
    public let primaryCookieDomain: String
    public let primaryCookieHost: String
    public let allowedHostSuffixes: [String]
    public let requiredCookieNames: Set<String>

    public init(
        mode: CoreMode,
        title: String,
        loginURL: URL,
        allowedHostSuffixes: [String],
        requiredCookieNames: Set<String>,
        primaryCookieDomain: String? = nil,
        primaryCookieHost: String? = nil
    ) {
        self.mode = mode
        self.title = title
        self.loginURL = loginURL
        self.allowedHostSuffixes = allowedHostSuffixes
        self.requiredCookieNames = requiredCookieNames
        let resolvedPrimaryDomain = primaryCookieDomain
            ?? allowedHostSuffixes.first
            ?? loginURL.host
            ?? ""
        self.primaryCookieDomain = resolvedPrimaryDomain
        self.primaryCookieHost = primaryCookieHost
            ?? loginURL.host
            ?? resolvedPrimaryDomain
    }

    /// True when `rawDomain` matches `primaryCookieDomain` (exact or subdomain), preventing cross-domain
    /// SSO cookies (such as `douyin.com` during Fanqie login) from contaminating this site's cookie export.
    public func matchesPrimaryCookieDomain(_ rawDomain: String) -> Bool {
        DuoNetworkProxyHelper.hostMatches(rawDomain, suffix: primaryCookieDomain)
    }

    public static let all: [WebLoginSite] = [
        WebLoginSite(
            mode: .douyin,
            title: "抖音网页登录",
            loginURL: URL(string: "https://www.douyin.com/user/self")!,
            allowedHostSuffixes: [
                "douyin.com", "iesdouyin.com", "bytedance.com", "snssdk.com", "zijieapi.com",
            ],
            requiredCookieNames: ["sessionid", "sessionid_ss", "sid_tt"],
            primaryCookieDomain: "douyin.com",
            primaryCookieHost: "www.douyin.com"
        ),
        WebLoginSite(
            mode: .tiktok,
            title: "TikTok 网页登录",
            loginURL: URL(string: "https://www.tiktok.com/login")!,
            allowedHostSuffixes: [
                "tiktok.com", "tiktokv.com", "tiktokcdn.com", "tiktokw.us", "byteoversea.com", "musical.ly",
            ],
            requiredCookieNames: ["sessionid", "sessionid_ss", "sid_tt"],
            primaryCookieDomain: "tiktok.com",
            primaryCookieHost: "www.tiktok.com"
        ),
        WebLoginSite(
            mode: .fanqie,
            title: "番茄小说登录",
            loginURL: URL(string: "https://fanqienovel.com/main/writer/login")!,
            allowedHostSuffixes: [
                "fanqienovel.com", "douyin.com", "iesdouyin.com", "bytedance.com", "snssdk.com", "zijieapi.com",
            ],
            requiredCookieNames: [
                "sessionid", "sessionid_ss", "sid_tt", "sid_guard",
                "sid_ucp_v1", "ssid_ucp_v1", "tt_sessionid", "uid_tt", "uid_tt_ss",
            ],
            primaryCookieDomain: "fanqienovel.com",
            primaryCookieHost: "fanqienovel.com"
        ),
        WebLoginSite(
            mode: .ximalaya,
            title: "喜马拉雅登录",
            loginURL: URL(string: "https://passport.ximalaya.com/page/web/login")!,
            allowedHostSuffixes: ["ximalaya.com", "xmcdn.com"],
            requiredCookieNames: ["1&_token", "1%26_token", "_token"],
            primaryCookieDomain: "ximalaya.com",
            primaryCookieHost: "www.ximalaya.com"
        ),
        WebLoginSite(
            mode: .bili,
            title: "哔哩哔哩登录",
            loginURL: URL(string: "https://passport.bilibili.com/login")!,
            allowedHostSuffixes: [
                "bilibili.com", "b23.tv", "biligame.com", "biliapi.net", "biliapi.com", "hdslb.com",
            ],
            requiredCookieNames: ["SESSDATA", "bili_jct"],
            primaryCookieDomain: "bilibili.com",
            primaryCookieHost: "www.bilibili.com"
        ),
    ]

    public static func site(for mode: CoreMode) -> WebLoginSite? {
        all.first { $0.mode == mode }
    }
}

// MARK: - Root Navigation & Active Stage Destination

public enum AppDestination: Equatable {
    case browse
    case detail(MediaCard)
    case creator(MediaCard)
    case shortFeed(
        cards: [MediaCard],
        startIndex: Int,
        initialRequest: PlayRequest? = nil,
        startAtSec: Double? = nil,
        paginationChannelId: String? = nil
    )
    case longPlayer(card: MediaCard, initialRequest: PlayRequest, queue: [MediaCard], startAtSec: Double? = nil)
    case audioPlayer(card: MediaCard, initialRequest: PlayRequest, startAtSec: Double? = nil)
    case reader(book: MediaCard, initialItemId: String)
}
