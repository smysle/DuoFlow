import Foundation
import XCTest
@testable import DuoFlow

final class FeedRecoveryTests: XCTestCase {
    @MainActor
    func testPiPRestoresExactMixRequestWithoutDisablingPagination() {
        let store = AppStore()
        let first = MediaCard(source: .douyin, id: "a", title: "首条")
        let active = MediaCard(source: .douyin, id: "b", title: "合集入口")
        for quality in ["", "1080p"] {
            let last = PlayRequest(
                source: .douyin, id: active.id, routeId: "mix:42", episodeIndex: 3,
                episodeId: "ep4", quality: quality, extra: ["item": .string("ep4")]
            )
            let restored = AppStore.resolveRestoredShortFeed(
                savedCards: [first, active], savedStartIndex: 0, savedRequest: nil,
                activeCard: active, lastRequest: last, resumeSec: nil, paginationChannelId: "recommend"
            )
            store.pushRestoredShortFeed(restored, lastRequest: last)
            guard case .shortFeed(let cards, let index, let initial, let time, let channel) = store.destination else {
                return XCTFail("未恢复短视频队列")
            }
            XCTAssertEqual(index, 1)
            XCTAssertNil(time)
            XCTAssertNil(initial)
            XCTAssertEqual(channel, "recommend")
            let request = ShortFeedStage.playbackRequest(
                for: cards[index], initialRequest: initial, restoredRequest: store.shortFeedPiPRequest,
                preferredQuality: "720p"
            )
            XCTAssertEqual(request, last)
            XCTAssertTrue(ShortFeedStage.shouldAllowFeedPagination(
                feedCount: cards.count, isEpisodeStepping: false, hasEpisodes: false,
                hasInitialRequest: initial != nil
            ))
            store.popDestination()
            XCTAssertNil(store.shortFeedPiPRequest)
        }
    }

    @MainActor
    func testPiPQualityOnlyAppliesToRestoredCard() {
        let card = MediaCard(source: .douyin, id: "b", title: "下一条")
        let last = PlayRequest(source: .douyin, id: "a", quality: "1080p")
        XCTAssertEqual(ShortFeedStage.playbackRequest(
            for: MediaCard(source: .douyin, id: "a", title: "首条"),
            initialRequest: nil, restoredRequest: last, preferredQuality: "720p"
        ), last)
        let request = ShortFeedStage.playbackRequest(
            for: card, initialRequest: nil, restoredRequest: last, preferredQuality: "720p"
        )
        XCTAssertEqual(request, PlayRequest(source: .douyin, id: "b", quality: "720p"))
    }

    @MainActor
    private func makeStore(cursor: String) -> AppStore {
        let store = AppStore()
        let first = MediaCard(source: .douyin, id: "a", title: "首条")
        store.feedCache.replaceFeedPage(
            mode: .douyin, channelId: "recommend",
            page: FeedPage(items: [first], nextCursor: cursor, hasMore: true), filter: [:]
        )
        store.launchShortFeed(cards: [first], startIndex: 0, paginationChannelId: "recommend")
        return store
    }

    @MainActor
    func testTimeoutRetriesSameCursorAndSkipsDuplicatePage() async {
        let store = makeStore(cursor: "p2")
        let transition = store.destinationTransitionID
        let failed = await store.loadShortFeedPage(mode: .douyin, channelId: "recommend", client: makeClient(timeout: true))
        XCTAssertNotNil(failed?.error)
        XCTAssertEqual(failed?.cards, [])
        XCTAssertEqual(failed?.nextCursor, "p2")
        XCTAssertEqual(failed?.exhausted, false)

        let result = await store.loadShortFeedPage(mode: .douyin, channelId: "recommend", client: makeClient())
        XCTAssertNil(result?.error)
        XCTAssertEqual(result?.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(result?.exhausted, true)
        XCTAssertEqual(store.destinationTransitionID, transition)
        guard case .shortFeed(let cards, _, _, _, _) = store.destination else { return XCTFail("队列已丢失") }
        XCTAssertEqual(cards.map(\.id), ["a", "b"])
    }

    @MainActor
    func testDuplicatePagesStopAfterThreeAttemptsAndRemainRetryable() async {
        let store = makeStore(cursor: "d1")
        let result = await store.loadShortFeedPage(mode: .douyin, channelId: "recommend", client: makeClient())
        XCTAssertEqual(result?.nextCursor, "p3")
        XCTAssertEqual(result?.exhausted, false)
        let retry = await store.loadShortFeedPage(mode: .douyin, channelId: "recommend", client: makeClient())
        XCTAssertEqual(retry?.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(retry?.exhausted, true)
    }

    @MainActor
    func testStalledCursorDoesNotMarkLastPage() async {
        let store = makeStore(cursor: "same")
        let result = await store.loadShortFeedPage(mode: .douyin, channelId: "recommend", client: makeClient())
        XCTAssertEqual(result?.nextCursor, "same")
        XCTAssertEqual(result?.exhausted, false)
        XCTAssertEqual(result?.cards.map(\.id), ["a"])
    }

    private func makeClient(timeout: Bool = false) -> CoreClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedPageProtocol.self]
        let endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:\(timeout ? 8124 : 8123)", token: "")
        return CoreClient(endpoint: endpoint, session: URLSession(configuration: config))
    }
}

private final class FeedPageProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let cursor = query?.first { $0.name == "cursor" }?.value
        if url.port == 8124 {
            XCTAssertEqual(cursor, "p2")
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let page: FeedPage
        switch cursor {
        case "d1", "d2":
            page = FeedPage(nextCursor: cursor == "d1" ? "d2" : "p2", hasMore: true)
        case "p2", "same":
            let card = MediaCard(source: .douyin, id: "a", title: "重复")
            page = FeedPage(items: [card], nextCursor: cursor == "same" ? "same" : "p3", hasMore: true)
        case "p3":
            page = FeedPage(items: [MediaCard(source: .douyin, id: "b", title: "新视频")])
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(page))
        client?.urlProtocolDidFinishLoading(self)
    }
}
