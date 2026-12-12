import Darwin
import Foundation
import MediaPlayer
import SwiftUI
import UIKit
import XCTest
@testable import DuoFlow

fileprivate struct SendableExpectation: @unchecked Sendable {
    let expectation: XCTestExpectation
    func fulfill() { expectation.fulfill() }
}

fileprivate final class RecordedFiltersBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String: String]] = []

    func append(_ filter: [String: String]) {
        lock.withLock {
            values.append(filter)
        }
    }

    var last: [String: String]? {
        lock.withLock {
            values.last
        }
    }
}

fileprivate final class RecordedStringsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.withLock {
            values.append(value)
        }
    }

    var all: [String] {
        lock.withLock { values }
    }
}

/// Deterministic local loopback TCP listener that accepts connections into the kernel backlog and holds them open
/// so `AVPlayerItem` stays `.unknown` without spurious `ECONNREFUSED` failures during unit tests.
fileprivate final class LoopbackHoldListener {
    private var fd: Int32 = -1
    let port: UInt16

    init() throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(sock, 32) == 0 else {
            let err = errno
            Darwin.close(sock)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(sock, saPtr, &boundLen)
            }
        }
        guard nameRes == 0 else {
            let err = errno
            Darwin.close(sock)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        self.fd = sock
        self.port = UInt16(bigEndian: boundAddr.sin_port)
    }

    func url(_ path: String) -> String {
        "http://127.0.0.1:\(port)/\(path)"
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit {
        close()
    }
}

fileprivate final class StubCoreClient: CoreClientProtocol, @unchecked Sendable {
    var endpoint: CoreEndpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:1", token: "t")
    var playCallCount: Int = 0
    private let closedLock = NSLock()
    private var _closedSessionIds: [String] = []
    private var _onClosePlay: (@Sendable (String) -> Void)?
    var closedSessionIds: [String] {
        closedLock.lock()
        defer { closedLock.unlock() }
        return _closedSessionIds
    }
    var onClosePlay: (@Sendable (String) -> Void)? {
        get {
            closedLock.lock()
            defer { closedLock.unlock() }
            return _onClosePlay
        }
        set {
            closedLock.lock()
            _onClosePlay = newValue
            closedLock.unlock()
        }
    }
    var nextPlayResult: Result<PlaySession, Error>
    var playHandler: (@Sendable (PlayRequest) throws -> PlaySession)?
    var feedHandler: (@Sendable (CoreMode, String, String, [String: String]) throws -> FeedPage)?
    var interactHandler: (@Sendable (InteractRequest) throws -> PlayActions)?

    init(
        nextPlayResult: Result<PlaySession, Error> = .failure(
            CoreAPIError(status: 500, detail: ErrorDetail(code: "upstream", message: "boom"))
        )
    ) {
        self.nextPlayResult = nextPlayResult
    }

    init(session: PlaySession) {
        self.nextPlayResult = .success(session)
    }

    var nextPlaySession: PlaySession {
        get { (try? nextPlayResult.get()) ?? PlaySession(source: .bili, id: "stub") }
        set { nextPlayResult = .success(newValue) }
    }

    func updateEndpoint(_ newEndpoint: CoreEndpoint) { endpoint = newEndpoint }
    func imageProxyURL(for rawURL: String, source: CoreMode) -> URL? { nil }
    func health() async throws -> HealthStatus { throw NSError(domain: "Stub", code: 0) }
    func modes() async throws -> [ModeInfo] { [] }
    func channels(mode: CoreMode) async throws -> [ChannelTab] { [] }
    func feed(mode: CoreMode, channel: String, cursor: String, filter: [String: String]) async throws -> FeedPage {
        if let feedHandler {
            return try feedHandler(mode, channel, cursor, filter)
        }
        return FeedPage()
    }
    func detail(card: MediaCard) async throws -> Detail { Detail() }
    func comments(mode: CoreMode, id: String, cursor: String) async throws -> CommentPage { CommentPage() }
    func search(query: String, mode: CoreMode?, cursor: String) async throws -> SearchResponse { SearchResponse() }
    func suggest(query: String, mode: CoreMode) async throws -> SuggestResponse { SuggestResponse() }
    func deleteRecent(query: String) async throws {}
    func play(request: PlayRequest) async throws -> PlaySession {
        playCallCount += 1
        if let playHandler {
            return try playHandler(request)
        }
        return try nextPlayResult.get()
    }
    private func recordClosedSession(_ sessionId: String) {
        let handler: (@Sendable (String) -> Void)?
        closedLock.lock()
        _closedSessionIds.append(sessionId)
        handler = _onClosePlay
        closedLock.unlock()
        handler?(sessionId)
    }

    func closePlay(sessionId: String) async throws {
        recordClosedSession(sessionId)
    }
    func reportProgress(_ report: ProgressReport) async throws {}
    func interact(_ request: InteractRequest) async throws -> PlayActions {
        if let interactHandler {
            return try interactHandler(request)
        }
        return PlayActions()
    }
    func danmaku(endpoint: String, segment: Int) async throws -> [DanmakuItem] { [] }
    func subtitleText(url: String) async throws -> String { "" }
    func openDanmakuStream(wsEndpoint: String) -> AsyncStream<DanmakuItem> { AsyncStream { $0.finish() } }
    func history(limit: Int) async throws -> [MediaCard] { [] }
    func deleteHistory(source: CoreMode, id: String) async throws {}
    func clearAllHistory() async throws {}
    func tvboxSources() async throws -> TvboxSources { TvboxSources() }
    func addTVBoxSource(_ input: TVSourceInput) async throws -> TVSourceAdded { TVSourceAdded() }
    func deleteTVBoxSource(id: String, kind: String) async throws {}
    func activateTVBoxSource(id: String) async throws {}
    func diskList(sourceId: String, path: String) async throws -> [DiskEntry] { [] }
    func liveGroups() async throws -> [LiveGroup] { [] }
    func readChapter(bookId: String, itemId: String) async throws -> ReadChapter { throw NSError(domain: "Stub", code: 0) }
    func saveReadProgress(_ progress: ReadProgress) async throws {}
    func deleteHongguoReservation(itemId: String, seriesId: String, online: Bool) async throws {}
    func syncHongguo() async throws {}
    func authStatus() async throws -> AuthStatus { AuthStatus() }
    func qrStart(mode: CoreMode) async throws -> QRStart { throw NSError(domain: "Stub", code: 0) }
    func qrPoll(mode: CoreMode, sessionId: String) async throws -> QRPoll { throw NSError(domain: "Stub", code: 0) }
    func importAuth(mode: CoreMode, cookies: [WebAuthCookie]) async throws -> AuthModeStatus { AuthModeStatus() }
    func importAuthRaw(mode: CoreMode, rawBody: Data, contentType: String) async throws -> AuthModeStatus { AuthModeStatus() }
    func logout(mode: CoreMode) async throws {}
    func plugins() async throws -> [PluginInfo] { [] }
    func installPlugin(bundleJSON: Data) async throws -> PluginInfo { PluginInfo() }
    func deletePlugin(id: String) async throws {}
    func verifyPlugin(id: String, probeNetwork: Bool) async throws -> PluginVerifyReport { PluginVerifyReport() }
    func settings() async throws -> CoreSettings { CoreSettings() }
    func saveSettings(_ settings: CoreSettings) async throws -> CoreSettings { settings }
    func reportProxy(_ proxyURL: String) async throws {}
    func discoverCompanions() async throws -> [CompanionPeer] { [] }
    func pair(_ request: PairRequest) async throws -> PairResult { throw NSError(domain: "Stub", code: 0) }
    func companionStatus() async throws -> CompanionStatus { CompanionStatus() }
    func companionSync() async throws {}
    func unpair() async throws {}
    func activateCompanion(peerId: String) async throws -> ActivateCompanionResult {
        ActivateCompanionResult(ok: true, peerId: peerId, peerName: "Stub", online: true)
    }
    func removeSavedCompanion(peerId: String) async throws {}
    func eventStream(onConnected: @escaping @Sendable () -> Void) -> AsyncStream<CoreEvent> { AsyncStream { $0.finish() } }
}

final class AppRoutingAndStateTests: XCTestCase {
    // MARK: - AppStore.resolveCardDestination Matrix

    @MainActor
    func testDouyinVerticalAndLandscapeBothRouteToShortFeedWithResume() {
        let vertical = MediaCard(
            source: .douyin,
            id: "dy-v1",
            title: "竖屏抖音",
            aspect: "9:16",
            progressSec: 18,
            isVertical: true
        )
        let landscape = MediaCard(
            source: .douyin,
            id: "dy-h1",
            title: "横屏抖音",
            aspect: "16:9",
            progressSec: 45,
            isVertical: false
        )
        let liveRoom = MediaCard(
            source: .douyin,
            id: "dy-live",
            title: "抖音直播",
            isLive: true,
            isVertical: true
        )
        let queue = [vertical, landscape, liveRoom]

        let verticalDest = AppStore.resolveCardDestination(vertical, queue: queue, modeInfos: [])
        if case .shortFeed(let cards, let idx, let req, let startSec, let paginationChannelId)? = verticalDest {
            XCTAssertEqual(cards.map(\.id), ["dy-v1", "dy-h1"])
            XCTAssertEqual(idx, 0)
            XCTAssertEqual(req?.id, "dy-v1")
            XCTAssertEqual(startSec, 18.0)
            XCTAssertNil(paginationChannelId)
        } else {
            XCTFail("Expected vertical Douyin card to route to .shortFeed, got \(String(describing: verticalDest))")
        }

        let landscapeDest = AppStore.resolveCardDestination(landscape, queue: queue, modeInfos: [])
        if case .shortFeed(let cards, let idx, let req, let startSec, let paginationChannelId)? = landscapeDest {
            XCTAssertEqual(cards.map(\.id), ["dy-v1", "dy-h1"])
            XCTAssertEqual(idx, 1)
            XCTAssertEqual(req?.id, "dy-h1")
            XCTAssertEqual(startSec, 45.0)
            XCTAssertNil(paginationChannelId)
        } else {
            XCTFail("Expected landscape Douyin card to route to .shortFeed, got \(String(describing: landscapeDest))")
        }
    }

    @MainActor
    func testHongguoRoutingForFeedHistoryAndReservation() {
        let feedDrama = MediaCard(
            source: .hongguo,
            id: "hg-feed",
            title: "热播短剧",
            totalEpisodes: 60,
            isVertical: true
        )
        let otherDrama = MediaCard(
            source: .hongguo,
            id: "hg-other",
            title: "另一部短剧",
            totalEpisodes: 40,
            isVertical: true
        )
        XCTAssertEqual(
            AppStore.resolveCardDestination(feedDrama, queue: [feedDrama, otherDrama], modeInfos: []),
            .detail(feedDrama)
        )

        // Vertical history resume -> single-drama ShortFeedStage so swiping steps episodes, not other dramas.
        let verticalResume = MediaCard(
            source: .hongguo,
            id: "hg-v-resume",
            title: "竖屏续播短剧",
            progressSec: 25,
            episode: 4,
            totalEpisodes: 80,
            isVertical: true
        )
        let vResumeDest = AppStore.resolveCardDestination(
            verticalResume,
            queue: [verticalResume, otherDrama],
            modeInfos: []
        )
        if case .shortFeed(let cards, let idx, let req, let startSec, let paginationChannelId)? = vResumeDest {
            XCTAssertEqual(cards, [verticalResume])
            XCTAssertEqual(idx, 0)
            XCTAssertEqual(req?.episodeIndex, 3)
            XCTAssertEqual(startSec, 25.0)
            XCTAssertNil(paginationChannelId)
        } else {
            XCTFail("Expected vertical Hongguo resume to route to single-card .shortFeed, got \(String(describing: vResumeDest))")
        }

        // Landscape history resume -> LongPlayerStage with resume timestamp and episode index.
        let landscapeResume = MediaCard(
            source: .hongguo,
            id: "hg-h-resume",
            title: "横屏短剧",
            progressSec: 120,
            episode: 2,
            totalEpisodes: 24,
            isVertical: false
        )
        let hResumeDest = AppStore.resolveCardDestination(
            landscapeResume,
            queue: [landscapeResume, otherDrama],
            modeInfos: []
        )
        if case .longPlayer(let card, let req, let queue, let startSec)? = hResumeDest {
            XCTAssertEqual(card, landscapeResume)
            XCTAssertEqual(req.episodeIndex, 1)
            XCTAssertTrue(queue.isEmpty)
            XCTAssertEqual(startSec, 120.0)
        } else {
            XCTFail("Expected landscape Hongguo resume to route to .longPlayer, got \(String(describing: hResumeDest))")
        }

        // Unreleased reservation -> nil (blocked from playback/detail).
        let reservation = MediaCard(
            source: .hongguo,
            id: "hg-upcoming",
            title: "预约新剧",
            isVertical: true,
            extra: ["reservationOnly": .bool(true)]
        )
        XCTAssertNil(AppStore.resolveCardDestination(reservation, queue: [reservation], modeInfos: []))
    }

    @MainActor
    func testYouTubeNormalVideoAndShortsRouting() {
        let video1 = MediaCard(
            source: .youtube,
            id: "yt-v1",
            title: "4K Documentary",
            progressSec: 90,
            isVertical: false
        )
        let video2 = MediaCard(
            source: .youtube,
            id: "yt-v2",
            title: "Next Video",
            isVertical: false
        )
        let short1 = MediaCard(
            source: .youtube,
            id: "yt-s1",
            title: "Short Clip 1",
            progressSec: 12,
            isVertical: true
        )
        let short2 = MediaCard(
            source: .youtube,
            id: "yt-s2",
            title: "Short Clip 2",
            isVertical: true
        )
        let mixedQueue = [video1, short1, video2, short2]

        let videoDest = AppStore.resolveCardDestination(video1, queue: mixedQueue, modeInfos: [])
        if case .longPlayer(let card, let req, let queue, let startSec)? = videoDest {
            XCTAssertEqual(card.id, "yt-v1")
            XCTAssertEqual(req.source, .youtube)
            XCTAssertEqual(queue.map(\.id), ["yt-v1", "yt-v2"])
            XCTAssertEqual(startSec, 90.0)
        } else {
            XCTFail("Expected YouTube normal video to route to .longPlayer, got \(String(describing: videoDest))")
        }

        let shortDest = AppStore.resolveCardDestination(short1, queue: mixedQueue, modeInfos: [])
        if case .shortFeed(let cards, let idx, let req, let startSec, _)? = shortDest {
            XCTAssertEqual(cards.map(\.id), ["yt-s1", "yt-s2"])
            XCTAssertEqual(idx, 0)
            XCTAssertEqual(req?.id, "yt-s1")
            XCTAssertEqual(startSec, 12.0)
        } else {
            XCTFail("Expected YouTube Short to route to .shortFeed, got \(String(describing: shortDest))")
        }
    }

    @MainActor
    func testDiskVideoAndAudioRouting() {
        let folder = MediaCard(
            source: .tvbox,
            id: "remote:d1:/movies",
            title: "movies",
            extra: ["folder": .bool(true)]
        )
        let videoA = MediaCard(
            source: .tvbox,
            id: "remote:d1:/movies/ep01.mp4",
            title: "ep01.mp4",
            progressSec: 300
        )
        let videoB = MediaCard(
            source: .tvbox,
            id: "remote:d1:/movies/ep02.mkv",
            title: "ep02.mkv"
        )
        let audioMP3 = MediaCard(
            source: .tvbox,
            id: "remote:d1:/music/track01.mp3",
            title: "track01.mp3",
            progressSec: 65
        )
        let audioFLAC = MediaCard(
            source: .tvbox,
            id: "remote:d1:/music/hires.flac",
            title: "hires.flac",
            progressSec: 120
        )
        let folderItems = [folder, videoA, audioMP3, videoB, audioFLAC]

        let videoDest = AppStore.resolveCardDestination(videoA, queue: folderItems, modeInfos: [])
        if case .longPlayer(let card, let req, let queue, let startSec)? = videoDest {
            XCTAssertEqual(card.id, videoA.id)
            XCTAssertEqual(req.id, videoA.id)
            XCTAssertEqual(queue.map(\.id), [videoA.id, videoB.id])
            XCTAssertEqual(startSec, 300.0)
        } else {
            XCTFail("Expected remote disk video to route to .longPlayer, got \(String(describing: videoDest))")
        }

        for audioCard in [audioMP3, audioFLAC] {
            let audioDest = AppStore.resolveCardDestination(audioCard, queue: folderItems, modeInfos: [])
            if case .audioPlayer(let card, let req, let startSec)? = audioDest {
                XCTAssertEqual(card.id, audioCard.id)
                XCTAssertEqual(req.id, audioCard.id)
                XCTAssertEqual(startSec, Double(audioCard.progressSec))
            } else {
                XCTFail("Expected remote disk audio \(audioCard.title) to route to .audioPlayer, got \(String(describing: audioDest))")
            }
        }
    }

    @MainActor
    func testPluginShortDramaFanqieAndLiveRouting() {
        let singleDongpian = MediaCard(
            source: .dongpian,
            id: "dp-short-1",
            title: "竖屏单集短片",
            totalEpisodes: 1,
            isVertical: true
        )
        let multiDongpian = MediaCard(
            source: .dongpian,
            id: "dp-drama-2",
            title: "竖屏多集短剧",
            totalEpisodes: 24,
            isVertical: true
        )

        if case .shortFeed(let cards, let idx, _, _, _)? = AppStore.resolveCardDestination(
            singleDongpian,
            queue: [singleDongpian, multiDongpian],
            modeInfos: []
        ) {
            XCTAssertEqual(cards, [singleDongpian])
            XCTAssertEqual(idx, 0)
        } else {
            XCTFail("Expected single-ep vertical dongpian card to route to .shortFeed")
        }

        XCTAssertEqual(
            AppStore.resolveCardDestination(multiDongpian, queue: [multiDongpian], modeInfos: []),
            .detail(multiDongpian)
        )

        // Fanqie novel -> .detail
        let novel = MediaCard(source: .fanqie, id: "book-720001", title: "四季")
        XCTAssertEqual(AppStore.resolveCardDestination(novel, queue: [novel], modeInfos: []), .detail(novel))

        // Live room -> .longPlayer with nil startAtSec
        let liveRoom = MediaCard(source: .live, id: "room-888", title: "游戏直播", isLive: true)
        if case .longPlayer(let card, let req, let queue, let startSec)? = AppStore.resolveCardDestination(
            liveRoom,
            queue: [liveRoom],
            modeInfos: []
        ) {
            XCTAssertEqual(card, liveRoom)
            XCTAssertEqual(req.source, .live)
            XCTAssertEqual(queue, [liveRoom])
            XCTAssertNil(startSec)
        } else {
            XCTFail("Expected live room to route to .longPlayer")
        }
    }

