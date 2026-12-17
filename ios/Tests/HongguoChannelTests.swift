import Foundation
import SwiftUI
import XCTest
@testable import DuoFlow

final class HongguoChannelTests: XCTestCase {
    private func makeClient(legacy: Bool = false) -> CoreClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HongguoChannelProtocol.self]
        let endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:\(legacy ? 8191 : 8190)", token: "")
        return CoreClient(endpoint: endpoint, session: URLSession(configuration: configuration))
    }

    @MainActor
    func testPosterShowsEpisodeCountOnlyOnceAndKeepsDistinctBadges() {
        let loader = CoverImageLoader(client: makeClient())
        func secondBadge(_ badge: String, episode: Int = 0) -> String? {
            let card = MediaCard(source: .hongguo, id: "a", badge: badge, episode: episode, totalEpisodes: 30)
            return MediaCardCoverView(card: card, ratio: 0.75, accent: .red, imageLoader: loader).bottomLeadingEpisodeBadge
        }
        XCTAssertNil(secondBadge(" 全30集 "))
        XCTAssertNil(secondBadge(""))
        XCTAssertEqual(secondBadge("真人剧"), "全30集")
        XCTAssertEqual(secondBadge("第二季", episode: 7), "第7/30集")
    }

    @MainActor
    func testDefaultFeedAndDiscoverUseSeparateRoutesAndCursors() async throws {
        let client = makeClient()
        let store = AppStore()
        store.currentMode = .hongguo
        let cache = store.feedCache
        await cache.ensureChannels(mode: .hongguo, client: client)
        XCTAssertEqual(cache.selectedChannel(for: .hongguo), ChannelTab(id: "recommend", title: "刷剧", kind: "short_feed"))
        let posters = try XCTUnwrap(cache.channels(for: .hongguo).first { $0.id == "discover" })
        XCTAssertEqual(posters, ChannelTab(id: "discover", title: "推荐"))
        await cache.ensureFeed(mode: .hongguo, channelId: "recommend", client: client)
        store.activeTab = .search
        store.enterHongguoFeed()
        XCTAssertEqual(store.destination, .browse)
        store.activeTab = .discover
        store.enterHongguoFeed()
        guard case .shortFeed(let cards, let start, let request, _, let channel) = store.destination else {
            return XCTFail("刷剧首屏没有进入短剧流")
        }
        XCTAssertEqual(cards.map(\.id), ["a"])
        XCTAssertEqual(start, 0)
        XCTAssertNil(request)
        XCTAssertEqual(channel, "recommend")
        XCTAssertTrue(AppStore.supportsShortFeedQueue(cards: cards, initialRequest: request, channelId: channel))
        let transition = store.destinationTransitionID
        let page = await store.loadShortFeedPage(mode: .hongguo, channelId: "recommend", client: client)
        XCTAssertEqual(page?.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(page?.exhausted, true)
        XCTAssertEqual(store.destinationTransitionID, transition)
        guard case .shortFeed(let merged, _, _, _, _) = store.destination else { return XCTFail("翻页后队列丢失") }
        XCTAssertEqual(merged.map(\.totalEpisodes), [60, 80])
        store.closeStage()
        cache.selectChannel(posters, for: .hongguo)
        await cache.ensureFeed(mode: .hongguo, channelId: posters.id, client: client)
        store.enterHongguoFeed()
        XCTAssertEqual(store.destination, .browse)
        let poster = try XCTUnwrap(cache.feedState(mode: .hongguo, channelId: "discover").page?.items.first)
        XCTAssertEqual(browseCardAspect(for: poster), "3:4")
        store.openCard(poster, queue: [poster], paginationChannelId: posters.id)
        XCTAssertEqual(store.destination, .detail(poster))
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "recommend").page?.items.last?.id, "b")
        await cache.ensureChannels(mode: .hongguo, client: client, force: true)
        XCTAssertEqual(cache.selectedChannel(for: .hongguo), posters)
    }

    @MainActor
    func testDramaEntrySkipsUnavailableCardsAndKeepsCursorUnderMemoryPressure() async {
        let client = makeClient()
        let store = AppStore()
        store.currentMode = .hongguo
        store.activeTab = .discover
        let cache = store.feedCache
        await cache.ensureChannels(mode: .hongguo, client: client)
        await cache.ensureFeed(mode: .hongguo, channelId: "discover", client: client)
        let invalid = MediaCard(source: .hongguo, id: "")
        let drama = MediaCard(source: .hongguo, id: "a", totalEpisodes: 30)
        cache.replaceFeedPage(mode: .hongguo, channelId: "recommend", page: FeedPage(items: [invalid]), filter: [:])
        store.enterHongguoFeed()
        XCTAssertEqual(store.destination, .browse)
        cache.replaceFeedPage(
            mode: .hongguo, channelId: "recommend",
            page: FeedPage(items: [invalid, drama, drama], nextCursor: "p2", hasMore: true), filter: [:]
        )
        store.enterHongguoFeed()
        XCTAssertEqual(store.destination, .shortFeed(cards: [drama], startIndex: 0, paginationChannelId: "recommend"))
        store.handleMemoryWarning()
        XCTAssertNil(cache.feedState(mode: .hongguo, channelId: "discover").page)
        XCTAssertEqual(cache.feedState(mode: .hongguo, channelId: "recommend").page?.nextCursor, "p2")
        let next = await store.loadShortFeedPage(mode: .hongguo, channelId: "recommend", client: client)
        XCTAssertEqual(next?.cards.map(\.id), ["a", "b"])
    }

    @MainActor
    func testLegacyGridRecommendLaunchesFeedAndRestoresSingleCardPiP() async throws {
        let client = makeClient(legacy: true)
        let store = AppStore()
        store.currentMode = .hongguo
        await store.feedCache.ensureChannels(mode: .hongguo, client: client)
        let tab = try XCTUnwrap(store.feedCache.selectedChannel(for: .hongguo))
        XCTAssertEqual(tab, ChannelTab(id: "recommend", title: "推荐", kind: "grid"))
        await store.feedCache.ensureFeed(mode: .hongguo, channelId: tab.id, client: client)
        store.enterHongguoFeed()
        guard case .shortFeed(let cards, let index, let request, _, let channel) = store.destination else {
            return XCTFail("旧内核的推荐频道无法刷剧")
        }
        let card = try XCTUnwrap(cards.first)
        let last = PlayRequest(source: .hongguo, id: card.id, episodeIndex: 0, episodeId: "a1", quality: "720p")
        let restored = AppStore.resolveRestoredShortFeed(
            savedCards: cards, savedStartIndex: index, savedRequest: request, activeCard: card,
            lastRequest: last, resumeSec: nil, paginationChannelId: channel
        )
        store.pushRestoredShortFeed(restored, lastRequest: last)
        XCTAssertEqual(store.destination, .shortFeed(cards: [card], startIndex: 0, paginationChannelId: "recommend"))
        XCTAssertEqual(store.shortFeedPiPRequest, last)
        let page = await store.loadShortFeedPage(mode: .hongguo, channelId: tab.id, client: client)
        XCTAssertEqual(page?.cards.map(\.id), ["a", "b"])
    }

    @MainActor
    func testSwipeAndAutoNextNeverReplaceTheFeedWithAnEpisodeOrSeason() {
        let episodes = [Episode(index: 0, id: "e1"), Episode(index: 1, id: "e2")]
        let nextSeason = MediaCard(source: .hongguo, id: "s2", episode: 1, totalEpisodes: 32, isVertical: true)
        var session = PlaySession(source: .hongguo, id: "s1", episodes: episodes,
                                  nextCard: MediaCard(source: .hongguo, id: "s1", episode: 2))
        for position in [0, 1] {
            session.currentEpisodeIndex = position
            if position == 1 { session.nextCard = nextSeason }
            for count in [1, 3] {
                let tail = ShortFeedStage.Navigation(isDramaFeed: true, feedCount: count, currentIndex: count - 1, session: session)
                XCTAssertFalse(tail.isEpisodeStepping)
                XCTAssertNil(tail.target(by: 1))
                XCTAssertNil(tail.target(by: 1, automatic: true))
                XCTAssertTrue(ShortFeedStage.shouldAllowFeedPagination(
                    feedCount: count, isEpisodeStepping: tail.isEpisodeStepping, hasEpisodes: true,
                    hasInitialRequest: false, isDramaFeed: true
                ))
            }
            let feed = ShortFeedStage.Navigation(isDramaFeed: true, feedCount: 3, currentIndex: 1, session: session)
            XCTAssertEqual(feed.target(by: -1), .card(0))
            XCTAssertEqual(feed.target(by: 1), .card(2))
            XCTAssertEqual(feed.target(by: 1, automatic: true), .card(2))
            let drama = ShortFeedStage.Navigation(isDramaFeed: false, feedCount: 1, currentIndex: 0, session: session)
            XCTAssertTrue(drama.isEpisodeStepping)
            XCTAssertEqual(drama.target(by: 1), position == 0 ? .episode(1) : .continuation(nextSeason))
            XCTAssertEqual(drama.target(by: 1, automatic: true), drama.target(by: 1))
        }
    }

    @MainActor
    func testPickingEpisodeStartsSingleDramaAndBackReturnsToSelectedDrama() {
        let store = AppStore()
        let a = MediaCard(source: .hongguo, id: "a", totalEpisodes: 35, isVertical: true)
        let b = MediaCard(source: .hongguo, id: "b", totalEpisodes: 40, isVertical: true)
        let queue = [a, MediaCard(source: .douyin, id: "other"), b, a]
        store.openCard(b, queue: queue, paginationChannelId: "recommend")
        let selected = AppDestination.shortFeed(cards: [a, b], startIndex: 1, paginationChannelId: "recommend")
        XCTAssertEqual(store.destination, selected)
        store.launchShortFeed(cards: queue, startIndex: 0, paginationChannelId: "recommend")
        let episode = PlayRequest(source: .hongguo, id: "b", episodeIndex: 6, episodeId: "b7")
        store.openHongguoEpisodeFromFeed(b, request: episode)
        XCTAssertEqual(store.destination, .shortFeed(cards: [b], startIndex: 0, initialRequest: episode))
        store.closeStage()
        XCTAssertEqual(store.destination, selected)
        store.closeStage()
        XCTAssertEqual(store.destination, .browse)
    }

    @MainActor
    func testTrackResumesLatestSeasonWithoutInheritingFeed() async throws {
        let store = AppStore()
        let client = makeClient()
        await store.feedCache.ensureFeed(mode: .hongguo, channelId: "track", client: client)
        let card = try XCTUnwrap(store.feedCache.feedState(mode: .hongguo, channelId: "track").page?.items.first)
        store.openCard(card, queue: [card], paginationChannelId: "track")
        let request = PlayRequest(source: .hongguo, id: "s2", episodeIndex: 6, extra: card.extra)
        XCTAssertEqual(store.destination, .shortFeed(cards: [card], startIndex: 0, initialRequest: request, startAtSec: 43))
        XCTAssertFalse(AppStore.supportsShortFeedQueue(cards: [card], initialRequest: request, channelId: "recommend"))
        var first = card
        first.episode = 1
        first.progressSec = 0
        store.openCard(first, paginationChannelId: "track")
        XCTAssertEqual(store.destination, .shortFeed(cards: [first], startIndex: 0,
            initialRequest: PlayRequest(source: .hongguo, id: "s2", episodeIndex: 0, extra: card.extra)))
        store.handlePlaybackInteraction(source: .hongguo, action: .collect)
        XCTAssertNil(store.feedCache.feedState(mode: .hongguo, channelId: "track").page)
    }
}

