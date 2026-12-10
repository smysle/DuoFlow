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
        XCTAssertFalse(comments.items.isEmpty)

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

        _ = try decodeFixture(ProgressReport.self, key: "progressReport", from: fixtures)
        _ = try decodeFixture(InteractRequest.self, key: "interaction", from: fixtures)

        let dm = try decodeFixture(DanmakuPage.self, key: "danmakuPage", from: fixtures)
        XCTAssertFalse(dm.items.isEmpty)

        let search = try decodeFixture(SearchResponse.self, key: "searchResponse", from: fixtures)
        XCTAssertFalse(search.sections.isEmpty)
        XCTAssertEqual(search.sections[0].kind, "video")
        XCTAssertEqual(search.sections[0].id, "bili:video")

        _ = try decodeFixture(SuggestResponse.self, key: "suggestResponse", from: fixtures)
        _ = try decodeFixture(HistoryResponse.self, key: "historyResponse", from: fixtures)

        // Expanded tvboxSources contract: sites, disks, lives (with fromSub), engineUrl, filterAds.
        let tvSources = try decodeFixture(TvboxSources.self, key: "tvboxSources", from: fixtures)
        XCTAssertEqual(tvSources.activeSubId, "sub-1")
        XCTAssertEqual(tvSources.engineUrl, "http://192.168.1.10:43220/engine")
        XCTAssertTrue(tvSources.filterAds)
        XCTAssertEqual(tvSources.skippedType3, ["爬虫站"])
        XCTAssertEqual(tvSources.subscriptions.count, 1)
        XCTAssertEqual(tvSources.sites.count, 1)
        XCTAssertEqual(tvSources.sites[0].key, "site-1")
        XCTAssertEqual(tvSources.sites[0].name, "主片库")
        XCTAssertEqual(tvSources.sites[0].type, "CMS")
        XCTAssertTrue(tvSources.sites[0].searchable)
        XCTAssertTrue(tvSources.sites[0].active)
        XCTAssertEqual(tvSources.disks.count, 1)
        XCTAssertEqual(tvSources.disks[0].kind, "webdav")
        XCTAssertEqual(tvSources.disks[0].username, "admin")
        XCTAssertEqual(tvSources.disks[0].rootPath, "/")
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

        let userSection = try decoder.decode(SearchSection.self, from: Data(#"{"source":"douyin","kind":"user","label":"创作者"}"#.utf8))
        XCTAssertEqual(userSection.kind, "user")
        XCTAssertEqual(userSection.id, "douyin:user")

        // 0.3.2 PlaySession.authorId & authorAvatar default to empty strings when omitted.
        let minimalSession = try decoder.decode(PlaySession.self, from: Data(#"{"source":"bili","id":"BV1minimal"}"#.utf8))
        XCTAssertEqual(minimalSession.authorId, "")
        XCTAssertEqual(minimalSession.authorAvatar, "")

        // 0.3.4 CoreSettings.tvboxUseProxy defaults to false when omitted.
        let emptySettings = try decoder.decode(CoreSettings.self, from: emptyObj)
        XCTAssertFalse(emptySettings.tvboxUseProxy)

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
            proxyUrl: "socks5://127.0.0.1:7891",
            tvboxUseProxy: true,
            skipLive: true,
            autoNext: false,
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
        let decodedSettings = try decoder.decode(CoreSettings.self, from: settingsData)
        XCTAssertEqual(decodedSettings, originalSettings)
        XCTAssertTrue(decodedSettings.tvboxUseProxy)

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
}