    // MARK: - AppStore Navigation Stack

    @MainActor
    func testAppStoreNavigationStackPushPopAndTransitionID() {
        let store = AppStore()
        let cardA = MediaCard(source: .bili, id: "BV1A", title: "视频 A")
        let reqA = PlayRequest(source: .bili, id: "BV1A")
        let initialID = store.destinationTransitionID

        XCTAssertEqual(store.destination, .browse)

        store.pushDestination(.detail(cardA))
        XCTAssertEqual(store.destination, .detail(cardA))
        XCTAssertEqual(store.destinationTransitionID, initialID + 1)

        store.pushDestination(.longPlayer(card: cardA, initialRequest: reqA, queue: [], startAtSec: nil))
        XCTAssertEqual(store.destination, .longPlayer(card: cardA, initialRequest: reqA, queue: [], startAtSec: nil))
        XCTAssertEqual(store.destinationTransitionID, initialID + 2)

        store.popDestination()
        XCTAssertEqual(store.destination, .detail(cardA))
        XCTAssertEqual(store.destinationTransitionID, initialID + 3)

        store.popDestination()
        XCTAssertEqual(store.destination, .browse)
        XCTAssertEqual(store.destinationTransitionID, initialID + 4)
    }

    // MARK: - FeedCacheStore Invalidation Epoch

    @MainActor
    func testFeedCacheStoreInvalidationEpochIncrementsOnAllMutations() {
        let cache = FeedCacheStore()
        XCTAssertEqual(cache.invalidationEpoch, 0)

        cache.invalidate(mode: .douyin)
        XCTAssertEqual(cache.invalidationEpoch, 1)

        cache.invalidateAll()
        XCTAssertEqual(cache.invalidationEpoch, 2)

        cache.trimMemory()
        XCTAssertEqual(cache.invalidationEpoch, 3)

        cache.trimMemory(keepingActiveKey: "bili/discover")
        XCTAssertEqual(cache.invalidationEpoch, 4)
    }

    // MARK: - WebLoginSheet Cookie Filtering

    func testWebLoginFilterCookiesExcludesExpiredAndCrossDomainSSOCookies() throws {
        let fanqieSite = try XCTUnwrap(WebLoginSite.site(for: .fanqie))
        let now = Date()

        func makeCookie(name: String, value: String, domain: String, expires: Date? = nil) throws -> HTTPCookie {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: "/",
            ]
            if let expires {
                props[.expires] = expires
            } else {
                props[.discard] = "TRUE"
            }
            return try XCTUnwrap(HTTPCookie(properties: props))
        }

        let validFanqie = try makeCookie(
            name: "sessionid",
            value: "fq-session-ok",
            domain: ".fanqienovel.com",
            expires: now.addingTimeInterval(3600)
        )
        let sessionFanqie = try makeCookie(
            name: "sid_tt",
            value: "fq-sid-session",
            domain: "fanqienovel.com",
            expires: nil
        )
        let expiredFanqie = try makeCookie(
            name: "uid_tt",
            value: "expired-uid",
            domain: ".fanqienovel.com",
            expires: now.addingTimeInterval(-120)
        )
        let douyinSSO = try makeCookie(
            name: "sessionid",
            value: "douyin-sso-must-not-leak",
            domain: ".douyin.com",
            expires: now.addingTimeInterval(3600)
        )
        let bytedanceSSO = try makeCookie(
            name: "ttwid",
            value: "bd-sso",
            domain: ".bytedance.com",
            expires: now.addingTimeInterval(3600)
        )

