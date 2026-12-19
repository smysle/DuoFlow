import XCTest
@testable import DuoFlow

final class ContractDecodingTests: XCTestCase {
    private func loadFixtures() throws -> [String: Any] {
        let bundle = Bundle(for: type(of: self))
        let url = try XCTUnwrap(bundle.url(forResource: "contract_fixtures", withExtension: "json"), "Missing contract_fixtures.json in test bundle")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decodeFixture<T: Decodable>(_ type: T.Type, key: String, from fixtures: [String: Any]) throws -> T {
        let obj = try XCTUnwrap(fixtures[key], "Missing fixture key \(key)")
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func testPicksTogglePreservesOtherHiddenChannels() throws {
        var settings = try JSONDecoder().decode(CoreSettings.self, from: Data(#"{"hiddenDouyinChannels":["live","picks"]}"#.utf8))
        settings.hideDouyinPicks = false
        XCTAssertEqual(settings.hiddenDouyinChannels, ["live"])
        settings.hideDouyinPicks = true
        settings.hideDouyinPicks = true
        XCTAssertEqual(settings.hiddenDouyinChannels, ["live", "picks"])
    }

    func testDownloadsUseSelectedEpisodeAndOnlyCurrentEndpoint() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReaderAndReplyProtocol.self]
        let endpoint = CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8123", token: "test")
        let client = CoreClient(endpoint: endpoint, session: URLSession(configuration: config))
        let request = PlayRequest(source: .hongguo, id: "series")
        let card = MediaCard(source: .hongguo, id: "series", title: "剧集")
        let session = PlaySession(source: .hongguo, id: "series",
                                  episodes: [Episode(index: 3, id: "ep4")], currentEpisodeIndex: 3)
        let download = try XCTUnwrap(DownloadRequest(card: card, request: request, session: session))
        XCTAssertEqual(download.episodeIndex, 3)
        XCTAssertEqual(download.episodeId, "ep4")
        XCTAssertNil(DownloadRequest(card: MediaCard(source: .live, id: "room", isLive: true), request: request))
        let job = try await client.enqueueDownload(download)
        XCTAssertNotNil(job.localURL(endpoint: endpoint))
        XCTAssertNil(job.localURL(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8124", token: "test")))
        let list = try await client.downloads()
        XCTAssertEqual(list.first?.phase, .completed)
        for action in [DownloadAction.cancel, .retry, .delete] {
            try await client.updateDownload(jobId: job.jobId, action: action)
        }
    }

    func testNarrationEndpoints() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReaderAndReplyProtocol.self]
        let client = CoreClient(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8123", token: "test"),
                                session: URLSession(configuration: config))
        let tones = try await client.fanqieAudioTones(book: "bk")
        XCTAssertEqual(tones.defaultToneId, 80)
        let chapter = try await client.fanqieAudioPlay(book: "bk", item: "i1", tone: 80)
        XCTAssertEqual(chapter.sessionId, "s1")
        let stream = try await client.fanqieAudioStream(CoreFanqieAudioStreamRequest(bookId: "bk", itemId: "i1", toneId: 80))
        XCTAssertEqual(stream.segments.first?.paraIndex, 5)
    }

    func testHistorySourcesAndFollowTransfers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReaderAndReplyProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CoreClient(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:1", token: "test"), session: session)
        let page = try await api.historyPage(limit: 500, mode: .bili)
        XCTAssertEqual(page.modes, [.douyin, .bili])
        XCTAssertEqual(page.items.map(\.source), [.bili])
        let old = try await api.historyPage(limit: 500, mode: .hongguo)
        XCTAssertEqual(old.modes, [.bili, .hongguo])
        XCTAssertEqual(old.items.map(\.id), ["s1"])
        let room = try await api.followLive(input: "hy:660000")
        XCTAssertEqual(room.card.source, .live)
        XCTAssertFalse(room.added)
        for kind in FollowBackup.allCases {
            let data = try await api.exportBackup(kind)
            let result = try await api.importBackup(kind, data: data)
            XCTAssertEqual(result.added, 2)
            XCTAssertEqual(result.updated, 1)
            XCTAssertEqual(result.skipped, 3)
        }
    }

    func testCommunityEndpoints() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReaderAndReplyProtocol.self]
        let client = CoreClient(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:8123", token: "test"),
                                session: URLSession(configuration: config))
        let packages = try await client.emotePackages(mode: .bili)
        XCTAssertEqual(packages.first?.emotes?.first?.text, "[赞]")
        let post = CommentSubmission(id: "BV1", text: "[赞]", replyId: nil, replyToReplyId: nil)
        let result = try await client.submitComment(mode: .bili, submission: post)
        XCTAssertEqual(result.text, "[赞]")
        let liked = try await client.likeComment(mode: .bili, id: "BV1", commentId: result.id, like: true)
        XCTAssertTrue(liked)
    }