private final class HongguoChannelProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let channel = query?.first { $0.name == "channel" }?.value
        let cursor = query?.first { $0.name == "cursor" }?.value ?? ""
        let json: String
        switch (url.lastPathComponent, channel, cursor) {
        case ("channels", nil, ""):
            json = url.port == 8191
                ? #"{"channels":[{"id":"recommend","title":"推荐","kind":"grid"}]}"#
                : #"{"channels":[{"id":"recommend","title":"刷剧","kind":"short_feed"},{"id":"discover","title":"推荐","kind":"grid"},{"id":"track","title":"追剧","kind":"mine"}]}"#
        case ("feed", "recommend", ""):
            json = #"{"items":[{"source":"hongguo","id":"a","totalEpisodes":60,"isVertical":true}],"nextCursor":"p2","hasMore":true}"#
        case ("feed", "recommend", "p2"):
            json = #"{"items":[{"source":"hongguo","id":"a","totalEpisodes":60,"isVertical":true},{"source":"hongguo","id":"待上线","extra":{"reservationOnly":true}},{"source":"hongguo","id":"b","totalEpisodes":80,"isVertical":true}]}"#
        case ("feed", "discover", ""):
            json = #"{"items":[{"source":"hongguo","id":"a","aspect":"3:4","totalEpisodes":60,"isVertical":true}]}"#
        case ("feed", "track", ""):
            json = #"{"items":[{"source":"hongguo","id":"s2","title":"第二季","progressSec":43,"episode":7,"totalEpisodes":60,"isVertical":true,"extra":{"contentType":1}}]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