        let filtered = WebLoginSheet.filterCookies(
            [validFanqie, sessionFanqie, expiredFanqie, douyinSSO, bytedanceSSO],
            for: fanqieSite,
            now: now
        )

        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(Set(filtered.map(\.name)), ["sessionid", "sid_tt"])
        XCTAssertEqual(filtered.first(where: { $0.name == "sessionid" })?.value, "fq-session-ok")
        XCTAssertFalse(filtered.contains(where: { $0.name == "uid_tt" }))
        XCTAssertFalse(filtered.contains(where: { $0.domain?.contains("douyin.com") == true }))
        XCTAssertTrue(WebLoginSheet.hasRequiredCookies(filtered, for: fanqieSite))
    }

    // MARK: - CompanionPairView Manual Address Parsing

    func testCompanionParseManualAddressHandlesFullwidthChinesePunctuationAndIPv6() {
        // Fullwidth Chinese colon and period.
        let fullwidthIPv4 = CompanionPairView.parseManualAddress("192。168。1。10：43220")
        XCTAssertEqual(fullwidthIPv4?.host, "192.168.1.10")
        XCTAssertEqual(fullwidthIPv4?.port, 43220)

        let fullwidthHTTP = CompanionPairView.parseManualAddress("  http://192。168。1。20：43221/remote  ")
        XCTAssertEqual(fullwidthHTTP?.host, "192.168.1.20")
        XCTAssertEqual(fullwidthHTTP?.port, 43221)

        let fullwidthHostOnly = CompanionPairView.parseManualAddress("192。168。1。10")
        XCTAssertEqual(fullwidthHostOnly?.host, "192.168.1.10")
        XCTAssertEqual(fullwidthHostOnly?.port, 0)

        // Bracketed IPv6 (ASCII and Chinese brackets / colons).
        let bracketedIPv6 = CompanionPairView.parseManualAddress("[::1]:43220")
        XCTAssertEqual(bracketedIPv6?.host, "::1")
        XCTAssertEqual(bracketedIPv6?.port, 43220)

        let fullwidthBracketedIPv6 = CompanionPairView.parseManualAddress("【2001：db8：：1】：43220")
        XCTAssertEqual(fullwidthBracketedIPv6?.host, "2001:db8::1")
        XCTAssertEqual(fullwidthBracketedIPv6?.port, 43220)

        let bracketedZoneIPv6 = CompanionPairView.parseManualAddress("[fe80::1%en0]")
        XCTAssertEqual(bracketedZoneIPv6?.host, "fe80::1%en0")
        XCTAssertEqual(bracketedZoneIPv6?.port, 0)

        // Unbracketed IPv6 literals.
        let bareLoopback = CompanionPairView.parseManualAddress("::1")
        XCTAssertEqual(bareLoopback?.host, "::1")
        XCTAssertEqual(bareLoopback?.port, 0)

        let bareGlobal = CompanionPairView.parseManualAddress("2001:db8::42")
        XCTAssertEqual(bareGlobal?.host, "2001:db8::42")
        XCTAssertEqual(bareGlobal?.port, 0)

        let bareZone = CompanionPairView.parseManualAddress("fe80::1%en0")
        XCTAssertEqual(bareZone?.host, "fe80::1%en0")
        XCTAssertEqual(bareZone?.port, 0)

        // Invalid addresses return nil.
        XCTAssertNil(CompanionPairView.parseManualAddress(""))
        XCTAssertNil(CompanionPairView.parseManualAddress("192.168.1.10:0"))
        XCTAssertNil(CompanionPairView.parseManualAddress("192.168.1.10:70000"))
        XCTAssertNil(CompanionPairView.parseManualAddress("[::1"))
        XCTAssertNil(CompanionPairView.parseManualAddress("not:a:valid:ipv6"))
    }

    // MARK: - ShortFeed Pagination Guard & WebLogin Proxy Isolation

    @MainActor
    func testShortFeedPaginationGuardProtectsEpisodeSteppingAndSingleDramaLaunches() {
        // Multi-card Discover short feed -> allowed.
        XCTAssertTrue(
            ShortFeedStage.shouldAllowFeedPagination(
                feedCount: 10,
                isEpisodeStepping: false,
                hasEpisodes: false,
                hasInitialRequest: false
            )
        )
        // Single-card Hongguo / dongpian multi-episode launch -> MUST NOT paginate unrelated dramas!
        XCTAssertFalse(
            ShortFeedStage.shouldAllowFeedPagination(
                feedCount: 1,
                isEpisodeStepping: true,
                hasEpisodes: true,
                hasInitialRequest: true
            )
        )
        XCTAssertFalse(
            ShortFeedStage.shouldAllowFeedPagination(
                feedCount: 1,
                isEpisodeStepping: false,
                hasEpisodes: true,
                hasInitialRequest: false
            )
        )
        XCTAssertFalse(
            ShortFeedStage.shouldAllowFeedPagination(
                feedCount: 1,
                isEpisodeStepping: false,
                hasEpisodes: false,
                hasInitialRequest: false
            )
        )
        XCTAssertFalse(
            ShortFeedStage.shouldAllowFeedPagination(
                feedCount: 5,
                isEpisodeStepping: false,
                hasEpisodes: false,
                hasInitialRequest: true
            )
        )
    }

    @MainActor
    func testWebLoginProxyIsolatesOverseasPlatformsFromDomesticLogins() {
        let store = AppStore()
        store.settings.proxyUrl = "http://127.0.0.1:7890"

        XCTAssertEqual(store.webLoginProxy(for: .tiktok), "http://127.0.0.1:7890")
        XCTAssertEqual(store.webLoginProxy(for: .youtube), "http://127.0.0.1:7890")
        XCTAssertEqual(store.webLoginProxy(for: .douyin), "")
        XCTAssertEqual(store.webLoginProxy(for: .fanqie), "")
        XCTAssertEqual(store.webLoginProxy(for: .bili), "")
        XCTAssertEqual(store.webLoginProxy(for: .ximalaya), "")
    }

    // MARK: - PlaybackController Background Audio, Rate Reset & Live Invalidation

    @MainActor
    func testPlaybackControllerAudioToVideoFailureClearsMiniBarAndSessionsInvalidatedReloads() async {
        let client = StubCoreClient()
        let controller = PlaybackController(client: client, imageLoader: nil)

        // 1. Start a Ximalaya audio session at 2.5× speed.
        let audioCard = MediaCard(source: .ximalaya, id: "xm-1", title: "三体有声书")
        let audioReq = PlayRequest(source: .ximalaya, id: "xm-1", episodeIndex: 0)
        client.nextPlayResult = .success(
            PlaySession(
                sessionId: "s-audio",
                source: .ximalaya,
                id: "xm-1",
                title: "三体有声书",
                streamUrl: "http://127.0.0.1:1/audio.m4a",
                streamType: "progressive"
            )
        )
        await controller.play(card: audioCard, request: audioReq, settings: CoreSettings(), autoPlay: false)
        controller.setRate(2.5)
        XCTAssertTrue(controller.isAudioBackgroundActive)
        XCTAssertEqual(controller.miniPlayerCard?.id, "xm-1")
        XCTAssertEqual(controller.playbackRate, 2.5, accuracy: 0.01)

        // 2. Switching to a video whose /play fails must clear stale GlobalAudioMiniBar state immediately.
        let videoCard = MediaCard(source: .bili, id: "BVfail", title: "失败视频")
        let videoReq = PlayRequest(source: .bili, id: "BVfail")
        client.nextPlayResult = .failure(
            CoreAPIError(status: 500, detail: ErrorDetail(code: "upstream", message: "boom"))
        )
        await controller.play(card: videoCard, request: videoReq, settings: CoreSettings(), autoPlay: false)
        XCTAssertFalse(controller.isAudioBackgroundActive)
        XCTAssertNil(controller.miniPlayerCard)
        XCTAssertNotNil(controller.errorMessage)

        // 3. Successful video playback resets audio 2.5× rate back to 1.0×, and sessionsInvalidated triggers reload.
        client.nextPlayResult = .success(
            PlaySession(
                sessionId: "s-live",
                source: .live,
                id: "room-1",
                title: "直播间",
                isLive: true,
                streamUrl: "http://127.0.0.1:1/live.m3u8",
                streamType: "hls"
            )
        )
        await controller.play(card: MediaCard(source: .live, id: "room-1", title: "直播间", isLive: true), request: PlayRequest(source: .live, id: "room-1"), settings: CoreSettings(), autoPlay: false)
        XCTAssertEqual(controller.playbackRate, 1.0, accuracy: 0.01)

        let beforeResumeCalls = client.playCallCount
        await controller.handleCoreResumed(portsChanged: false, sessionsInvalidated: true, settings: CoreSettings())
        XCTAssertEqual(client.playCallCount, beforeResumeCalls + 1)

        // 4. Explicit stop resets rate and clears active background keep-alive.
        controller.setRate(1.5)
        controller.stop()
        XCTAssertEqual(controller.playbackRate, 1.0, accuracy: 0.01)
        XCTAssertFalse(controller.hasActiveBackgroundKeepAlive)
    }

    // MARK: - 0.3.2 User Card Guard, Theme Luminance & Core URL Matching

    @MainActor
    func testUserCardRoutesToCreatorProfileForDouyinAndGuardsUnsupportedModes() {
        let idPrefixedUser = MediaCard(
            source: .douyin,
            id: "user:MS4wLjABAAAA1234",
            title: "抖音创作者",
            isVertical: true
        )
        let extraAuthorUser = MediaCard(
            source: .douyin,
            id: "u-fallback",
            title: "抖音关注博主",
            authorId: "MS4wLjABAAAA5678",
            extra: ["kind": .string("user")]
        )
        let emptyAuthorDouyinUser = MediaCard(
            source: .douyin,
            id: "user:",
            title: "无ID创作者"
        )
        let extraKindUser = MediaCard(
            source: .bili,
            id: "mid-998877",
            title: "B站UP主",
            extra: ["kind": .string("user")]
        )
        let normalVideo = MediaCard(
            source: .douyin,
            id: "aweme-778899",
            title: "普通短视频",
            isVertical: true
        )

        XCTAssertTrue(idPrefixedUser.isUserCard)
        XCTAssertEqual(idPrefixedUser.creatorAuthorId, "MS4wLjABAAAA1234")
        XCTAssertTrue(idPrefixedUser.supportsCreatorProfile)

        XCTAssertTrue(extraAuthorUser.isUserCard)
        XCTAssertEqual(extraAuthorUser.creatorAuthorId, "MS4wLjABAAAA5678")
        XCTAssertTrue(extraAuthorUser.supportsCreatorProfile)

        XCTAssertTrue(emptyAuthorDouyinUser.isUserCard)
        XCTAssertEqual(emptyAuthorDouyinUser.creatorAuthorId, "")
        XCTAssertFalse(emptyAuthorDouyinUser.supportsCreatorProfile)

        XCTAssertTrue(extraKindUser.isUserCard)
        XCTAssertFalse(extraKindUser.supportsCreatorProfile)
        XCTAssertFalse(normalVideo.isUserCard)

        XCTAssertEqual(
            AppStore.resolveCardDestination(idPrefixedUser, queue: [idPrefixedUser], modeInfos: []),
            .creator(idPrefixedUser)
        )
        XCTAssertEqual(
            AppStore.resolveCardDestination(extraAuthorUser, queue: [extraAuthorUser], modeInfos: []),
            .creator(extraAuthorUser)
        )
        XCTAssertNil(AppStore.resolveCardDestination(emptyAuthorDouyinUser, queue: [emptyAuthorDouyinUser], modeInfos: []))
        XCTAssertNil(AppStore.resolveCardDestination(extraKindUser, queue: [extraKindUser], modeInfos: []))
        XCTAssertNotNil(AppStore.resolveCardDestination(normalVideo, queue: [normalVideo], modeInfos: []))

        let store = AppStore()
        // Unsupported user card (e.g. Bili UP) remains guarded and shows toast.
        store.openCard(extraKindUser, queue: [extraKindUser])
        XCTAssertEqual(store.destination, .browse)
        XCTAssertEqual(store.toastState.message, "创作者主页功能敬请期待")

        // Supported Douyin creator card opens CreatorProfileView directly.
        store.openCard(idPrefixedUser, queue: [idPrefixedUser])
        XCTAssertEqual(store.destination, .creator(idPrefixedUser))
    }

    func testDuoThemeOnAccentColorRespectsRelativeLuminance() {
        // High-luminance built-in accent (TikTok #25F4EE) receives dark background foreground.
        XCTAssertEqual(DuoTheme.onAccentColor(for: .tiktok), DuoTheme.background)
        // Darker built-in accents receive light textPrimary foreground.
        XCTAssertEqual(DuoTheme.onAccentColor(for: .douyin), DuoTheme.textPrimary)
        XCTAssertEqual(DuoTheme.onAccentColor(for: .youtube), DuoTheme.textPrimary)
        XCTAssertEqual(DuoTheme.onAccentColor(for: .tvbox), DuoTheme.textPrimary)

        // Dynamic plugin ModeInfo accent colors follow WCAG relative luminance threshold.
        let lightPlugin = ModeInfo(
            id: CoreMode("plugin-sun"),
            name: "Sun",
            label: "亮色插件",
            accentColor: "#FDE047"
        )
        let darkPlugin = ModeInfo(
            id: CoreMode("plugin-navy"),
            name: "Navy",
            label: "深色插件",
            accentColor: "#1D4ED8"
        )
        XCTAssertEqual(
            DuoTheme.onAccentColor(for: lightPlugin.id, modeInfos: [lightPlugin, darkPlugin]),
            DuoTheme.background
        )
        XCTAssertEqual(
            DuoTheme.onAccentColor(for: darkPlugin.id, modeInfos: [lightPlugin, darkPlugin]),
            DuoTheme.textPrimary
        )
    }

    func testCoreClientIsCoreURLRejectsNilHostsAndMismatchedPorts() throws {
        let client = CoreClient(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:43210", token: "secret"))

        let valid = try XCTUnwrap(URL(string: "http://127.0.0.1:43210/api/v1/image?url=a"))
        let wrongPort = try XCTUnwrap(URL(string: "http://127.0.0.1:43211/api/v1/image?url=a"))
        let wrongHost = try XCTUnwrap(URL(string: "https://example.com:43210/api/v1/image?url=a"))
        let relative = try XCTUnwrap(URL(string: "/api/v1/image?url=a"))
        let dataURL = try XCTUnwrap(URL(string: "data:text/plain,hello"))

        XCTAssertTrue(client.isCoreURL(valid))
        XCTAssertFalse(client.isCoreURL(wrongPort))
        XCTAssertFalse(client.isCoreURL(wrongHost))
        XCTAssertFalse(client.isCoreURL(relative))
        XCTAssertFalse(client.isCoreURL(dataURL))
        // Even if apiBaseURL has no host, nil == nil must NEVER match.
        XCTAssertFalse(CoreClient.isCoreURL(relative, apiBaseURL: "/relative-base"))
        XCTAssertFalse(CoreClient.isCoreURL(dataURL, apiBaseURL: "data:text/plain,base"))
    }

    @MainActor
    func testApplySavedSettingsClearsLastModeWhenDefaultModeChangesEvenAfterBindingMutation() {
        let defaults = UserDefaults.standard
        let lastModeKey = "duoflow.ios.lastMode"
        let priorLastMode = defaults.string(forKey: lastModeKey)
        defer {
            if let priorLastMode {
                defaults.set(priorLastMode, forKey: lastModeKey)
            } else {
                defaults.removeObject(forKey: lastModeKey)
            }
        }

        let store = AppStore()
        store.selectMode(.bili)
        XCTAssertEqual(defaults.string(forKey: lastModeKey), CoreMode.bili.id)

        // Simulate SettingsView mutating `$store.settings` via `@Binding` before invoking `onSettingsSaved`.
        var updated = store.settings
        updated.defaultMode = .douyin
        store.settings = updated
        store.applySavedSettings(updated)

        XCTAssertNil(defaults.string(forKey: lastModeKey))
    }

    @MainActor
    func testResolveCardDestinationFallsBackToTappedCardWhenExcludedFromFilteredQueue() {
        // 1. Vertical-mode plugin card (`modeInfo.isVertical == true, card.isVertical == false`) is excluded
        //    from `$0.isVertical` filter — must open `[tappedCard]` rather than `filtered[0]`.
        let pluginMode = CoreMode("plugin-vertical")
        let pluginModeInfo = ModeInfo(
            id: pluginMode,
            name: "VerticalPlugin",
            label: "竖屏插件",
            isVertical: true
        )
        let otherVerticalCard = MediaCard(
            source: pluginMode,
            id: "pv-other",
            title: "队列首位竖屏卡",
            totalEpisodes: 1,
            isVertical: true
        )
        let tappedLandscapePluginCard = MediaCard(
            source: pluginMode,
            id: "pv-tapped",
            title: "被点击的非竖屏标记卡",
            totalEpisodes: 1,
            isVertical: false
        )
        let pluginDest = AppStore.resolveCardDestination(
            tappedLandscapePluginCard,
            queue: [otherVerticalCard],
            modeInfos: [pluginModeInfo]
        )
        if case .shortFeed(let cards, let idx, _, _, _)? = pluginDest {
            XCTAssertEqual(cards, [tappedLandscapePluginCard])
            XCTAssertEqual(idx, 0)
        } else {
            XCTFail("Expected fallback to [tappedLandscapePluginCard], got \(String(describing: pluginDest))")
        }

        // 2. Douyin card absent from `filtered` (e.g. unrelated queue or multi-ep) must never open `filtered[0]`.
        let otherDouyin = MediaCard(source: .douyin, id: "dy-other", title: "其他抖音", isVertical: true)
        let tappedDouyin = MediaCard(source: .douyin, id: "dy-target", title: "目标抖音", totalEpisodes: 2, isVertical: true)
        let douyinDest = AppStore.resolveCardDestination(tappedDouyin, queue: [otherDouyin, tappedDouyin], modeInfos: [])
        if case .shortFeed(let cards, let idx, _, _, _)? = douyinDest {
            XCTAssertEqual(cards, [tappedDouyin])
            XCTAssertEqual(idx, 0)
        } else {
            XCTFail("Expected fallback to [tappedDouyin], got \(String(describing: douyinDest))")
        }

        // 3. YouTube Short absent from `queue` must open `[tappedShort]` instead of `shortsQueue[0]`.
        let otherShort = MediaCard(source: .youtube, id: "yt-s-other", title: "其他 Short", isVertical: true)
        let tappedShort = MediaCard(source: .youtube, id: "yt-s-target", title: "目标 Short", isVertical: true)
        let ytDest = AppStore.resolveCardDestination(tappedShort, queue: [otherShort], modeInfos: [])
        if case .shortFeed(let cards, let idx, _, _, _)? = ytDest {
            XCTAssertEqual(cards, [tappedShort])
            XCTAssertEqual(idx, 0)
        } else {
            XCTFail("Expected fallback to [tappedShort], got \(String(describing: ytDest))")
        }
    }

    @MainActor
    func testPushDestinationStopsActiveNonPiPPlayerWhenPushingReaderOrDetail() async {
        let client = StubCoreClient(
            session: PlaySession(
                sessionId: "s-vid",
                source: .bili,
                id: "BV1",
                title: "视频",
                streamUrl: "http://127.0.0.1:1/v.m3u8",
                streamType: "hls"
            )
        )
        let controller = PlaybackController(client: client, imageLoader: nil)
        let store = AppStore()
        store.playbackController = controller

        let videoCard = MediaCard(source: .bili, id: "BV1", title: "视频")
        let videoReq = PlayRequest(source: .bili, id: "BV1")
        store.pushDestination(.longPlayer(card: videoCard, initialRequest: videoReq, queue: [], startAtSec: nil))
        await controller.play(card: videoCard, request: videoReq, settings: CoreSettings(), autoPlay: false)
        XCTAssertNotNil(controller.session)
        XCTAssertFalse(controller.isAudioBackgroundActive)

        // Pushing Reader over active non-PiP video player (e.g. Fanqie companion handoff) must stop playback.
        let novel = MediaCard(source: .fanqie, id: "book-1", title: "测试小说")
        store.openReader(book: novel, itemId: "ch-1")
        XCTAssertEqual(store.destination, .reader(book: novel, initialItemId: "ch-1"))
        XCTAssertNil(controller.session)

        // Pushing Detail over active non-PiP ShortFeed (e.g. remote.open) must also stop playback.
        let shortCard = MediaCard(source: .douyin, id: "dy-1", title: "短视频", isVertical: true)
        let shortReq = PlayRequest(source: .douyin, id: "dy-1")
        client.nextPlaySession = PlaySession(
            sessionId: "s-dy",
            source: .douyin,
            id: "dy-1",
            title: "短视频",
            streamUrl: "http://127.0.0.1:1/dy.mp4",
            streamType: "progressive"
        )
        store.pushDestination(.shortFeed(cards: [shortCard], startIndex: 0, initialRequest: nil, startAtSec: nil))
        await controller.play(card: shortCard, request: shortReq, settings: CoreSettings(), autoPlay: false)
        XCTAssertNotNil(controller.session)

        let detailCard = MediaCard(source: .bili, id: "BV2", title: "详情页目标")
        store.openCard(detailCard)
        XCTAssertEqual(store.destination, .detail(detailCard))
        XCTAssertNil(controller.session)

        // Background audio session (Ximalaya) stays alive when navigating to Reader/Detail.
        let audioCard = MediaCard(source: .ximalaya, id: "xm-9", title: "后台有声书")
        let audioReq = PlayRequest(source: .ximalaya, id: "xm-9")
        client.nextPlaySession = PlaySession(
            sessionId: "s-xm",
            source: .ximalaya,
            id: "xm-9",
            title: "后台有声书",
            streamUrl: "http://127.0.0.1:1/xm.m4a",
            streamType: "progressive"
        )
        store.pushDestination(.audioPlayer(card: audioCard, initialRequest: audioReq, startAtSec: nil))
        await controller.play(card: audioCard, request: audioReq, settings: CoreSettings(), autoPlay: false)
        XCTAssertTrue(controller.isAudioBackgroundActive)

        store.openReader(book: novel, itemId: "ch-2")
        XCTAssertEqual(store.destination, .reader(book: novel, initialItemId: "ch-2"))
        XCTAssertNotNil(controller.session)
        XCTAssertTrue(controller.isAudioBackgroundActive)

        controller.stop()
    }

    @MainActor
    func testResolveRestoredShortFeedPreservesPaginationAndIncludesPaginatedCard() {
        let c0 = MediaCard(source: .douyin, id: "dy-0", title: "0", isVertical: true)
        let c1 = MediaCard(source: .douyin, id: "dy-1", title: "1", isVertical: true)
        let c2 = MediaCard(source: .douyin, id: "dy-2", title: "2", isVertical: true)
        let c9 = MediaCard(source: .douyin, id: "dy-9", title: "9 (paginated)", isVertical: true)
        let lastReq = PlayRequest(source: .douyin, id: "dy-9")

        // 1. Multi-card Discover feed where activeCard is still in initial `cards`:
        //    must keep `initialRequest == nil` so pagination remains enabled.
        let inList = AppStore.resolveRestoredShortFeed(
            savedCards: [c0, c1, c2],
            savedStartIndex: 0,
            savedRequest: nil,
            activeCard: c1,
            lastRequest: PlayRequest(source: .douyin, id: "dy-1"),
            resumeSec: nil
        )
        if case .shortFeed(let cards, let idx, let req, _, let paginationChannelId) = inList {
            XCTAssertEqual(cards.map(\.id), ["dy-0", "dy-1", "dy-2"])
            XCTAssertEqual(idx, 1)
            XCTAssertNil(req)
            XCTAssertNil(paginationChannelId)
        } else {
            XCTFail("Expected .shortFeed, got \(inList)")
        }

        // 2. Multi-card Discover feed where user paginated beyond initial `cards` before PiP:
        //    must append `activeCard`, point `startIndex` to it, and preserve `initialRequest == nil`.
        let paginated = AppStore.resolveRestoredShortFeed(
            savedCards: [c0, c1, c2],
            savedStartIndex: 0,
            savedRequest: nil,
            activeCard: c9,
            lastRequest: lastReq,
            resumeSec: 12.5,
            paginationChannelId: "recommend"
        )
        if case .shortFeed(let cards, let idx, let req, let startSec, let paginationChannelId) = paginated {
            XCTAssertEqual(cards.map(\.id), ["dy-0", "dy-1", "dy-2", "dy-9"])
            XCTAssertEqual(idx, 3)
            XCTAssertNil(req)
            XCTAssertEqual(startSec, 12.5)
            XCTAssertEqual(paginationChannelId, "recommend")
        } else {
            XCTFail("Expected .shortFeed, got \(paginated)")
        }

        // 3. Single-card episode-stepping short drama that advanced to next season:
        //    must remain single-card `[drama2]` with explicit `lastRequest` and nil `paginationChannelId`.
        let drama1 = MediaCard(source: .hongguo, id: "hg-1", title: "第一季", totalEpisodes: 60, isVertical: true)
        let drama2 = MediaCard(source: .hongguo, id: "hg-2", title: "第二季", totalEpisodes: 50, isVertical: true)
        let savedDramaReq = PlayRequest(source: .hongguo, id: "hg-1", episodeIndex: 10)
        let nextSeasonReq = PlayRequest(source: .hongguo, id: "hg-2", episodeIndex: 2)
        let singleDrama = AppStore.resolveRestoredShortFeed(
            savedCards: [drama1],
            savedStartIndex: 0,
            savedRequest: savedDramaReq,
            activeCard: drama2,
            lastRequest: nextSeasonReq,
            resumeSec: nil,
            paginationChannelId: "recommend"
        )
        if case .shortFeed(let cards, let idx, let req, _, let paginationChannelId) = singleDrama {
            XCTAssertEqual(cards, [drama2])
            XCTAssertEqual(idx, 0)
            XCTAssertEqual(req, nextSeasonReq)
            XCTAssertNil(paginationChannelId)
        } else {
            XCTFail("Expected .shortFeed, got \(singleDrama)")
        }
    }

    @MainActor
    func testPlaybackControllerRemoteCommandsAndNowPlayingLifecycle() async {
        let singleSession = PlaySession(
            sessionId: "s-single",
            source: .bili,
            id: "BVsingle",
            title: "单集视频",
            streamUrl: "http://127.0.0.1:1/single.mp4",
            streamType: "progressive"
        )
        let client = StubCoreClient(session: singleSession)
        let controller = PlaybackController(client: client, imageLoader: nil)
        let center = MPRemoteCommandCenter.shared()

        // Freshly initialized controller must leave all 8 remote commands disabled (never hijack other apps).
        XCTAssertFalse(center.playCommand.isEnabled)
        XCTAssertFalse(center.pauseCommand.isEnabled)
        XCTAssertFalse(center.togglePlayPauseCommand.isEnabled)
        XCTAssertFalse(center.changePlaybackPositionCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)

        // Single-episode video enables transport/seek, but keeps next/previous disabled even when stage registers closures.
        let singleCard = MediaCard(source: .bili, id: "BVsingle", title: "单集视频")
        let ownerID = UUID()
        controller.registerStageCallbacks(
            ownerID: ownerID,
            canAutoAdvanceNext: { false },
            canAutoAdvancePrevious: { false },
            onRemoteNextTrack: {},
            onRemotePreviousTrack: {}
        )
        await controller.play(
            card: singleCard,
            request: PlayRequest(source: .bili, id: "BVsingle"),
            settings: CoreSettings(),
            autoPlay: false
        )
        XCTAssertTrue(center.playCommand.isEnabled)
        XCTAssertTrue(center.pauseCommand.isEnabled)
        XCTAssertTrue(center.changePlaybackPositionCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)

        // Multi-episode video at currentEpisodeIndex 1/3 enables both previousTrack and nextTrack.
        client.nextPlaySession = PlaySession(
            sessionId: "s-multi",
            source: .bili,
            id: "BVmulti",
            title: "多集视频",
            streamUrl: "http://127.0.0.1:1/ep2.mp4",
            streamType: "progressive",
            episodes: [
                Episode(index: 0, id: "e1", title: "P1", url: "u1"),
                Episode(index: 1, id: "e2", title: "P2", url: "u2"),
                Episode(index: 2, id: "e3", title: "P3", url: "u3"),
            ],
            currentEpisodeIndex: 1
        )
        let multiCard = MediaCard(source: .bili, id: "BVmulti", title: "多集视频", totalEpisodes: 3)
        await controller.play(
            card: multiCard,
            request: PlayRequest(source: .bili, id: "BVmulti", episodeIndex: 1),
            settings: CoreSettings(),
            autoPlay: false
        )
        XCTAssertTrue(center.nextTrackCommand.isEnabled)
        XCTAssertTrue(center.previousTrackCommand.isEnabled)

        // Switching to a failing client.play() must clear Now Playing, set .stopped, and disable all remote commands.
        client.nextPlayResult = .failure(
            CoreAPIError(status: 500, detail: ErrorDetail(code: "upstream", message: "failed"))
        )
        await controller.play(
            card: MediaCard(source: .bili, id: "BVfail", title: "失败视频"),
            request: PlayRequest(source: .bili, id: "BVfail"),
            settings: CoreSettings(),
            autoPlay: false
        )
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)
        XCTAssertFalse(center.playCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)

        // External-player-only session keeps session non-nil for handoff, yet clears Now Playing and ignores updates.
        client.nextPlaySession = PlaySession(
            sessionId: "s-ext",
            source: .tvbox,
            id: "tv-1",
            title: "MKV 外置片源",
            streamUrl: "http://127.0.0.1:1/movie.mkv",
            streamType: "mkv"
        )
        await controller.play(
            card: MediaCard(source: .tvbox, id: "tv-1", title: "MKV 外置片源"),
            request: PlayRequest(source: .tvbox, id: "tv-1"),
            settings: CoreSettings(),
            autoPlay: false
        )
        XCTAssertTrue(controller.needsExternalPlayer)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)
        XCTAssertFalse(center.playCommand.isEnabled)

        // stop() leaves all 8 commands disabled and Now Playing cleared.
        controller.stop()
        XCTAssertFalse(center.playCommand.isEnabled)
        XCTAssertFalse(center.pauseCommand.isEnabled)
        XCTAssertFalse(center.togglePlayPauseCommand.isEnabled)
        XCTAssertFalse(center.changePlaybackPositionCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(MPNowPlayingInfoCenter.default().playbackState, .stopped)
    }

    func testPlayerLandscapeOrientationStateReleasesFlatDeviceAndHoldsPhysicalLandscape() {
        var state = PlayerLandscapeOrientationState()
        XCTAssertEqual(state.desiredOrientation(isFolded: true), .automatic)

        // Enter forced landscape under portrait lock.
        state.toggleLandscape(isCurrentlyLandscape: false, deviceOrientation: .portrait)
        XCTAssertTrue(state.isForcedLandscape)
        XCTAssertEqual(state.desiredOrientation(isFolded: true), .landscape)

        // Exit landscape while phone is physically held sideways -> holds portrait against physical landscape.
        state.toggleLandscape(isCurrentlyLandscape: true, deviceOrientation: .landscapeLeft)
        XCTAssertFalse(state.isForcedLandscape)
        XCTAssertTrue(state.wantsPortraitExit)
        XCTAssertEqual(state.desiredOrientation(isFolded: true), .portrait)

        // Window finishes rotating to portrait while phone is still held sideways -> must keep holding portrait.
        state.reconcile(isCurrentlyLandscape: false, deviceOrientation: .landscapeLeft)
        XCTAssertTrue(state.wantsPortraitExit)
        XCTAssertEqual(state.desiredOrientation(isFolded: true), .portrait)

        // Phone placed flat (.faceUp) or upright (.portrait) or Simulator (.unknown) -> releases hold back to .automatic!
        for nonLandscape in [UIDeviceOrientation.faceUp, .faceDown, .unknown, .portrait] {
            var s = PlayerLandscapeOrientationState(isForcedLandscape: false, wantsPortraitExit: true)
            s.reconcile(isCurrentlyLandscape: false, deviceOrientation: nonLandscape)
            XCTAssertFalse(s.wantsPortraitExit, "Expected \(nonLandscape.rawValue) to release portrait exit hold")
            XCTAssertEqual(s.desiredOrientation(isFolded: true), .automatic)
        }

        // Swiping onto a vertical clip while forced landscape (when already portrait / rejected rotation) never strands wantsPortraitExit.
        var rejected = PlayerLandscapeOrientationState(isForcedLandscape: true, wantsPortraitExit: false)
        rejected.handleClipBecameNonLandscape(isCurrentlyLandscape: false, deviceOrientation: .portrait)
        XCTAssertFalse(rejected.isForcedLandscape)
        XCTAssertFalse(rejected.wantsPortraitExit)

        // Unfolded posture always stays .automatic.
        var forced = PlayerLandscapeOrientationState(isForcedLandscape: true, wantsPortraitExit: false)
        XCTAssertEqual(forced.desiredOrientation(isFolded: false), .automatic)
        forced.reset()
        XCTAssertEqual(forced, PlayerLandscapeOrientationState())
    }

    @MainActor
    func testBuiltInRadioRoutesDirectlyToAudioPlayerAndResetsLiveSpeed() async {
        // `.radio` is an optional built-in plugin (not preinstalled): omitted from default built-ins
        // until installed via `/api/v1/modes`, while static grouping/icon/audio metadata stays intact.
        XCTAssertFalse(CoreMode.allBuiltins.contains(.radio))
        XCTAssertFalse(ModeGroup.readListen.defaultModes.contains(.radio))
        let baseReadListenInfos = [
            ModeInfo(id: .fanqie, group: "read_listen"),
            ModeInfo(id: .ximalaya, group: "read_listen"),
        ]
        XCTAssertFalse(ModeGroup.readListen.modes(modeInfos: []).contains(.radio))
        XCTAssertFalse(ModeGroup.readListen.modes(modeInfos: baseReadListenInfos).contains(.radio))
        XCTAssertFalse(ModeGroup.allModes(modeInfos: baseReadListenInfos).contains(.radio))

        let installedRadioInfo = ModeInfo(id: .radio, name: "Radio", label: "网络电台", group: "read_listen")
        let installedInfos = baseReadListenInfos + [installedRadioInfo]
        XCTAssertTrue(ModeGroup.readListen.modes(modeInfos: installedInfos).contains(.radio))
        XCTAssertTrue(ModeGroup.allModes(modeInfos: installedInfos).contains(.radio))

        let radioCard = MediaCard(
            source: .radio,
            id: "station-bbc-1",
            title: "BBC Radio 1",
            aspect: "1:1",
            isLive: true
        )
        XCTAssertTrue(CoreMode.radio.isAudioMode)
        XCTAssertEqual(ModeGroup.of(.radio), .readListen)
        XCTAssertEqual(ModeGroup.of(.radio, modeInfos: installedInfos), .readListen)
        XCTAssertEqual(ModeGroup.symbolName(for: .radio), "radio.fill")

        let dest = AppStore.resolveCardDestination(radioCard, queue: [radioCard], modeInfos: [])
        if case .audioPlayer(let card, let req, let startAt)? = dest {
            XCTAssertEqual(card.id, "station-bbc-1")
            XCTAssertEqual(req.source, .radio)
            XCTAssertNil(startAt)
        } else {
            XCTFail("Expected .radio card to route directly to .audioPlayer, got \(String(describing: dest))")
        }

        let client = StubCoreClient(
            session: PlaySession(
                sessionId: "sess-radio-1",
                source: .radio,
                id: "station-bbc-1",
                title: "BBC Radio 1",
                isLive: true,
                streamUrl: "http://127.0.0.1:1/live.mp3",
                streamType: "mp3"
            )
        )
        let closeExp = expectation(description: "closePlay called for both radio sessions")
        closeExp.expectedFulfillmentCount = 2
        closeExp.assertForOverFulfill = true
        let sendableCloseExp = SendableExpectation(expectation: closeExp)
        client.onClosePlay = { _ in
            sendableCloseExp.fulfill()
        }

        let controller = PlaybackController(client: client)
        controller.setRate(1.5)
        await controller.play(
            card: radioCard,
            request: PlayRequest(source: .radio, id: "station-bbc-1"),
            settings: CoreSettings(),
            autoPlay: false
        )
        XCTAssertTrue(controller.isAudioBackgroundActive)
        XCTAssertEqual(controller.playbackRate, 1.0, accuracy: 0.001)
        XCTAssertFalse(controller.needsExternalPlayer)

        // Switching to a second session closes the outgoing server-side PlayScope (#468).
        client.nextPlaySession = PlaySession(
            sessionId: "sess-radio-2",
            source: .radio,
            id: "station-cnr-1",
            title: "中国之声",
            isLive: true,
            streamUrl: "http://127.0.0.1:1/cnr.aac",
            streamType: "aac"
        )
        await controller.play(
            card: MediaCard(source: .radio, id: "station-cnr-1", title: "中国之声", isLive: true),
            request: PlayRequest(source: .radio, id: "station-cnr-1"),
            settings: CoreSettings(),
            autoPlay: false
        )
        controller.stop()
        await fulfillment(of: [closeExp], timeout: 2.0)
        XCTAssertEqual(client.closedSessionIds.count, 2)
        XCTAssertEqual(Set(client.closedSessionIds), ["sess-radio-1", "sess-radio-2"])
    }

    @MainActor
    func testApplySavedSettingsInvalidatesTVBoxFeedCacheOnTVBoxUseProxyChange() async {
        let store = AppStore()
        let client = StubCoreClient()

        await store.feedCache.ensureFeed(mode: .tvbox, channelId: "discover", client: client)
        await store.feedCache.ensureFeed(mode: .bili, channelId: "discover", client: client)
        XCTAssertNotNil(store.feedCache.feeds["tvbox/discover"])
        XCTAssertNotNil(store.feedCache.feeds["bili/discover"])
        let epochBefore = store.feedCache.invalidationEpoch

        // Simulate SettingsView mutating `$store.settings` via `@Binding` before calling `applySavedSettings`.
        var updated = store.settings
        updated.tvboxUseProxy = true
        store.settings = updated
        store.applySavedSettings(updated)

        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)
        XCTAssertNil(store.feedCache.feeds["tvbox/discover"])
        XCTAssertNotNil(store.feedCache.feeds["bili/discover"])

        // Unrelated setting changes must not invalidate remaining feeds.
        var unrelated = store.settings
        unrelated.oledBlack = true
        store.settings = unrelated
        store.applySavedSettings(unrelated)
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)
        XCTAssertNotNil(store.feedCache.feeds["bili/discover"])
    }

    @MainActor
    func testLiveRadioDisablesSeekSkipAndFailedAudioSwitchClearsMiniBarAndClosesOutgoingSession() async {
        let liveRadioSession = PlaySession(
            sessionId: "sess-radio-live",
            source: .radio,
            id: "station-live-1",
            title: "BBC World Service",
            isLive: true,
            streamUrl: "http://127.0.0.1:1/world.mp3",
            streamType: "mp3",
            episodes: [Episode(index: 0, id: "live-0", title: "正在直播", url: "")]
        )
        let client = StubCoreClient(session: liveRadioSession)
        let closeExp = expectation(description: "closePlay called for outgoing audio session on failed switch")
        closeExp.expectedFulfillmentCount = 1
        closeExp.assertForOverFulfill = true
        let sendableCloseExp = SendableExpectation(expectation: closeExp)
        client.onClosePlay = { _ in
            sendableCloseExp.fulfill()
        }

        let controller = PlaybackController(client: client, imageLoader: nil)
        let center = MPRemoteCommandCenter.shared()

        let radioCard = MediaCard(source: .radio, id: "station-live-1", title: "BBC World Service", isLive: true)
        await controller.play(
            card: radioCard,
            request: PlayRequest(source: .radio, id: "station-live-1"),
            settings: CoreSettings(),
            autoPlay: false
        )

        XCTAssertTrue(controller.isAudioBackgroundActive)
        XCTAssertFalse(controller.miniBarState.hasEpisodeQueue)
        XCTAssertTrue(center.playCommand.isEnabled)
        XCTAssertTrue(center.pauseCommand.isEnabled)
        XCTAssertTrue(center.togglePlayPauseCommand.isEnabled)
        XCTAssertFalse(center.changePlaybackPositionCommand.isEnabled)
        XCTAssertFalse(center.skipForwardCommand.isEnabled)
        XCTAssertFalse(center.skipBackwardCommand.isEnabled)
        XCTAssertFalse(center.nextTrackCommand.isEnabled)
        XCTAssertFalse(center.previousTrackCommand.isEnabled)

        // Switching to another audio stream whose /play fails must close the outgoing session
        // and clear MiniBar state so no zombie GlobalAudioMiniBar remains.
        client.nextPlayResult = .failure(
            CoreAPIError(status: 502, detail: ErrorDetail(code: "upstream", message: "station offline"))
        )
        await controller.play(
            card: MediaCard(source: .radio, id: "station-fail-2", title: "离线电台", isLive: true),
            request: PlayRequest(source: .radio, id: "station-fail-2"),
            settings: CoreSettings(),
            autoPlay: false
        )

        XCTAssertFalse(controller.isAudioBackgroundActive)
        XCTAssertNil(controller.miniPlayerCard)
        XCTAssertNil(controller.miniPlayerRequest)
        XCTAssertFalse(controller.miniBarState.hasEpisodeQueue)
        XCTAssertNotNil(controller.errorMessage)

        await fulfillment(of: [closeExp], timeout: 2.0)
        XCTAssertEqual(client.closedSessionIds, ["sess-radio-live"])

        controller.stop()
        XCTAssertEqual(client.closedSessionIds, ["sess-radio-live"])
    }

    func testShortVideoStageLayoutModes() {
        let portraitStage = CGSize(width: 390, height: 844)
        let videoAspect: CGFloat = 16.0 / 9.0

        let fitCenter = PlayerVideoScale.resolveShortStageLayout(
            mode: .fitCenter,
            stageSize: portraitStage,
            videoAspect: videoAspect,
            topSafeInset: 59
        )
        XCTAssertEqual(fitCenter.videoGravity, .resizeAspect)
        XCTAssertFalse(fitCenter.coverStretchToFill)
        XCTAssertEqual(fitCenter.surfaceFrame, CGRect(origin: .zero, size: portraitStage))
        XCTAssertEqual(fitCenter.mediaRect.width, 390, accuracy: 0.5)
        XCTAssertEqual(fitCenter.mediaRect.height, 390 / videoAspect, accuracy: 0.5)
        XCTAssertEqual(fitCenter.mediaRect.midY, 422, accuracy: 0.5)

        let fitTop = PlayerVideoScale.resolveShortStageLayout(
            mode: .fitTop,
            stageSize: portraitStage,
            videoAspect: videoAspect,
            topSafeInset: 59
        )
        XCTAssertEqual(fitTop.videoGravity, .resizeAspect)
        XCTAssertFalse(fitTop.coverStretchToFill)
        XCTAssertEqual(fitTop.topPadding, 59, accuracy: 0.5)
        XCTAssertEqual(fitTop.surfaceFrame.minY, 59, accuracy: 0.5)
        XCTAssertEqual(fitTop.mediaRect, fitTop.surfaceFrame)

        let landscapeStage = CGSize(width: 844, height: 390)
        let fitTopLandscape = PlayerVideoScale.resolveShortStageLayout(
            mode: .fitTop,
            stageSize: landscapeStage,
            videoAspect: videoAspect,
            topSafeInset: 59
        )
        XCTAssertEqual(fitTopLandscape.topPadding, 0, accuracy: 0.5)
        XCTAssertFalse(fitTopLandscape.coverStretchToFill)

        let cropZoom = PlayerVideoScale.resolveShortStageLayout(
            mode: .cropZoom,
            stageSize: portraitStage,
            videoAspect: videoAspect,
            topSafeInset: 59
        )
        XCTAssertEqual(cropZoom.videoGravity, .resizeAspectFill)
        XCTAssertFalse(cropZoom.coverStretchToFill)
        XCTAssertEqual(cropZoom.mediaRect, CGRect(origin: .zero, size: portraitStage))

        let stretchFill = PlayerVideoScale.resolveShortStageLayout(
            mode: .stretchFill,
            stageSize: portraitStage,
            videoAspect: videoAspect,
            topSafeInset: 59
        )
        XCTAssertEqual(stretchFill.videoGravity, .resize)
        XCTAssertTrue(stretchFill.coverStretchToFill)
        XCTAssertEqual(stretchFill.mediaRect, CGRect(origin: .zero, size: portraitStage))

        XCTAssertEqual(VideoScaleMode.fitCenter.nextMode(), .fitTop)
        XCTAssertEqual(VideoScaleMode.fitTop.nextMode(), .cropZoom)
        XCTAssertEqual(VideoScaleMode.cropZoom.nextMode(), .stretchFill)
        XCTAssertEqual(VideoScaleMode.stretchFill.nextMode(), .fitCenter)
    }

    @MainActor
    func testDouyinPicksCardAspectAndFeedCacheHelpers() {
        let picksCard = MediaCard(
            source: .douyin,
            id: "dy-picks-1",
            title: "精选横屏",
            aspect: "16:9",
            isVertical: true
        )
        XCTAssertEqual(browseCardAspect(for: picksCard), "16:9")

        let cache = FeedCacheStore()
        cache.selectChannel(ChannelTab(id: "picks", title: "精选", kind: "grid"), for: .douyin)
        cache.clearSelectedChannelIfMatches(mode: .douyin, channelId: "picks", fallback: "recommend")
        XCTAssertEqual(cache.selectedChannelIdByMode[.douyin], "recommend")
    }

    func testBrowseCardAspectFallbacksAndMediaCardOmittedAspectDecoding() throws {
        let emptyVertical = MediaCard(source: .douyin, id: "v-empty", title: "竖屏无比例", aspect: "", isVertical: true)
        let emptyVerticalLive = MediaCard(
            source: .douyin,
            id: "vl-empty",
            title: "竖屏直播无比例",
            aspect: "",
            isLive: true,
            isVertical: true
        )
        let emptyLandscape = MediaCard(source: .bili, id: "h-empty", title: "横屏无比例", aspect: "", isVertical: false)
        let explicitPoster = MediaCard(source: .hongguo, id: "hg-poster", title: "海报", aspect: "3:4", isVertical: true)

        XCTAssertEqual(browseCardAspect(for: emptyVertical), "9:16")
        XCTAssertEqual(browseCardAspect(for: emptyVerticalLive), "16:9")
        XCTAssertEqual(browseCardAspect(for: emptyLandscape), "16:9")
        XCTAssertEqual(browseCardAspect(for: explicitPoster), "3:4")

        let decoder = JSONDecoder()
        let omittedVertical = try decoder.decode(
            MediaCard.self,
            from: Data(#"{"source":"douyin","id":"dy-omit-v","title":"竖屏省略比例","isVertical":true}"#.utf8)
        )
        XCTAssertTrue(omittedVertical.isVertical)
        XCTAssertEqual(omittedVertical.aspect, "9:16")
        XCTAssertEqual(browseCardAspect(for: omittedVertical), "9:16")

        let omittedLandscape = try decoder.decode(
            MediaCard.self,
            from: Data(#"{"source":"bili","id":"bili-omit-h","title":"横屏省略比例","isVertical":false}"#.utf8)
        )
        XCTAssertFalse(omittedLandscape.isVertical)
        XCTAssertEqual(omittedLandscape.aspect, "16:9")
        XCTAssertEqual(browseCardAspect(for: omittedLandscape), "16:9")

        let explicitPicksLandscape = try decoder.decode(
            MediaCard.self,
            from: Data(#"{"source":"douyin","id":"dy-picks-explicit","aspect":"16:9","isVertical":true}"#.utf8)
        )
        XCTAssertTrue(explicitPicksLandscape.isVertical)
        XCTAssertEqual(explicitPicksLandscape.aspect, "16:9")
        XCTAssertEqual(browseCardAspect(for: explicitPicksLandscape), "16:9")
    }

    @MainActor
    func testFeedCacheStoreRemoveItemsFilterMatchingAndEnsureFeedPreservesPage() async {
        let cache = FeedCacheStore()
        let client = StubCoreClient()
        let c1 = MediaCard(source: .hongguo, id: "hg-1", title: "短剧一", isVertical: true)
        let c2 = MediaCard(source: .hongguo, id: "hg-2", title: "短剧二", isVertical: true)
        client.feedHandler = { _, _, _, _ in
            FeedPage(items: [c1, c2])
        }

        await cache.setFilter(
            mode: .hongguo,
            channelId: "track",
            filterKey: "track",
            value: "recent",
            client: client
        )
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-1", "hg-2"])

        // Mismatched requiredFilter leaves cached items untouched.
        cache.removeItems(
            mode: .hongguo,
            channelId: "track",
            requiredFilter: (key: "track", value: "reservations")
        ) { $0.id == "hg-1" }
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-1", "hg-2"])

        // Matching requiredFilter removes matching item in place.
        cache.removeItems(
            mode: .hongguo,
            channelId: "track",
            requiredFilter: (key: "track", value: "recent")
        ) { $0.id == "hg-1" }
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-2"])

        // `ensureFeed` on `hongguo/track` preserves existing page on transient refresh error.
        client.feedHandler = { _, _, _, _ in
            throw CoreAPIError(status: 502, detail: ErrorDetail(code: "upstream", message: "network blip"))
        }
        await cache.ensureFeed(mode: .hongguo, channelId: "track", client: client)
        let afterError = cache.feedState(mode: .hongguo, channelId: "track")
        XCTAssertEqual(afterError.page?.items.map(\.id), ["hg-2"])
        XCTAssertNotNil(afterError.error)

        // Nil requiredFilter removes regardless of active filter state.
        cache.removeItems(mode: .hongguo, channelId: "track", requiredFilter: nil) { $0.id == "hg-2" }
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), [])
    }

    @MainActor
    func testApplySavedSettingsHideDouyinPicksBothDirectionsWithOptimisticBinding() async {
        let store = AppStore()
        let client = StubCoreClient()

        await store.feedCache.ensureFeed(mode: .douyin, channelId: "picks", client: client)
        await store.feedCache.ensureFeed(mode: .douyin, channelId: "recommend", client: client)
        await store.feedCache.ensureFeed(mode: .bili, channelId: "discover", client: client)
        store.feedCache.selectChannel(ChannelTab(id: "picks", title: "精选", kind: "grid"), for: .douyin)
        store.feedCache.selectChannel(ChannelTab(id: "discover", title: "发现", kind: "grid"), for: .bili)
        let epochBefore = store.feedCache.invalidationEpoch

        // 1. false -> true with SettingsView optimistic `@Binding` mutation before `applySavedSettings`.
        var hidePicks = store.settings
        hidePicks.hideDouyinPicks = true
        store.settings = hidePicks
        store.applySavedSettings(hidePicks)

        XCTAssertEqual(store.feedCache.selectedChannelIdByMode[.douyin], "recommend")
        XCTAssertEqual(store.feedCache.selectedChannelIdByMode[.bili], "discover")
        XCTAssertNil(store.feedCache.feeds["douyin/picks"])
        XCTAssertNil(store.feedCache.feeds["douyin/recommend"])
        XCTAssertNotNil(store.feedCache.feeds["bili/discover"])
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)

        // 2. true -> false invalidates Douyin again so "picks" channel returns without disturbing other channels/modes.
        await store.feedCache.ensureFeed(mode: .douyin, channelId: "recommend", client: client)
        store.feedCache.selectChannel(ChannelTab(id: "hot", title: "热门", kind: "grid"), for: .douyin)
        let epochAfterHide = store.feedCache.invalidationEpoch

        var showPicks = store.settings
        showPicks.hideDouyinPicks = false
        store.settings = showPicks
        store.applySavedSettings(showPicks)

        XCTAssertEqual(store.feedCache.invalidationEpoch, epochAfterHide + 1)
        XCTAssertNil(store.feedCache.feeds["douyin/recommend"])
        XCTAssertEqual(store.feedCache.selectedChannelIdByMode[.douyin], "hot")
        XCTAssertNotNil(store.feedCache.feeds["bili/discover"])

        // 3. Re-saving with unchanged `hideDouyinPicks` does not bump invalidationEpoch.
        store.applySavedSettings(showPicks)
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochAfterHide + 1)
    }

    @MainActor
    func testAppStoreNotifyHistoryMutatedOnlyAffectsHongguoRecentTrack() async {
        let store = AppStore()
        let client = StubCoreClient()
        let c1 = MediaCard(source: .hongguo, id: "hg-1", title: "短剧一", isVertical: true)
        let c2 = MediaCard(source: .hongguo, id: "hg-2", title: "短剧二", isVertical: true)
        client.feedHandler = { _, _, _, _ in
            FeedPage(items: [c1, c2])
        }

        // Non-recent filter (`favorites`) must NOT be mutated by history deletions or clear-all.
        await store.feedCache.setFilter(
            mode: .hongguo,
            channelId: "track",
            filterKey: "track",
            value: "favorites",
            client: client
        )
        store.notifyHistoryMutated(source: .hongguo, id: "hg-1")
        store.notifyHistoryMutated(source: nil, id: nil)
        XCTAssertEqual(store.feedCache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-1", "hg-2"])

        // Active `recent` filter ignores other sources, removes matching Hongguo ID, and clears all on `(nil, nil)`.
        await store.feedCache.setFilter(
            mode: .hongguo,
            channelId: "track",
            filterKey: "track",
            value: "recent",
            client: client
        )
        store.notifyHistoryMutated(source: .bili, id: "hg-1")
        XCTAssertEqual(store.feedCache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-1", "hg-2"])

        store.notifyHistoryMutated(source: .hongguo, id: "hg-1")
        XCTAssertEqual(store.feedCache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), ["hg-2"])

        store.notifyHistoryMutated(source: nil, id: nil)
        XCTAssertEqual(store.feedCache.feedState(mode: .hongguo, channelId: "track").page?.items.map(\.id), [])
    }

    // MARK: - 0.3.7+ Bili Dynamic Post Sheet, Detail Episode Order & Fanqie Comic Shelf

    @MainActor
    func testBiliDynamicPostOpensSheetAndExcludedFromShortFeed() {
        let dynCard = MediaCard(
            source: .bili,
            id: "dyn:8848",
            title: "图文动态",
            author: "UP主",
            extra: ["kind": .string("dynamic"), "dynamicType": .string("draw")]
        )
        let prefixOnlyDynCard = MediaCard(
            source: .bili,
            id: "dyn:9999",
            title: "纯文字动态"
        )
        let extraOnlyDynCard = MediaCard(
            source: .bili,
            id: "post-7777",
            title: "无前缀动态",
            extra: ["kind": .string("dynamic")]
        )
        let normalVideo = MediaCard(
            source: .douyin,
            id: "aweme-1",
            title: "普通视频",
            isVertical: true
        )

        XCTAssertTrue(dynCard.isDynamicPostCard)
        XCTAssertTrue(prefixOnlyDynCard.isDynamicPostCard)
        XCTAssertTrue(extraOnlyDynCard.isDynamicPostCard)
        XCTAssertFalse(normalVideo.isDynamicPostCard)

        // Verify `!card.isDynamicPostCard` actually blocks vertical short-stage routing on modes
        // that would otherwise return `true` (built-in `.douyin` and vertical plugins).
        let verticalDouyinDyn = MediaCard(
            source: .douyin,
            id: "post-dy-dyn",
            title: "竖屏动态",
            isVertical: true,
            extra: ["kind": .string("dynamic")]
        )
        XCTAssertTrue(CoreMode.douyin.supportsVerticalShortStage(card: normalVideo))
        XCTAssertFalse(CoreMode.douyin.supportsVerticalShortStage(card: verticalDouyinDyn))

        let verticalPluginMode = CoreMode("plugin-vertical-feed")
        let verticalPluginInfo = ModeInfo(
            id: verticalPluginMode,
            name: "VerticalPlugin",
            label: "竖屏插件",
            isVertical: true,
            isPlugin: true
        )
        let pluginNormal = MediaCard(
            source: verticalPluginMode,
            id: "pv-1",
            title: "插件竖屏视频",
            isVertical: true
        )
        let pluginDyn = MediaCard(
            source: verticalPluginMode,
            id: "pv-dyn-1",
            title: "插件动态",
            isVertical: true,
            extra: ["kind": .string("dynamic")]
        )
        XCTAssertTrue(verticalPluginMode.supportsVerticalShortStage(card: pluginNormal, modeInfo: verticalPluginInfo))
        XCTAssertFalse(verticalPluginMode.supportsVerticalShortStage(card: pluginDyn, modeInfo: verticalPluginInfo))

        XCTAssertNil(AppStore.resolveCardDestination(dynCard, queue: [dynCard], modeInfos: []))
        XCTAssertNil(AppStore.resolveCardDestination(prefixOnlyDynCard, queue: [prefixOnlyDynCard], modeInfos: []))
        XCTAssertNil(AppStore.resolveCardDestination(extraOnlyDynCard, queue: [extraOnlyDynCard], modeInfos: []))

        let filtered = FeedCacheStore.filterShortFeedCards([dynCard, prefixOnlyDynCard, extraOnlyDynCard, normalVideo])
        XCTAssertEqual(filtered.map(\.id), ["aweme-1"])

        let store = AppStore()
        store.openCard(dynCard, queue: [dynCard])
        XCTAssertEqual(store.destination, .browse)
        XCTAssertEqual(store.activeDynamicPost, dynCard)
    }

    func testDetailBuildEpisodeGroupsAscendingAndReversedPreservesIndices() {
        let episodes = (0..<75).map { idx in
            Episode(index: idx, id: "ep-\(idx)", title: "第\(idx + 1)集")
        }

        let asc = DetailView.buildEpisodeGroups(episodes: episodes, reversed: false, perGroup: 30)
        XCTAssertEqual(asc.map(\.label), ["1-30", "31-60", "61-75"])
        XCTAssertEqual(asc[0].episodes.first?.index, 0)
        XCTAssertEqual(asc[0].episodes.last?.index, 29)
        XCTAssertEqual(asc[2].episodes.first?.index, 60)
        XCTAssertEqual(asc[2].episodes.last?.index, 74)

        let rev = DetailView.buildEpisodeGroups(episodes: episodes, reversed: true, perGroup: 30)
        XCTAssertEqual(rev.map(\.label), ["75-61", "60-31", "30-1"])
        XCTAssertEqual(rev[0].episodes.first?.index, 74)
        XCTAssertEqual(rev[0].episodes.first?.id, "ep-74")
        XCTAssertEqual(rev[0].episodes.last?.index, 60)
        XCTAssertEqual(rev[2].episodes.first?.index, 29)
        XCTAssertEqual(rev[2].episodes.last?.index, 0)
        XCTAssertEqual(rev[2].episodes.last?.id, "ep-0")

        // Edge cases: empty list, invalid `perGroup <= 0`, single episode, and exact multiple (60).
        XCTAssertTrue(DetailView.buildEpisodeGroups(episodes: [], reversed: false).isEmpty)
        XCTAssertTrue(DetailView.buildEpisodeGroups(episodes: [], reversed: true).isEmpty)
        XCTAssertTrue(DetailView.buildEpisodeGroups(episodes: episodes, reversed: false, perGroup: 0).isEmpty)
        XCTAssertTrue(DetailView.buildEpisodeGroups(episodes: episodes, reversed: true, perGroup: 0).isEmpty)

        let single = [Episode(index: 0, id: "ep-0", title: "第1集")]
        let singleAsc = DetailView.buildEpisodeGroups(episodes: single, reversed: false, perGroup: 30)
        XCTAssertEqual(singleAsc.map(\.label), ["1-1"])
        XCTAssertEqual(singleAsc[0].episodes.map(\.index), [0])
        let singleRev = DetailView.buildEpisodeGroups(episodes: single, reversed: true, perGroup: 30)
        XCTAssertEqual(singleRev.map(\.label), ["1-1"])
        XCTAssertEqual(singleRev[0].episodes.map(\.index), [0])

        let sixty = Array(episodes.prefix(60))
        let sixtyAsc = DetailView.buildEpisodeGroups(episodes: sixty, reversed: false, perGroup: 30)
        XCTAssertEqual(sixtyAsc.map(\.label), ["1-30", "31-60"])
        XCTAssertEqual(sixtyAsc[0].episodes.count, 30)
        XCTAssertEqual(sixtyAsc[1].episodes.count, 30)
        XCTAssertEqual(sixtyAsc[1].episodes.last?.index, 59)
        let sixtyRev = DetailView.buildEpisodeGroups(episodes: sixty, reversed: true, perGroup: 30)
        XCTAssertEqual(sixtyRev.map(\.label), ["60-31", "30-1"])
        XCTAssertEqual(sixtyRev[0].episodes.first?.index, 59)
        XCTAssertEqual(sixtyRev[0].episodes.last?.index, 30)
        XCTAssertEqual(sixtyRev[1].episodes.first?.index, 29)
        XCTAssertEqual(sixtyRev[1].episodes.last?.index, 0)
    }

    func testFanqieShelfEmptyFeedStateInfoDistinguishesNovelAndComic() {
        let comicSignedOut = FeedGridView.emptyFeedStateInfo(
            mode: .fanqie,
            channelId: "shelf",
            filter: ["kind": "comic"],
            signedIn: false
        )
        XCTAssertTrue(comicSignedOut.showFanqieLoginAction)
        XCTAssertTrue(comicSignedOut.message.contains("番茄漫剧"))

        let comicSignedIn = FeedGridView.emptyFeedStateInfo(
            mode: .fanqie,
            channelId: "shelf",
            filter: ["kind": "comic"],
            signedIn: true
        )
        XCTAssertFalse(comicSignedIn.showFanqieLoginAction)
        XCTAssertEqual(comicSignedIn.message, "暂无番茄漫剧收藏")

        let novelSignedOut = FeedGridView.emptyFeedStateInfo(
            mode: .fanqie,
            channelId: "shelf",
            filter: ["kind": "novel"],
            signedIn: false
        )
        XCTAssertTrue(novelSignedOut.showFanqieLoginAction)
        XCTAssertTrue(novelSignedOut.message.contains("云端书架"))

        let novelSignedIn = FeedGridView.emptyFeedStateInfo(
            mode: .fanqie,
            channelId: "shelf",
            filter: [:],
            signedIn: true
        )
        XCTAssertFalse(novelSignedIn.showFanqieLoginAction)
        XCTAssertEqual(novelSignedIn.message, "这里还没有内容")

        // Non-`shelf` channel on `.fanqie` and non-`.fanqie` modes must always fall back to generic empty state.
        let fanqieDiscoverSignedOut = FeedGridView.emptyFeedStateInfo(
            mode: .fanqie,
            channelId: "discover",
            filter: ["kind": "comic"],
            signedIn: false
        )
        XCTAssertFalse(fanqieDiscoverSignedOut.showFanqieLoginAction)
        XCTAssertEqual(fanqieDiscoverSignedOut.message, "这里还没有内容")

        let biliShelfSignedOut = FeedGridView.emptyFeedStateInfo(
            mode: .bili,
            channelId: "shelf",
            filter: ["kind": "comic"],
            signedIn: false
        )
        XCTAssertFalse(biliShelfSignedOut.showFanqieLoginAction)
        XCTAssertEqual(biliShelfSignedOut.message, "这里还没有内容")
    }

    // MARK: - Player Auto-Scroll Target Resolvers & Episode Grid Entry Uniqueness

    func testLongPlayerResolveAutoScrollTarget() {
        let ep0 = Episode(index: 0, id: "cid-0", title: "P1")
        let ep1 = Episode(index: 1, id: "cid-1", title: "P2")
        let ep2 = Episode(index: 2, id: "cid-2", title: "P3")
        let cardA = MediaCard(source: .bili, id: "BV1A", title: "视频 A")
        let cardB = MediaCard(source: .bili, id: "BV1B", title: "视频 B")
        let cardC = MediaCard(source: .bili, id: "BV1C", title: "视频 C")
        let multiEpCard = MediaCard(source: .bili, id: "BV1M", title: "多集视频", totalEpisodes: 12)

        // Multi-episode prefers episode target even when queue is non-empty.
        XCTAssertEqual(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [ep0, ep1, ep2],
                currentEpisodeIndex: 2,
                queue: [cardA, multiEpCard, cardC],
                activeCard: multiEpCard,
                isLoadingSession: false
            ),
            "player-episode-2"
        )

        // Single-part video in a multi-item queue scrolls to active queue item (never hijacked by 1-ep slice).
        XCTAssertEqual(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [ep0],
                currentEpisodeIndex: 0,
                queue: [cardA, cardB, cardC],
                activeCard: cardB,
                isLoadingSession: false
            ),
            "player-queue-1"
        )

        // Single-part video with empty queue still targets its sole episode.
        XCTAssertEqual(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [ep0],
                currentEpisodeIndex: 0,
                queue: [],
                activeCard: cardB,
                isLoadingSession: false
            ),
            "player-episode-0"
        )

        // Loading state (`session == nil`): multi-episode item returns `nil` to prevent transient yank to queue,
        // while single-part item immediately anchors to its queue item.
        XCTAssertNil(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                queue: [cardA, multiEpCard],
                activeCard: multiEpCard,
                isLoadingSession: true
            )
        )
        XCTAssertEqual(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                queue: [cardA, cardB],
                activeCard: cardB,
                isLoadingSession: true
            ),
            "player-queue-1"
        )

        // Missing or nil `currentEpisodeIndex` on multi-episode list returns `nil`.
        XCTAssertNil(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [ep0, ep1],
                currentEpisodeIndex: 99,
                queue: [multiEpCard],
                activeCard: multiEpCard,
                isLoadingSession: false
            )
        )
        XCTAssertNil(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [ep0, ep1],
                currentEpisodeIndex: nil,
                queue: [],
                activeCard: multiEpCard,
                isLoadingSession: false
            )
        )

        // Duplicate IDs in `queue` resolve deterministically to positional index (`firstIndex`) respecting `source`.
        let youtubeSameId = MediaCard(source: .youtube, id: "BV1B", title: "YouTube 同 ID")
        XCTAssertEqual(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                queue: [youtubeSameId, cardB, cardB],
                activeCard: cardB,
                isLoadingSession: false
            ),
            "player-queue-1"
        )
        XCTAssertNil(
            LongPlayerStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                queue: [cardA, cardC],
                activeCard: cardB,
                isLoadingSession: false
            )
        )
    }

    func testShortFeedResolveAutoScrollTarget() {
        let eps = (0..<10).map { Episode(index: $0, id: "hg-ep-\($0)", title: "第\($0 + 1)集") }
        let singleDrama = MediaCard(source: .hongguo, id: "hg-1", title: "热门短剧", totalEpisodes: 10, isVertical: true)
        let feed = [
            MediaCard(source: .douyin, id: "dy-0", title: "短视频 0", isVertical: true),
            MediaCard(source: .douyin, id: "dy-1", title: "短视频 1", isVertical: true),
            MediaCard(source: .douyin, id: "dy-2", title: "短视频 2", isVertical: true),
            singleDrama,
        ]

        // Multi-episode single drama targets the active episode.
        XCTAssertEqual(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: eps,
                currentEpisodeIndex: 7,
                feedCards: [singleDrama],
                currentIndex: 0,
                isLoadingSession: false
            ),
            "player-episode-7"
        )

        // Transient `session == nil` during single-drama episode switch returns `nil` (no yank to `short-feed-0`).
        XCTAssertNil(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                feedCards: [singleDrama],
                currentIndex: 0,
                isLoadingSession: true
            )
        )

        // Transient `session == nil` on a multi-ep card inside a multi-card feed also returns `nil`,
        // while regular single-ep short clips stay anchored on `short-feed-N`.
        XCTAssertNil(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                feedCards: feed,
                currentIndex: 3,
                isLoadingSession: true
            )
        )
        XCTAssertEqual(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                feedCards: feed,
                currentIndex: 2,
                isLoadingSession: true
            ),
            "short-feed-2"
        )

        // Single-part episode in a multi-card feed keeps scrolling to `short-feed-N` instead of hijacking to episode 0.
        XCTAssertEqual(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [eps[0]],
                currentEpisodeIndex: 0,
                feedCards: feed,
                currentIndex: 2,
                isLoadingSession: false
            ),
            "short-feed-2"
        )

        // Single-part episode in a single-card feed targets `player-episode-0`.
        XCTAssertEqual(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [eps[0]],
                currentEpisodeIndex: 0,
                feedCards: [feed[0]],
                currentIndex: 0,
                isLoadingSession: false
            ),
            "player-episode-0"
        )

        // Missing `currentEpisodeIndex` on multi-episode drama returns `nil`, and out-of-bounds feed index returns `nil`.
        XCTAssertNil(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: eps,
                currentEpisodeIndex: 99,
                feedCards: [singleDrama],
                currentIndex: 0,
                isLoadingSession: false
            )
        )
        XCTAssertNil(
            ShortFeedStage.resolveAutoScrollTarget(
                episodes: [],
                currentEpisodeIndex: nil,
                feedCards: feed,
                currentIndex: 99,
                isLoadingSession: false
            )
        )
    }

    func testAudioPlayerResolveChapterScrollTargetAndEpisodeGridEntryDeduplication() {
        let chapters = [
            Episode(index: 0, id: "t-100", title: "序章"),
            Episode(index: 1, id: "t-101", title: "第一章"),
            Episode(index: 42, id: "t-142", title: "第四十三章"),
        ]

        XCTAssertEqual(
            AudioPlayerStage.resolveChapterScrollTarget(episodes: chapters, currentEpisodeIndex: 42),
            "audio-chapter-42"
        )
        XCTAssertNil(
            AudioPlayerStage.resolveChapterScrollTarget(episodes: chapters, currentEpisodeIndex: nil)
        )
        XCTAssertNil(
            AudioPlayerStage.resolveChapterScrollTarget(episodes: chapters, currentEpisodeIndex: 99)
        )
        XCTAssertNil(
            AudioPlayerStage.resolveChapterScrollTarget(episodes: [], currentEpisodeIndex: 0)
        )

        // Duplicate `Episode.index` entries keep unique `ForEach` IDs while primary occurrence matches `scrollTargetID`.
        let dupEpisodes = [
            Episode(index: 0, id: "a", title: "EP1"),
            Episode(index: 1, id: "b", title: "EP2"),
            Episode(index: 1, id: "c", title: "EP2 (dup)"),
        ]
        let entries = PlayerEpisodeGrid.makeEntries(from: dupEpisodes)
        XCTAssertEqual(entries.map(\.id), ["player-episode-0", "player-episode-1", "player-episode-1#1"])
        XCTAssertEqual(entries[1].id, PlayerEpisodeGrid.scrollTargetID(for: 1))
    }

    @MainActor
    func testAppStoreRootModalSheetsMutuallyClearAndResetOnNavigation() {
        let store = AppStore()
        let dynCard = MediaCard(
            source: .bili,
            id: "dyn:777",
            title: "动态",
            extra: ["kind": .string("dynamic")]
        )
        let videoCard = MediaCard(source: .bili, id: "BV1777", title: "普通视频")

        let firstToken = store.activeDynamicPostToken
        store.openCard(dynCard)
        XCTAssertEqual(store.activeDynamicPost, dynCard)
        XCTAssertNotEqual(store.activeDynamicPostToken, firstToken)
        let secondToken = store.activeDynamicPostToken

        // Opening login sheet clears activeDynamicPost cleanly.
        store.openQRLogin(for: .bili)
        XCTAssertNotNil(store.loginSheet)
        XCTAssertNil(store.activeDynamicPost)

        // Re-opening same dynamic card bumps token and clears loginSheet.
        store.openCard(dynCard)
        XCTAssertEqual(store.activeDynamicPost, dynCard)
        XCTAssertNotEqual(store.activeDynamicPostToken, secondToken)
        XCTAssertNil(store.loginSheet)

        // Navigating to a destination clears activeDynamicPost.
        store.openCard(videoCard)
        XCTAssertNil(store.activeDynamicPost)
        XCTAssertEqual(store.destination, .detail(videoCard))
    }

    func testDetailEpisodeGroupDescriptorsAndSliceMatchBuildEpisodeGroups() {
        let episodes = (0..<75).map { idx in
            Episode(index: idx, id: "ep-\(idx)", title: "第\(idx + 1)集")
        }
        for reversed in [false, true] {
            let fullGroups = DetailView.buildEpisodeGroups(episodes: episodes, reversed: reversed, perGroup: 30)
            let descriptors = DetailView.episodeGroupDescriptors(count: episodes.count, reversed: reversed, perGroup: 30)
            XCTAssertEqual(descriptors.map(\.id), fullGroups.map(\.id))
            XCTAssertEqual(descriptors.map(\.label), fullGroups.map(\.label))
            for idx in descriptors.indices {
                let sliced = DetailView.episodeSlice(
                    episodes: episodes,
                    groupOffset: idx,
                    reversed: reversed,
                    perGroup: 30
                )
                XCTAssertEqual(sliced, fullGroups[idx].episodes)
            }
        }
        XCTAssertTrue(DetailView.episodeGroupDescriptors(count: 0, reversed: false).isEmpty)
        XCTAssertTrue(DetailView.episodeSlice(episodes: episodes, groupOffset: 99, reversed: false).isEmpty)
    }

    // MARK: - 0.3.8 Douyin Personal Center, Creator Profile & Scoped Cache Invalidation

    func testCreatorProfileCompactCountAndStatsFormatting() {
        XCTAssertEqual(CreatorProfileView.formatCompactCount(0), "")
        XCTAssertEqual(CreatorProfileView.formatCompactCount(-5), "")
        XCTAssertEqual(CreatorProfileView.formatCompactCount(842), "842")
        XCTAssertEqual(CreatorProfileView.formatCompactCount(12_400), "1.2万")
        XCTAssertEqual(CreatorProfileView.formatCompactCount(12_600), "1.3万")
        XCTAssertEqual(CreatorProfileView.formatCompactCount(150_000_000), "1.5亿")

        XCTAssertEqual(
            CreatorProfileView.formatStats(followers: 25_000, liked: 120_000_000, works: 48),
            "2.5万 粉丝 · 1.2亿 获赞 · 48 作品"
        )
        XCTAssertEqual(CreatorProfileView.formatStats(followers: 0, liked: 0, works: 12), "12 作品")
        XCTAssertEqual(CreatorProfileView.formatStats(followers: 0, liked: 0, works: 0), "")
    }

    func testEmptyFeedStateInfoCoversDouyinMineAndBiliDynamicTabs() {
        let followingDefault = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: [:], signedIn: true)
        XCTAssertEqual(followingDefault.message, "还没有关注的创作者")
        XCTAssertFalse(followingDefault.showFanqieLoginAction)

        let followingExplicit = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "following"], signedIn: true)
        XCTAssertEqual(followingExplicit.message, "还没有关注的创作者")

        let likes = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "likes"], signedIn: true)
        XCTAssertEqual(likes.message, "还没有喜欢的视频")

        let collect = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "collect"], signedIn: true)
        XCTAssertEqual(collect.message, "还没有收藏的视频")

        let watchLater = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "watch_later"], signedIn: true)
        XCTAssertEqual(watchLater.message, "稍后再看还是空的")

        let posts = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "posts"], signedIn: true)
        XCTAssertEqual(posts.message, "还没有发布作品")

        let unknownTab = FeedGridView.emptyFeedStateInfo(mode: .douyin, channelId: "mine", filter: ["tab": "future"], signedIn: true)
        XCTAssertEqual(unknownTab.message, "这里还没有内容")

        let biliDynAll = FeedGridView.emptyFeedStateInfo(mode: .bili, channelId: "dynamic", filter: [:], signedIn: true)
        XCTAssertEqual(biliDynAll.message, "暂无关注 UP 主的新动态")

        let biliDynVideo = FeedGridView.emptyFeedStateInfo(mode: .bili, channelId: "dynamic", filter: ["type": "video"], signedIn: true)
        XCTAssertEqual(biliDynVideo.message, "暂无关注 UP 主的新视频")
    }

    @MainActor
    func testFeedCacheInvalidateFeedIsScopedAndAppStoreInteractionsRefreshDouyinMine() async {
        let stub = StubCoreClient()
        stub.feedHandler = { mode, channel, _, _ in
            FeedPage(items: [MediaCard(source: mode, id: "\(mode.id)-\(channel)-1", title: "Item")])
        }

        let store = AppStore()
        await store.feedCache.loadFeed(mode: .douyin, channelId: "mine", filter: [:], client: stub, keepExistingOnRefresh: false)
        await store.feedCache.loadFeed(mode: .douyin, channelId: "recommend", filter: [:], client: stub, keepExistingOnRefresh: false)
        await store.feedCache.loadFeed(mode: .bili, channelId: "discover", filter: [:], client: stub, keepExistingOnRefresh: false)

        XCTAssertNotNil(store.feedCache.feedState(mode: .douyin, channelId: "mine").page)
        XCTAssertNotNil(store.feedCache.feedState(mode: .douyin, channelId: "recommend").page)
        XCTAssertNotNil(store.feedCache.feedState(mode: .bili, channelId: "discover").page)

        let epochBefore = store.feedCache.invalidationEpoch
        // Douyin follow/like/collect only invalidates `douyin/mine`, keeping `douyin/recommend` and `bili/discover`.
        store.handlePlaybackInteraction(source: .douyin, action: .like)
        XCTAssertNil(store.feedCache.feedState(mode: .douyin, channelId: "mine").page)
        XCTAssertNotNil(store.feedCache.feedState(mode: .douyin, channelId: "recommend").page)
        XCTAssertNotNil(store.feedCache.feedState(mode: .bili, channelId: "discover").page)
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)

        // Reload `douyin/mine` and verify CreatorProfile follow toggle also invalidates only `douyin/mine`.
        await store.feedCache.loadFeed(mode: .douyin, channelId: "mine", filter: [:], client: stub, keepExistingOnRefresh: false)
        XCTAssertNotNil(store.feedCache.feedState(mode: .douyin, channelId: "mine").page)
        store.handleCreatorFollowChanged(for: .douyin)
        XCTAssertNil(store.feedCache.feedState(mode: .douyin, channelId: "mine").page)
        XCTAssertNotNil(store.feedCache.feedState(mode: .douyin, channelId: "recommend").page)

        // Non-matching interaction (e.g. bili like) does not invalidate `douyin/recommend` or `bili/discover`.
        let epochAfterFollow = store.feedCache.invalidationEpoch
        store.handlePlaybackInteraction(source: .bili, action: .like)
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochAfterFollow)
        XCTAssertNotNil(store.feedCache.feedState(mode: .bili, channelId: "discover").page)
    }

    @MainActor
    func testFeedCacheInvalidateFeedPreservesActiveFilterAndSkipsAbsentKey() async {
        let stub = StubCoreClient()
        let recordedFilters = RecordedFiltersBox()
        stub.feedHandler = { mode, channel, _, filter in
            recordedFilters.append(filter)
            return FeedPage(items: [MediaCard(source: mode, id: "\(mode.id)-\(channel)-1", title: "Item")])
        }

        let cache = FeedCacheStore()
        // Absent key must NOT bump invalidationEpoch.
        let initialEpoch = cache.invalidationEpoch
        cache.invalidateFeed(mode: .douyin, channelId: "mine")
        XCTAssertEqual(cache.invalidationEpoch, initialEpoch)
        XCTAssertNil(cache.feeds["douyin/mine"])

        // Load `douyin/mine` on the `likes` sub-tab.
        await cache.setFilter(mode: .douyin, channelId: "mine", filterKey: "tab", value: "likes", client: stub)
        XCTAssertEqual(cache.feedState(mode: .douyin, channelId: "mine").filter, ["tab": "likes"])
        XCTAssertNotNil(cache.feedState(mode: .douyin, channelId: "mine").page)

        // Invalidating `douyin/mine` drops the cached page, bumps epoch once, and preserves `["tab": "likes"]`.
        let epochBefore = cache.invalidationEpoch
        cache.invalidateFeed(mode: .douyin, channelId: "mine")
        XCTAssertEqual(cache.invalidationEpoch, epochBefore + 1)
        let invalidated = cache.feedState(mode: .douyin, channelId: "mine")
        XCTAssertNil(invalidated.page)
        XCTAssertEqual(invalidated.filter, ["tab": "likes"])

        // Redundant invalidation while already cleared must NOT bump epoch again.
        cache.invalidateFeed(mode: .douyin, channelId: "mine")
        XCTAssertEqual(cache.invalidationEpoch, epochBefore + 1)

        // Subsequent `ensureFeed` re-fetches using the preserved `["tab": "likes"]` filter.
        await cache.ensureFeed(mode: .douyin, channelId: "mine", client: stub)
        XCTAssertEqual(recordedFilters.last, ["tab": "likes"])
        XCTAssertNotNil(cache.feedState(mode: .douyin, channelId: "mine").page)
    }

    @MainActor
    func testFeedCacheHandlesURLErrorCancelledWithoutBogusError() async {
        let stub = StubCoreClient()
        let cache = FeedCacheStore()

        // 1. `loadFeed` cancellation via `URLError(.cancelled)` clears `isLoading` without setting `error`.
        stub.feedHandler = { _, _, _, _ in
            throw URLError(.cancelled)
        }
        await cache.loadFeed(mode: .douyin, channelId: "author:sec-cancel", filter: [:], client: stub, keepExistingOnRefresh: false)
        let afterCancelledInitial = cache.feedState(mode: .douyin, channelId: "author:sec-cancel")
        XCTAssertFalse(afterCancelledInitial.isLoading)
        XCTAssertNil(afterCancelledInitial.error)

        // 2. Load page 1, then cancel `loadMore` via `URLError(.cancelled)` -> clears `isLoadingMore` & cursor without `loadMoreError`.
        let work1 = MediaCard(source: .douyin, id: "aweme-1", title: "作品1", isVertical: true)
        let work2 = MediaCard(source: .douyin, id: "aweme-2", title: "作品2", isVertical: true)
        stub.feedHandler = { _, _, cursor, _ in
            if cursor.isEmpty {
                return FeedPage(items: [work1], nextCursor: "cursor-2", hasMore: true)
            }
            throw URLError(.cancelled)
        }
        await cache.loadFeed(mode: .douyin, channelId: "author:sec-cancel", filter: [:], client: stub, keepExistingOnRefresh: false)
        await cache.loadMore(mode: .douyin, channelId: "author:sec-cancel", client: stub)
        let afterCancelledMore = cache.feedState(mode: .douyin, channelId: "author:sec-cancel")
        XCTAssertFalse(afterCancelledMore.isLoadingMore)
        XCTAssertNil(afterCancelledMore.loadMoreError)
        XCTAssertEqual(afterCancelledMore.page?.items.map(\.id), ["aweme-1"])

        // Retry same cursor succeeds once transient cancellation passes.
        stub.feedHandler = { _, _, cursor, _ in
            XCTAssertEqual(cursor, "cursor-2")
            return FeedPage(items: [work2], nextCursor: "", hasMore: false)
        }
        await cache.loadMore(mode: .douyin, channelId: "author:sec-cancel", client: stub)
        XCTAssertEqual(cache.feedState(mode: .douyin, channelId: "author:sec-cancel").page?.items.map(\.id), ["aweme-1", "aweme-2"])
    }

    @MainActor
    func testFeedCacheUpdateCreatorFollowStateUpdatesHeroInPlaceWithoutDiscardingItems() async {
        let stub = StubCoreClient()
        let hero = MediaCard(
            source: .douyin,
            id: "user:sec-abc",
            title: "测试博主",
            authorId: "sec-abc",
            extra: ["canFollow": .bool(true), "followed": .bool(false)]
        )
        let w1 = MediaCard(source: .douyin, id: "w-1", title: "作品1", isVertical: true)
        let w2 = MediaCard(source: .douyin, id: "w-2", title: "作品2", isVertical: true)
        stub.feedHandler = { _, _, _, _ in
            FeedPage(hero: hero, items: [w1, w2], nextCursor: "c-next", hasMore: true)
        }

        let cache = FeedCacheStore()
        await cache.loadFeed(mode: .douyin, channelId: "author:sec-abc", filter: [:], client: stub, keepExistingOnRefresh: false)
        let epochBefore = cache.invalidationEpoch

        cache.updateCreatorFollowState(mode: .douyin, authorId: "sec-abc", followed: true)
        let updated = cache.feedState(mode: .douyin, channelId: "author:sec-abc")
        XCTAssertEqual(updated.page?.hero?.extra["followed"], .bool(true))
        XCTAssertEqual(updated.page?.items.map(\.id), ["w-1", "w-2"])
        XCTAssertEqual(updated.page?.nextCursor, "c-next")
        XCTAssertEqual(updated.page?.hasMore, true)
        XCTAssertEqual(cache.invalidationEpoch, epochBefore)

        cache.updateCreatorFollowState(mode: .douyin, authorId: "sec-abc", followed: false)
        XCTAssertEqual(cache.feedState(mode: .douyin, channelId: "author:sec-abc").page?.hero?.extra["followed"], .bool(false))
        XCTAssertEqual(cache.feedState(mode: .douyin, channelId: "author:sec-abc").page?.items.map(\.id), ["w-1", "w-2"])
    }

    @MainActor
    func testScopedPaginationChannelIdPreservedAcrossResolveOpenLaunchAndPiPRestore() {
        let w1 = MediaCard(source: .douyin, id: "dy-w1", title: "作品1", isVertical: true)
        let w2 = MediaCard(source: .douyin, id: "dy-w2", title: "作品2", isVertical: true)

        // Creator profile channel ID preserved in resolveCardDestination & openCard.
        let creatorDest = AppStore.resolveCardDestination(
            w1,
            queue: [w1, w2],
            modeInfos: [],
            paginationChannelId: "author:sec-creator-1"
        )
        if case .shortFeed(let cards, let idx, let req, _, let channelId)? = creatorDest {
            XCTAssertEqual(cards.map(\.id), ["dy-w1", "dy-w2"])
            XCTAssertEqual(idx, 0)
            XCTAssertNil(req)
            XCTAssertEqual(channelId, "author:sec-creator-1")
        } else {
            XCTFail("Expected .shortFeed with author paginationChannelId, got \(String(describing: creatorDest))")
        }

        // Discover channel ID vs nil (Search/History/Detail).
        let discoverDest = AppStore.resolveCardDestination(
            w2,
            queue: [w1, w2],
            modeInfos: [],
            paginationChannelId: "recommend"
        )
        if case .shortFeed(_, let idx, _, _, let channelId)? = discoverDest {
            XCTAssertEqual(idx, 1)
            XCTAssertEqual(channelId, "recommend")
        } else {
            XCTFail("Expected .shortFeed with recommend paginationChannelId")
        }

        let searchDest = AppStore.resolveCardDestination(w1, queue: [w1, w2], modeInfos: [])
        if case .shortFeed(_, _, _, _, let channelId)? = searchDest {
            XCTAssertNil(channelId)
        } else {
            XCTFail("Expected .shortFeed with nil paginationChannelId")
        }

        // Hongguo single-drama resume never inherits paginationChannelId.
        let hgResume = MediaCard(source: .hongguo, id: "hg-r1", title: "短剧", progressSec: 30, episode: 2, totalEpisodes: 60, isVertical: true)
        let hgDest = AppStore.resolveCardDestination(hgResume, queue: [hgResume], modeInfos: [], paginationChannelId: "track")
        if case .shortFeed(_, _, _, _, let channelId)? = hgDest {
            XCTAssertNil(channelId)
        } else {
            XCTFail("Expected .shortFeed with nil paginationChannelId for Hongguo resume")
        }

        // `AppStore.openCard` & `launchShortFeed` forward `paginationChannelId`.
        let store = AppStore()
        store.openCard(w1, queue: [w1, w2], paginationChannelId: "author:sec-creator-1")
        if case .shortFeed(_, _, _, _, let channelId) = store.destination {
            XCTAssertEqual(channelId, "author:sec-creator-1")
        } else {
            XCTFail("Expected store.destination .shortFeed with author paginationChannelId")
        }

        store.launchShortFeed(cards: [w1, w2], startIndex: 0, paginationChannelId: "recommend")
        if case .shortFeed(_, _, _, _, let channelId) = store.destination {
            XCTAssertEqual(channelId, "recommend")
        } else {
            XCTFail("Expected store.destination .shortFeed with recommend paginationChannelId")
        }

        // PiP restore preserves creator `author:...` paginationChannelId.
        let restoredCreator = AppStore.resolveRestoredShortFeed(
            savedCards: [w1, w2],
            savedStartIndex: 0,
            savedRequest: nil,
            activeCard: w2,
            lastRequest: PlayRequest(source: .douyin, id: "dy-w2"),
            resumeSec: nil,
            paginationChannelId: "author:sec-creator-1"
        )
        if case .shortFeed(let cards, let idx, let req, _, let channelId) = restoredCreator {
            XCTAssertEqual(cards.map(\.id), ["dy-w1", "dy-w2"])
            XCTAssertEqual(idx, 1)
            XCTAssertNil(req)
            XCTAssertEqual(channelId, "author:sec-creator-1")
        } else {
            XCTFail("Expected restored .shortFeed with author paginationChannelId")
        }
    }

    @MainActor
    func testPlaybackFollowUpdatesCachedCreatorHeroAndPreservesDouyinMineFilter() async {
        let stub = StubCoreClient()
        let authorId = "sec-follow-sync"
        let hero = MediaCard(
            source: .douyin,
            id: "user:\(authorId)",
            title: "同步测试博主",
            authorId: authorId,
            extra: ["canFollow": .bool(true), "followed": .bool(false)]
        )
        let w1 = MediaCard(source: .douyin, id: "aweme-sync-1", title: "视频1", isVertical: true)
        let w2 = MediaCard(source: .douyin, id: "aweme-sync-2", title: "视频2", isVertical: true)
        stub.feedHandler = { _, channel, _, _ in
            if channel == "author:\(authorId)" {
                return FeedPage(hero: hero, items: [w1, w2], nextCursor: "c1", hasMore: true)
            }
            return FeedPage(items: [w1])
        }
        stub.nextPlaySession = PlaySession(
            sessionId: "sess-dy-follow",
            source: .douyin,
            id: "aweme-sync-1",
            title: "视频1",
            authorId: authorId,
            streamUrl: "http://127.0.0.1:1/v.mp4",
            streamType: "progressive",
            actions: PlayActions(canFollow: true, followed: false)
        )
        stub.interactHandler = { req in
            XCTAssertEqual(req.authorId, authorId)
            return PlayActions(canFollow: true, followed: req.on)
        }

        let store = AppStore()
        let controller = PlaybackController(client: stub, imageLoader: nil)
        controller.onDidInteract = { [weak store] source, action, resolvedAuthorId, followed in
            store?.handlePlaybackInteraction(
                source: source,
                action: action,
                authorId: resolvedAuthorId,
                followed: followed
            )
        }

        // Populate both `douyin/mine` (with active `likes` filter) and `douyin/author:<id>`.
        await store.feedCache.setFilter(mode: .douyin, channelId: "mine", filterKey: "tab", value: "likes", client: stub)
        await store.feedCache.loadFeed(mode: .douyin, channelId: "author:\(authorId)", filter: [:], client: stub, keepExistingOnRefresh: false)
        let epochBefore = store.feedCache.invalidationEpoch

        // Card has empty `authorId` so `PlaybackController` falls back to `session.authorId`.
        await controller.play(card: w1, request: PlayRequest(source: .douyin, id: w1.id), settings: CoreSettings(), autoPlay: false)
        await controller.toggleInteraction(.follow)

        let authorState = store.feedCache.feedState(mode: .douyin, channelId: "author:\(authorId)")
        XCTAssertEqual(authorState.page?.hero?.extra["followed"], .bool(true))
        XCTAssertEqual(authorState.page?.items.map(\.id), ["aweme-sync-1", "aweme-sync-2"])

        let mineState = store.feedCache.feedState(mode: .douyin, channelId: "mine")
        XCTAssertNil(mineState.page)
        XCTAssertEqual(mineState.filter, ["tab": "likes"])
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)

        // Direct unfollow when `douyin/mine` is already invalidated updates cached author hero without extra epoch bump.
        store.handlePlaybackInteraction(source: .douyin, action: .follow, authorId: authorId, followed: false)
        XCTAssertEqual(store.feedCache.feedState(mode: .douyin, channelId: "author:\(authorId)").page?.hero?.extra["followed"], .bool(false))
        XCTAssertEqual(store.feedCache.invalidationEpoch, epochBefore + 1)

        controller.stop()
    }

    func testCreatorProfileDisplayNameAndMajorityVoteGridAspect() {
        XCTAssertEqual(
            CreatorProfileView.resolveDisplayName(heroTitle: "主页昵称", cardTitle: "卡片名", cardAuthor: "作者名"),
            "主页昵称"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveDisplayName(heroTitle: "  ", cardTitle: "卡片名", cardAuthor: "作者名"),
            "卡片名"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveDisplayName(heroTitle: nil, cardTitle: "", cardAuthor: "作者名"),
            "作者名"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveDisplayName(heroTitle: nil, cardTitle: " ", cardAuthor: ""),
            "创作者"
        )

        // Single pinned 16:9 clip among predominantly 9:16 vertical works keeps vertical grid aspect.
        let pinnedLandscape = MediaCard(source: .douyin, id: "pin-h", title: "置顶横屏", aspect: "16:9", isVertical: false)
        let v1 = MediaCard(source: .douyin, id: "v1", title: "竖屏1", aspect: "9:16", isVertical: true)
        let v2 = MediaCard(source: .douyin, id: "v2", title: "竖屏2", aspect: "9:16", isVertical: true)
        let v3 = MediaCard(source: .douyin, id: "v3", title: "竖屏3", aspect: "9:16", isVertical: true)
        XCTAssertEqual(
            CreatorProfileView.resolveGridAspect(for: [pinnedLandscape, v1, v2, v3], fallbackSource: .douyin),
            "9:16"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveGridAspect(for: [pinnedLandscape], fallbackSource: .douyin),
            "16:9"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveGridAspect(for: [], fallbackSource: .douyin),
            "9:16"
        )
        XCTAssertEqual(
            CreatorProfileView.resolveGridAspect(for: [], fallbackSource: .bili),
            "16:9"
        )
    }

    @MainActor
    func testFeedCacheScopedInvalidationTokensIsolateUnrelatedFeedsAndChannels() async {
        let stub = StubCoreClient()
        stub.feedHandler = { mode, channel, _, _ in
            FeedPage(items: [MediaCard(source: mode, id: "\(mode.id)-\(channel)-1", title: "Item")])
        }

        let cache = FeedCacheStore()
        await cache.loadFeed(mode: .douyin, channelId: "mine", filter: ["tab": "likes"], client: stub, keepExistingOnRefresh: false)
        await cache.loadFeed(mode: .douyin, channelId: "author:sec-1", filter: [:], client: stub, keepExistingOnRefresh: false)
        await cache.loadFeed(mode: .douyin, channelId: "recommend", filter: [:], client: stub, keepExistingOnRefresh: false)
        await cache.loadFeed(mode: .bili, channelId: "discover", filter: [:], client: stub, keepExistingOnRefresh: false)

        let mineBefore = cache.feedInvalidationToken(for: .douyin, channelId: "mine")
        let authorBefore = cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1")
        let recommendBefore = cache.feedInvalidationToken(for: .douyin, channelId: "recommend")
        let biliBefore = cache.feedInvalidationToken(for: .bili, channelId: "discover")
        let douyinChBefore = cache.channelInvalidationToken(for: .douyin)
        let biliChBefore = cache.channelInvalidationToken(for: .bili)

        // 1. Single-feed invalidation advances ONLY `douyin/mine`, leaving author/recommend/bili/channels untouched.
        cache.invalidateFeed(mode: .douyin, channelId: "mine")
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "mine"), mineBefore)
        XCTAssertEqual(cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1"), authorBefore)
        XCTAssertEqual(cache.feedInvalidationToken(for: .douyin, channelId: "recommend"), recommendBefore)
        XCTAssertEqual(cache.feedInvalidationToken(for: .bili, channelId: "discover"), biliBefore)
        XCTAssertEqual(cache.channelInvalidationToken(for: .douyin), douyinChBefore)
        XCTAssertEqual(cache.channelInvalidationToken(for: .bili), biliChBefore)

        // 2. `trimMemory(keepingActiveKey:)` advances evicted feeds only, keeping the active feed and channels stable.
        let mineAfterInv = cache.feedInvalidationToken(for: .douyin, channelId: "mine")
        cache.trimMemory(keepingActiveKey: cache.feedKey(mode: .douyin, channelId: "author:sec-1"))
        XCTAssertEqual(cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1"), authorBefore)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "recommend"), recommendBefore)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .bili, channelId: "discover"), biliBefore)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "mine"), mineAfterInv)
        XCTAssertEqual(cache.channelInvalidationToken(for: .douyin), douyinChBefore)
        XCTAssertEqual(cache.channelInvalidationToken(for: .bili), biliChBefore)

        // 3. `invalidate(mode: .douyin)` advances Douyin channel + all Douyin feed tokens, leaving Bili untouched.
        let biliAfterTrim = cache.feedInvalidationToken(for: .bili, channelId: "discover")
        cache.invalidate(mode: .douyin)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1"), authorBefore)
        XCTAssertNotEqual(cache.channelInvalidationToken(for: .douyin), douyinChBefore)
        XCTAssertEqual(cache.feedInvalidationToken(for: .bili, channelId: "discover"), biliAfterTrim)
        XCTAssertEqual(cache.channelInvalidationToken(for: .bili), biliChBefore)

        // 4. `trimMemory()` full-clear advances all feed tokens without disturbing channel tokens.
        let authorAfterMode = cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1")
        let douyinChAfterMode = cache.channelInvalidationToken(for: .douyin)
        cache.trimMemory()
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1"), authorAfterMode)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .bili, channelId: "discover"), biliAfterTrim)
        XCTAssertEqual(cache.channelInvalidationToken(for: .douyin), douyinChAfterMode)
        XCTAssertEqual(cache.channelInvalidationToken(for: .bili), biliChBefore)

        // 5. `invalidateAll()` advances both channel and feed tokens across all modes.
        let authorAfterFullTrim = cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1")
        let biliAfterFullTrim = cache.feedInvalidationToken(for: .bili, channelId: "discover")
        cache.invalidateAll()
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .douyin, channelId: "author:sec-1"), authorAfterFullTrim)
        XCTAssertNotEqual(cache.feedInvalidationToken(for: .bili, channelId: "discover"), biliAfterFullTrim)
        XCTAssertNotEqual(cache.channelInvalidationToken(for: .douyin), douyinChAfterMode)
        XCTAssertNotEqual(cache.channelInvalidationToken(for: .bili), biliChBefore)
    }

    @MainActor
    private func waitUntil(
        timeoutSec: TimeInterval = 2.0,
        intervalNs: UInt64 = 10_000_000,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: intervalNs)
        }
        return condition()
    }

    @MainActor
    func testBiliDynamicPGCEpisodeRoutesToDetail() {
        // #589: Bilibili dynamic PGC episode cards (`ep<epid>`) route to Detail rather than dynamic sheet.
        let pgcCard = MediaCard(
            source: .bili,
            id: "ep1002",
            title: "凡人修仙传 第100集",
            badge: "国创"
        )
        XCTAssertFalse(pgcCard.isDynamicPostCard)
        XCTAssertEqual(
            AppStore.resolveCardDestination(pgcCard, queue: [pgcCard], modeInfos: []),
            .detail(pgcCard)
        )

        let store = AppStore()
        store.openCard(pgcCard, queue: [pgcCard])
        XCTAssertNil(store.activeDynamicPost)
        XCTAssertEqual(store.destination, .detail(pgcCard))
    }

    func testNextFallbackLiveRouteCyclesHandlesUnsetActiveAndDuplicateIDs() {
        // #594: `nextFallbackLiveRoute` is `nonisolated` and advances through untried lines cleanly.
        let routes = [
            RouteRef(id: "route-0", name: "线路 1", active: true),
            RouteRef(id: "live-1", name: "线路 2", active: false),
            RouteRef(id: "live-2", name: "线路 3", active: false),
        ]
        var attempted: Set<String> = ["route-0"]
        let firstFallback = PlaybackController.nextFallbackLiveRoute(in: routes, excluding: attempted)
        XCTAssertEqual(firstFallback?.id, "live-1")
        attempted.insert("live-1")

        let secondFallback = PlaybackController.nextFallbackLiveRoute(in: routes, excluding: attempted)
        XCTAssertEqual(secondFallback?.id, "live-2")
        attempted.insert("live-2")

        XCTAssertNil(PlaybackController.nextFallbackLiveRoute(in: routes, excluding: attempted))

        // Wraps around when active route is not index 0.
        let midActiveRoutes = [
            RouteRef(id: "route-0", name: "线路 1", active: false),
            RouteRef(id: "live-1", name: "线路 2", active: true),
            RouteRef(id: "live-2", name: "线路 3", active: false),
        ]
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: midActiveRoutes, excluding: ["live-1", "live-2"])?.id,
            "route-0"
        )
        XCTAssertNil(PlaybackController.nextFallbackLiveRoute(in: [routes[0]], excluding: []))

        // When no route is marked `active`, scans from index 0 (never skipping `routes[0]`).
        let unsetActiveRoutes = [
            RouteRef(id: "route-0", name: "线路 1", active: false),
            RouteRef(id: "live-1", name: "线路 2", active: false),
            RouteRef(id: "live-2", name: "线路 3", active: false),
        ]
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: unsetActiveRoutes, excluding: ["live-1"])?.id,
            "route-0"
        )
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: unsetActiveRoutes, excluding: [])?.id,
            "route-0"
        )
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: unsetActiveRoutes, excluding: ["route-0"])?.id,
            "live-1"
        )

        // Duplicate active IDs are skipped even when `excluding` is empty.
        let duplicateActiveRoutes = [
            RouteRef(id: "route-0", name: "线路 1", active: true),
            RouteRef(id: "route-0", name: "线路 1 备用", active: false),
            RouteRef(id: "live-1", name: "线路 2", active: false),
        ]
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: duplicateActiveRoutes, excluding: [])?.id,
            "live-1"
        )
        XCTAssertNil(
            PlaybackController.nextFallbackLiveRoute(
                in: [duplicateActiveRoutes[0], duplicateActiveRoutes[1]],
                excluding: []
            )
        )

        // Empty route IDs are skipped.
        let withEmptyId = [
            RouteRef(id: "", name: "", active: false),
            RouteRef(id: "live-1", name: "线路 2", active: false),
        ]
        XCTAssertEqual(
            PlaybackController.nextFallbackLiveRoute(in: withEmptyId, excluding: [])?.id,
            "live-1"
        )
    }

    @MainActor
    func testPlaybackControllerLiveFailoverAdvancesRoutesViaPlayerItemFailureAndEmitsToast() async throws {
        let listener = try LoopbackHoldListener()
        defer { listener.close() }

        let client = StubCoreClient()
        let requestedRoutes = RecordedStringsBox()
        let toasts = RecordedStringsBox()
        let streamURLs = [
            "route-0": listener.url("route0.m3u8"),
            "live-1": listener.url("live1.m3u8"),
            "live-2": listener.url("live2.m3u8"),
        ]

        client.playHandler = { req in
            requestedRoutes.append(req.routeId)
            let activeId = req.routeId.isEmpty ? "route-0" : req.routeId
            let routes = [
                RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                RouteRef(id: "live-2", name: "线路 3", active: activeId == "live-2"),
            ]
            return PlaySession(
                sessionId: "sess-\(activeId)",
                source: .live,
                id: "room-594",
                title: "多线路直播间",
                isLive: true,
                streamUrl: streamURLs[activeId] ?? "",
                streamType: "hls",
                routes: routes
            )
        }

        let controller = PlaybackController(client: client, imageLoader: nil)
        defer { controller.stop() }
        controller.transientRetryBackoffNs = { _ in 10_000_000 }
        controller.onToast = { toasts.append($0) }

        let card = MediaCard(source: .live, id: "room-594", title: "多线路直播间", isLive: true)
        await controller.play(
            card: card,
            request: PlayRequest(source: .live, id: "room-594"),
            settings: CoreSettings(),
            autoPlay: true
        )
        XCTAssertEqual(controller.session?.sessionId, "sess-route-0")

        // 1. Real AVPlayerItemFailedToPlayToEndTime on route-0 -> seamlessly advances to live-1 (no self-cancellation!).
        let item0 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item0,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
        )
        let reachedLine1 = await waitUntil { controller.session?.sessionId == "sess-live-1" }
        XCTAssertTrue(reachedLine1, "Expected failover to advance to live-1")
        XCTAssertEqual(controller.lastRequest?.routeId, "live-1")
        XCTAssertEqual(controller.transientToast, "线路中断，正在切换至 线路 2")
        XCTAssertEqual(toasts.all, ["线路中断，正在切换至 线路 2"])
        XCTAssertNil(controller.errorMessage)

        // 2. Real failure on live-1 -> advances to live-2.
        let item1 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item1,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
        )
        let reachedLine2 = await waitUntil { controller.session?.sessionId == "sess-live-2" }
        XCTAssertTrue(reachedLine2, "Expected failover to advance to live-2")
        XCTAssertEqual(controller.lastRequest?.routeId, "live-2")
        XCTAssertEqual(controller.transientToast, "线路中断，正在切换至 线路 3")
        XCTAssertEqual(toasts.all, ["线路中断，正在切换至 线路 2", "线路中断，正在切换至 线路 3"])

        // 3. Real failure on final route live-2 -> exhausts immediately without redundant retry on live-2
        //    and restores `lastRequest?.routeId == ""` for manual Retry auto-fallback.
        let item2 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item2,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
        )
        let surfacedError = await waitUntil { controller.errorMessage != nil }
        XCTAssertTrue(surfacedError, "Expected exhaustion to surface an actionable error")
        XCTAssertEqual(requestedRoutes.all, ["", "live-1", "live-2"])
        XCTAssertEqual(client.playCallCount, 3)
        XCTAssertEqual(controller.lastRequest?.routeId, "")
        XCTAssertTrue(controller.needsExternalPlayer)
        XCTAssertEqual(controller.errorAction, .retry)
    }

    @MainActor
    func testPlaybackControllerDuplicateFailureCallbacksDoNotSkipFallbackRoute() async throws {
        let listener = try LoopbackHoldListener()
        defer { listener.close() }

        let client = StubCoreClient()
        let requestedRoutes = RecordedStringsBox()
        let streamURLs = [
            "route-0": listener.url("dup0.m3u8"),
            "live-1": listener.url("dup1.m3u8"),
            "live-2": listener.url("dup2.m3u8"),
        ]

        client.playHandler = { req in
            requestedRoutes.append(req.routeId)
            let activeId = req.routeId.isEmpty ? "route-0" : req.routeId
            return PlaySession(
                sessionId: "dup-\(activeId)",
                source: .live,
                id: "room-dup",
                title: "防重入直播间",
                isLive: true,
                streamUrl: streamURLs[activeId] ?? "",
                streamType: "hls",
                routes: [
                    RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                    RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                    RouteRef(id: "live-2", name: "线路 3", active: activeId == "live-2"),
                ]
            )
        }

        let controller = PlaybackController(client: client, imageLoader: nil)
        defer { controller.stop() }
        controller.transientRetryBackoffNs = { _ in 80_000_000 }

        let card = MediaCard(source: .live, id: "room-dup", title: "防重入直播间", isLive: true)
        await controller.play(
            card: card,
            request: PlayRequest(source: .live, id: "room-dup"),
            settings: CoreSettings(),
            autoPlay: true
        )
        let item0 = try XCTUnwrap(controller.player.currentItem)

        // Fire overlapping failure notifications back-to-back and mid-backoff on the same broken item.
        let err = NSError(domain: "TestLive", code: -1001)
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item0,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: err]
        )
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item0,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: err]
        )
        try? await Task.sleep(nanoseconds: 20_000_000)
        NotificationCenter.default.post(
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: item0,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: err]
        )

        let reachedLine1 = await waitUntil { controller.session?.sessionId == "dup-live-1" }
        XCTAssertTrue(reachedLine1, "Duplicate failure notifications must not skip live-1")
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(requestedRoutes.all, ["", "live-1"])
        XCTAssertEqual(controller.session?.sessionId, "dup-live-1")
        XCTAssertEqual(client.playCallCount, 2)
    }

    @MainActor
    func testPlaybackControllerLiveFailoverContinuesAcrossAPIErrorAndFLVAndClearsRouteOnExhaustion() async throws {
        let listener = try LoopbackHoldListener()
        defer { listener.close() }

        let card = MediaCard(source: .live, id: "room-chain", title: "链路穿透测试", isLive: true)

        // 1. API error (502) on live-1 continues cleanly to live-2.
        do {
            let client = StubCoreClient()
            let requestedRoutes = RecordedStringsBox()
            let hls0 = listener.url("api0.m3u8")
            let hls2 = listener.url("api2.m3u8")

            client.playHandler = { req in
                requestedRoutes.append(req.routeId)
                let activeId = req.routeId.isEmpty ? "route-0" : req.routeId
                if activeId == "live-1" {
                    throw CoreAPIError(status: 502, detail: ErrorDetail(code: "upstream", message: "线路2上游异常"))
                }
                return PlaySession(
                    sessionId: "api-\(activeId)",
                    source: .live,
                    id: card.id,
                    title: card.title,
                    isLive: true,
                    streamUrl: activeId == "route-0" ? hls0 : hls2,
                    streamType: "hls",
                    routes: [
                        RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                        RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                        RouteRef(id: "live-2", name: "线路 3", active: activeId == "live-2"),
                    ]
                )
            }

            let controller = PlaybackController(client: client, imageLoader: nil)
            defer { controller.stop() }
            controller.transientRetryBackoffNs = { _ in 10_000_000 }

            await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)
            let item0 = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: item0,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )

            let reachedLine2 = await waitUntil { controller.session?.sessionId == "api-live-2" }
            XCTAssertTrue(reachedLine2, "API 502 on live-1 must continue failover to live-2")
            XCTAssertEqual(requestedRoutes.all, ["", "live-1", "live-2"])
            XCTAssertEqual(controller.lastRequest?.routeId, "live-2")
            XCTAssertNil(controller.errorMessage)
        }

        // 2. Unsupported `.flv` (`requiresExternalPlayer`) on live-1 and empty `streamUrl` on live-2 continue to live-3.
        do {
            let client = StubCoreClient()
            let requestedRoutes = RecordedStringsBox()
            let hls0 = listener.url("flv0.m3u8")
            let flv1 = listener.url("flv1.flv")
            let hls3 = listener.url("flv3.m3u8")

            client.playHandler = { req in
                requestedRoutes.append(req.routeId)
                let activeId = req.routeId.isEmpty ? "route-0" : req.routeId
                let url: String
                switch activeId {
                case "route-0": url = hls0
                case "live-1": url = flv1
                case "live-2": url = ""
                default: url = hls3
                }
                return PlaySession(
                    sessionId: "flv-\(activeId)",
                    source: .live,
                    id: card.id,
                    title: card.title,
                    isLive: true,
                    streamUrl: url,
                    streamType: activeId == "live-1" ? "flv" : "hls",
                    routes: [
                        RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                        RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                        RouteRef(id: "live-2", name: "线路 3", active: activeId == "live-2"),
                        RouteRef(id: "live-3", name: "线路 4", active: activeId == "live-3"),
                    ]
                )
            }

            let controller = PlaybackController(client: client, imageLoader: nil)
            defer { controller.stop() }
            controller.transientRetryBackoffNs = { _ in 10_000_000 }

            await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)
            let item0 = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: item0,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )

            let reachedLine3 = await waitUntil { controller.session?.sessionId == "flv-live-3" }
            XCTAssertTrue(reachedLine3, "`.flv` and empty streamUrl must continue failover to live-3")
            XCTAssertEqual(requestedRoutes.all, ["", "live-1", "live-2", "live-3"])
            XCTAssertFalse(controller.needsExternalPlayer)
            XCTAssertNil(controller.errorMessage)
            let closedUnusable = await waitUntil {
                client.closedSessionIds.contains("flv-live-1") && client.closedSessionIds.contains("flv-live-2")
            }
            XCTAssertTrue(closedUnusable, "Unusable intermediate failover sessions must be closed")
        }

        // 3. Exhausting all fallback routes via API errors leaves `session == nil` AND restores `lastRequest?.routeId == ""`.
        do {
            let client = StubCoreClient()
            let requestedRoutes = RecordedStringsBox()
            let hls0 = listener.url("dead0.m3u8")

            client.playHandler = { req in
                requestedRoutes.append(req.routeId)
                if req.routeId.isEmpty {
                    return PlaySession(
                        sessionId: "dead-route-0",
                        source: .live,
                        id: card.id,
                        title: card.title,
                        isLive: true,
                        streamUrl: hls0,
                        streamType: "hls",
                        routes: [
                            RouteRef(id: "route-0", name: "线路 1", active: true),
                            RouteRef(id: "live-1", name: "线路 2", active: false),
                            RouteRef(id: "live-2", name: "线路 3", active: false),
                        ]
                    )
                }
                throw CoreAPIError(status: 502, detail: ErrorDetail(code: "upstream", message: "线路不可用"))
            }

            let controller = PlaybackController(client: client, imageLoader: nil)
            defer { controller.stop() }
            controller.transientRetryBackoffNs = { _ in 10_000_000 }

            await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)
            let item0 = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: item0,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )

            let surfaced = await waitUntil { controller.errorMessage != nil }
            XCTAssertTrue(surfaced, "Expected API error after all fallback routes fail")
            XCTAssertEqual(requestedRoutes.all, ["", "live-1", "live-2"])
            XCTAssertNil(controller.session)
            XCTAssertEqual(controller.lastRequest?.routeId, "")
        }
    }

    @MainActor
    func testPlaybackControllerLiveStallFailoverIsBoundedWithoutInfiniteResetLoop() async throws {
        let listener = try LoopbackHoldListener()
        defer { listener.close() }

        let client = StubCoreClient()
        let requestedRoutes = RecordedStringsBox()
        let toasts = RecordedStringsBox()
        let streamURLs = [
            "route-0": listener.url("stall0.m3u8"),
            "live-1": listener.url("stall1.m3u8"),
            "live-2": listener.url("stall2.m3u8"),
        ]

        client.playHandler = { req in
            requestedRoutes.append(req.routeId)
            let activeId = req.routeId.isEmpty ? "route-0" : req.routeId
            return PlaySession(
                sessionId: "stall-\(activeId)",
                source: .live,
                id: "room-stall",
                title: "卡顿切线直播间",
                isLive: true,
                streamUrl: streamURLs[activeId] ?? "",
                streamType: "hls",
                routes: [
                    RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                    RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                    RouteRef(id: "live-2", name: "线路 3", active: activeId == "live-2"),
                ]
            )
        }

        let controller = PlaybackController(client: client, imageLoader: nil)
        defer { controller.stop() }
        controller.liveStallInitialDelayNs = 10_000_000
        controller.liveStallReconnectDelayNs = 15_000_000
        controller.onToast = { toasts.append($0) }

        let card = MediaCard(source: .live, id: "room-stall", title: "卡顿切线直播间", isLive: true)
        await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)

        // Stall 1 on route-0 -> live-1.
        let item0 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item0)
        let reachedLine1 = await waitUntil { controller.session?.sessionId == "stall-live-1" }
        XCTAssertTrue(reachedLine1, "Expected stall failover from route-0 to live-1")
        XCTAssertEqual(controller.transientToast, "直播卡顿，正在切换至 线路 2")

        // Stall 2 on live-1 -> live-2.
        let item1 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item1)
        let reachedLine2 = await waitUntil { controller.session?.sessionId == "stall-live-2" }
        XCTAssertTrue(reachedLine2, "Expected stall failover from live-1 to live-2")
        XCTAssertEqual(controller.transientToast, "直播卡顿，正在切换至 线路 3")

        // Stall 3 on live-2 -> bounded exhaustion (surfaces error, NEVER resets attemptedLiveRouteIds to wrap to route-0).
        let item2 = try XCTUnwrap(controller.player.currentItem)
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: item2)
        let surfaced = await waitUntil { controller.errorMessage != nil }
        XCTAssertTrue(surfaced, "Expected bounded stall exhaustion to surface error")

        // Confirm no runaway loop fires extra requests or toasts after exhaustion.
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(requestedRoutes.all, ["", "live-1", "live-2"])
        XCTAssertEqual(toasts.all, ["直播卡顿，正在切换至 线路 2", "直播卡顿，正在切换至 线路 3"])
        XCTAssertEqual(controller.lastRequest?.routeId, "")
        XCTAssertEqual(controller.errorAction, .retry)
    }

    @MainActor
    func testPlaybackControllerPauseAndBackgroundSuspendCancelPendingRetryWithoutFailover() async throws {
        let listener = try LoopbackHoldListener()
        defer { listener.close() }

        let card = MediaCard(source: .live, id: "room-pause", title: "暂停取消重试直播间", isLive: true)
        let hls0 = listener.url("pause0.m3u8")
        let hls1 = listener.url("pause1.m3u8")

        let makeSession: @Sendable (String) -> PlaySession = { activeId in
            PlaySession(
                sessionId: "pause-\(activeId)",
                source: .live,
                id: card.id,
                title: card.title,
                isLive: true,
                streamUrl: activeId == "route-0" ? hls0 : hls1,
                streamType: "hls",
                routes: [
                    RouteRef(id: "route-0", name: "线路 1", active: activeId == "route-0"),
                    RouteRef(id: "live-1", name: "线路 2", active: activeId == "live-1"),
                ]
            )
        }

        // 1. User pause (`togglePlayPause`) during retry backoff cancels `retryTask` without firing failover or toast.
        do {
            let client = StubCoreClient()
            client.playHandler = { req in
                makeSession(req.routeId.isEmpty ? "route-0" : req.routeId)
            }
            let controller = PlaybackController(client: client, imageLoader: nil)
            defer { controller.stop() }
            controller.transientRetryBackoffNs = { _ in 120_000_000 }

            await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)
            XCTAssertEqual(client.playCallCount, 1)

            let item0 = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: item0,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )
            try? await Task.sleep(nanoseconds: 25_000_000)
            controller.togglePlayPause()

            try? await Task.sleep(nanoseconds: 180_000_000)
            XCTAssertEqual(client.playCallCount, 1, "Pausing during backoff must cancel pending retry failover")
            XCTAssertNil(controller.transientToast)
            XCTAssertFalse(controller.isPlaying)
            XCTAssertFalse(controller.isBuffering)

            // Resuming after pause reloads cleanly with intact observers and unburned `live-1` fallback.
            controller.transientRetryBackoffNs = { _ in 10_000_000 }
            controller.togglePlayPause()
            let reloaded = await waitUntil { client.playCallCount == 2 && controller.player.currentItem != nil }
            XCTAssertTrue(reloaded, "Resuming after pause during retry backoff must reload playback")

            let reloadedItem = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: reloadedItem,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )
            let failedOverToLine1 = await waitUntil { controller.session?.sessionId == "pause-live-1" }
            XCTAssertTrue(failedOverToLine1, "Unburned live-1 route and item observers must still work after pause+resume")
            XCTAssertEqual(controller.transientToast, "线路中断，正在切换至 线路 2")
        }

        // 2. Background suspend (`pauseForBackgroundSuspend`) during retry backoff also cancels `retryTask`.
        do {
            let client = StubCoreClient()
            client.playHandler = { req in
                makeSession(req.routeId.isEmpty ? "route-0" : req.routeId)
            }
            let controller = PlaybackController(client: client, imageLoader: nil)
            defer { controller.stop() }
            controller.transientRetryBackoffNs = { _ in 120_000_000 }

            await controller.play(card: card, request: PlayRequest(source: .live, id: card.id), settings: CoreSettings(), autoPlay: true)
            XCTAssertEqual(client.playCallCount, 1)

            let item0 = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(
                name: .AVPlayerItemFailedToPlayToEndTime,
                object: item0,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: NSError(domain: "TestLive", code: -1005)]
            )
            try? await Task.sleep(nanoseconds: 25_000_000)
            controller.pauseForBackgroundSuspend()

            try? await Task.sleep(nanoseconds: 180_000_000)
            XCTAssertEqual(client.playCallCount, 1, "Background suspend during backoff must cancel pending retry failover")
            XCTAssertNil(controller.transientToast)
            XCTAssertFalse(controller.isPlaying)
            XCTAssertFalse(controller.isBuffering)
        }
    }
}
