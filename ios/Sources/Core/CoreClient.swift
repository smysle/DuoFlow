import Foundation

public enum CoreClientError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case invalidURL(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let base):
            return "内核地址无效：\(base)"
        case .invalidURL(let raw):
            return "请求地址无效：\(raw)"
        case .invalidResponse:
            return "内核返回了无效的 HTTP 响应"
        }
    }
}

/// Typed HTTP & WebSocket client for the in-process Go core's loopback API (`/api/v1/*`).
/// Always bypasses system/VPN proxies for loopback traffic and signs core requests with `Bearer <token>`.
public final class CoreClient: CoreClientProtocol, @unchecked Sendable {
    private static let bridgeMaxMessageBytes = 16 * 1024 * 1024
    private static let pingIntervalNanoseconds: UInt64 = 20_000_000_000

    private let endpointLock = NSLock()
    private var _endpoint: CoreEndpoint

    private let httpSession: URLSession
    private let wsSession: URLSession
    private let ownsHTTPSession: Bool

    public var endpoint: CoreEndpoint {
        endpointLock.withLock { _endpoint }
    }

    public init(endpoint: CoreEndpoint, session: URLSession? = nil) {
        self._endpoint = endpoint
        if let session {
            self.httpSession = session
            self.ownsHTTPSession = false
        } else {
            self.httpSession = Self.makeLoopbackHTTPSession()
            self.ownsHTTPSession = true
        }
        self.wsSession = Self.makeLoopbackWebSocketSession()
    }

    deinit {
        if ownsHTTPSession {
            httpSession.invalidateAndCancel()
        }
        wsSession.invalidateAndCancel()
    }

    public func updateEndpoint(_ newEndpoint: CoreEndpoint) {
        endpointLock.withLock {
            _endpoint = newEndpoint
        }
    }

    // MARK: - URL & Proxy Helpers

    public static func makeLoopbackHTTPSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    public static func makeLoopbackWebSocketSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    public func isCoreURL(_ url: URL) -> Bool {
        isCoreURL(url, against: endpoint)
    }

    private func isCoreURL(_ url: URL, against current: CoreEndpoint) -> Bool {
        guard let apiBase = normalizedBaseURL(from: current.apiBaseUrl) else { return false }
        return isCoreURL(url, apiBase: apiBase)
    }

    private func isCoreURL(_ url: URL, apiBase: URL) -> Bool {
        url.host?.lowercased() == apiBase.host?.lowercased() && url.port == apiBase.port
    }

    /// Rewrites a stale pre-Resume loopback `/api/v1/*` URL to the active core `apiBase`,
    /// returning `nil` if `url` already matches `apiBase` or is not a loopback core URL.
    private func rewriteLoopbackCoreURL(_ url: URL, to apiBase: URL) -> URL? {
        guard !isCoreURL(url, apiBase: apiBase),
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1",
              url.path.hasPrefix("/api/v1/"),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.host = apiBase.host
        comps.port = apiBase.port
        return comps.url
    }

    public func imageProxyURL(for rawURL: String, source: CoreMode) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let current = endpoint
        guard let apiBase = normalizedBaseURL(from: current.apiBaseUrl) else { return nil }

        let normalized: String
        if trimmed.hasPrefix("//") {
            normalized = "https:" + trimmed
        } else if trimmed.hasPrefix("/") {
            return URL(string: trimmed, relativeTo: apiBase)?.absoluteURL
        } else {
            normalized = trimmed
        }

        guard let parsed = URL(string: normalized) else { return nil }