    func testReaderAndReplyRequestsUseTheSelectedSource() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReaderAndReplyProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CoreClient(endpoint: CoreEndpoint(apiBaseUrl: "http://127.0.0.1:1", token: "test"), session: session)
        for mode in [CoreMode.fanqie, .weread, CoreMode("books")] {
            let chapter = try await api.readChapter(mode: mode, bookId: "bk", itemId: "123")
            XCTAssertEqual(chapter.title, mode.id)
            try await api.saveReadProgress(ReadProgress(bookId: "bk", itemId: "123", paragraph: 5), mode: mode)
        }
        let page = try await api.commentReplies(mode: .bili, id: "BV1", replyId: "thread", cursor: "2")
        XCTAssertEqual(page.items.first?.text, "已回复")
    }

    func testContractFixturesDecodeCleanly() throws {
        let fixtures = try loadFixtures()

        let startCfg = try decodeFixture(CoreStartConfig.self, key: "startCoreConfig", from: fixtures)
        XCTAssertEqual(startCfg.deviceId, "android-tv-uuid")
        XCTAssertEqual(startCfg.deviceName, "客厅电视")
        XCTAssertTrue(startCfg.enableRemoteWeb)

        let startRes = try decodeFixture(CoreEndpoint.self, key: "startCoreResult", from: fixtures)
        XCTAssertEqual(startRes.apiBaseUrl, "http://127.0.0.1:43210")
        XCTAssertEqual(startRes.mediaBaseUrl, "http://127.0.0.1:43211")
        XCTAssertFalse(startRes.token.isEmpty)
        XCTAssertFalse(startRes.portsChanged)
        XCTAssertFalse(startRes.sessionsInvalidated)

        let resumeRes = try decodeFixture(CoreEndpoint.self, key: "resumeCoreResult", from: fixtures)
        XCTAssertEqual(resumeRes.apiBaseUrl, "http://127.0.0.1:43210")
        XCTAssertEqual(resumeRes.mediaBaseUrl, "http://127.0.0.1:43211")
        XCTAssertTrue(resumeRes.portsChanged)
        XCTAssertTrue(resumeRes.sessionsInvalidated)

        let errBody = try decodeFixture(ErrorBody.self, key: "errorBody", from: fixtures)
        XCTAssertEqual(errBody.error.action, .login)

        let modeInfo = try decodeFixture(ModeInfo.self, key: "modeInfo", from: fixtures)
        XCTAssertEqual(modeInfo.id, .tvbox)
        let modes = try decodeFixture(ModesResponse.self, key: "modesResponse", from: fixtures)
        XCTAssertFalse(modes.modes.isEmpty)

        let channels = try decodeFixture(ChannelsResponse.self, key: "channelsResponse", from: fixtures)
        XCTAssertFalse(channels.channels.isEmpty)

        let feed = try decodeFixture(FeedPage.self, key: "feedPage", from: fixtures)
        XCTAssertTrue(!feed.items.isEmpty || !feed.shelves.isEmpty)
        XCTAssertFalse(feed.filters.isEmpty)

        let card = try decodeFixture(MediaCard.self, key: "mediaCard", from: fixtures)
        XCTAssertFalse(card.id.isEmpty)

        let detail = try decodeFixture(Detail.self, key: "detail", from: fixtures)
        XCTAssertFalse(detail.card.id.isEmpty)
        XCTAssertFalse(detail.routes.isEmpty)

        let comments = try decodeFixture(CommentPage.self, key: "commentPage", from: fixtures)
        let comment = try XCTUnwrap(comments.items.first)
        XCTAssertEqual(comment.location, "广东")
        XCTAssertEqual(comment.replies.first?.replyTo, "观众")
        XCTAssertEqual(comment.replies.first?.text, "谢谢")
        let event = try JSONSerialization.data(withJSONObject: XCTUnwrap(fixtures["eventDownloadUpdated"]))
        XCTAssertEqual(CoreEvent.parse(event), .downloadUpdated(jobId: "dl-2", title: "短视频", status: "downloading"))

        _ = try decodeFixture(PlayRequest.self, key: "playRequest", from: fixtures)
        let session = try decodeFixture(PlaySession.self, key: "playSession", from: fixtures)
        XCTAssertFalse(session.streamUrl.isEmpty)
        XCTAssertFalse(session.qualities.isEmpty)
        XCTAssertFalse(session.routes.isEmpty)
        XCTAssertFalse(session.subtitles.isEmpty)
        XCTAssertEqual(session.authorId, "12345")
        XCTAssertEqual(
            session.authorAvatar,
            "http://127.0.0.1:43210/api/v1/image?url=https%3A%2F%2Fexample.com%2Fa.jpg&source=bili"
        )
        XCTAssertEqual(session.volumeGain, 0.75, accuracy: 0.0001)

        _ = try decodeFixture(ProgressReport.self, key: "progressReport", from: fixtures)
        _ = try decodeFixture(InteractRequest.self, key: "interaction", from: fixtures)

        let dm = try decodeFixture(DanmakuPage.self, key: "danmakuPage", from: fixtures)
        XCTAssertFalse(dm.items.isEmpty)

        let search = try decodeFixture(SearchResponse.self, key: "searchResponse", from: fixtures)
        XCTAssertFalse(search.sections.isEmpty)
        XCTAssertEqual(search.sections[0].kind, "video")
        XCTAssertEqual(search.sections[0].id, "bili:video")
        XCTAssertEqual(search.sections[0].errorCode, "")

        _ = try decodeFixture(SuggestResponse.self, key: "suggestResponse", from: fixtures)
        _ = try decodeFixture(HistoryResponse.self, key: "historyResponse", from: fixtures)

        // Expanded tvboxSources contract: sites, disks, lives (with fromSub), engineUrl, filterAds.
        let tvSources = try decodeFixture(TvboxSources.self, key: "tvboxSources", from: fixtures)
        XCTAssertEqual(tvSources.activeSubId, "sub-1")
        XCTAssertEqual(tvSources.engineUrl, "http://192.168.1.10:43221")
        XCTAssertTrue(tvSources.filterAds)
        XCTAssertEqual(tvSources.skippedType3, ["爬虫站"])
        XCTAssertEqual(tvSources.subscriptions.count, 1)
        XCTAssertEqual(tvSources.sites.count, 1)
        XCTAssertEqual(tvSources.sites[0].key, "csp_Douban")
        XCTAssertEqual(tvSources.sites[0].name, "豆瓣")
        XCTAssertEqual(tvSources.sites[0].type, "3")
        XCTAssertTrue(tvSources.sites[0].searchable)
        XCTAssertTrue(tvSources.sites[0].active)
        XCTAssertEqual(tvSources.disks.count, 1)
        XCTAssertEqual(tvSources.disks[0].kind, "webdav")
        XCTAssertEqual(tvSources.disks[0].username, "admin")
        XCTAssertEqual(tvSources.disks[0].rootPath, "/影视")
        XCTAssertEqual(tvSources.lives.count, 1)
        XCTAssertEqual(tvSources.lives[0].id, "live-1")
        XCTAssertTrue(tvSources.lives[0].fromSub)

        _ = try decodeFixture(DiskListing.self, key: "diskListing", from: fixtures)
        _ = try decodeFixture(LiveGroupsResponse.self, key: "liveGroups", from: fixtures)
        _ = try decodeFixture(ReadChapter.self, key: "readChapter", from: fixtures)
        _ = try decodeFixture(ReadProgress.self, key: "readProgress", from: fixtures)

        let auth = try decodeFixture(AuthStatus.self, key: "authStatus", from: fixtures)
        XCTAssertEqual(auth.modes["bili"]?.signedIn, true)
        XCTAssertNil(auth.modes["bili"]?.needsLogin)
        XCTAssertNil(auth.modes["live"]?.needsLogin)

        _ = try decodeFixture(QRStart.self, key: "qrStart", from: fixtures)
        _ = try decodeFixture(QRPoll.self, key: "qrPoll", from: fixtures)

        let settings = try decodeFixture(CoreSettings.self, key: "settings", from: fixtures)
        XCTAssertEqual(settings.preferredQuality, "1080P")
        XCTAssertFalse(settings.tvboxUseProxy)
        XCTAssertTrue(settings.hideDouyinPicks)
        XCTAssertEqual(settings.shortVideoScale, .fitCenter)
        XCTAssertTrue(settings.loudnessNorm)
        XCTAssertEqual(settings.defaultSpeed, 2.5, accuracy: 0.0001)
        XCTAssertTrue(settings.hiddenModes.contains(.tiktok))
        XCTAssertEqual(settings.danmakuBlock, ["剧透"])

        let health = try decodeFixture(HealthStatus.self, key: "health", from: fixtures)
        XCTAssertTrue(health.ok)
        XCTAssertEqual(health.version, "tvcore-1")

        _ = try decodeFixture(CompanionPeersResponse.self, key: "companionPeers", from: fixtures)
        let comp = try decodeFixture(CompanionStatus.self, key: "companionStatus", from: fixtures)
        XCTAssertTrue(comp.paired)
        XCTAssertTrue(comp.online)
        XCTAssertEqual(comp.peerId, "peer-1")
        XCTAssertEqual(comp.peerName, "书房电脑")
        XCTAssertEqual(comp.host, "192.168.1.10")
        XCTAssertEqual(comp.port, 43220)
        XCTAssertEqual(comp.lastSyncAt, "2026-12-03T18:00:00Z")
        XCTAssertEqual(comp.capabilities, ["handoff", "history"])
        XCTAssertEqual(comp.saved.count, 2)
        XCTAssertEqual(comp.saved[0].id, "peer-1")
        XCTAssertEqual(comp.saved[0].peerId, "peer-1")
        XCTAssertEqual(comp.saved[0].peerName, "书房电脑")
        XCTAssertEqual(comp.saved[0].host, "192.168.1.10")
        XCTAssertEqual(comp.saved[0].port, 43220)
        XCTAssertEqual(comp.saved[0].version, "1")
        XCTAssertTrue(comp.saved[0].active)
        XCTAssertTrue(comp.saved[0].online)
        XCTAssertEqual(comp.saved[0].capabilities, ["handoff", "history"])
        XCTAssertEqual(comp.saved[0].lastSyncAt, "2026-12-03T18:00:00Z")
        XCTAssertTrue(comp.saved[0].hasSnapshot)
        XCTAssertEqual(comp.saved[0].snapshotFiles, 3)
        XCTAssertEqual(comp.saved[1].id, "peer-2")
        XCTAssertEqual(comp.saved[1].peerId, "peer-2")
        XCTAssertEqual(comp.saved[1].peerName, "MyDouyin NAS")
        XCTAssertEqual(comp.saved[1].host, "192.168.1.20")
        XCTAssertEqual(comp.saved[1].port, 43220)
        XCTAssertEqual(comp.saved[1].version, "1")
        XCTAssertFalse(comp.saved[1].active)
        XCTAssertFalse(comp.saved[1].online)
        XCTAssertEqual(comp.saved[1].capabilities, ["export", "tvbox-engine"])
        XCTAssertEqual(comp.saved[1].lastSyncAt, "2026-12-02T10:00:00Z")
        XCTAssertTrue(comp.saved[1].hasSnapshot)
        XCTAssertEqual(comp.saved[1].snapshotFiles, 2)

        let activateReq = try decodeFixture(ActivateCompanionRequest.self, key: "activateCompanionRequest", from: fixtures)
        XCTAssertEqual(activateReq.peerId, "peer-2")
        let activateRes = try decodeFixture(ActivateCompanionResult.self, key: "activateCompanionResult", from: fixtures)
        XCTAssertTrue(activateRes.ok)
        XCTAssertEqual(activateRes.peerId, "peer-2")
        XCTAssertEqual(activateRes.peerName, "MyDouyin NAS")
        XCTAssertFalse(activateRes.online)
        XCTAssertTrue(activateRes.appliedSnapshot)
        XCTAssertEqual(activateRes.lastSyncAt, "2026-12-02T10:00:00Z")

        _ = try decodeFixture(PairRequest.self, key: "pairRequest", from: fixtures)
        _ = try decodeFixture(PairResult.self, key: "pairResult", from: fixtures)
    }

    func testAuthModeStatusPreservesNilNeedsLoginWhenOmitted() throws {
        let omittedJSON = #"{"signedIn":false,"account":"","canQr":true,"canImport":true}"#.data(using: .utf8)!
        let omitted = try JSONDecoder().decode(AuthModeStatus.self, from: omittedJSON)
        XCTAssertNil(omitted.needsLogin, "Omitted needsLogin must decode as nil so UI falls back to ModeInfo.needsLogin")

        let explicitTrueJSON = #"{"signedIn":false,"needsLogin":true}"#.data(using: .utf8)!
        let explicitTrue = try JSONDecoder().decode(AuthModeStatus.self, from: explicitTrueJSON)
        XCTAssertEqual(explicitTrue.needsLogin, true)

        let explicitFalseJSON = #"{"signedIn":false,"needsLogin":false}"#.data(using: .utf8)!
        let explicitFalse = try JSONDecoder().decode(AuthModeStatus.self, from: explicitFalseJSON)
        XCTAssertEqual(explicitFalse.needsLogin, false)
    }

    func testDetailDecodesWithEmptyOrOmittedCard() throws {
        let emptyCardJSON = #"{"card":{},"description":"测试简介","canCollect":true}"#.data(using: .utf8)!
        let withEmptyCard = try JSONDecoder().decode(Detail.self, from: emptyCardJSON)
        XCTAssertEqual(withEmptyCard.card.source, CoreMode(""))
        XCTAssertEqual(withEmptyCard.card.id, "")
        XCTAssertEqual(withEmptyCard.description, "测试简介")
        XCTAssertTrue(withEmptyCard.canCollect)

        let omittedCardJSON = #"{"description":"省略卡片","year":"2026","routes":[]}"#.data(using: .utf8)!
        let withOmittedCard = try JSONDecoder().decode(Detail.self, from: omittedCardJSON)
        XCTAssertEqual(withOmittedCard.card.source, CoreMode(""))
        XCTAssertEqual(withOmittedCard.card.id, "")
        XCTAssertEqual(withOmittedCard.description, "省略卡片")
        XCTAssertEqual(withOmittedCard.year, "2026")
    }

    func testPluginGalleryDetailDecodesImagesAndSocialState() throws {
        let data = Data(#"""
        {
          "card":{"source":"xhs","id":"n1","authorId":"u1","extra":{"contentKind":"gallery"}},
          "description":"第一行\n\n第二行",
          "postBody":{
            "images":["/api/v1/image?url=a","  "," /api/v1/image?url=b "],
            "blocks":[{"kind":"image","ratio":0.75},{"kind":"paragraph","runs":[{"text":"第一行"}]}]
          },
          "canCollect":true,"collected":true,"canFollow":true,"followed":false
        }
        """#.utf8)
        let detail = try JSONDecoder().decode(Detail.self, from: data)
        XCTAssertTrue(detail.isGallery)
        XCTAssertEqual(detail.postBody?.images, ["/api/v1/image?url=a", "/api/v1/image?url=b"])
        XCTAssertEqual(detail.description, "第一行\n\n第二行")
        XCTAssertEqual(detail.card.authorId, "u1")
        XCTAssertTrue(detail.canCollect && detail.collected)
        XCTAssertTrue(detail.canFollow)
        XCTAssertFalse(detail.followed)
    }

    func testPluginGalleryDetectionWithMissingFields() throws {
        let decoder = JSONDecoder()
        let textOnly = try decoder.decode(Detail.self, from: Data(
            #"{"card":{"extra":{"contentKind":"gallery"}},"postBody":{"blocks":[]},"description":"只有正文"}"#.utf8
        ))
        XCTAssertTrue(textOnly.isGallery)
        XCTAssertEqual(textOnly.postBody?.images, [])

        let imagesOnly = try decoder.decode(Detail.self, from: Data(
            #"{"card":{"source":"notes"},"postBody":{"images":["/a.jpg"]}}"#.utf8
        ))
        XCTAssertTrue(imagesOnly.isGallery)

        let video = try decoder.decode(Detail.self, from: Data(
            #"{"card":{"source":"xhs","extra":{"contentKind":"video"}}}"#.utf8
        ))
        XCTAssertNil(video.postBody)
        XCTAssertFalse(video.isGallery)
    }

    @MainActor
    func testVerticalPluginGalleryOpensDetailAndStaysOutOfVideoQueue() {
        let mode = CoreMode("notes")
        let note = MediaCard(source: mode, id: "n1", isVertical: true, extra: ["contentKind": .string("gallery")])
        let video = MediaCard(source: mode, id: "v1", isVertical: true)
        let queue = [note, video]
        XCTAssertEqual(FeedCacheStore.filterShortFeedCards(queue), [video])
        XCTAssertNil(DownloadRequest(card: note, request: PlayRequest(source: mode, id: note.id)))
        XCTAssertEqual(AppStore.resolveCardDestination(note, queue: queue, modeInfos: []), .detail(note))
        XCTAssertEqual(AppStore.resolveCardDestination(video, queue: queue, modeInfos: []),
                       .shortFeed(cards: [video], startIndex: 0))
    }

    func testCoreEventParsing() throws {
        let handoffJSON = """
        {"type":"companion.handoff","payload":{"card":{"source":"bili","id":"BV1xx","title":"测试视频"},"positionSec":42,"episode":2}}
        """.data(using: .utf8)!
        if case .companionHandoff(let h) = CoreEvent.parse(handoffJSON) {
            XCTAssertEqual(h.card.source, .bili)
            XCTAssertEqual(h.card.id, "BV1xx")
            XCTAssertEqual(h.positionSec, 42)
            XCTAssertEqual(h.episode, 2)
        } else {
            XCTFail("Expected companionHandoff event")
        }

        // Toast with omitted level defaults to "info"; explicit level is preserved.
        let defaultToastJSON = #"{"type":"toast","payload":{"message":"同步完成"}}"#.data(using: .utf8)!
        let parsedDefaultToast = CoreEvent.parse(defaultToastJSON)
        XCTAssertEqual(parsedDefaultToast, .toast(message: "同步完成", level: "info"))

        let warnToastJSON = #"{"type":"toast","payload":{"message":"网络较慢","level":"warn"}}"#.data(using: .utf8)!
        let parsedWarnToast = CoreEvent.parse(warnToastJSON)
        XCTAssertEqual(parsedWarnToast, .toast(message: "网络较慢", level: "warn"))

        let compStatusJSON = #"{"type":"companion.status","payload":{"paired":true,"online":true,"peerName":"客厅电脑"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(compStatusJSON), .companionStatus(paired: true, online: true, peerName: "客厅电脑"))

        let proxyUpdatedJSON = #"{"type":"remote.proxy_updated","payload":{"proxyUrl":"http://127.0.0.1:7890"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(proxyUpdatedJSON), .remoteProxyUpdated(proxyUrl: "http://127.0.0.1:7890"))

        let sourceAddedJSON = #"{"type":"remote.source_added","payload":{"kind":"sub","name":"主影视源"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(sourceAddedJSON), .remoteSourceAdded(kind: "sub", name: "主影视源"))

        let authJSON = #"{"type":"auth.updated","payload":{"mode":"douyin","signedIn":true,"account":"测试号"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(authJSON), .authUpdated(mode: .douyin, signedIn: true, account: "测试号"))

        // Contract fixture `eventRemoteSearch` uses mode="all" which must map to nil (cross-platform search).
        let fixtures = try loadFixtures()
        let remoteSearchObj = try XCTUnwrap(fixtures["eventRemoteSearch"])
        let remoteSearchData = try JSONSerialization.data(withJSONObject: remoteSearchObj)
        XCTAssertEqual(CoreEvent.parse(remoteSearchData), .remoteSearch(query: "三体", mode: nil))

        // `remote.open` carries optional source/id/url fields.
        let remoteOpenJSON = #"{"type":"remote.open","payload":{"source":"bili","id":"BV1xx411c7mD"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(remoteOpenJSON), .remoteOpen(source: .bili, id: "BV1xx411c7mD", url: ""))

        let remoteOpenURLOnlyJSON = #"{"type":"remote.open","payload":{"url":"https://example.com/v/1"}}"#.data(using: .utf8)!
        XCTAssertEqual(CoreEvent.parse(remoteOpenURLOnlyJSON), .remoteOpen(source: nil, id: "", url: "https://example.com/v/1"))

        // Unknown ErrorAction values degrade gracefully to `.none`.
        let unknownActionJSON = #"{"code":"future","message":"升级版本","action":"upgrade_app"}"#.data(using: .utf8)!
        let decodedErr = try JSONDecoder().decode(ErrorDetail.self, from: unknownActionJSON)
        XCTAssertEqual(decodedErr.action, .none)

        // SourceEntry.fromSub defaults false when absent and decodes true when present.
        let subLiveJSON = #"{"id":"l1","name":"央视","url":"http://x","kind":"live","fromSub":true}"#.data(using: .utf8)!
        let decodedEntry = try JSONDecoder().decode(SourceEntry.self, from: subLiveJSON)
        XCTAssertTrue(decodedEntry.fromSub)
    }

    func testResilientDecodingWithMinimalOrOmittedFields() throws {
        let emptyObj = Data("{}".utf8)
        let decoder = JSONDecoder()

        let emptyFilter = try decoder.decode(FilterOption.self, from: emptyObj)
        XCTAssertEqual(emptyFilter.value, "")
        XCTAssertEqual(emptyFilter.label, "")
        let valueOnlyFilter = try decoder.decode(FilterOption.self, from: Data(#"{"value":"2026"}"#.utf8))
        XCTAssertEqual(valueOnlyFilter.value, "2026")
        XCTAssertEqual(valueOnlyFilter.label, "2026")

        let emptyQuality = try decoder.decode(Quality.self, from: emptyObj)
        XCTAssertEqual(emptyQuality.id, "")
        XCTAssertEqual(emptyQuality.label, "")
        XCTAssertFalse(emptyQuality.active)
        let idOnlyQuality = try decoder.decode(Quality.self, from: Data(#"{"id":"80"}"#.utf8))
        XCTAssertEqual(idOnlyQuality.label, "80")

        let emptyRoute = try decoder.decode(RouteRef.self, from: emptyObj)
        XCTAssertEqual(emptyRoute.id, "")
        XCTAssertEqual(emptyRoute.name, "")
        XCTAssertFalse(emptyRoute.active)
        let idOnlyRoute = try decoder.decode(RouteRef.self, from: Data(#"{"id":"route-main"}"#.utf8))
        XCTAssertEqual(idOnlyRoute.name, "route-main")

        let emptyAdded = try decoder.decode(TVSourceAdded.self, from: emptyObj)
        XCTAssertEqual(emptyAdded.id, "")
        XCTAssertEqual(emptyAdded.kind, "")
        XCTAssertEqual(emptyAdded.name, "")

        let emptyPlugin = try decoder.decode(PluginInfo.self, from: emptyObj)
        XCTAssertEqual(emptyPlugin.id, "")
        XCTAssertEqual(emptyPlugin.label, "")
        XCTAssertEqual(emptyPlugin.accentColor, "#FE2C55")
        XCTAssertFalse(emptyPlugin.builtin)
        XCTAssertTrue(emptyPlugin.capabilities.isEmpty)

        let minimalPlugin = try decoder.decode(PluginInfo.self, from: Data(#"{"id":"novavod","name":"Nova影视"}"#.utf8))
        XCTAssertEqual(minimalPlugin.id, "novavod")
        XCTAssertEqual(minimalPlugin.label, "Nova影视")

        let emptyReport = try decoder.decode(PluginVerifyReport.self, from: emptyObj)
        XCTAssertEqual(emptyReport.pluginId, "")
        XCTAssertFalse(emptyReport.ok)
        XCTAssertTrue(emptyReport.steps.isEmpty)

        let partialReport = try decoder.decode(
            PluginVerifyReport.self,
            from: Data(#"{"pluginId":"novavod","ok":true,"steps":[{"name":"manifest"}]}"#.utf8)
        )
        XCTAssertEqual(partialReport.pluginId, "novavod")
        XCTAssertTrue(partialReport.ok)
        XCTAssertEqual(partialReport.steps.count, 1)
        XCTAssertEqual(partialReport.steps[0].name, "manifest")
        XCTAssertFalse(partialReport.steps[0].ok)
        XCTAssertEqual(partialReport.steps[0].durationMs, 0)
        XCTAssertEqual(partialReport.steps[0].detail, "")
        XCTAssertEqual(partialReport.steps[0].error, "")

        // 0.3.2 SearchSection.kind & composite id: empty kind uses source.id; non-empty kind uses "\(source.id):\(kind)".
        let plainSection = try decoder.decode(SearchSection.self, from: Data(#"{"source":"douyin"}"#.utf8))
        XCTAssertEqual(plainSection.kind, "")
        XCTAssertEqual(plainSection.id, "douyin")
        XCTAssertEqual(plainSection.errorCode, "")

        let userSection = try decoder.decode(SearchSection.self, from: Data(#"{"source":"douyin","kind":"user","label":"创作者"}"#.utf8))
        XCTAssertEqual(userSection.kind, "user")
        XCTAssertEqual(userSection.id, "douyin:user")
        XCTAssertEqual(userSection.errorCode, "")

        // 0.3.10 SearchSection.errorCode decoding.
        let blockedSection = try decoder.decode(
            SearchSection.self,
            from: Data(#"{"source":"douyin","kind":"video","label":"视频","error":"触发验证","errorCode":"need_companion","nextCursor":"c1"}"#.utf8)
        )
        XCTAssertEqual(blockedSection.error, "触发验证")
        XCTAssertEqual(blockedSection.errorCode, "need_companion")
        XCTAssertEqual(blockedSection.nextCursor, "c1")

        // 0.3.2 PlaySession.authorId & authorAvatar default to empty strings when omitted;
        // 0.3.10 volumeGain defaults to 1.0 when omitted or non-positive.
        let minimalSession = try decoder.decode(PlaySession.self, from: Data(#"{"source":"bili","id":"BV1minimal"}"#.utf8))
        XCTAssertEqual(minimalSession.authorId, "")
        XCTAssertEqual(minimalSession.authorAvatar, "")
        XCTAssertEqual(minimalSession.volumeGain, 1.0, accuracy: 0.0001)

        let zeroGainSession = try decoder.decode(PlaySession.self, from: Data(#"{"source":"bili","id":"BV1zero","volumeGain":0}"#.utf8))
        XCTAssertEqual(zeroGainSession.volumeGain, 1.0, accuracy: 0.0001)
        let negativeGainSession = try decoder.decode(PlaySession.self, from: Data(#"{"source":"bili","id":"BV1neg","volumeGain":-0.5}"#.utf8))
        XCTAssertEqual(negativeGainSession.volumeGain, 1.0, accuracy: 0.0001)
        let positiveGainSession = try decoder.decode(PlaySession.self, from: Data(#"{"source":"bili","id":"BV1pos","volumeGain":0.62}"#.utf8))
        XCTAssertEqual(positiveGainSession.volumeGain, 0.62, accuracy: 0.0001)

        // 0.3.4 CoreSettings.tvboxUseProxy, 0.3.7 hideDouyinPicks/shortVideoScale, & 0.3.10 loudnessNorm/defaultSpeed defaults.
        let emptySettings = try decoder.decode(CoreSettings.self, from: emptyObj)
        XCTAssertFalse(emptySettings.tvboxUseProxy)
        XCTAssertFalse(emptySettings.hideDouyinPicks)
        XCTAssertEqual(emptySettings.shortVideoScale, .fitCenter)
        XCTAssertTrue(emptySettings.loudnessNorm)
        XCTAssertEqual(emptySettings.defaultSpeed, 1.0, accuracy: 0.0001)

        // 0.3.10 loudnessNorm & defaultSpeed normalization on decode.
        let customPlaybackSettings = try decoder.decode(
            CoreSettings.self,
            from: Data(#"{"loudnessNorm":false,"defaultSpeed":1.25}"#.utf8)
        )
        XCTAssertFalse(customPlaybackSettings.loudnessNorm)
        XCTAssertEqual(customPlaybackSettings.defaultSpeed, 1.25, accuracy: 0.0001)

        let invalidSpeedSettings = try decoder.decode(
            CoreSettings.self,
            from: Data(#"{"defaultSpeed":1.33}"#.utf8)
        )
        XCTAssertEqual(invalidSpeedSettings.defaultSpeed, 1.0, accuracy: 0.0001)
        for validSpeed in DuoPlaybackLimits.playbackSpeeds {
            XCTAssertEqual(DuoPlaybackLimits.normalizeDefaultSpeed(validSpeed), validSpeed, accuracy: 0.0001)
        }
        XCTAssertEqual(DuoPlaybackLimits.normalizeDefaultSpeed(0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(DuoPlaybackLimits.normalizeDefaultSpeed(-1), 1.0, accuracy: 0.0001)
        XCTAssertEqual(DuoPlaybackLimits.normalizeDefaultSpeed(3.0), 3.0, accuracy: 0.0001)
        XCTAssertEqual(DuoPlaybackLimits.normalizeDefaultSpeed(3.5), 1.0, accuracy: 0.0001)

        // 0.3.7 unknown VideoScaleMode string falls back safely to .fitCenter.
        let unknownScaleSettings = try decoder.decode(
            CoreSettings.self,
            from: Data(#"{"shortVideoScale":"future_mode","hideDouyinPicks":true}"#.utf8)
        )
        XCTAssertEqual(unknownScaleSettings.shortVideoScale, .fitCenter)
        XCTAssertTrue(unknownScaleSettings.hideDouyinPicks)

        // 0.3.7 Hongguo reservation card helpers.
        let onlineReservation = MediaCard(
            source: .hongguo,
            id: "series-99",
            title: "已上线短剧",
            extra: [
                "isReservation": .bool(true),
                "reservationOnline": .bool(true),
                "subscribeItemId": .string("sub-item-42"),
            ]
        )
        XCTAssertTrue(onlineReservation.isHongguoReservation)
        XCTAssertTrue(onlineReservation.hongguoReservationOnline)
        XCTAssertEqual(onlineReservation.hongguoSubscribeItemId, "sub-item-42")

        let fallbackReservation = MediaCard(
            source: .hongguo,
            id: "reservation:item-77",
            title: "待上线短剧",
            extra: [
                "isReservation": .bool(true),
                "reservationOnly": .bool(true),
            ]
        )
        XCTAssertTrue(fallbackReservation.isHongguoReservation)
        XCTAssertFalse(fallbackReservation.hongguoReservationOnline)
        XCTAssertEqual(fallbackReservation.hongguoSubscribeItemId, "item-77")

        // 0.3.4 SourceEntry.userAgent defaults to "" when omitted and decodes custom UA when present.
        let emptySourceEntry = try decoder.decode(SourceEntry.self, from: emptyObj)
        XCTAssertEqual(emptySourceEntry.userAgent, "")
        XCTAssertFalse(emptySourceEntry.fromSub)
        let uaEntry = try decoder.decode(
            SourceEntry.self,
            from: Data(#"{"id":"sub-ua","name":"定制源","url":"https://example.com/sub.json","kind":"sub","userAgent":"okhttp/4.12.0","active":true}"#.utf8)
        )
        XCTAssertEqual(uaEntry.userAgent, "okhttp/4.12.0")
        XCTAssertTrue(uaEntry.active)

        // 0.3.4 CompanionStatus.saved, SavedCompanion (including empty-peerId `.id` fallback), & ActivateCompanionResult.
        let emptyCompStatus = try decoder.decode(CompanionStatus.self, from: emptyObj)
        XCTAssertFalse(emptyCompStatus.paired)
        XCTAssertFalse(emptyCompStatus.online)
        XCTAssertTrue(emptyCompStatus.saved.isEmpty)

        let emptySaved = try decoder.decode(SavedCompanion.self, from: emptyObj)
        XCTAssertEqual(emptySaved.peerId, "")
        XCTAssertEqual(emptySaved.peerName, "")
        XCTAssertEqual(emptySaved.host, "")
        XCTAssertEqual(emptySaved.port, 0)
        XCTAssertEqual(emptySaved.version, "")
        XCTAssertFalse(emptySaved.active)
        XCTAssertFalse(emptySaved.online)
        XCTAssertTrue(emptySaved.capabilities.isEmpty)
        XCTAssertEqual(emptySaved.lastSyncAt, "")
        XCTAssertFalse(emptySaved.hasSnapshot)
        XCTAssertEqual(emptySaved.snapshotFiles, 0)

        let hostFallbackSaved = try decoder.decode(
            SavedCompanion.self,
            from: Data(#"{"host":"192.168.1.99","port":43220}"#.utf8)
        )
        XCTAssertEqual(hostFallbackSaved.peerId, "")
        XCTAssertEqual(hostFallbackSaved.id, "192.168.1.99:43220")

        let emptyActivateRes = try decoder.decode(ActivateCompanionResult.self, from: emptyObj)
        XCTAssertFalse(emptyActivateRes.ok)
        XCTAssertEqual(emptyActivateRes.peerId, "")
        XCTAssertEqual(emptyActivateRes.peerName, "")
        XCTAssertFalse(emptyActivateRes.online)
        XCTAssertFalse(emptyActivateRes.appliedSnapshot)
        XCTAssertEqual(emptyActivateRes.lastSyncAt, "")
    }

    func testJSONEncodeDecodeRoundTrips() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let originalSettings = CoreSettings(
            theme: "dark",
            oledBlack: true,
            shortVideoScale: .fitTop,
            proxyUrl: "socks5://127.0.0.1:7891",
            tvboxUseProxy: true,
            skipLive: true,
            hideDouyinPicks: true,
            autoNext: false,
            doubleTapLike: false,
            danmaku: true,
            danmakuDensity: 1.5,
            danmakuSize: 1.25,
            danmakuOpacity: 0.75,
            danmakuArea: 0.5,
            danmakuBlock: ["剧透", "广告"],
            subtitles: true,
            subtitleBilingual: false,
            subtitleSize: 1.2,
            skipIntroOutro: false,
            loudnessNorm: false,
            defaultSpeed: 1.5,
            tiktokRegion: "JP",
            defaultMode: .bili,
            preferredQuality: "1080P",
            hiddenModes: [.tiktok, .renren],
            newModesDisabled: true,
            knownModes: [.tvbox, .bili, .douyin]
        )
        let settingsData = try encoder.encode(originalSettings)
        let rawSettings = try XCTUnwrap(JSONSerialization.jsonObject(with: settingsData) as? [String: Any])
        XCTAssertEqual(rawSettings["tvboxUseProxy"] as? Bool, true)
        XCTAssertEqual(rawSettings["hiddenDouyinChannels"] as? [String], ["picks"])
        XCTAssertNil(rawSettings["hideDouyinPicks"])
        XCTAssertEqual(rawSettings["shortVideoScale"] as? String, "fit_top")
        XCTAssertEqual(rawSettings["loudnessNorm"] as? Bool, false)
        XCTAssertEqual(rawSettings["doubleTapLike"] as? Bool, false)
        XCTAssertTrue(try decoder.decode(CoreSettings.self, from: Data("{}".utf8)).doubleTapLike)
        XCTAssertEqual(rawSettings["defaultSpeed"] as? Double, 1.5)
        let decodedSettings = try decoder.decode(CoreSettings.self, from: settingsData)
        XCTAssertEqual(decodedSettings, originalSettings)
        XCTAssertTrue(decodedSettings.tvboxUseProxy)
        XCTAssertTrue(decodedSettings.hideDouyinPicks)
        XCTAssertEqual(decodedSettings.shortVideoScale, .fitTop)
        XCTAssertFalse(decodedSettings.loudnessNorm)
        XCTAssertEqual(decodedSettings.defaultSpeed, 1.5, accuracy: 0.0001)

        // 0.3.10 InteractAction.dislike round-trip.
        let dislikeReq = InteractRequest(source: .douyin, id: "aweme-123", action: .dislike, on: true, authorId: "sec-1")
        let dislikeData = try encoder.encode(dislikeReq)
        let rawDislike = try XCTUnwrap(JSONSerialization.jsonObject(with: dislikeData) as? [String: Any])
        XCTAssertEqual(rawDislike["action"] as? String, "dislike")
        let decodedDislike = try decoder.decode(InteractRequest.self, from: dislikeData)
        XCTAssertEqual(decodedDislike, dislikeReq)
        XCTAssertEqual(decodedDislike.action, .dislike)

        let sourceInput = TVSourceInput(
            kind: "sub",
            name: "自定义订阅",
            url: "https://example.com/tvbox.json",
            userAgent: "MyTV/1.0"
        )
        let sourceInputData = try encoder.encode(sourceInput)
        let rawSourceInput = try XCTUnwrap(JSONSerialization.jsonObject(with: sourceInputData) as? [String: Any])
        XCTAssertEqual(rawSourceInput["userAgent"] as? String, "MyTV/1.0")
        let decodedSourceInput = try decoder.decode(TVSourceInput.self, from: sourceInputData)
        XCTAssertEqual(decodedSourceInput, sourceInput)
        XCTAssertEqual(decodedSourceInput.userAgent, "MyTV/1.0")

        let activateReq = ActivateCompanionRequest(peerId: "peer-nas-1")
        let activateReqData = try encoder.encode(activateReq)
        let rawActivateReq = try XCTUnwrap(JSONSerialization.jsonObject(with: activateReqData) as? [String: Any])
        XCTAssertEqual(rawActivateReq["peerId"] as? String, "peer-nas-1")
        let decodedActivateReq = try decoder.decode(ActivateCompanionRequest.self, from: activateReqData)
        XCTAssertEqual(decodedActivateReq, activateReq)

        let originalPlayReq = PlayRequest(
            source: .tvbox,
            id: "vod-42",
            routeId: "route-1",
            episodeIndex: 3,
            episodeId: "ep-4",
            quality: "1080P",
            extra: [
                "siteKey": .string("main"),
                "isDrama": .bool(true),
                "retry": .int(2),
                "tags": .array([.string("hd"), .string("sub")]),
            ]
        )
        let playReqData = try encoder.encode(originalPlayReq)
        let decodedPlayReq = try decoder.decode(PlayRequest.self, from: playReqData)
        XCTAssertEqual(decodedPlayReq, originalPlayReq)

        for av1Support in [true, false] {
            let startConfig = CoreStartConfig(
                deviceId: "ios-duo-test",
                deviceName: "iPhone Duo",
                appVersion: "0.3.2",
                systemProxy: "http://127.0.0.1:7890",
                enableRemoteWeb: false,
                apiPort: 0,
                remotePort: 0,
                supportsAV1: av1Support
            )
            let cfgData = try encoder.encode(startConfig)
            let rawMap = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
            XCTAssertEqual(rawMap["supportsAV1"] as? Bool, av1Support)
            let decodedCfg = try decoder.decode(CoreStartConfig.self, from: cfgData)
            XCTAssertEqual(decodedCfg, startConfig)
            XCTAssertEqual(decodedCfg.supportsAV1, av1Support)
        }
    }

    func testBiliDynamicPostDecodingAndPreviewHelpers() throws {
        let decoder = JSONDecoder()

        let wordJSON = """
        {
            "source": "bili",
            "id": "dyn:9001",
            "title": "晚安各位",
            "subtitle": "小张 · 1小时前",
            "author": "小张",
            "authorId": "1001",
            "badge": "动态",
            "extra": {
                "kind": "dynamic",
                "dynamicType": "word",
                "dynamicId": "9001",
                "text": "今天写完代码早点休息",
                "topic": "日常打卡",
                "link": "https://t.bilibili.com/9001"
            }
        }
        """
        let wordCard = try decoder.decode(MediaCard.self, from: Data(wordJSON.utf8))
        XCTAssertTrue(wordCard.isDynamicPostCard)
        let wordPost = try XCTUnwrap(wordCard.biliDynamicPost)
        XCTAssertEqual(wordPost.dynamicId, "9001")
        XCTAssertEqual(wordPost.dynamicType, "word")
        XCTAssertEqual(wordPost.kindLabel, "文字动态")
        XCTAssertEqual(wordPost.pubTime, "1小时前")
        XCTAssertEqual(wordPost.topic, "日常打卡")
        XCTAssertTrue(wordPost.allImages.isEmpty)
        XCTAssertFalse(wordPost.hasQuotedOriginal)
        XCTAssertNil(wordPost.origVideoCard)
        XCTAssertEqual(wordPost.cardPreviewText(fallbackTitle: wordCard.title), "今天写完代码早点休息")

        let forwardJSON = """
        {
            "source": "bili",
            "id": "dyn:9002",
            "title": "转发动态",
            "author": "转发君",
            "extra": {
                "kind": "dynamic",
                "dynamicType": "forward",
                "dynamicId": "9002",
                "pubTime": "2026-12-11 18:00",
                "forwardText": "这个视频太实用了",
                "origAuthor": "技术UP",
                "origAuthorId": "2002",
                "origTitle": "SwiftUI 实战技巧",
                "origBvid": "BV1xx411c7mD",
                "origCover": "http://127.0.0.1:43210/api/v1/image?u=cover",
                "origImages": ["http://127.0.0.1:43210/api/v1/image?u=1", "http://127.0.0.1:43210/api/v1/image?u=2"]
            }
        }
        """
        let forwardCard = try decoder.decode(MediaCard.self, from: Data(forwardJSON.utf8))
        let forwardPost = try XCTUnwrap(forwardCard.biliDynamicPost)
        XCTAssertTrue(forwardPost.isForward)
        XCTAssertTrue(forwardPost.hasQuotedOriginal)
        XCTAssertEqual(forwardPost.kindLabel, "转发图文")
        XCTAssertEqual(forwardPost.allImages.count, 2)
        XCTAssertEqual(forwardPost.cardPreviewText(fallbackTitle: forwardCard.title), "这个视频太实用了\n@技术UP：SwiftUI 实战技巧")
        let origVideo = try XCTUnwrap(forwardPost.origVideoCard)
        XCTAssertEqual(origVideo.source, .bili)
        XCTAssertEqual(origVideo.id, "BV1xx411c7mD")
        XCTAssertEqual(origVideo.title, "SwiftUI 实战技巧")
        XCTAssertEqual(origVideo.author, "技术UP")
        XCTAssertEqual(origVideo.cover, "http://127.0.0.1:43210/api/v1/image?u=cover")

        // Non-dynamic card must NOT parse as a Bilibili dynamic post.
        let regularVideoJSON = """
        {
            "source": "bili",
            "id": "BV1regular99",
            "title": "普通视频",
            "cover": "http://127.0.0.1:43210/api/v1/image?u=vid"
        }
        """
        let regularCard = try decoder.decode(MediaCard.self, from: Data(regularVideoJSON.utf8))
        XCTAssertFalse(regularCard.isDynamicPostCard)
        XCTAssertNil(regularCard.biliDynamicPost)

        // Draw dynamic post with explicit images + postTitle fallback preview.
        let drawJSON = """
        {
            "source": "bili",
            "id": "dyn:9003",
            "title": "",
            "author": "摄影君",
            "extra": {
                "kind": "dynamic",
                "dynamicType": "draw",
                "postTitle": "周末胶片扫街",
                "images": ["  https://img.example/1.jpg  ", "", "   ", "https://img.example/2.jpg"]
            }
        }
        """
        let drawCard = try decoder.decode(MediaCard.self, from: Data(drawJSON.utf8))
        let drawPost = try XCTUnwrap(drawCard.biliDynamicPost)
        XCTAssertEqual(drawPost.dynamicId, "9003")
        XCTAssertEqual(drawPost.dynamicType, "draw")
        XCTAssertEqual(drawPost.kindLabel, "图文动态")
        XCTAssertEqual(drawPost.images, ["https://img.example/1.jpg", "https://img.example/2.jpg"])
        XCTAssertEqual(drawPost.allImages, ["https://img.example/1.jpg", "https://img.example/2.jpg"])
        XCTAssertEqual(drawPost.cardPreviewText(fallbackTitle: "兜底标题"), "周末胶片扫街")

        // Omitted dynamicType + omitted images falls back to `card.cover` and infers `draw` (`图文动态`).
        let drawFallbackJSON = """
        {
            "source": "bili",
            "id": "dyn:9004",
            "title": "封面图文",
            "cover": "  https://img.example/cover.jpg  ",
            "extra": {
                "kind": "dynamic"
            }
        }
        """
        let drawFallbackCard = try decoder.decode(MediaCard.self, from: Data(drawFallbackJSON.utf8))
        let drawFallbackPost = try XCTUnwrap(drawFallbackCard.biliDynamicPost)
        XCTAssertEqual(drawFallbackPost.dynamicId, "9004")
        XCTAssertEqual(drawFallbackPost.dynamicType, "draw")
        XCTAssertEqual(drawFallbackPost.kindLabel, "图文动态")
        XCTAssertEqual(drawFallbackPost.images, ["https://img.example/cover.jpg"])
        XCTAssertEqual(drawFallbackPost.allImages, ["https://img.example/cover.jpg"])
        XCTAssertEqual(drawFallbackPost.cardPreviewText(fallbackTitle: drawFallbackCard.title), "封面图文")

        // Forward post without `origImages`: `card.cover` must NOT be absorbed into `images`,
        // and `origText` takes precedence over `origTitle` in `cardPreviewText`.
        let forwardNoImagesJSON = """
        {
            "source": "bili",
            "id": "dyn:9005",
            "title": "转发占位标题",
            "cover": "https://img.example/should-not-absorb.jpg",
            "author": "转发者",
            "extra": {
                "kind": "dynamic",
                "dynamicType": "forward",
                "forwardText": "推荐看看",
                "origAuthor": "原作者",
                "origTitle": "原动态标题",
                "origText": "原动态正文优先展示"
            }
        }
        """
        let forwardNoImagesCard = try decoder.decode(MediaCard.self, from: Data(forwardNoImagesJSON.utf8))
        let forwardNoImagesPost = try XCTUnwrap(forwardNoImagesCard.biliDynamicPost)
        XCTAssertTrue(forwardNoImagesPost.isForward)
        XCTAssertTrue(forwardNoImagesPost.images.isEmpty)
        XCTAssertTrue(forwardNoImagesPost.origImages.isEmpty)
        XCTAssertTrue(forwardNoImagesPost.allImages.isEmpty)
        XCTAssertEqual(forwardNoImagesPost.kindLabel, "转发动态")
        XCTAssertTrue(forwardNoImagesPost.hasQuotedOriginal)
        XCTAssertNil(forwardNoImagesPost.origVideoCard)
        XCTAssertEqual(
            forwardNoImagesPost.cardPreviewText(fallbackTitle: forwardNoImagesCard.title),
            "推荐看看\n@原作者：原动态正文优先展示"
        )

        // Forward post where `origText` is empty falls back to `origTitle` (and omits `@author` when absent).
        let forwardTitleOnlyJSON = """
        {
            "source": "bili",
            "id": "dyn:9006",
            "title": "转发占位",
            "extra": {
                "kind": "dynamic",
                "dynamicType": "forward",
                "forwardText": "收藏备用",
                "origTitle": "仅标题原动态"
            }
        }
        """
        let forwardTitleOnlyCard = try decoder.decode(MediaCard.self, from: Data(forwardTitleOnlyJSON.utf8))
        let forwardTitleOnlyPost = try XCTUnwrap(forwardTitleOnlyCard.biliDynamicPost)
        XCTAssertEqual(
            forwardTitleOnlyPost.cardPreviewText(fallbackTitle: forwardTitleOnlyCard.title),
            "收藏备用\n仅标题原动态"
        )

        // Author containing `" · "` still extracts trailing publish time, and `allImages` merges
        // `images` + `origImages` in order without duplicating shared URLs.
        let compoundAuthorCard = MediaCard(
            source: .bili,
            id: "dyn:9007",
            title: "合集转发",
            subtitle: "A · B 工作室 · 2小时前",
            author: "A · B 工作室",
            extra: [
                "kind": .string("dynamic"),
                "dynamicType": .string("forward"),
                "images": .array([.string("https://img.example/1.jpg"), .string("https://img.example/shared.jpg")]),
                "origImages": .array([.string("https://img.example/shared.jpg"), .string("https://img.example/2.jpg")]),
            ]
        )
        let compoundPost = try XCTUnwrap(compoundAuthorCard.biliDynamicPost)
        XCTAssertEqual(compoundPost.pubTime, "2小时前")
        XCTAssertEqual(
            compoundPost.allImages,
            ["https://img.example/1.jpg", "https://img.example/shared.jpg", "https://img.example/2.jpg"]
        )
    }

    func testAnyCodableValueStringArrayValueTrimmingAndFiltering() {
        let mixed = AnyCodableValue.array([
            .string("  https://img.example/a.jpg \n"),
            .string("   "),
            .string(""),
            .int(42),
            .bool(true),
            .null,
            .object(["k": .string("v")]),
            .array([.string("nested")]),
            .string("\thttps://img.example/b.jpg\t"),
        ])
        XCTAssertEqual(
            mixed.stringArrayValue,
            ["https://img.example/a.jpg", "42", "true", "https://img.example/b.jpg"]
        )
        XCTAssertEqual(AnyCodableValue.array([]).stringArrayValue, [])
        XCTAssertNil(AnyCodableValue.string("not-an-array").stringArrayValue)
        XCTAssertNil(AnyCodableValue.int(7).stringArrayValue)
        XCTAssertNil(AnyCodableValue.null.stringArrayValue)
    }

    func testAnyCodableValueIntValueAndOverflowSafety() {
        XCTAssertEqual(AnyCodableValue.int(42).intValue, 42)
        XCTAssertEqual(AnyCodableValue.double(12.9).intValue, 12)
        XCTAssertEqual(AnyCodableValue.double(-7.8).intValue, -7)
        XCTAssertNil(AnyCodableValue.double(.infinity).intValue)
        XCTAssertNil(AnyCodableValue.double(.nan).intValue)
        XCTAssertNil(AnyCodableValue.double(1e30).intValue)
        XCTAssertEqual(AnyCodableValue.string(" 12345 ").intValue, 12345)
        XCTAssertNil(AnyCodableValue.string("12.3").intValue)
        XCTAssertNil(AnyCodableValue.bool(true).intValue)
        XCTAssertNil(AnyCodableValue.null.intValue)
    }

    @MainActor
    func testNativeReverseBridgeCrossSubdomainCookieMatching() throws {
        final class EmptyNameHTTPCookie: HTTPCookie, @unchecked Sendable {
            override var name: String { "" }
            override var value: String { "ignored" }
            override var domain: String { ".douyin.com" }
            override var path: String { "/" }
            override var isSecure: Bool { true }
            override var expiresDate: Date? { nil }
        }

        func makeCookie(
            name: String,
            value: String,
            domain: String,
            path: String = "/",
            secure: Bool = true,
            expires: Date?
        ) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path,
            ]
            if secure {
                properties[.secure] = "TRUE"
            }
            if let expires {
                properties[.expires] = expires
            }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }

        let now = Date()
        let future = now.addingTimeInterval(3600)

        // 1. Douyin cross-subdomain matching, dedupe, host-only sibling isolation, session cookie,
        //    exact-expiry boundary (`expires == now` excluded), expired cookie, empty-name cookie,
        //    and delimiter-safe cookie names (`|` in name).
        let sharedDomainCookie = try makeCookie(name: "sessionid", value: "s-shared", domain: ".douyin.com", expires: future)
        let wwwHostOnlyCookie = try makeCookie(name: "ttwid", value: "t-www", domain: "www.douyin.com", expires: future)
        let creatorSiblingCookie = try makeCookie(name: "creator_only", value: "c-only", domain: "creator.douyin.com", expires: future)
        let sessionCookie = try makeCookie(name: "session_only", value: "live", domain: ".douyin.com", expires: nil)
        let exactExpiryCookie = try makeCookie(name: "at_boundary", value: "expired-now", domain: ".douyin.com", expires: now)
        let expiredCookie = try makeCookie(name: "old", value: "expired", domain: ".douyin.com", expires: now.addingTimeInterval(-60))
        let unrelatedCookie = try makeCookie(name: "other", value: "x", domain: ".example.com", expires: future)
        let pipeNameCookie = try makeCookie(name: "a|b", value: "pipe-val", domain: ".douyin.com", expires: future)
        let emptyNameCookie = try XCTUnwrap(EmptyNameHTTPCookie(properties: [
            .name: "placeholder",
            .value: "ignored",
            .domain: ".douyin.com",
            .path: "/",
            .secure: "TRUE",
        ]))

        let ssoURL = try XCTUnwrap(URL(string: "https://sso.douyin.com/login"))
        let matched = NativeReverseBridge.filterMatchingCookies(
            [
                sharedDomainCookie,
                wwwHostOnlyCookie,
                wwwHostOnlyCookie,
                creatorSiblingCookie,
                sessionCookie,
                exactExpiryCookie,
                expiredCookie,
                unrelatedCookie,
                pipeNameCookie,
                emptyNameCookie,
            ],
            for: ssoURL,
            now: now
        )
        XCTAssertEqual(
            matched,
            [
                BridgeCookie(name: "a|b", value: "pipe-val", domain: ".douyin.com", path: "/"),
                BridgeCookie(name: "session_only", value: "live", domain: ".douyin.com", path: "/"),
                BridgeCookie(name: "sessionid", value: "s-shared", domain: ".douyin.com", path: "/"),
                BridgeCookie(name: "ttwid", value: "t-www", domain: "www.douyin.com", path: "/"),
            ]
        )

        // 2. Plaintext `http://` URLs must NEVER receive `Secure` cookies and must NOT expand to
        //    primary-origin host-only cookies, while still returning eligible non-secure cookies.
        let insecureSharedCookie = try makeCookie(name: "plain_shared", value: "p-shared", domain: ".douyin.com", secure: false, expires: future)
        let insecureWWWCookie = try makeCookie(name: "plain_www", value: "p-www", domain: "www.douyin.com", secure: false, expires: future)
        let insecureSSOCookie = try makeCookie(name: "plain_sso", value: "p-sso", domain: "sso.douyin.com", secure: false, expires: future)
        let httpPool = [sharedDomainCookie, wwwHostOnlyCookie, insecureSharedCookie, insecureWWWCookie, insecureSSOCookie]

        let httpSSOURL = try XCTUnwrap(URL(string: "http://sso.douyin.com/login"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies(httpPool, for: httpSSOURL, now: now),
            [
                BridgeCookie(name: "plain_shared", value: "p-shared", domain: ".douyin.com", path: "/"),
                BridgeCookie(name: "plain_sso", value: "p-sso", domain: "sso.douyin.com", path: "/"),
            ]
        )

        let httpWWWURL = try XCTUnwrap(URL(string: "http://www.douyin.com/"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies(httpPool, for: httpWWWURL, now: now),
            [
                BridgeCookie(name: "plain_shared", value: "p-shared", domain: ".douyin.com", path: "/"),
                BridgeCookie(name: "plain_www", value: "p-www", domain: "www.douyin.com", path: "/"),
            ]
        )

        // Non-default port and credentialed HTTPS URLs must not expand to primary-origin host-only cookies.
        let customPortURL = try XCTUnwrap(URL(string: "https://sso.douyin.com:8443/login"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([sharedDomainCookie, wwwHostOnlyCookie], for: customPortURL, now: now),
            [BridgeCookie(name: "sessionid", value: "s-shared", domain: ".douyin.com", path: "/")]
        )
        let credentialedURL = try XCTUnwrap(URL(string: "https://user:pass@sso.douyin.com/login"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([sharedDomainCookie, wwwHostOnlyCookie], for: credentialedURL, now: now),
            [BridgeCookie(name: "sessionid", value: "s-shared", domain: ".douyin.com", path: "/")]
        )

        // 3. Same-name precedence across creator.douyin.com vs www.douyin.com vs .douyin.com must be
        //    deterministic regardless of cookie store iteration order and match Android (`www` > `.douyin.com` > `creator`).
        let creatorTtwid = try makeCookie(name: "ttwid", value: "t-creator", domain: "creator.douyin.com", expires: future)
        let dotTtwid = try makeCookie(name: "ttwid", value: "t-dot", domain: ".douyin.com", expires: future)
        let wwwTtwid = try makeCookie(name: "ttwid", value: "t-www", domain: "www.douyin.com", expires: future)
        let creatorCSRF = try makeCookie(name: "passport_csrf_token", value: "csrf1", domain: "creator.douyin.com", expires: future)
        let creatorURL = try XCTUnwrap(URL(string: "https://creator.douyin.com/?tv_login=abc"))

        let allThreeForward = NativeReverseBridge.filterMatchingCookies(
            [creatorTtwid, dotTtwid, wwwTtwid, creatorCSRF, sharedDomainCookie],
            for: creatorURL,
            now: now
        )
        let allThreeReversed = NativeReverseBridge.filterMatchingCookies(
            [sharedDomainCookie, creatorCSRF, wwwTtwid, dotTtwid, creatorTtwid],
            for: creatorURL,
            now: now
        )
        let expectedCreatorPrimary = [
            BridgeCookie(name: "passport_csrf_token", value: "csrf1", domain: "creator.douyin.com", path: "/"),
            BridgeCookie(name: "sessionid", value: "s-shared", domain: ".douyin.com", path: "/"),
            BridgeCookie(name: "ttwid", value: "t-www", domain: "www.douyin.com", path: "/"),
        ]
        XCTAssertEqual(allThreeForward, expectedCreatorPrimary)
        XCTAssertEqual(allThreeReversed, expectedCreatorPrimary)

        let dotVsCreatorForward = NativeReverseBridge.filterMatchingCookies([creatorTtwid, dotTtwid], for: creatorURL, now: now)
        let dotVsCreatorReversed = NativeReverseBridge.filterMatchingCookies([dotTtwid, creatorTtwid], for: creatorURL, now: now)
        let expectedDotWinner = [BridgeCookie(name: "ttwid", value: "t-dot", domain: ".douyin.com", path: "/")]
        XCTAssertEqual(dotVsCreatorForward, expectedDotWinner)
        XCTAssertEqual(dotVsCreatorReversed, expectedDotWinner)

        // 4. Ximalaya & Bilibili expand to `www.*` primaryCookieHost rather than `passport.*` loginURL.host.
        let xmWWW = try makeCookie(name: "xm_www", value: "w1", domain: "www.ximalaya.com", expires: future)
        let xmShared = try makeCookie(name: "1&_token", value: "tok-xm", domain: ".ximalaya.com", expires: future)
        let xmPassport = try makeCookie(name: "xm_passport", value: "p-only", domain: "passport.ximalaya.com", expires: future)
        let xmMobileURL = try XCTUnwrap(URL(string: "https://m.ximalaya.com/sound/1"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([xmPassport, xmShared, xmWWW], for: xmMobileURL, now: now),
            [
                BridgeCookie(name: "1&_token", value: "tok-xm", domain: ".ximalaya.com", path: "/"),
                BridgeCookie(name: "xm_www", value: "w1", domain: "www.ximalaya.com", path: "/"),
            ]
        )

        let biliWWW = try makeCookie(name: "bili_www", value: "bw1", domain: "www.bilibili.com", expires: future)
        let biliShared = try makeCookie(name: "SESSDATA", value: "sess-bili", domain: ".bilibili.com", expires: future)
        let biliPassport = try makeCookie(name: "bili_passport", value: "bp-only", domain: "passport.bilibili.com", expires: future)
        let biliAPIURL = try XCTUnwrap(URL(string: "https://api.bilibili.com/x/web-interface/nav"))
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([biliPassport, biliShared, biliWWW], for: biliAPIURL, now: now),
            [
                BridgeCookie(name: "SESSDATA", value: "sess-bili", domain: ".bilibili.com", path: "/"),
                BridgeCookie(name: "bili_www", value: "bw1", domain: "www.bilibili.com", path: "/"),
            ]
        )

        // 5. Path boundary matching: `/login` matches `/login` and `/login/sub`, not `/login2` or `/other`.
        let loginPathCookie = try makeCookie(name: "login_only", value: "lp", domain: "sso.douyin.com", path: "/login", expires: future)
        let expectedLoginPath = [BridgeCookie(name: "login_only", value: "lp", domain: "sso.douyin.com", path: "/login")]
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([loginPathCookie], for: try XCTUnwrap(URL(string: "https://sso.douyin.com/login")), now: now),
            expectedLoginPath
        )
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([loginPathCookie], for: try XCTUnwrap(URL(string: "https://sso.douyin.com/login/sub")), now: now),
            expectedLoginPath
        )
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([loginPathCookie], for: try XCTUnwrap(URL(string: "https://sso.douyin.com/login2")), now: now),
            []
        )
        XCTAssertEqual(
            NativeReverseBridge.filterMatchingCookies([loginPathCookie], for: try XCTUnwrap(URL(string: "https://sso.douyin.com/other")), now: now),
            []
        )
    }

    // MARK: - Collection, Playback Speed & Dislike Helpers

    func testSeasonPositionAndScore() throws {
        let data = Data(#"{"source":"hongguo","id":"s2","drama":{"seasonNumber":2,"seasonCount":3,"score":"9.1"}}"#.utf8)
        let session = try JSONDecoder().decode(PlaySession.self, from: data)
        XCTAssertEqual(session.drama?.seasonLabel, "第2/3季")
        XCTAssertEqual(session.drama?.score, "9.1")
        XCTAssertNil(DramaInfo(seasonNumber: 3, seasonCount: 2, score: nil).seasonLabel)
    }

    func testCollectionPlaySessionAndCommentTargetHelpers() {
        let douyinMix = MediaCard(source: .douyin, id: "mix:7301", title: "科普合集", isVertical: true)
        let douyinClip = MediaCard(source: .douyin, id: "7302", title: "普通短视频", isVertical: true)
        let biliSeason = MediaCard(source: .bili, id: "ugc_season:42", title: "系列合集")
        let biliFolder = MediaCard(source: .bili, id: "fav_folder:99", title: "订阅收藏夹")
        let biliVideo = MediaCard(source: .bili, id: "BV1xx411c7mD", title: "普通视频")
        let crossPrefixBili = MediaCard(source: .bili, id: "mix:1", title: "非合集")
        let crossPrefixDouyin = MediaCard(source: .douyin, id: "ugc_season:1", title: "非合集", isVertical: true)

        XCTAssertTrue(douyinMix.isCollection)
        XCTAssertFalse(douyinClip.isCollection)
        XCTAssertTrue(biliSeason.isCollection)
        XCTAssertTrue(biliFolder.isCollection)
        XCTAssertFalse(biliVideo.isCollection)
        XCTAssertFalse(crossPrefixBili.isCollection)
        XCTAssertFalse(crossPrefixDouyin.isCollection)

        XCTAssertFalse(CoreMode.douyin.supportsVerticalShortStage(card: douyinMix))
        XCTAssertTrue(CoreMode.douyin.supportsVerticalShortStage(card: douyinClip))

        let shortDouyinSession = PlaySession(
            source: .douyin,
            id: "aweme-1",
            isLive: false,
            routes: [RouteRef(id: "mix:900", name: "物理合集", active: false)]
        )
        XCTAssertTrue(shortDouyinSession.isDouyinShortVideo)
        XCTAssertFalse(shortDouyinSession.isCollectionSession)
        XCTAssertEqual(shortDouyinSession.douyinMixRoute?.id, "mix:900")
        XCTAssertEqual(shortDouyinSession.commentTargetId, "aweme-1")

        let liveDouyinSession = PlaySession(source: .douyin, id: "live-1", isLive: true)
        XCTAssertFalse(liveDouyinSession.isDouyinShortVideo)

        let douyinMixSession = PlaySession(
            source: .douyin,
            id: "mix:900",
            routes: [RouteRef(id: "collection", name: "合集", active: true)],
            episodes: [
                Episode(index: 0, id: "aweme-ep1", title: "第1集"),
                Episode(index: 1, id: "aweme-ep2", title: "第2集"),
            ],
            currentEpisodeIndex: 1
        )
        XCTAssertFalse(douyinMixSession.isDouyinShortVideo)
        XCTAssertTrue(douyinMixSession.isCollectionSession)
        XCTAssertEqual(douyinMixSession.commentTargetId, "aweme-ep2")

        let biliCollectionSession = PlaySession(
            source: .bili,
            id: "ugc_season:42",
            routes: [RouteRef(id: "collection", name: "合集", active: true)],
            episodes: [
                Episode(index: 0, id: "BV1first", title: "P1"),
                Episode(index: 1, id: "ep999", title: "P2"),
                Episode(index: 2, id: "cid-plain", title: "P3"),
            ],
            currentEpisodeIndex: 1
        )
        XCTAssertFalse(biliCollectionSession.isDouyinShortVideo)
        XCTAssertTrue(biliCollectionSession.isCollectionSession)
        XCTAssertEqual(biliCollectionSession.commentTargetId, "ep999")

        var biliPlainEp = biliCollectionSession
        biliPlainEp.currentEpisodeIndex = 2
        XCTAssertEqual(biliPlainEp.commentTargetId, "ugc_season:42")
    }

    func testPlaybackSpeedFormattingAndDouyinDislikeEligibility() {
        let speedCases: [(Double, String)] = [
            (0.5, "0.5×"),
            (0.75, "0.75×"),
            (1.0, "1×"),
            (1.25, "1.25×"),
            (1.5, "1.5×"),
            (1.75, "1.75×"),
            (2.0, "2×"),
            (2.5, "2.5×"),
            (3.0, "3×"),
        ]
        for (speed, expected) in speedCases {
            XCTAssertEqual(DuoPlaybackLimits.formatSpeed(speed), expected)
            XCTAssertEqual(DuoPlaybackLimits.formatSpeed(Float(speed)), expected)
        }

        XCTAssertTrue(MediaCard(source: .douyin, id: "dy-1", title: "短视频", isVertical: true).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "", title: "空ID", isVertical: true).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .bili, id: "BV1xx", title: "B站视频").isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "live-1", title: "直播", isLive: true).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "mix:1", title: "合集", isVertical: true).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "user:sec-1", title: "创作者").isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "dy-folder", extra: ["folder": .bool(true)]).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "dy-res", extra: ["reservationOnly": .bool(true)]).isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "dyn:1", title: "动态").isDouyinDislikeEligible)
        XCTAssertFalse(MediaCard(source: .douyin, id: "dy-radio", extra: ["contentKind": .string("radio")]).isDouyinDislikeEligible)
    }
}

private final class ReaderAndReplyProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let result: String
        let job = #"{"jobId":"dl-1","source":"hongguo","title":"剧集","subtitle":"","author":"","status":"completed","fileUrl":"http://127.0.0.1:8123/api/v1/downloads/dl-1/file","error":"","bytesDone":8,"bytesTotal":8,"progress":1}"#
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/v1/hub/history"):
            XCTAssertEqual(query.first, URLQueryItem(name: "limit", value: "500"))
            XCTAssertEqual(query.last?.name, "mode")
            if query.last?.value == "bili" {
                result = #"{"modes":["douyin","bili"],"items":[{"source":"bili","id":"BV1"}]}"#
            } else {
                result = #"{"items":[{"source":"bili","id":"BV1"},{"source":"hongguo","id":"s1"}]}"#
            }
        case ("POST", "/api/v1/live/follows"):
            result = #"{"card":{"source":"live","id":"hy:660000"},"added":false}"#
        case ("GET", "/api/v1/live/follows/backup"):
            result = #"{"channels":[]}"#
        case ("GET", "/api/v1/hongguo/backup"):
            result = #"{"kind":"mydouyin-hongguo-history","entries":[]}"#
        case ("POST", "/api/v1/live/follows/backup"), ("POST", "/api/v1/hongguo/backup"):
            result = #"{"added":2,"updated":1,"skipped":3}"#
        case ("GET", "/api/v1/fanqie/audio/tones"):
            XCTAssertEqual(query.first?.value, "bk")
            result = #"{"defaultToneId":80}"#
        case ("GET", "/api/v1/fanqie/audio/play"):
            XCTAssertEqual(query.compactMap(\.value), ["bk", "i1", "80"])
            result = #"{"sessionId":"s1"}"#
        case ("POST", "/api/v1/fanqie/audio/stream"):
            result = #"{"segments":[{"paraIndex":5,"hasParaIndex":true}]}"#
        case ("GET", "/api/v1/downloads"):
            result = #"{"items":[\#(job)]}"#
        case ("POST", "/api/v1/downloads"), ("POST", "/api/v1/downloads/dl-1/cancel"), ("POST", "/api/v1/downloads/dl-1/retry"):
            result = job
        case ("DELETE", "/api/v1/downloads/dl-1"):
            result = #"{"ok":true}"#
        case ("GET", "/api/v1/modes/bili/emotes"):
            result = #"{"packages":[{"title":"默认","emotes":[{"text":"[赞]"}]}]}"#
        case ("POST", "/api/v1/modes/bili/comments"):
            result = #"{"id":"comment","text":"[赞]"}"#
        case ("POST", "/api/v1/modes/bili/comments/like"):
            result = #"{"liked":true}"#
        case ("GET", "/api/v1/fanqie/chapter"), ("GET", "/api/v1/weread/chapter"), ("GET", "/api/v1/modes/books/chapter"):
            XCTAssertEqual(query, [URLQueryItem(name: "book", value: "bk"), URLQueryItem(name: "item", value: "123")])
            let mode = url.deletingLastPathComponent().lastPathComponent
            result = #"{"bookId":"bk","itemId":"123","title":"\#(mode)"}"#
        case ("POST", "/api/v1/fanqie/progress"), ("POST", "/api/v1/weread/progress"), ("POST", "/api/v1/modes/books/progress"):
            result = #"{"ok":true}"#
        case ("GET", "/api/v1/modes/bili/comments"):
            XCTAssertEqual(query, [URLQueryItem(name: "id", value: "BV1"), URLQueryItem(name: "replyId", value: "thread"),
                                   URLQueryItem(name: "cursor", value: "2")])
            result = #"{"items":[{"id":"reply","text":"已回复"}]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
