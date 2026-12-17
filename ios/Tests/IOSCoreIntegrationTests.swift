import XCTest
@testable import DuoFlow

final class IOSCoreIntegrationTests: XCTestCase {
    func testEmbeddedGoCoreStartsServesAPIsAndSuspendsResumes() async throws {
        let suiteName = "com.smysle.duoflow.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let tempRoot = support
            .appendingPathComponent("duoflow-ios-test-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tempRoot.appendingPathComponent("data", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)

        let runtime = CoreRuntime(dataDir: dataDir, cacheDir: cacheDir, userDefaults: defaults)
        defer {
            runtime.stop()
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let endpoint = try runtime.start(systemProxy: "", supportsAV1: CoreRuntime.detectAV1HardwareSupport())
        XCTAssertTrue(endpoint.error.isEmpty, "Core start error: \(endpoint.error)")
        XCTAssertTrue(endpoint.apiBaseUrl.hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(endpoint.mediaBaseUrl.hasPrefix("http://127.0.0.1:"))
        XCTAssertFalse(endpoint.token.isEmpty)

        let client = CoreClient(endpoint: endpoint)

        // Health returns ok + non-empty version.
        let health = try await client.health()
        XCTAssertTrue(health.ok)
        XCTAssertFalse(health.version.isEmpty)

        // Built-in modes are registered and exposed cleanly.
        let modes = try await client.modes()
        XCTAssertGreaterThanOrEqual(modes.count, 10)
        XCTAssertTrue(modes.contains(where: { $0.id == .douyin }))
        XCTAssertTrue(modes.contains(where: { $0.id == .bili }))
        XCTAssertTrue(modes.contains(where: { $0.id == .fanqie }))
        XCTAssertTrue(modes.contains(where: { $0.id == .ximalaya }))
        XCTAssertEqual(modes.filter { $0.id == .weread }.count, 1)

        // 从实际嵌入的 Go 内核读取频道，避免仅靠模拟数据通过测试。
        let dramaChannels = try await client.channels(mode: .hongguo)
        XCTAssertEqual(Array(dramaChannels.prefix(2)), [
            ChannelTab(id: "recommend", title: "刷剧", kind: "short_feed"),
            ChannelTab(id: "discover", title: "推荐", kind: "grid")
        ])
        let readingChannels = try await client.channels(mode: .weread)
        XCTAssertEqual(readingChannels.first, ChannelTab(id: "shelf", title: "书架", kind: "shelves"))
        let signedOutBooks = try await client.feed(mode: .weread, channel: "shelf")
        XCTAssertTrue(signedOutBooks.shelves.isEmpty && signedOutBooks.items.isEmpty)

        // Settings decode with valid defaults.
        let settings = try await client.settings()
        XCTAssertFalse(settings.theme.isEmpty)
        XCTAssertGreaterThan(settings.danmakuOpacity, 0)

        var edited = settings
        edited.hideDouyinPicks = true
        edited.defaultSpeed = 2.5
        let saved = try await client.saveSettings(edited)
        XCTAssertTrue(saved.hideDouyinPicks)
        XCTAssertEqual(saved.defaultSpeed, 2.5)
        let restored = try await client.saveSettings(settings)
        XCTAssertEqual(restored.hideDouyinPicks, settings.hideDouyinPicks)

        // Auth status returns mode entries and keeps omitted needsLogin as nil.
        let auth = try await client.authStatus()
        XCTAssertFalse(auth.modes.isEmpty)
        let biliAuth = try XCTUnwrap(auth.modes[CoreMode.bili.id])
        XCTAssertFalse(biliAuth.signedIn)
        XCTAssertNil(biliAuth.needsLogin)

        // Companion status on a clean dataDir is unpaired and offline.
        let companion = try await client.companionStatus()
        XCTAssertFalse(companion.paired)
        XCTAssertFalse(companion.online)

        // Plugins list decodes cleanly (built-in plugins carry non-empty IDs).
        let plugins = try await client.plugins()
        let reader = try XCTUnwrap(plugins.first { $0.id == "weread" })
        XCTAssertTrue(reader.builtin && reader.capabilities.contains("reader"))
        for plugin in plugins {
            XCTAssertFalse(plugin.id.isEmpty)
        }

        // TVBox sources endpoint returns valid empty configuration on clean dataDir.
        let tvSources = try await client.tvboxSources()
        XCTAssertTrue(tvSources.subscriptions.isEmpty)
        XCTAssertTrue(tvSources.disks.isEmpty)

        // Clearing all history succeeds with 200 OK and leaves history empty.
        try await client.clearAllHistory()
        let historyAfterClear = try await client.history(limit: 20)
        XCTAssertTrue(historyAfterClear.isEmpty)

        // Verify Suspend -> Resume returns valid loopback endpoint (with sessionsInvalidated decoded)
        // and subsequent health() succeeds.
        runtime.suspend()
        let resumed = try runtime.resume()
        XCTAssertTrue(resumed.error.isEmpty, "Core resume error: \(resumed.error)")
        XCTAssertTrue(resumed.apiBaseUrl.hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(resumed.mediaBaseUrl.hasPrefix("http://127.0.0.1:"))
        XCTAssertFalse(resumed.token.isEmpty)
        XCTAssertFalse(resumed.sessionsInvalidated)
        client.updateEndpoint(resumed)

        let postResumeHealth = try await client.health()
        XCTAssertTrue(postResumeHealth.ok)
        XCTAssertFalse(postResumeHealth.version.isEmpty)

        runtime.trimMemory(level: 1)
        let channelsAfterTrim = try await client.channels(mode: .hongguo)
        XCTAssertEqual(channelsAfterTrim, dramaChannels)
        let booksAfterTrim = try await client.channels(mode: .weread)
        XCTAssertEqual(booksAfterTrim, readingChannels)
        let postTrimSettings = try await client.settings()
        XCTAssertFalse(postTrimSettings.theme.isEmpty)
    }
}