        if isCoreURL(parsed, apiBase: apiBase) {
            return parsed
        }
        if let rewritten = rewriteLoopbackCoreURL(parsed, to: apiBase) {
            return rewritten
        }
        guard let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return parsed
        }

        return try? makeV1URL(
            segments: ["image"],
            queryItems: [("url", normalized), ("source", source.id)],
            base: current.apiBaseUrl
        )
    }

    /// Encodes filter dictionary as a single URL-encoded `k=v&...` query value matching Go `url.ParseQuery`.
    public static func encodeFilter(_ filter: [String: String]) -> String {
        filter
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\(percentEncodeQueryComponent($0.key))=\(percentEncodeQueryComponent($0.value))" }
            .joined(separator: "&")
    }

    /// Creates an authenticated WebSocket task for `WS /api/v1/native/bridge`.
    public func makeBridgeWebSocketTask() -> URLSessionWebSocketTask? {
        let current = endpoint
        guard let httpURL = try? makeV1URL(segments: ["native", "bridge"], base: current.apiBaseUrl),
              let wsURL = toWebSocketURL(httpURL) else {
            return nil
        }
        var request = URLRequest(url: wsURL)
        if !current.token.isEmpty {
            request.setValue("Bearer \(current.token)", forHTTPHeaderField: "Authorization")
        }
        let task = wsSession.webSocketTask(with: request)
        task.maximumMessageSize = Self.bridgeMaxMessageBytes
        return task
    }

    // MARK: - Health & Modes

    public func health() async throws -> HealthStatus {
        try await requestJSON(method: "GET", segments: ["health"])
    }

    public func modes() async throws -> [ModeInfo] {
        let response: ModesResponse = try await requestJSON(method: "GET", segments: ["modes"])
        return response.modes
    }

    public func channels(mode: CoreMode) async throws -> [ChannelTab] {
        let response: ChannelsResponse = try await requestJSON(
            method: "GET",
            segments: ["modes", mode.id, "channels"]
        )
        return response.channels
    }

    public func feed(
        mode: CoreMode,
        channel: String,
        cursor: String = "",
        filter: [String: String] = [:]
    ) async throws -> FeedPage {
        try await requestJSON(
            method: "GET",
            segments: ["modes", mode.id, "feed"],
            queryItems: [
                ("channel", channel),
                ("cursor", cursor),
                ("filter", Self.encodeFilter(filter)),
            ]
        )
    }

    public func detail(card: MediaCard) async throws -> Detail {
        let siteKey = card.extra["siteKey"]?.stringValue ?? ""
        let extraJSON: String
        if card.extra.isEmpty {
            extraJSON = ""
        } else if let encoded = try? JSONEncoder().encode(card.extra),
                  let text = String(data: encoded, encoding: .utf8) {
            extraJSON = text
        } else {
            extraJSON = ""
        }
        return try await requestJSON(
            method: "GET",
            segments: ["modes", card.source.id, "detail"],
            queryItems: [
                ("id", card.id),
                ("siteKey", siteKey),
                ("extra", extraJSON),
            ]
        )
    }

    public func comments(mode: CoreMode, id: String, cursor: String = "") async throws -> CommentPage {
        try await requestJSON(
            method: "GET",
            segments: ["modes", mode.id, "comments"],
            queryItems: [
                ("id", id),
                ("cursor", cursor),
            ]
        )
    }

    // MARK: - Search

    public func search(query: String, mode: CoreMode?, cursor: String = "") async throws -> SearchResponse {
        try await requestJSON(
            method: "GET",
            segments: ["search"],
            queryItems: [
                ("q", query),
                ("mode", mode?.id ?? "all"),
                ("cursor", cursor),
            ]
        )
    }

    public func suggest(query: String, mode: CoreMode) async throws -> SuggestResponse {
        try await requestJSON(
            method: "GET",
            segments: ["search", "suggest"],
            queryItems: [
                ("q", query),
                ("mode", mode.id),
            ]
        )
    }

    public func deleteRecent(query: String = "") async throws {
        try await requestVoid(
            method: "DELETE",
            segments: ["search", "recent"],
            queryItems: [("q", query)]
        )
    }

    // MARK: - Playback & Danmaku & Subtitles

    public func play(request: PlayRequest) async throws -> PlaySession {
        try await requestJSON(method: "POST", segments: ["play"], body: request)
    }

    public func reportProgress(_ report: ProgressReport) async throws {
        try await requestVoid(method: "POST", segments: ["play", "progress"], body: report)
    }

    public func interact(_ request: InteractRequest) async throws -> PlayActions {
        try await requestJSON(method: "POST", segments: ["play", "interact"], body: request)
    }

    public func danmaku(endpoint danmakuEndpoint: String, segment: Int) async throws -> [DanmakuItem] {
        let current = self.endpoint
        guard let resolved = resolveURL(danmakuEndpoint, base: current.apiBaseUrl),
              var components = URLComponents(url: resolved, resolvingAgainstBaseURL: true) else {
            throw CoreClientError.invalidURL(danmakuEndpoint)
        }
        var items = components.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == "seg" }
        items.append(URLQueryItem(name: "seg", value: String(segment)))
        components.percentEncodedQueryItems = items
        guard let finalURL = components.url else {
            throw CoreClientError.invalidURL(danmakuEndpoint)
        }
        let data = try await execute(method: "GET", url: finalURL, endpoint: current, body: nil)
        let page = try decodeJSON(DanmakuPage.self, from: data)
        return page.items
    }

    public func subtitleText(url: String) async throws -> String {
        let current = self.endpoint
        guard let resolved = resolveURL(url, base: current.apiBaseUrl) else {
            throw CoreClientError.invalidURL(url)
        }
        let data = try await execute(method: "GET", url: resolved, endpoint: current, body: nil)
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    private func makeDanmakuWebSocketTask(wsEndpoint: String) -> URLSessionWebSocketTask? {
        let current = endpoint
        guard let resolved = resolveURL(wsEndpoint, base: current.apiBaseUrl),
              let wsURL = toWebSocketURL(resolved) else {
            return nil
        }
        var request = URLRequest(url: wsURL)
        if !current.token.isEmpty, isCoreURL(resolved, against: current) {
            request.setValue("Bearer \(current.token)", forHTTPHeaderField: "Authorization")
        }
        return wsSession.webSocketTask(with: request)
    }

    private struct DanmakuBatchEnvelope: Decodable {
        let items: [DanmakuItem]
    }

    private struct DanmakuTextProbe: Decodable {
        let text: String
    }

    static func parseDanmakuFrame(_ payload: Data, decoder: JSONDecoder = JSONDecoder()) -> [DanmakuItem] {
        if let batch = try? decoder.decode(DanmakuBatchEnvelope.self, from: payload) {
            return batch.items
        }
        if (try? decoder.decode(DanmakuTextProbe.self, from: payload)) != nil,
           let item = try? decoder.decode(DanmakuItem.self, from: payload) {
            return [item]
        }
        return []
    }

    public func openDanmakuStream(wsEndpoint: String) -> AsyncStream<DanmakuItem> {
        AsyncStream { continuation in
            let trimmedEndpoint = wsEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialEndpoint = self.endpoint
            guard !trimmedEndpoint.isEmpty,
                  let initialResolved = self.resolveURL(trimmedEndpoint, base: initialEndpoint.apiBaseUrl),
                  self.toWebSocketURL(initialResolved) != nil else {
                continuation.finish()
                return
            }

            let activeSocket = ActiveWebSocketBox()
            let attemptCounter = BackoffAttemptCounter()

            let runner = Task { [weak self] in
                defer {
                    activeSocket.close()
                    continuation.finish()
                }
                let decoder = JSONDecoder()

                while !Task.isCancelled && !activeSocket.isClosed {
                    let maybeTask: URLSessionWebSocketTask?
                    if let client = self {
                        maybeTask = client.makeDanmakuWebSocketTask(wsEndpoint: trimmedEndpoint)
                    } else {
                        break
                    }

                    if let wsTask = maybeTask {
                        wsTask.delegate = WebSocketOpenDelegate {
                            guard !activeSocket.isClosed else { return }
                            attemptCounter.reset()
                        }
                        guard activeSocket.setIfOpen(wsTask) else {
                            wsTask.delegate = nil
                            wsTask.cancel(with: .goingAway, reason: nil)
                            break
                        }
                        wsTask.resume()

                        let pingTask = Task {
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: Self.pingIntervalNanoseconds)
                                guard !Task.isCancelled else { break }
                                let failed: Bool = await withCheckedContinuation { cont in
                                    wsTask.sendPing { err in
                                        cont.resume(returning: err != nil)
                                    }
                                }
                                if failed {
                                    wsTask.cancel(with: .goingAway, reason: nil)
                                    break
                                }
                            }
                        }

                        do {
                            while !Task.isCancelled && !activeSocket.isClosed {
                                let message = try await withTaskCancellationHandler {
                                    try await wsTask.receive()
                                } onCancel: {
                                    wsTask.cancel(with: .goingAway, reason: nil)
                                }
                                let payload: Data
                                switch message {
                                case .string(let text):
                                    payload = Data(text.utf8)
                                case .data(let raw):
                                    payload = raw
                                @unknown default:
                                    continue
                                }
                                for item in Self.parseDanmakuFrame(payload, decoder: decoder) {
                                    continuation.yield(item)
                                }
                            }
                        } catch {
                            // Reconnect with exponential backoff below.
                        }

                        pingTask.cancel()
                        wsTask.cancel(with: .goingAway, reason: nil)
                        wsTask.delegate = nil
                        activeSocket.clearIfMatching(wsTask)
                    }

                    guard !Task.isCancelled && !activeSocket.isClosed, self != nil else { break }
                    let delaySeconds = attemptCounter.nextDelaySeconds()
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                }
            }

            continuation.onTermination = { _ in
                activeSocket.close()
                runner.cancel()
            }
        }
    }

    // MARK: - History

    public func history(limit: Int = 60) async throws -> [MediaCard] {
        let response: HistoryResponse = try await requestJSON(
            method: "GET",
            segments: ["hub", "history"],
            queryItems: [("limit", String(limit))]
        )
        return response.items
    }

    public func deleteHistory(source: CoreMode, id: String) async throws {
        try await requestVoid(
            method: "DELETE",
            segments: ["hub", "history"],
            queryItems: [
                ("source", source.id),
                ("id", id),
            ]
        )
    }

    public func clearAllHistory() async throws {
        try await requestVoid(
            method: "DELETE",
            segments: ["hub", "history"]
        )
    }

    // MARK: - TVBox / Disk / Live

    public func tvboxSources() async throws -> TvboxSources {
        try await requestJSON(method: "GET", segments: ["tvbox", "sources"])
    }

    public func addTVBoxSource(_ input: TVSourceInput) async throws -> TVSourceAdded {
        try await requestJSON(method: "POST", segments: ["tvbox", "sources"], body: input)
    }

    public func deleteTVBoxSource(id: String, kind: String) async throws {
        try await requestVoid(
            method: "DELETE",
            segments: ["tvbox", "sources", id],
            queryItems: [("kind", kind)]
        )
    }

    public func activateTVBoxSource(id: String) async throws {
        try await requestVoid(
            method: "POST",
            segments: ["tvbox", "sources", id, "activate"],
            body: EmptyObject()
        )
    }

    public func diskList(sourceId: String, path: String) async throws -> [DiskEntry] {
        let response: DiskListing = try await requestJSON(
            method: "GET",
            segments: ["tvbox", "disk", "list"],
            queryItems: [
                ("sourceId", sourceId),
                ("path", path),
            ]
        )
        return response.entries
    }

    public func liveGroups() async throws -> [LiveGroup] {
        let response: LiveGroupsResponse = try await requestJSON(
            method: "GET",
            segments: ["tvbox", "live", "groups"]
        )
        return response.groups
    }

    // MARK: - Fanqie Reader

    public func readChapter(bookId: String, itemId: String = "") async throws -> ReadChapter {
        try await requestJSON(
            method: "GET",
            segments: ["fanqie", "chapter"],
            queryItems: [
                ("book", bookId),
                ("item", itemId),
            ]
        )
    }

    public func saveReadProgress(_ progress: ReadProgress) async throws {
        try await requestVoid(method: "POST", segments: ["fanqie", "progress"], body: progress)
    }

    // MARK: - Auth

    public func authStatus() async throws -> AuthStatus {
        try await requestJSON(method: "GET", segments: ["auth", "status"])
    }

    public func qrStart(mode: CoreMode) async throws -> QRStart {
        try await requestJSON(
            method: "POST",
            segments: ["auth", mode.id, "qr", "start"],
            body: EmptyObject()
        )
    }

    public func qrPoll(mode: CoreMode, sessionId: String) async throws -> QRPoll {
        try await requestJSON(
            method: "GET",
            segments: ["auth", mode.id, "qr", "poll"],
            queryItems: [("sessionId", sessionId)]
        )
    }

    public func importAuth(mode: CoreMode, cookies: [WebAuthCookie]) async throws -> AuthModeStatus {
        try await requestJSON(
            method: "POST",
            segments: ["auth", mode.id, "import"],
            body: cookies,
            followRedirects: false
        )
    }

    public func importAuthRaw(mode: CoreMode, rawBody: Data, contentType: String) async throws -> AuthModeStatus {
        try await requestJSON(
            method: "POST",
            segments: ["auth", mode.id, "import"],
            rawBody: rawBody,
            contentType: contentType,
            followRedirects: false
        )
    }

    public func logout(mode: CoreMode) async throws {
        try await requestVoid(
            method: "POST",
            segments: ["auth", mode.id, "logout"],
            body: EmptyObject()
        )
    }

    // MARK: - Plugins

    public func plugins() async throws -> [PluginInfo] {
        let response: PluginsResponse = try await requestJSON(
            method: "GET",
            segments: ["plugins"]
        )
        return response.plugins
    }

    public func installPlugin(bundleJSON: Data) async throws -> PluginInfo {
        let response: PluginInstallResponse = try await requestJSON(
            method: "POST",
            segments: ["plugins"],
            rawBody: bundleJSON,
            contentType: "application/json; charset=utf-8"
        )
        return response.plugin
    }

    public func deletePlugin(id: String) async throws {
        try await requestVoid(
            method: "DELETE",
            segments: ["plugins", id]
        )
    }

    public func verifyPlugin(id: String, probeNetwork: Bool) async throws -> PluginVerifyReport {
        try await requestJSON(
            method: "POST",
            segments: ["plugins", id, "verify"],
            body: PluginVerifyRequest(probeNetwork: probeNetwork)
        )
    }

    // MARK: - Settings & Native

    public func settings() async throws -> CoreSettings {
        try await requestJSON(method: "GET", segments: ["settings"])
    }

    public func saveSettings(_ settings: CoreSettings) async throws -> CoreSettings {
        try await requestJSON(method: "PUT", segments: ["settings"], body: settings)
    }

    public func reportProxy(_ proxyURL: String) async throws {
        try await requestVoid(
            method: "POST",
            segments: ["native", "proxy"],
            body: ProxyUpdatePayload(proxyUrl: proxyURL)
        )
    }

    // MARK: - Companion

    public func discoverCompanions() async throws -> [CompanionPeer] {
        let response: CompanionPeersResponse = try await requestJSON(
            method: "GET",
            segments: ["companion", "discover"]
        )
        return response.peers
    }

    public func pair(_ request: PairRequest) async throws -> PairResult {
        try await requestJSON(method: "POST", segments: ["companion", "pair"], body: request)
    }

    public func companionStatus() async throws -> CompanionStatus {
        try await requestJSON(method: "GET", segments: ["companion", "status"])
    }

    public func companionSync() async throws {
        try await requestVoid(
            method: "POST",
            segments: ["companion", "sync"],
            body: EmptyObject()
        )
    }

    public func unpair() async throws {
        try await requestVoid(method: "DELETE", segments: ["companion", "pair"])
    }

    // MARK: - Live Event Stream (WS /api/v1/events)

    private func makeEventWebSocketTask() -> URLSessionWebSocketTask? {
        let current = endpoint
        guard let httpURL = try? makeV1URL(segments: ["events"], base: current.apiBaseUrl),
              let wsURL = toWebSocketURL(httpURL) else {
            return nil
        }
        var request = URLRequest(url: wsURL)
        if !current.token.isEmpty {
            request.setValue("Bearer \(current.token)", forHTTPHeaderField: "Authorization")
        }
        return wsSession.webSocketTask(with: request)
    }

    public func eventStream(onConnected: @escaping @Sendable () -> Void) -> AsyncStream<CoreEvent> {
        AsyncStream { continuation in
            let activeSocket = ActiveWebSocketBox()
            let attemptCounter = BackoffAttemptCounter()

            let runner = Task { [weak self] in
                defer {
                    activeSocket.close()
                    continuation.finish()
                }
                while !Task.isCancelled && !activeSocket.isClosed {
                    let maybeTask: URLSessionWebSocketTask?
                    if let client = self {
                        maybeTask = client.makeEventWebSocketTask()
                    } else {
                        break
                    }
                    if let wsTask = maybeTask {
                        wsTask.delegate = WebSocketOpenDelegate {
                            guard !activeSocket.isClosed else { return }
                            attemptCounter.reset()
                            onConnected()
                        }
                        guard activeSocket.setIfOpen(wsTask) else {
                            wsTask.delegate = nil
                            wsTask.cancel(with: .goingAway, reason: nil)
                            break
                        }
                        wsTask.resume()

                        let pingTask = Task {
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: Self.pingIntervalNanoseconds)
                                guard !Task.isCancelled else { break }
                                let failed: Bool = await withCheckedContinuation { cont in
                                    wsTask.sendPing { err in
                                        cont.resume(returning: err != nil)
                                    }
                                }
                                if failed {
                                    wsTask.cancel(with: .goingAway, reason: nil)
                                    break
                                }
                            }
                        }

                        do {
                            while !Task.isCancelled && !activeSocket.isClosed {
                                let message = try await withTaskCancellationHandler {
                                    try await wsTask.receive()
                                } onCancel: {
                                    wsTask.cancel(with: .goingAway, reason: nil)
                                }
                                let payload: Data
                                switch message {
                                case .string(let text):
                                    payload = Data(text.utf8)
                                case .data(let raw):
                                    payload = raw
                                @unknown default:
                                    continue
                                }
                                continuation.yield(CoreEvent.parse(payload))
                            }
                        } catch {
                            // Reconnect with exponential backoff below.
                        }

                        pingTask.cancel()
                        wsTask.cancel(with: .goingAway, reason: nil)
                        wsTask.delegate = nil
                        activeSocket.clearIfMatching(wsTask)
                    }

                    guard !Task.isCancelled && !activeSocket.isClosed, self != nil else { break }
                    let delaySeconds = attemptCounter.nextDelaySeconds()
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                }
            }

            continuation.onTermination = { _ in
                activeSocket.close()
                runner.cancel()
            }
        }
    }

    // MARK: - Request Plumbing

    private struct EmptyObject: Encodable {}

    private struct ProxyUpdatePayload: Encodable {
        let proxyUrl: String
    }

    private func requestJSON<Response: Decodable>(
        method: String,
        segments: [String],
        queryItems: [(String, String)] = [],
        followRedirects: Bool = true
    ) async throws -> Response {
        let current = endpoint
        let url = try makeV1URL(segments: segments, queryItems: queryItems, base: current.apiBaseUrl)
        let data = try await execute(
            method: method,
            url: url,
            endpoint: current,
            body: nil,
            followRedirects: followRedirects
        )
        return try decodeJSON(Response.self, from: data)
    }

    private func requestJSON<Body: Encodable, Response: Decodable>(
        method: String,
        segments: [String],
        queryItems: [(String, String)] = [],
        body: Body,
        followRedirects: Bool = true
    ) async throws -> Response {
        let current = endpoint
        let url = try makeV1URL(segments: segments, queryItems: queryItems, base: current.apiBaseUrl)
        let encodedBody = try JSONEncoder().encode(body)
        let data = try await execute(
            method: method,
            url: url,
            endpoint: current,
            body: encodedBody,
            followRedirects: followRedirects
        )
        return try decodeJSON(Response.self, from: data)
    }

    private func requestJSON<Response: Decodable>(
        method: String,
        segments: [String],
        queryItems: [(String, String)] = [],
        rawBody: Data,
        contentType: String = "application/json; charset=utf-8",
        followRedirects: Bool = true
    ) async throws -> Response {
        let current = endpoint
        let url = try makeV1URL(segments: segments, queryItems: queryItems, base: current.apiBaseUrl)
        let data = try await execute(
            method: method,
            url: url,
            endpoint: current,
            body: rawBody,
            contentType: contentType,
            followRedirects: followRedirects
        )
        return try decodeJSON(Response.self, from: data)
    }

    private func requestVoid(
        method: String,
        segments: [String],
        queryItems: [(String, String)] = []
    ) async throws {
        let current = endpoint
        let url = try makeV1URL(segments: segments, queryItems: queryItems, base: current.apiBaseUrl)
        _ = try await execute(method: method, url: url, endpoint: current, body: nil)
    }

    private func requestVoid<Body: Encodable>(
        method: String,
        segments: [String],
        queryItems: [(String, String)] = [],
        body: Body
    ) async throws {
        let current = endpoint
        let url = try makeV1URL(segments: segments, queryItems: queryItems, base: current.apiBaseUrl)
        let encodedBody = try JSONEncoder().encode(body)
        _ = try await execute(method: method, url: url, endpoint: current, body: encodedBody)
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let payload = data.isEmpty ? Data("{}".utf8) : data
        return try JSONDecoder().decode(type, from: payload)
    }

    private func execute(
        method: String,
        url: URL,
        endpoint current: CoreEndpoint,
        body: Data?,
        contentType: String = "application/json; charset=utf-8",
        followRedirects: Bool = true
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !current.token.isEmpty, isCoreURL(url, against: current) {
            request.setValue("Bearer \(current.token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            let effectiveContentType = contentType.trimmingCharacters(in: .whitespacesAndNewlines)
            request.setValue(
                effectiveContentType.isEmpty ? "application/json; charset=utf-8" : effectiveContentType,
                forHTTPHeaderField: "Content-Type"
            )
        }

        let (data, response): (Data, URLResponse)
        if followRedirects {
            (data, response) = try await httpSession.data(for: request)
        } else {
            (data, response) = try await httpSession.data(for: request, delegate: NoRedirectTaskDelegate.shared)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CoreClientError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let status = httpResponse.statusCode
            if let envelope = try? JSONDecoder().decode(ErrorBody.self, from: data) {
                var detail = envelope.error
                if detail.message.isEmpty {
                    detail.message = "HTTP \(status)"
                }
                throw CoreAPIError(status: status, detail: detail)
            }
            throw CoreAPIError(
                status: status,
                detail: ErrorDetail(code: "", message: "HTTP \(status)", action: .none)
            )
        }
        return data
    }

    // MARK: - URL Construction & Encoding

    private func normalizedBaseURL(from base: String) -> URL? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withoutTrailingSlash = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        return URL(string: withoutTrailingSlash)
    }

    private func makeV1URL(
        segments: [String],
        queryItems: [(String, String)] = [],
        base: String
    ) throws -> URL {
        guard let baseURL = normalizedBaseURL(from: base),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw CoreClientError.invalidEndpoint(base)
        }
        let encodedSegments = (["api", "v1"] + segments).map(Self.percentEncodePathSegment)
        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullPath = (basePath.isEmpty ? [] : [basePath]) + encodedSegments
        components.percentEncodedPath = "/" + fullPath.joined(separator: "/")

        if !queryItems.isEmpty {
            components.percentEncodedQuery = queryItems
                .map { "\(Self.percentEncodeQueryComponent($0.0))=\(Self.percentEncodeQueryComponent($0.1))" }
                .joined(separator: "&")
        }

        guard let url = components.url else {
            throw CoreClientError.invalidURL(segments.joined(separator: "/"))
        }
        return url
    }

    private func resolveURL(_ pathOrURL: String, base: String) -> URL? {
        let trimmed = pathOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let baseURL = normalizedBaseURL(from: base) else {
            return nil
        }
        guard let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL else {
            return nil
        }
        return rewriteLoopbackCoreURL(resolved, to: baseURL) ?? resolved
    }

    private func toWebSocketURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        case "ws", "wss":
            break
        default:
            return nil
        }
        return components.url
    }

    // RFC 3986 unreserved characters so `+`, `&`, `=`, `/`, `:`, `%`, etc. are always percent-encoded for Go's net/url.
    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func percentEncodeQueryComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }

    private static func percentEncodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }
}

// MARK: - Internal Delegates & Thread-Safe Helpers

private final class NoRedirectTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirectTaskDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class WebSocketOpenDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let onOpen: @Sendable () -> Void

    init(onOpen: @escaping @Sendable () -> Void) {
        self.onOpen = onOpen
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen()
    }
}

private final class ActiveWebSocketBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var closed = false

    var isClosed: Bool {
        lock.withLock { closed }
    }

    func setIfOpen(_ newTask: URLSessionWebSocketTask) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            task = newTask
            return true
        }
    }

    func clearIfMatching(_ candidate: URLSessionWebSocketTask) {
        lock.withLock {
            if task === candidate {
                task = nil
            }
        }
    }

    func close() {
        let current = lock.withLock { () -> URLSessionWebSocketTask? in
            closed = true
            let existing = task
            task = nil
            return existing
        }
        current?.cancel(with: .goingAway, reason: nil)
    }
}

final class BackoffAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var attempt = 0

    func reset() {
        lock.withLock { attempt = 0 }
    }

    func nextDelaySeconds() -> Int {
        lock.withLock {
            let current = attempt
            attempt += 1
            return min(15, 1 << min(current, 4))
        }
    }
}
