import SwiftUI

// MARK: - Shared Browse Helpers

internal func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError || Task.isCancelled {
        return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
        return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
}

internal func browseErrorDetail(from error: Error) -> ErrorDetail {
    if let apiError = error as? CoreAPIError {
        let message = apiError.detail.message.isEmpty ? "请求失败 (HTTP \(apiError.status))" : apiError.detail.message
        return ErrorDetail(code: apiError.detail.code, message: message, action: apiError.detail.action)
    }
    let message = error.localizedDescription.isEmpty ? "网络请求失败" : error.localizedDescription
    return ErrorDetail(code: "io", message: message, action: .retry)
}

internal func browseCardAspect(for card: MediaCard) -> String {
    if !card.aspect.isEmpty {
        return card.aspect
    }
    if card.isLive || !card.isVertical {
        return "16:9"
    }
    return "9:16"
}

internal struct IdentifiableMediaCard: Identifiable {
    let id: String
    let index: Int
    let card: MediaCard
}

extension MediaCard {
    var pluginPosterRatio: CGFloat? {
        let ratio: Double
        switch extra["posterAspect"] {
        case .double(let value): ratio = value
        case .int(let value): ratio = Double(value)
        default: return nil
        }
        guard ratio.isFinite, ratio > 0 else { return nil }
        return CGFloat(min(2, max(0.5, ratio)))
    }
}

// 按封面高宽比估算列高。依次追加到最短的一列，翻页时已有卡片保持原位。
func waterfallColumns(_ entries: [IdentifiableMediaCard], count: Int) -> [[IdentifiableMediaCard]] {
    var columns = Array(repeating: [IdentifiableMediaCard](), count: max(1, count))
    var heights = Array(repeating: CGFloat.zero, count: columns.count)
    for entry in entries {
        let column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
        columns[column].append(entry)
        let ratio = entry.card.pluginPosterRatio ?? entry.card.aspectRatioValue
        heights[column] += 1 / ratio + 0.4 // 标题、作者和间距约占卡片宽度的四成。
    }
    return columns
}

private struct FeedCardGrid<Tile: View>: View {
    let entries: [IdentifiableMediaCard]
    let count: Int
    let waterfall: Bool
    @ViewBuilder let tile: (IdentifiableMediaCard) -> Tile

    var body: some View {
        if waterfall {
            let columns = waterfallColumns(entries, count: count)
            HStack(alignment: .top, spacing: 12) {
                ForEach(columns.indices, id: \.self) { index in
                    LazyVStack(spacing: 16) {
                        ForEach(columns[index], content: tile)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: count)
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(entries, content: tile)
            }
        }
    }
}

/// Produces stable, deduplicated SwiftUI `ForEach` IDs for `MediaCard` lists so diffing
/// and `CoverAsyncImage` tasks stay anchored across pagination, filtering, and refresh.
internal func stableCardEntries(_ cards: [MediaCard]) -> [IdentifiableMediaCard] {
    var counts: [String: Int] = [:]
    counts.reserveCapacity(cards.count)
    return cards.enumerated().map { idx, card in
        let base = "\(card.source.id):\(card.id):\(card.episode)"
        let seen = counts[base, default: 0]
        counts[base] = seen + 1
        let uniqueId = seen == 0 ? base : "\(base)#\(seen)"
        return IdentifiableMediaCard(id: uniqueId, index: idx, card: card)
    }
}

// MARK: - Feed Cache Store

public struct ShortFeedPageResult: Sendable {
    let cards: [MediaCard]
    let nextCursor: String
    let hasMore: Bool
    let error: ErrorDetail?

    var exhausted: Bool { error == nil && !hasMore }
}

public struct CachedFeedState: Equatable {
    public var page: FeedPage?
    public var filter: [String: String]
    public var isLoading: Bool
    public var isLoadingMore: Bool
    public var error: ErrorDetail?
    public var loadMoreError: ErrorDetail?

    public init(
        page: FeedPage? = nil,
        filter: [String: String] = [:],
        isLoading: Bool = false,
        isLoadingMore: Bool = false,
        error: ErrorDetail? = nil,
        loadMoreError: ErrorDetail? = nil
    ) {
        self.page = page
        self.filter = filter
        self.isLoading = isLoading
        self.isLoadingMore = isLoadingMore
        self.error = error
        self.loadMoreError = loadMoreError
    }
}

public struct FeedFolderCrumb: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Bounded LRU cache for channels and paginated feed pages across mode/channel switches inside Browse.
@MainActor
public final class FeedCacheStore: ObservableObject {
    public static let maxCachedFeeds = 12
    public static let maxItemsPerPage = 300
    public static let maxShelvesPerPage = 60
    public static let maxItemsPerShelf = 120

    @Published public private(set) var invalidationEpoch: Int = 0
    @Published public private(set) var channelsByMode: [CoreMode: [ChannelTab]] = [:]
    @Published public private(set) var loadingChannelsModes: Set<CoreMode> = []
    @Published public private(set) var channelErrors: [CoreMode: ErrorDetail] = [:]
    @Published public private(set) var selectedChannelIdByMode: [CoreMode: String] = [:]
    @Published public private(set) var feeds: [String: CachedFeedState] = [:]
    @Published public private(set) var folderStacksByKey: [String: [FeedFolderCrumb]] = [:]
    @Published public private(set) var loadingShelfKeys: Set<String> = []
    @Published public private(set) var shelfErrors: [String: ErrorDetail] = [:]

    /// Optional exclusion predicate (e.g. pending Douyin dislike IDs) applied to incoming pages
    /// so in-flight refreshes or pagination never resurrect cards being removed.
    public var shouldExcludeCard: ((CoreMode, String, MediaCard) -> Bool)?

    private weak var lastClient: (any CoreClientProtocol)?
    private var globalInvalidationEpoch: Int = 0
    private var allFeedsInvalidationEpoch: Int = 0
    private var modeInvalidationEpochs: [CoreMode: Int] = [:]
    private var feedInvalidationEpochs: [String: Int] = [:]
    private var feedAccessOrder: [String] = []
    private var requestTokens: [String: UUID] = [:]
    private var resetTokens: [String: UUID] = [:]
    private var channelTokens: [CoreMode: UUID] = [:]
    private var activeLoadMoreCursorByKey: [String: String] = [:]
    private var activeShelfCursorByKey: [String: String] = [:]
    private var shelfRequestTokens: [String: UUID] = [:]

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func launchChannelID(for mode: CoreMode) -> String? {
        userDefaults.string(forKey: "duoflow.ios.launchChannel.\(mode.id)")
    }

    func setLaunchChannel(_ id: String?, for mode: CoreMode) {
        userDefaults.set(id, forKey: "duoflow.ios.launchChannel.\(mode.id)")
    }

    public func attachClient(_ client: any CoreClientProtocol) {
        lastClient = client
    }

    public static func filterShortFeedCards(_ cards: [MediaCard]) -> [MediaCard] {
        cards.filter(\.isShortFeedCandidate)
    }

    static func isHongguoDramaCard(_ card: MediaCard) -> Bool {
        card.source == .hongguo && !card.id.isEmpty && card.isShortFeedCandidate
    }

    static func hongguoDramaCards(_ cards: [MediaCard]) -> [MediaCard] {
        var seen = Set<String>()
        return cards.filter { isHongguoDramaCard($0) && seen.insert($0.id).inserted }
    }

    public func feedKey(mode: CoreMode, channelId: String) -> String {
        "\(mode.id)/\(channelId)"
    }

    public func channelInvalidationToken(for mode: CoreMode) -> String {
        "\(mode.id.count):\(mode.id)|g\(globalInvalidationEpoch)|m\(modeInvalidationEpochs[mode, default: 0])"
    }

    public func feedInvalidationToken(for mode: CoreMode, channelId: String) -> String {
        let key = feedKey(mode: mode, channelId: channelId)
        return "\(mode.id.count):\(mode.id)|\(channelId.count):\(channelId)|g\(globalInvalidationEpoch)|a\(allFeedsInvalidationEpoch)|m\(modeInvalidationEpochs[mode, default: 0])|f\(feedInvalidationEpochs[key, default: 0])"
    }

    public func shelfKey(mode: CoreMode, channelId: String, shelfId: String) -> String {
        "\(feedKey(mode: mode, channelId: channelId))#\(shelfId)"
    }

    public func channels(for mode: CoreMode) -> [ChannelTab] {
        channelsByMode[mode] ?? []
    }

    public func selectedChannel(for mode: CoreMode) -> ChannelTab? {
        let list = channels(for: mode)
        if let selected = selectedChannelIdByMode[mode], let tab = list.first(where: { $0.id == selected }) {
            return tab
        }
        if let preferred = launchChannelID(for: mode), let tab = list.first(where: { $0.id == preferred }) {
            return tab
        }
        return list.first
    }

    public func selectChannel(_ tab: ChannelTab, for mode: CoreMode) {
        selectedChannelIdByMode[mode] = tab.id
    }

    public func clearSelectedChannelIfMatches(mode: CoreMode, channelId: String, fallback: String? = nil) {
        guard selectedChannelIdByMode[mode] == channelId else { return }
        if let fallback, !fallback.isEmpty {
            selectedChannelIdByMode[mode] = fallback
        } else {
            selectedChannelIdByMode.removeValue(forKey: mode)
        }
    }

    /// Removes matching items from a cached feed page in place (e.g. after deleting a Hongguo
    /// reservation or watch history entry) without disrupting scroll position or active filters.
    public func removeItems(
        mode: CoreMode,
        channelId: String,
        requiredFilter: (key: String, value: String)? = nil,
        where predicate: (MediaCard) -> Bool
    ) {
        _ = removeItemsWithSnapshot(
            mode: mode,
            channelId: channelId,
            requiredFilter: requiredFilter,
            where: predicate
        )
    }

    /// Optimistically removes matching items from a cached feed page and returns the `(original, updated)`
    /// snapshot pair so callers can safely roll back only if the feed entry has not changed in the meantime.
    @discardableResult
    public func removeItemsWithSnapshot(
        mode: CoreMode,
        channelId: String,
        requiredFilter: (key: String, value: String)? = nil,
        where predicate: (MediaCard) -> Bool
    ) -> (original: CachedFeedState, updated: CachedFeedState)? {
        let key = feedKey(mode: mode, channelId: channelId)
        guard let original = feeds[key], var page = original.page else { return nil }
        if let requiredFilter, original.filter[requiredFilter.key] != requiredFilter.value {
            return nil
        }
        let beforeCount = page.items.count
        page.items.removeAll(where: predicate)
        guard page.items.count != beforeCount else { return nil }
        var updated = original
        updated.page = page
        feeds[key] = updated
        return (original, updated)
    }

    /// Restores a previously snapshotted feed page only if the cached page & filter still match
    /// `expectedCurrent`, preserving live loading flags (`isLoadingMore` / `isLoading` / errors)
    /// when a concurrent `loadMore` started without mutating `page`.
    public func restoreFeedStateIfUnchanged(
        mode: CoreMode,
        channelId: String,
        expectedCurrent: CachedFeedState,
        restore original: CachedFeedState
    ) {
        let key = feedKey(mode: mode, channelId: channelId)
        guard var current = feeds[key],
              current.page == expectedCurrent.page,
              current.filter == expectedCurrent.filter else {
            return
        }
        current.page = original.page
        feeds[key] = current
    }

    /// Replaces a cached feed's page with a freshly fetched page while preserving its active filter.
    public func replaceFeedPage(
        mode: CoreMode,
        channelId: String,
        page: FeedPage,
        filter: [String: String]
    ) {
        let key = feedKey(mode: mode, channelId: channelId)
        let token = UUID()
        requestTokens[key] = token
        resetTokens[key] = token
        activeLoadMoreCursorByKey.removeValue(forKey: key)
        clearShelfTransientState(forFeedKey: key)
        feeds[key] = CachedFeedState(
            page: clampPage(page),
            filter: filter,
            isLoading: false,
            isLoadingMore: false,
            error: nil,
            loadMoreError: nil
        )
        touchFeedKey(key)
    }

    /// Updates a single `hero.extra` entry on a cached feed page in place without discarding
    /// loaded items, cursors, or scroll state.
    public func updateHeroExtra(
        mode: CoreMode,
        channelId: String,
        key extraKey: String,
        value: AnyCodableValue
    ) {
        let key = feedKey(mode: mode, channelId: channelId)
        guard var state = feeds[key], var page = state.page, var hero = page.hero else { return }
        if hero.extra[extraKey] == value {
            return
        }
        hero.extra[extraKey] = value
        page.hero = hero
        state.page = page
        feeds[key] = state
    }

    /// Updates cached `author:<authorId>` creator hero follow state in place without discarding
    /// loaded works or forcing a Profile+Posts refetch.
    public func updateCreatorFollowState(mode: CoreMode, authorId: String, followed: Bool) {
        let trimmed = authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateHeroExtra(
            mode: mode,
            channelId: "author:\(trimmed)",
            key: "followed",
            value: .bool(followed)
        )
    }

    public func ensureChannels(mode: CoreMode, client: any CoreClientProtocol, force: Bool = false) async {
        lastClient = client
        if !force, let cached = channelsByMode[mode], !cached.isEmpty {
            if selectedChannelIdByMode[mode] == nil {
                selectedChannelIdByMode[mode] = selectedChannel(for: mode)?.id
            }
            return
        }
        let token = UUID()
        channelTokens[mode] = token
        loadingChannelsModes.insert(mode)
        channelErrors[mode] = nil
        do {
            let loaded = try await client.channels(mode: mode)
            guard channelTokens[mode] == token else { return }
            channelsByMode[mode] = loaded
            loadingChannelsModes.remove(mode)
            selectedChannelIdByMode[mode] = selectedChannel(for: mode)?.id
        } catch {
            guard channelTokens[mode] == token else { return }
            loadingChannelsModes.remove(mode)
            if !Task.isCancelled {
                channelErrors[mode] = browseErrorDetail(from: error)
            }
        }
    }

    public func feedState(mode: CoreMode, channelId: String) -> CachedFeedState {
        feeds[feedKey(mode: mode, channelId: channelId)] ?? CachedFeedState()
    }

    public func folderStack(mode: CoreMode, channelId: String) -> [FeedFolderCrumb] {
        folderStacksByKey[feedKey(mode: mode, channelId: channelId)] ?? []
    }

    public func setFolderStack(_ stack: [FeedFolderCrumb], mode: CoreMode, channelId: String) {
        let key = feedKey(mode: mode, channelId: channelId)
        if stack.isEmpty {
            folderStacksByKey.removeValue(forKey: key)
        } else {
            folderStacksByKey[key] = stack
        }
    }

    public func ensureFeed(mode: CoreMode, channelId: String, client: any CoreClientProtocol) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        let current = feeds[key]
        if let current, current.page != nil, current.error == nil, !(mode == .hongguo && channelId == "track") {
            touchFeedKey(key)
            return
        }
        if current?.isLoading == true { return }
        await loadFeed(
            mode: mode,
            channelId: channelId,
            filter: current?.filter ?? [:],
            client: client,
            keepExistingOnRefresh: current?.page != nil
        )
    }

    public func refreshFeed(mode: CoreMode, channelId: String, client: any CoreClientProtocol) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        let currentFilter = feeds[key]?.filter ?? [:]
        await loadFeed(
            mode: mode,
            channelId: channelId,
            filter: currentFilter,
            client: client,
            keepExistingOnRefresh: true
        )
    }

    public func setFilter(
        mode: CoreMode,
        channelId: String,
        filterKey: String,
        value: String,
        client: any CoreClientProtocol
    ) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        var nextFilter = feeds[key]?.filter ?? [:]

        // Clear dependent child filter keys when a parent filter changes so stale IDs are never sent.
        if filterKey == "site" {
            nextFilter.removeAll()
        } else if filterKey == "type" && mode == .tvbox {
            let preservedSite = nextFilter["site"]
            nextFilter.removeAll()
            if let preservedSite, !preservedSite.isEmpty {
                nextFilter["site"] = preservedSite
            }
        } else if filterKey == "content" {
            nextFilter.removeValue(forKey: "board")
            nextFilter.removeValue(forKey: "folder")
        } else if filterKey != "folder" {
            nextFilter.removeValue(forKey: "folder")
        }

        if value.isEmpty {
            nextFilter.removeValue(forKey: filterKey)
        } else {
            nextFilter[filterKey] = value
        }
        if filterKey != "folder" || value.isEmpty {
            folderStacksByKey.removeValue(forKey: key)
        }
        await loadFeed(
            mode: mode,
            channelId: channelId,
            filter: nextFilter,
            client: client,
            keepExistingOnRefresh: false
        )
    }

    private func shouldExcludeItem(
        _ item: MediaCard,
        mode: CoreMode,
        channelId: String
    ) -> Bool {
        shouldExcludeCard?(mode, channelId, item) == true
    }

    public func loadFeed(
        mode: CoreMode,
        channelId: String,
        filter: [String: String],
        client: any CoreClientProtocol,
        keepExistingOnRefresh: Bool
    ) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        let token = UUID()
        requestTokens[key] = token
        resetTokens[key] = token
        activeLoadMoreCursorByKey.removeValue(forKey: key)
        clearShelfTransientState(forFeedKey: key)
        if (filter["folder"] ?? "").isEmpty {
            folderStacksByKey.removeValue(forKey: key)
        }

        var state = feeds[key] ?? CachedFeedState()
        state.filter = filter
        state.isLoading = true
        state.isLoadingMore = false
        state.error = nil
        state.loadMoreError = nil
        if !keepExistingOnRefresh {
            state.page = nil
        }
        feeds[key] = state
        touchFeedKey(key)

        do {
            var fetched = try await client.feed(mode: mode, channel: channelId, cursor: "", filter: filter)
            guard requestTokens[key] == token else { return }
            if shouldExcludeCard != nil {
                fetched.items.removeAll { shouldExcludeItem($0, mode: mode, channelId: channelId) }
                for idx in fetched.shelves.indices {
                    fetched.shelves[idx].items.removeAll { shouldExcludeItem($0, mode: mode, channelId: channelId) }
                }
            }
            let page = clampPage(fetched)
            feeds[key] = CachedFeedState(
                page: page,
                filter: filter,
                isLoading: false,
                isLoadingMore: false,
                error: nil,
                loadMoreError: nil
            )
            touchFeedKey(key)
        } catch {
            guard requestTokens[key] == token else { return }
            var latest = feeds[key] ?? state
            latest.isLoading = false
            if Task.isCancelled && latest.page == nil {
                // 快速切回频道时，新视图可能已因旧请求仍在加载而跳过首屏请求。
                feedInvalidationEpochs[key, default: 0] &+= 1
            } else if latest.page == nil || !isCancellationError(error) {
                latest.error = browseErrorDetail(from: error)
            }
            feeds[key] = latest
        }
    }

    public func loadMore(
        mode: CoreMode,
        channelId: String,
        client: any CoreClientProtocol,
        retryStalledCursor: Bool = false
    ) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        guard var state = feeds[key],
              let currentPage = state.page,
              currentPage.hasMore,
              !currentPage.nextCursor.isEmpty,
              currentPage.items.count < Self.maxItemsPerPage,
              currentPage.shelves.count < Self.maxShelvesPerPage,
              !state.isLoading,
              !state.isLoadingMore else {
            return
        }

        let currentCursor = currentPage.nextCursor
        let initialKeys = Set(currentPage.items.map(\.uniqueKey))
        guard activeLoadMoreCursorByKey[key] != currentCursor else {
            return
        }

        let token = UUID()
        requestTokens[key] = token
        activeLoadMoreCursorByKey[key] = currentCursor
        state.isLoadingMore = true
        state.loadMoreError = nil
        feeds[key] = state
        touchFeedKey(key)

        do {
            let nextPage = try await client.feed(
                mode: mode,
                channel: channelId,
                cursor: currentCursor,
                filter: state.filter
            )
            guard requestTokens[key] == token else { return }
            activeLoadMoreCursorByKey.removeValue(forKey: key)

            guard let latestState = feeds[key], var merged = latestState.page else {
                return
            }
            var existingKeys = initialKeys.union(merged.items.map(\.uniqueKey))
            for item in nextPage.items {
                if shouldExcludeItem(item, mode: mode, channelId: channelId) {
                    continue
                }
                if existingKeys.insert(item.uniqueKey).inserted {
                    merged.items.append(item)
                }
            }
            if !nextPage.shelves.isEmpty {
                var existingShelfIds = Set(merged.shelves.map { $0.id })
                for var shelf in nextPage.shelves {
                    guard existingShelfIds.insert(shelf.id).inserted else { continue }
                    shelf.items.removeAll { shouldExcludeItem($0, mode: mode, channelId: channelId) }
                    merged.shelves.append(shelf)
                }
            }

            let cursorAdvanced = !nextPage.nextCursor.isEmpty && nextPage.nextCursor != currentCursor
            // 短视频流允许用户再次上滑重试，列表自动加载仍沿用防循环保护。
            let retry = retryStalledCursor && nextPage.hasMore && !cursorAdvanced
            merged.nextCursor = cursorAdvanced ? nextPage.nextCursor : (retry ? currentCursor : "")
            merged.hasMore = nextPage.hasMore && (cursorAdvanced || retry)
            merged = clampPage(merged)
            if merged.filters.isEmpty {
                merged.filters = nextPage.filters
            }

            feeds[key] = CachedFeedState(
                page: merged,
                filter: latestState.filter,
                isLoading: false,
                isLoadingMore: false,
                error: nil,
                loadMoreError: nil
            )
            touchFeedKey(key)
        } catch {
            guard requestTokens[key] == token else { return }
            activeLoadMoreCursorByKey.removeValue(forKey: key)
            if var latest = feeds[key] {
                latest.isLoadingMore = false
                if !isCancellationError(error) {
                    latest.loadMoreError = browseErrorDetail(from: error)
                }
                feeds[key] = latest
            }
        }
    }

    public func loadMoreShelf(
        mode: CoreMode,
        channelId: String,
        shelfId: String,
        client: any CoreClientProtocol
    ) async {
        lastClient = client
        let key = feedKey(mode: mode, channelId: channelId)
        let sKey = shelfKey(mode: mode, channelId: channelId, shelfId: shelfId)
        guard let state = feeds[key],
              let currentPage = state.page,
              let shelfIdx = currentPage.shelves.firstIndex(where: { $0.id == shelfId }) else {
            return
        }
        let shelf = currentPage.shelves[shelfIdx]
        guard shelf.hasMore,
              !shelf.cursor.isEmpty,
              shelf.items.count < Self.maxItemsPerShelf,
              !loadingShelfKeys.contains(sKey),
              activeShelfCursorByKey[sKey] != shelf.cursor else {
            return
        }

        let currentCursor = shelf.cursor
        let feedResetToken = resetTokens[key]
        let shelfToken = UUID()
        shelfRequestTokens[sKey] = shelfToken
        activeShelfCursorByKey[sKey] = currentCursor
        loadingShelfKeys.insert(sKey)
        shelfErrors.removeValue(forKey: sKey)

        do {
            let nextPage = try await client.feed(
                mode: mode,
                channel: channelId,
                cursor: currentCursor,
                filter: state.filter
            )
            guard shelfRequestTokens[sKey] == shelfToken else { return }
            shelfRequestTokens.removeValue(forKey: sKey)
            loadingShelfKeys.remove(sKey)
            activeShelfCursorByKey.removeValue(forKey: sKey)
            guard resetTokens[key] == feedResetToken else {
                return
            }

            guard var latestState = feeds[key],
                  var latestPage = latestState.page,
                  let idx = latestPage.shelves.firstIndex(where: { $0.id == shelfId }) else {
                return
            }

            var updatedShelf = latestPage.shelves[idx]
            let matchedShelf = nextPage.shelves.first(where: { $0.id == shelfId })
            let usedMatchedShelf = nextPage.items.isEmpty && matchedShelf != nil
            let incoming = usedMatchedShelf ? (matchedShelf?.items ?? []) : nextPage.items
            var existingKeys = Set(updatedShelf.items.map { $0.uniqueKey })
            for item in incoming {
                if shouldExcludeItem(item, mode: mode, channelId: channelId) {
                    continue
                }
                if existingKeys.insert(item.uniqueKey).inserted {
                    updatedShelf.items.append(item)
                }
            }
            if updatedShelf.items.count >= Self.maxItemsPerShelf {
                updatedShelf.items = Array(updatedShelf.items.prefix(Self.maxItemsPerShelf))
                updatedShelf.hasMore = false
                updatedShelf.cursor = ""
            } else {
                let nextCursor = usedMatchedShelf ? (matchedShelf?.cursor ?? "") : nextPage.nextCursor
                let nextHasMore = usedMatchedShelf ? (matchedShelf?.hasMore ?? false) : nextPage.hasMore
                let cursorAdvanced = !nextCursor.isEmpty && nextCursor != currentCursor
                updatedShelf.cursor = cursorAdvanced ? nextCursor : ""
                updatedShelf.hasMore = nextHasMore && cursorAdvanced
            }

            latestPage.shelves[idx] = updatedShelf
            latestState.page = latestPage
            feeds[key] = latestState
            touchFeedKey(key)
        } catch {
            guard shelfRequestTokens[sKey] == shelfToken else { return }
            shelfRequestTokens.removeValue(forKey: sKey)
            loadingShelfKeys.remove(sKey)
            activeShelfCursorByKey.removeValue(forKey: sKey)
            if !isCancellationError(error), resetTokens[key] == feedResetToken {
                shelfErrors[sKey] = browseErrorDetail(from: error)
            }
        }
    }

    /// Triggers pagination for the specified short-feed channel and returns the updated
    /// filtered short-feed cards array (excluding live rooms, reservations, folders,
    /// and mode-incompatible items such as horizontal YouTube videos or multi-episode dramas).
    public func loadMoreForShortFeed(
        mode: CoreMode,
        channelId: String,
        client: (any CoreClientProtocol)? = nil
    ) async -> [MediaCard] {
        await loadShortFeedPage(mode: mode, channelId: channelId, client: client)?.cards ?? []
    }

    func loadShortFeedPage(
        mode: CoreMode,
        channelId: String,
        client: (any CoreClientProtocol)? = nil
    ) async -> ShortFeedPageResult? {
        let resolvedChannel = channelId.isEmpty ? (selectedChannel(for: mode)?.id ?? "") : channelId
        let key = feedKey(mode: mode, channelId: resolvedChannel)
        guard !resolvedChannel.isEmpty, let effectiveClient = client ?? lastClient,
              let before = feeds[key], !before.isLoading, !before.isLoadingMore else { return nil }
        let resetToken = resetTokens[key]
        await loadMore(mode: mode, channelId: resolvedChannel, client: effectiveClient, retryStalledCursor: true)
        guard !Task.isCancelled, resetTokens[key] == resetToken,
              let state = feeds[key], let page = state.page else { return nil }
        if let error = state.loadMoreError {
            return ShortFeedPageResult(cards: [], nextCursor: page.nextCursor, hasMore: page.hasMore, error: error)
        }
        let rawItems = page.items.isEmpty ? page.shelves.flatMap(\.items) : page.items
        if mode.isHongguoDramaFeed(channelId: resolvedChannel) {
            return ShortFeedPageResult(
                cards: Self.hongguoDramaCards(rawItems), nextCursor: page.nextCursor, hasMore: page.hasMore, error: nil
            )
        }
        let cards = Self.filterShortFeedCards(rawItems).filter { card in
            if mode == .youtube {
                return card.isVertical
            }
            if mode != .douyin && mode != .tiktok {
                return card.isVertical && card.totalEpisodes <= 1
            }
            return card.totalEpisodes <= 1
        }
        return ShortFeedPageResult(cards: cards, nextCursor: page.nextCursor, hasMore: page.hasMore, error: nil)
    }

    public func trimMemory(keepingActiveKey: String? = nil) {
        if let keep = keepingActiveKey, let activeState = feeds[keep] {
            var evictedKeys = Set(feeds.keys)
            evictedKeys.formUnion(folderStacksByKey.keys)
            evictedKeys.formUnion(requestTokens.keys)
            evictedKeys.formUnion(resetTokens.keys)
            evictedKeys.formUnion(activeLoadMoreCursorByKey.keys)
            evictedKeys.remove(keep)
            for evictedKey in evictedKeys {
                feedInvalidationEpochs[evictedKey, default: 0] &+= 1
            }

            feeds = [keep: activeState]
            feedAccessOrder = [keep]
            if let stack = folderStacksByKey[keep] {
                folderStacksByKey = [keep: stack]
            } else {
                folderStacksByKey.removeAll()
            }
            if let token = requestTokens[keep] {
                requestTokens = [keep: token]
            } else {
                requestTokens.removeAll()
            }
            if let rToken = resetTokens[keep] {
                resetTokens = [keep: rToken]
            } else {
                resetTokens.removeAll()
            }
            if let cursor = activeLoadMoreCursorByKey[keep] {
                activeLoadMoreCursorByKey = [keep: cursor]
            } else {
                activeLoadMoreCursorByKey.removeAll()
            }
            let keepPrefix = "\(keep)#"
            loadingShelfKeys = loadingShelfKeys.filter { $0.hasPrefix(keepPrefix) }
            shelfErrors = shelfErrors.filter { $0.key.hasPrefix(keepPrefix) }
            activeShelfCursorByKey = activeShelfCursorByKey.filter { $0.key.hasPrefix(keepPrefix) }
            shelfRequestTokens = shelfRequestTokens.filter { $0.key.hasPrefix(keepPrefix) }
        } else {
            feeds.removeAll()
            folderStacksByKey.removeAll()
            feedAccessOrder.removeAll()
            requestTokens.removeAll()
            resetTokens.removeAll()
            activeLoadMoreCursorByKey.removeAll()
            loadingShelfKeys.removeAll()
            shelfErrors.removeAll()
            activeShelfCursorByKey.removeAll()
            shelfRequestTokens.removeAll()
            feedInvalidationEpochs.removeAll()
            allFeedsInvalidationEpoch &+= 1
        }
        invalidationEpoch &+= 1
    }

    public func invalidateFeed(mode: CoreMode, channelId: String) {
        let key = feedKey(mode: mode, channelId: channelId)
        let hasActiveFeedState = feeds[key].map {
            $0.page != nil
                || $0.isLoading
                || $0.isLoadingMore
                || $0.error != nil
                || $0.loadMoreError != nil
                || $0.filter.isEmpty
        } ?? false
        let hasCachedState = hasActiveFeedState
            || folderStacksByKey[key] != nil
            || requestTokens[key] != nil
            || resetTokens[key] != nil
            || activeLoadMoreCursorByKey[key] != nil
            || hasShelfTransientState(forFeedKey: key)
        guard hasCachedState else { return }

        let existingFilter = feeds[key]?.filter ?? [:]
        folderStacksByKey.removeValue(forKey: key)
        requestTokens.removeValue(forKey: key)
        resetTokens.removeValue(forKey: key)
        activeLoadMoreCursorByKey.removeValue(forKey: key)
        clearShelfTransientState(forFeedKey: key)
        if !existingFilter.isEmpty {
            feeds[key] = CachedFeedState(filter: existingFilter)
            touchFeedKey(key)
        } else {
            feeds.removeValue(forKey: key)
            feedAccessOrder.removeAll { $0 == key }
        }
        feedInvalidationEpochs[key, default: 0] &+= 1
        invalidationEpoch &+= 1
    }

    public func invalidate(mode: CoreMode) {
        channelsByMode.removeValue(forKey: mode)
        channelErrors.removeValue(forKey: mode)
        loadingChannelsModes.remove(mode)
        channelTokens.removeValue(forKey: mode)
        let prefix = "\(mode.id)/"
        for key in Array(feeds.keys) where key.hasPrefix(prefix) {
            feeds.removeValue(forKey: key)
        }
        for key in Array(folderStacksByKey.keys) where key.hasPrefix(prefix) {
            folderStacksByKey.removeValue(forKey: key)
        }
        for key in Array(requestTokens.keys) where key.hasPrefix(prefix) {
            requestTokens.removeValue(forKey: key)
        }
        for key in Array(resetTokens.keys) where key.hasPrefix(prefix) {
            resetTokens.removeValue(forKey: key)
        }
        for key in Array(activeLoadMoreCursorByKey.keys) where key.hasPrefix(prefix) {
            activeLoadMoreCursorByKey.removeValue(forKey: key)
        }
        loadingShelfKeys = loadingShelfKeys.filter { !$0.hasPrefix(prefix) }
        for key in Array(shelfErrors.keys) where key.hasPrefix(prefix) {
            shelfErrors.removeValue(forKey: key)
        }
        for key in Array(activeShelfCursorByKey.keys) where key.hasPrefix(prefix) {
            activeShelfCursorByKey.removeValue(forKey: key)
        }
        for key in Array(shelfRequestTokens.keys) where key.hasPrefix(prefix) {
            shelfRequestTokens.removeValue(forKey: key)
        }
        for key in Array(feedInvalidationEpochs.keys) where key.hasPrefix(prefix) {
            feedInvalidationEpochs.removeValue(forKey: key)
        }
        feedAccessOrder.removeAll { $0.hasPrefix(prefix) }
        modeInvalidationEpochs[mode, default: 0] &+= 1
        invalidationEpoch &+= 1
    }

    public func invalidateAll() {
        channelsByMode.removeAll()
        loadingChannelsModes.removeAll()
        channelErrors.removeAll()
        feeds.removeAll()
        folderStacksByKey.removeAll()
        feedAccessOrder.removeAll()
        requestTokens.removeAll()
        resetTokens.removeAll()
        channelTokens.removeAll()
        activeLoadMoreCursorByKey.removeAll()
        loadingShelfKeys.removeAll()
        shelfErrors.removeAll()
        activeShelfCursorByKey.removeAll()
        shelfRequestTokens.removeAll()
        modeInvalidationEpochs.removeAll()
        feedInvalidationEpochs.removeAll()
        globalInvalidationEpoch &+= 1
        invalidationEpoch &+= 1
    }

    private func hasShelfTransientState(forFeedKey key: String) -> Bool {
        let prefix = "\(key)#"
        return loadingShelfKeys.contains(where: { $0.hasPrefix(prefix) })
            || shelfErrors.keys.contains(where: { $0.hasPrefix(prefix) })
            || activeShelfCursorByKey.keys.contains(where: { $0.hasPrefix(prefix) })
            || shelfRequestTokens.keys.contains(where: { $0.hasPrefix(prefix) })
    }

    private func clearShelfTransientState(forFeedKey key: String) {
        let prefix = "\(key)#"
        loadingShelfKeys = loadingShelfKeys.filter { !$0.hasPrefix(prefix) }
        for sKey in Array(shelfErrors.keys) where sKey.hasPrefix(prefix) {
            shelfErrors.removeValue(forKey: sKey)
        }
        for sKey in Array(activeShelfCursorByKey.keys) where sKey.hasPrefix(prefix) {
            activeShelfCursorByKey.removeValue(forKey: sKey)
        }
        for sKey in Array(shelfRequestTokens.keys) where sKey.hasPrefix(prefix) {
            shelfRequestTokens.removeValue(forKey: sKey)
        }
    }

    private func clampPage(_ page: FeedPage) -> FeedPage {
        var clamped = page
        if clamped.items.count > Self.maxItemsPerPage {
            clamped.items = Array(clamped.items.prefix(Self.maxItemsPerPage))
        }
        if clamped.shelves.count > Self.maxShelvesPerPage {
            clamped.shelves = Array(clamped.shelves.prefix(Self.maxShelvesPerPage))
        }
        if clamped.items.count >= Self.maxItemsPerPage || clamped.shelves.count >= Self.maxShelvesPerPage || clamped.nextCursor.isEmpty {
            clamped.hasMore = false
            clamped.nextCursor = ""
        }
        for idx in clamped.shelves.indices {
            if clamped.shelves[idx].items.count > Self.maxItemsPerShelf {
                clamped.shelves[idx].items = Array(clamped.shelves[idx].items.prefix(Self.maxItemsPerShelf))
                clamped.shelves[idx].hasMore = false
                clamped.shelves[idx].cursor = ""
            } else if clamped.shelves[idx].items.count >= Self.maxItemsPerShelf {
                clamped.shelves[idx].hasMore = false
                clamped.shelves[idx].cursor = ""
            }
        }
        return clamped
    }

    private func touchFeedKey(_ key: String) {
        if let existingIdx = feedAccessOrder.firstIndex(of: key) {
            feedAccessOrder.remove(at: existingIdx)
        }
        feedAccessOrder.append(key)
        while feedAccessOrder.count > Self.maxCachedFeeds {
            let evicted = feedAccessOrder.removeFirst()
            if evicted == key { continue }
            feeds.removeValue(forKey: evicted)
            folderStacksByKey.removeValue(forKey: evicted)
            requestTokens.removeValue(forKey: evicted)
            resetTokens.removeValue(forKey: evicted)
            activeLoadMoreCursorByKey.removeValue(forKey: evicted)
            clearShelfTransientState(forFeedKey: evicted)
        }
    }
}

// MARK: - Shared Media Card Cover & Tile

internal struct MediaCardCoverView: View {
    let card: MediaCard
    let ratio: CGFloat
    let accent: Color
    let imageLoader: any CoverImageLoaderProtocol
    var cornerRadius: CGFloat = 12
    var showSourceBadge: Bool = false
    var sourceLabel: String? = nil
    var onAccentColor: Color? = nil
    var showTopTrailingBadge: Bool = true
    var showBottomLeadingBadge: Bool = true
    var bottomTrailingBadge: String? = nil

    private var resolvedOnAccent: Color {
        onAccentColor ?? DuoTheme.onAccentColor(for: card.source)
    }

    /// Parses strict ASCII `M+:SS` or `H+:MM:SS` durations (with 2-digit `00...59` minutes/seconds).
    private static func parseDurationBadgeSeconds(_ text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        for part in parts {
            guard !part.isEmpty,
                  part.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
                return nil
            }
        }
        if parts.count == 2 {
            guard parts[1].count == 2,
                  let minutes = Int(parts[0]),
                  let seconds = Int(parts[1]),
                  minutes >= 0, minutes <= 99_999,
                  (0...59).contains(seconds) else {
                return nil
            }
            return minutes * 60 + seconds
        } else {
            guard parts[1].count == 2,
                  parts[2].count == 2,
                  let hours = Int(parts[0]),
                  let minutes = Int(parts[1]),
                  let seconds = Int(parts[2]),
                  hours >= 0, hours <= 9_999,
                  (0...59).contains(minutes),
                  (0...59).contains(seconds) else {
                return nil
            }
            return hours * 3600 + minutes * 60 + seconds
        }
    }

    /// Suppresses `card.badge` only when it strictly duplicates the bottom-right formatted duration pill.
    private var effectiveTopBadge: String? {
        let trimmed = card.badge.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if bottomTrailingBadge != nil,
           let parsedSec = Self.parseDurationBadgeSeconds(trimmed),
           card.durationSec <= 0 || abs(parsedSec - card.durationSec) <= 1
        {
            return nil
        }
        return trimmed
    }

    private var episodeTag: String? {
        if card.episode > 0 && card.totalEpisodes > 0 {
            return card.isBook()
                ? "第\(card.episode)/\(card.totalEpisodes)章"
                : "第\(card.episode)/\(card.totalEpisodes)集"
        }
        if card.totalEpisodes > 0 {
            return card.isBook() ? "共\(card.totalEpisodes)章" : "全\(card.totalEpisodes)集"
        }
        if card.episode > 0 {
            return card.isBook() ? "第\(card.episode)章" : "第\(card.episode)集"
        }
        return nil
    }

    var bottomLeadingEpisodeBadge: String? {
        guard showBottomLeadingBadge,
              showTopTrailingBadge,
              card.score.isEmpty,
              let topBadge = effectiveTopBadge,
              let episodeTag, topBadge != episodeTag else {
            return nil
        }
        return episodeTag
    }

    private var showsBottomLeadingOverlay: Bool {
        (showBottomLeadingBadge && !card.score.isEmpty) || bottomLeadingEpisodeBadge != nil
    }

    private var progressFraction: CGFloat? {
        guard card.progressSec > 0, card.durationSec > 0 else { return nil }
        return min(1.0, max(0.02, CGFloat(card.progressSec) / CGFloat(card.durationSec)))
    }

    var body: some View {
        Color.clear
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                if card.isDynamicPostCard && card.cover.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    dynamicTextCardSurface
                } else {
                    CoverAsyncImage(
                        urlString: card.cover,
                        source: card.source,
                        loader: imageLoader,
                        contentMode: .fill
                    )
                }
            }
            .overlay(alignment: .bottom) {
                if showsBottomLeadingOverlay || bottomTrailingBadge != nil || progressFraction != nil {
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 44)
                }
            }
            .overlay(alignment: .topLeading) {
                if showSourceBadge {
                    badgePill(
                        text: sourceLabel ?? card.source.fallbackLabel,
                        fill: accent.opacity(0.88),
                        foreground: resolvedOnAccent
                    )
                    .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showTopTrailingBadge {
                    if card.isLive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 5, height: 5)
                            Text("直播")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(DuoTheme.danger.opacity(0.92)))
                        .padding(6)
                    } else if card.isFolder {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text(card.badge.isEmpty ? "文件夹" : card.badge)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(resolvedOnAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(accent.opacity(0.88)))
                        .padding(6)
                    } else if card.isReservationOnly {
                        badgePill(
                            text: card.badge.isEmpty ? "预约中" : card.badge,
                            fill: DuoTheme.warning.opacity(0.92),
                            foreground: DuoTheme.background
                        )
                        .padding(6)
                    } else if let badge = effectiveTopBadge {
                        badgePill(text: badge, fill: Color.black.opacity(0.68))
                            .padding(6)
                    } else if let ep = episodeTag {
                        badgePill(text: ep, fill: Color.black.opacity(0.68))
                            .padding(6)
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showBottomLeadingBadge && !card.score.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                        Text(card.score)
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(DuoTheme.ratingGold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .padding(6)
                } else if let ep = bottomLeadingEpisodeBadge {
                    badgePill(text: ep, fill: Color.black.opacity(0.62))
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let badge = bottomTrailingBadge {
                    Text(badge)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.black.opacity(0.72)))
                        .padding(6)
                }
            }
            .overlay(alignment: .bottom) {
                if let progress = progressFraction {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(Color.white.opacity(0.28))
                            Rectangle()
                                .fill(accent)
                                .frame(width: geo.size.width * progress)
                        }
                    }
                    .frame(height: 3)
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(DuoTheme.stroke, lineWidth: 1)
            )
    }

    private var hasTopTrailingBadge: Bool {
        showTopTrailingBadge
            && (card.isLive || card.isFolder || card.isReservationOnly || effectiveTopBadge != nil || episodeTag != nil)
    }

    private var dynamicTextCardSurface: some View {
        let post = BiliDynamicPost(card: card)
        let preview = post.cardPreviewText(fallbackTitle: card.title)
        let reservesTopRow = showSourceBadge || (post.author.isEmpty && hasTopTrailingBadge)
        let authorTrailingInset: CGFloat = (!showSourceBadge && hasTopTrailingBadge) ? 76 : 0
        let previewLineLimit = (reservesTopRow && !post.author.isEmpty) ? 2 : 3
        return ZStack(alignment: .leading) {
            LinearGradient(
                colors: [DuoTheme.surfaceElevated, DuoTheme.surface],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Rectangle()
                .fill(accent.opacity(0.82))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 4) {
                if !post.author.isEmpty {
                    Text(post.author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                        .padding(.trailing, authorTrailingInset)
                }
                Text(preview)
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineSpacing(1.5)
                    .lineLimit(previewLineLimit)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.leading, 11)
            .padding(.trailing, 10)
            .padding(.top, reservesTopRow ? 28 : 8)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func badgePill(text: String, fill: Color, foreground: Color = .white) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(fill))
    }
}

public struct MediaCardTile: View {
    public let card: MediaCard
    public let aspect: String
    public let accent: Color
    public let imageLoader: any CoverImageLoaderProtocol
    public var fixedWidth: CGFloat?
    public var showSourceBadge: Bool
    public var sourceLabel: String?
    public var onAccentColor: Color?
    public var showTopTrailingBadge: Bool
    public var showBottomLeadingBadge: Bool
    public var subtitleOverride: String?
    public var bottomTrailingBadgeOverride: String?
    public var onTap: () -> Void

    public init(
        card: MediaCard,
        aspect: String? = nil,
        accent: Color? = nil,
        imageLoader: any CoverImageLoaderProtocol,
        fixedWidth: CGFloat? = nil,
        showSourceBadge: Bool = false,
        sourceLabel: String? = nil,
        onAccentColor: Color? = nil,
        showTopTrailingBadge: Bool = true,
        showBottomLeadingBadge: Bool = true,
        subtitleOverride: String? = nil,
        bottomTrailingBadgeOverride: String? = nil,
        onTap: @escaping () -> Void
    ) {
        self.card = card
        self.aspect = (aspect?.isEmpty == false ? aspect! : browseCardAspect(for: card))
        self.accent = accent ?? DuoTheme.accentColor(for: card.source)
        self.imageLoader = imageLoader
        self.fixedWidth = fixedWidth
        self.showSourceBadge = showSourceBadge
        self.sourceLabel = sourceLabel
        self.onAccentColor = onAccentColor
        self.showTopTrailingBadge = showTopTrailingBadge
        self.showBottomLeadingBadge = showBottomLeadingBadge
        self.subtitleOverride = subtitleOverride
        self.bottomTrailingBadgeOverride = bottomTrailingBadgeOverride
        self.onTap = onTap
    }

    private var ratio: CGFloat {
        card.pluginPosterRatio ?? MediaCard.aspectRatio(for: aspect, isVertical: card.isVertical)
    }

    private var metaLine: String {
        if let subtitleOverride {
            return subtitleOverride
        }
        if !card.subtitle.isEmpty {
            return card.subtitle
        }
        return card.author
    }

    private var bottomTrailingBadge: String? {
        if let bottomTrailingBadgeOverride {
            return bottomTrailingBadgeOverride
        }
        if !card.isLive && card.durationSec > 0 {
            return DuoFormatters.duration(card.durationSec)
        }
        return nil
    }

    public var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                MediaCardCoverView(
                    card: card,
                    ratio: ratio,
                    accent: accent,
                    imageLoader: imageLoader,
                    showSourceBadge: showSourceBadge,
                    sourceLabel: sourceLabel,
                    onAccentColor: onAccentColor,
                    showTopTrailingBadge: showTopTrailingBadge,
                    showBottomLeadingBadge: showBottomLeadingBadge,
                    bottomTrailingBadge: bottomTrailingBadge
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title.isEmpty ? "未命名" : card.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !metaLine.isEmpty {
                        Text(metaLine)
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 2)
            }
            .frame(width: fixedWidth, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Feed Grid View

public struct FeedGridView: View {
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    private let mode: CoreMode
    private let modeInfo: ModeInfo
    private let metrics: DuoLayoutMetrics
    private let channel: ChannelTab
    @ObservedObject private var cacheStore: FeedCacheStore
    private let showShortFeedBanner: Bool
    private let oledBlack: Bool
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onLaunchShortFeed: (([MediaCard], Int) -> Void)?
    private let onOpenLogin: (CoreMode) -> Void
    private let onOpenSettings: () -> Void
    private let onOpenSources: (() -> Void)?
    private let onAddLiveRoom: (() -> Void)?
    private let onHistoryChanged: (() -> Void)?
    private let onToast: ((String) -> Void)?
    private let onDislikeDouyinCard: ((MediaCard) async -> Bool)?

    @State private var deletingKeys: Set<String> = []

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        mode: CoreMode,
        modeInfo: ModeInfo? = nil,
        metrics: DuoLayoutMetrics,
        channel: ChannelTab,
        cacheStore: FeedCacheStore,
        showShortFeedBanner: Bool = false,
        oledBlack: Bool = false,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onLaunchShortFeed: (([MediaCard], Int) -> Void)? = nil,
        onOpenLogin: @escaping (CoreMode) -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenSources: (() -> Void)? = nil,
        onAddLiveRoom: (() -> Void)? = nil,
        onHistoryChanged: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onDislikeDouyinCard: ((MediaCard) async -> Bool)? = nil
    ) {
        self.client = client
        self.imageLoader = imageLoader
        self.mode = mode
        self.modeInfo = modeInfo ?? ModeInfo(id: mode)
        self.metrics = metrics
        self.channel = channel
        _cacheStore = ObservedObject(wrappedValue: cacheStore)
        self.showShortFeedBanner = showShortFeedBanner
        self.oledBlack = oledBlack
        self.onOpenCard = onOpenCard
        self.onLaunchShortFeed = onLaunchShortFeed
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onOpenSources = onOpenSources
        self.onAddLiveRoom = onAddLiveRoom
        self.onHistoryChanged = onHistoryChanged
        self.onToast = onToast
        self.onDislikeDouyinCard = onDislikeDouyinCard
    }

    public static func canDislikeCard(_ card: MediaCard, mode: CoreMode, channelId: String) -> Bool {
        mode == .douyin
            && (channelId == "recommend" || channelId == "picks")
            && card.isDouyinDislikeEligible
    }

    private var accent: Color {
        DuoTheme.accentColor(for: mode, modeInfos: [modeInfo])
    }

    private var activeFolderStack: [FeedFolderCrumb] {
        cacheStore.folderStack(mode: mode, channelId: channel.id)
    }

    private var feedState: CachedFeedState {
        cacheStore.feedState(mode: mode, channelId: channel.id)
    }

    private var taskKey: String {
        cacheStore.feedInvalidationToken(for: mode, channelId: channel.id)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !activeFolderStack.isEmpty {
                folderBreadcrumbBar
                Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
            }

            feedBody(channel: channel)
        }
        .background(DuoTheme.canvasBackground(oledBlack: oledBlack))
        .task(id: taskKey) {
            if (feedState.filter["folder"] ?? "").isEmpty && !activeFolderStack.isEmpty {
                cacheStore.setFolderStack([], mode: mode, channelId: channel.id)
            }
            await cacheStore.ensureFeed(mode: mode, channelId: channel.id, client: client)
        }
    }

    private var folderBreadcrumbBar: some View {
        HStack(spacing: 8) {
            Button {
                popFolderOneLevel()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.backward")
                        .font(.caption.weight(.semibold))
                    Text("返回上级")
                }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button("全部") {
                        cacheStore.setFolderStack([], mode: mode, channelId: channel.id)
                        applyFolderFilter(folderId: "")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(accent)
                    .buttonStyle(.plain)

                    ForEach(Array(activeFolderStack.enumerated()), id: \.offset) { idx, crumb in
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(DuoTheme.textTertiary)

                        let isCurrent = idx == activeFolderStack.count - 1
                        Button(crumb.title) {
                            guard !isCurrent else { return }
                            cacheStore.setFolderStack(
                                Array(activeFolderStack.prefix(idx + 1)),
                                mode: mode,
                                channelId: channel.id
                            )
                            applyFolderFilter(folderId: crumb.id)
                        }
                        .font(.caption.weight(isCurrent ? .semibold : .medium))
                        .foregroundStyle(isCurrent ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                        .lineLimit(1)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.trailing, 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DuoTheme.surface.opacity(0.75).ignoresSafeArea(edges: .horizontal))
    }

    private func handleCardTap(_ card: MediaCard, context: [MediaCard]) {
        if card.isFolder {
            pushFolder(card)
            return
        }
        onOpenCard(card, context)
    }

    private func pushFolder(_ card: MediaCard) {
        var stack = activeFolderStack
        if stack.last?.id == card.id { return }
        let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        stack.append(FeedFolderCrumb(id: card.id, title: title.isEmpty ? "文件夹" : title))
        cacheStore.setFolderStack(stack, mode: mode, channelId: channel.id)
        applyFolderFilter(folderId: card.id)
    }

    private func popFolderOneLevel() {
        var stack = activeFolderStack
        guard !stack.isEmpty else { return }
        stack.removeLast()
        cacheStore.setFolderStack(stack, mode: mode, channelId: channel.id)
        applyFolderFilter(folderId: stack.last?.id ?? "")
    }

    private func applyFolderFilter(folderId: String) {
        let targetChannelId = channel.id
        Task {
            await cacheStore.setFilter(
                mode: mode,
                channelId: targetChannelId,
                filterKey: "folder",
                value: folderId,
                client: client
            )
        }
    }

    @ViewBuilder
    private func feedBody(channel: ChannelTab) -> some View {
        let state = feedState
        if state.isLoading && state.page == nil {
            centeredLoading("正在加载 \(channel.title)…")
        } else if let err = state.error, state.page == nil {
            centeredError(err) {
                Task { await cacheStore.refreshFeed(mode: mode, channelId: channel.id, client: client) }
            }
        } else if let page = state.page {
            let visibleShelves = page.shelves.filter { !$0.items.isEmpty }
            let flattenedItems = page.items.isEmpty ? visibleShelves.flatMap(\.items) : page.items
            let shouldRenderShelves = !visibleShelves.isEmpty
                && channel.kind != "grid"
                && channel.kind != "short_feed"
                && channel.kind != "live"
            let isDramaFeed = mode.isHongguoDramaFeed(channelId: channel.id)
            let isShortChannel = isDramaFeed || showShortFeedBanner || channel.kind == "short_feed"
            let launchableShortItems = isDramaFeed
                ? FeedCacheStore.hongguoDramaCards(flattenedItems)
                : (isShortChannel ? FeedCacheStore.filterShortFeedCards(flattenedItems) : [])

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let refreshError = state.error {
                        compactRefreshErrorBanner(refreshError, channel: channel)
                            .padding(.horizontal, 14)
                    }

                    if isShortChannel && !launchableShortItems.isEmpty {
                        shortFeedLaunchBanner(items: launchableShortItems, isDramaFeed: isDramaFeed)
                            .padding(.horizontal, 14)
                    }

                    if !page.filters.isEmpty {
                        filterGroupsSection(groups: page.filters, currentFilter: state.filter, channelId: channel.id)
                    }

                    if mode == .hongguo && channel.id == "track" && state.filter["track"] == "reservations" && !flattenedItems.isEmpty {
                        Text("长按卡片可移除「已上线」或取消预约")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                            .padding(.horizontal, 14)
                    }

                    if shouldRenderShelves {
                        if let hero = page.hero {
                            heroCardBanner(hero: hero, contextList: flattenedItems.isEmpty ? [hero] : flattenedItems)
                                .padding(.horizontal, 14)
                        }

                        ForEach(Array(visibleShelves.enumerated()), id: \.element.id) { idx, shelf in
                            shelfRow(shelf: shelf, channel: channel)
                                .onAppear {
                                    if page.items.isEmpty,
                                       page.hasMore,
                                       !state.isLoadingMore,
                                       state.loadMoreError == nil,
                                       idx >= max(0, visibleShelves.count - 2) {
                                        Task {
                                            await cacheStore.loadMore(mode: mode, channelId: channel.id, client: client)
                                        }
                                    }
                                }
                        }

                        if !page.items.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("全部内容")
                                    .font(.headline)
                                    .foregroundStyle(DuoTheme.textPrimary)
                                    .padding(.horizontal, 14)
                                adaptiveItemsGrid(
                                    items: page.items,
                                    channel: channel,
                                    hasMore: page.hasMore,
                                    isLoadingMore: state.isLoadingMore,
                                    loadMoreError: state.loadMoreError
                                )
                            }
                        } else {
                            loadMoreFooter(
                                hasMore: page.hasMore,
                                isLoadingMore: state.isLoadingMore,
                                loadMoreError: state.loadMoreError,
                                hasContent: !visibleShelves.isEmpty,
                                channel: channel
                            )
                            .frame(maxWidth: .infinity)
                        }
                    } else if flattenedItems.isEmpty {
                        emptyFeedState(channel: channel)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                        if page.hasMore {
                            loadMoreFooter(
                                hasMore: true, isLoadingMore: state.isLoadingMore,
                                loadMoreError: state.loadMoreError, hasContent: false, channel: channel
                            )
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        adaptiveItemsGrid(
                            items: flattenedItems,
                            channel: channel,
                            hasMore: page.hasMore,
                            isLoadingMore: state.isLoadingMore,
                            loadMoreError: state.loadMoreError
                        )
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .refreshable {
                if mode == .hongguo && channel.id == "track" {
                    try? await client.syncHongguo()
                    onHistoryChanged?()
                }
                await cacheStore.refreshFeed(mode: mode, channelId: channel.id, client: client)
            }
            // 空页或全重复页只推进游标时，保留手动加载入口，避免自动请求循环。
            .task(id: isDramaFeed ? taskKey : "\(taskKey)|\(flattenedItems.count)") {
                // 刷剧首屏没有可播内容时只自动补一页，避免连续空页触发无限请求。
                if isDramaFeed && !launchableShortItems.isEmpty { return }
                if page.hasMore && !page.nextCursor.isEmpty && flattenedItems.count < 6 && !state.isLoadingMore && state.loadMoreError == nil {
                    await cacheStore.loadMore(mode: mode, channelId: channel.id, client: client)
                }
            }
        } else {
            centeredLoading("正在加载 \(channel.title)…")
        }
    }

    private func compactRefreshErrorBanner(_ error: ErrorDetail, channel: ChannelTab) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.warning)
                Text(error.message)
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                if error.action == .login {
                    Button("前往登录") {
                        onOpenLogin(mode)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if error.action == .proxy || error.action == .companion {
                    Button(error.action == .proxy ? "配置代理" : "配对伴侣") {
                        onOpenSettings()
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if error.code == "need_source", let onOpenSources {
                    Button("片源管理", action: onOpenSources)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                Button("重试") {
                    Task { await cacheStore.refreshFeed(mode: mode, channelId: channel.id, client: client) }
                }
                .buttonStyle(DuoPillButtonStyle(active: error.action == .none || error.action == .retry, accent: accent))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.warning.opacity(0.38), lineWidth: 1)
                )
        )
    }

    private func shortFeedLaunchBanner(items: [MediaCard], isDramaFeed: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "play.rectangle.on.rectangle.fill")
                        .foregroundStyle(accent)
                    Text(isDramaFeed ? "刷剧" : "沉浸短视频流")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)
                }
                Text(isDramaFeed ? "上下滑换剧，点选集追看本剧" : "已就绪 \(items.count) 条 · 上下滑切全屏播放")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button {
                guard !items.isEmpty else { return }
                if let onLaunchShortFeed {
                    onLaunchShortFeed(items, 0)
                } else if let first = items.first {
                    onOpenCard(first, items)
                }
            } label: {
                Label(isDramaFeed ? "开始刷剧" : "沉浸刷", systemImage: "flame.fill")
            }
            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DuoTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(accent.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func heroCardBanner(hero: MediaCard, contextList: [MediaCard]) -> some View {
        let heroHeight: CGFloat = {
            if metrics.isCompactLandscape {
                let baseHeight = metrics.contentSize.height > 0 ? metrics.contentSize.height : metrics.containerSize.height
                return min(185, max(120, baseHeight * 0.42))
            }
            return metrics.supportsSideBySide ? 220 : 185
        }()

        return Button {
            handleCardTap(hero, context: contextList)
        } label: {
            ZStack(alignment: .bottomLeading) {
                Color.clear
                    .frame(height: heroHeight)
                    .overlay {
                        CoverAsyncImage(urlString: hero.cover, source: hero.source, loader: imageLoader, contentMode: .fill)
                    }
                    .overlay {
                        LinearGradient(
                            colors: [Color.black.opacity(0.05), Color.black.opacity(0.84)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .clipped()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if !hero.badge.isEmpty {
                            Text(hero.badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DuoTheme.onAccentColor(for: hero.source, modeInfos: [modeInfo]))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(accent))
                        }
                        if !hero.score.isEmpty {
                            Text("★ \(hero.score)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(DuoTheme.ratingGold)
                        }
                    }
                    Text(hero.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    let sub = [hero.author, hero.subtitle].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(16)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func filterGroupsSection(groups: [FilterGroup], currentFilter: [String: String], channelId: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(groups) { group in
                if !group.options.isEmpty {
                    HStack(alignment: .center, spacing: 8) {
                        Text(group.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .frame(minWidth: 42, alignment: .leading)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(group.options.enumerated()), id: \.offset) { _, option in
                                    let selectedValue = currentFilter[group.key] ?? group.options.first?.value ?? ""
                                    let isSelected = selectedValue == option.value
                                    Button(option.label) {
                                        if group.key != "folder" && !activeFolderStack.isEmpty {
                                            cacheStore.setFolderStack([], mode: mode, channelId: channelId)
                                        }
                                        Task {
                                            await cacheStore.setFilter(
                                                mode: mode,
                                                channelId: channelId,
                                                filterKey: group.key,
                                                value: option.value,
                                                client: client
                                            )
                                        }
                                    }
                                    .buttonStyle(DuoPillButtonStyle(active: isSelected, accent: accent, compact: true))
                                }
                            }
                            .padding(.trailing, 14)
                        }
                    }
                    .padding(.leading, 14)
                }
            }
        }
    }

    private func shelfRow(shelf: Shelf, channel: ChannelTab) -> some View {
        let allVerticalNonLive = !shelf.items.isEmpty && shelf.items.allSatisfy { $0.isVertical && !$0.isLive }
        let shelfAspect: String = {
            if modeInfo.isVertical && shelf.aspect == "16:9" && allVerticalNonLive {
                return shelf.items.first.map { browseCardAspect(for: $0) } ?? "9:16"
            }
            if !shelf.aspect.isEmpty {
                return shelf.aspect
            }
            return shelf.items.first.map { browseCardAspect(for: $0) } ?? "16:9"
        }()
        let entries = stableCardEntries(shelf.items)
        let sKey = cacheStore.shelfKey(mode: mode, channelId: channel.id, shelfId: shelf.id)
        let isShelfLoading = cacheStore.loadingShelfKeys.contains(sKey)
        let shelfError = cacheStore.shelfErrors[sKey]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(shelf.title)
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Spacer()
                Text("\(shelf.items.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DuoTheme.textTertiary)
                if shelf.hasMore && !shelf.cursor.isEmpty {
                    if isShelfLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(accent)
                    } else {
                        Button("更多") {
                            Task {
                                await cacheStore.loadMoreShelf(
                                    mode: mode,
                                    channelId: channel.id,
                                    shelfId: shelf.id,
                                    client: client
                                )
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(entries) { entry in
                        let tileAspect: String = {
                            if entry.card.isLive || !entry.card.isVertical {
                                return browseCardAspect(for: entry.card)
                            }
                            return shelfAspect
                        }()
                        let tileIsPortrait = tileAspect == "2:3" || tileAspect == "3:4" || tileAspect == "9:16"
                        let tileWidth: CGFloat = tileIsPortrait
                            ? (metrics.supportsSideBySide ? 148 : 126)
                            : (metrics.supportsSideBySide ? 248 : 204)

                        MediaCardTile(
                            card: entry.card,
                            aspect: tileAspect,
                            accent: accent,
                            imageLoader: imageLoader,
                            fixedWidth: tileWidth,
                            onAccentColor: DuoTheme.onAccentColor(for: entry.card.source, modeInfos: [modeInfo])
                        ) {
                            handleCardTap(entry.card, context: shelf.items)
                        }
                    }

                    if shelf.hasMore && !shelf.cursor.isEmpty {
                        Button {
                            Task {
                                await cacheStore.loadMoreShelf(
                                    mode: mode,
                                    channelId: channel.id,
                                    shelfId: shelf.id,
                                    client: client
                                )
                            }
                        } label: {
                            VStack(spacing: 8) {
                                if isShelfLoading {
                                    ProgressView().tint(accent)
                                    Text("加载中…")
                                        .font(.caption)
                                        .foregroundStyle(DuoTheme.textSecondary)
                                } else if let shelfError {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.callout)
                                        .foregroundStyle(DuoTheme.warning)
                                    Text(shelfError.message)
                                        .font(.caption2)
                                        .foregroundStyle(DuoTheme.textSecondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                    Text("重试")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(accent)
                                } else {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(accent)
                                    Text("加载更多")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(DuoTheme.textPrimary)
                                }
                            }
                            .padding(12)
                            .frame(width: 108, height: 148)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(DuoTheme.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(DuoTheme.stroke, lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isShelfLoading)
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private func deleteHongguoReservation(_ card: MediaCard) async {
        guard card.isHongguoReservation else { return }
        let key = card.uniqueKey
        guard !deletingKeys.contains(key) else { return }
        deletingKeys.insert(key)
        defer { deletingKeys.remove(key) }

        let itemId = card.hongguoSubscribeItemId
        let online = card.hongguoReservationOnline
        do {
            try await client.deleteHongguoReservation(itemId: itemId, seriesId: card.id, online: online)
            cacheStore.removeItems(
                mode: .hongguo,
                channelId: "track",
                requiredFilter: (key: "track", value: "reservations")
            ) { candidate in
                candidate.id == card.id || (!itemId.isEmpty && candidate.hongguoSubscribeItemId == itemId)
            }
            onToast?(online ? "已从「已上线」移除「\(card.title)」" : "已取消预约「\(card.title)」")
        } catch {
            onToast?(browseErrorDetail(from: error).message)
        }
    }

    private func deleteHongguoRecentHistory(_ card: MediaCard) async {
        let key = card.uniqueKey
        guard !deletingKeys.contains(key) else { return }
        deletingKeys.insert(key)
        defer { deletingKeys.remove(key) }

        do {
            try await client.deleteHistory(source: card.source, id: card.id)
            cacheStore.removeItems(
                mode: .hongguo,
                channelId: "track",
                requiredFilter: (key: "track", value: "recent")
            ) { candidate in
                candidate.id == card.id
            }
            onHistoryChanged?()
            onToast?("已删除「\(card.title)」")
        } catch {
            onToast?(browseErrorDetail(from: error).message)
        }
    }

    @MainActor
    private func dislikeDouyinCard(_ card: MediaCard, handler: @escaping (MediaCard) async -> Bool) async {
        guard Self.canDislikeCard(card, mode: mode, channelId: channel.id) else { return }
        let key = card.uniqueKey
        guard !deletingKeys.contains(key) else { return }
        deletingKeys.insert(key)
        defer { deletingKeys.remove(key) }
        _ = await handler(card)
    }

    private func adaptiveItemsGrid(
        items: [MediaCard],
        channel: ChannelTab,
        hasMore: Bool,
        isLoadingMore: Bool,
        loadMoreError: ErrorDetail?
    ) -> some View {
        let isDouyinPicks = mode == .douyin && channel.id == "picks"
        let isHongguoRecent = mode == .hongguo && channel.id == "track" && feedState.filter["track"] == "recent"
        let verticalCount = items.filter { $0.isVertical && !$0.isLive }.count
        let predominantlyVertical = !isDouyinPicks && !items.isEmpty && verticalCount * 2 >= items.count
        let gridAspect: String = {
            if isDouyinPicks {
                return "16:9"
            }
            if channel.kind == "live" {
                if let first = items.first, !first.aspect.isEmpty {
                    return first.aspect
                }
                return "16:9"
            }
            if !items.isEmpty && items.allSatisfy({ $0.aspect == "16:9" }) {
                return "16:9"
            }
            if predominantlyVertical {
                if let firstV = items.first(where: { $0.isVertical && !$0.isLive }) {
                    return browseCardAspect(for: firstV)
                }
                return "9:16"
            }
            if let first = items.first {
                return browseCardAspect(for: first)
            }
            return "16:9"
        }()

        let columnsCount = metrics.gridColumns(forAspect: gridAspect)
        let entries = stableCardEntries(items)

        return VStack(spacing: 16) {
            FeedCardGrid(entries: entries, count: columnsCount, waterfall: modeInfo.layout == "waterfall") { entry in
                let tileAspect = isDouyinPicks ? "16:9" : browseCardAspect(for: entry.card)
                let showReservationMenu = entry.card.isHongguoReservation
                let showRecentDeleteMenu = isHongguoRecent && entry.card.source == .hongguo
                let showDouyinDislikeMenu = onDislikeDouyinCard != nil
                    && Self.canDislikeCard(entry.card, mode: mode, channelId: channel.id)
                let isDeleting = deletingKeys.contains(entry.card.uniqueKey)
                let tile = MediaCardTile(
                    card: entry.card,
                    aspect: tileAspect,
                    accent: accent,
                    imageLoader: imageLoader,
                    onAccentColor: DuoTheme.onAccentColor(for: entry.card.source, modeInfos: [modeInfo])
                ) {
                    handleCardTap(entry.card, context: items)
                }
                Group {
                    if showReservationMenu || showRecentDeleteMenu || showDouyinDislikeMenu {
                        tile.contextMenu {
                            if showReservationMenu {
                                if !entry.card.isReservationOnly {
                                    Button {
                                        handleCardTap(entry.card, context: items)
                                    } label: {
                                        Label("查看详情", systemImage: "play.rectangle")
                                    }
                                }
                                Button(role: .destructive) {
                                    Task { await deleteHongguoReservation(entry.card) }
                                } label: {
                                    Label(
                                        entry.card.hongguoReservationOnline ? "从「已上线」移除" : "取消预约",
                                        systemImage: "trash"
                                    )
                                }
                                .disabled(isDeleting)
                            } else if showRecentDeleteMenu {
                                Button {
                                    handleCardTap(entry.card, context: items)
                                } label: {
                                    Label("继续观看", systemImage: "play.fill")
                                }
                                Button(role: .destructive) {
                                    Task { await deleteHongguoRecentHistory(entry.card) }
                                } label: {
                                    Label("删除观看记录", systemImage: "trash")
                                }
                                .disabled(isDeleting)
                            } else if showDouyinDislikeMenu, let onDislikeDouyinCard {
                                Button(role: .destructive) {
                                    Task { await dislikeDouyinCard(entry.card, handler: onDislikeDouyinCard) }
                                } label: {
                                    Label("不感兴趣", systemImage: "hand.thumbsdown")
                                }
                                .disabled(isDeleting)
                            }
                        }
                    } else {
                        tile
                    }
                }
                .onAppear {
                    // 刷剧播放器和下层网格共用游标，首屏补页交给播放器。
                    guard !mode.isHongguoDramaFeed(channelId: channel.id) else { return }
                    if hasMore && loadMoreError == nil && !isLoadingMore && entry.index >= max(0, items.count - 4) {
                        Task {
                            await cacheStore.loadMore(mode: mode, channelId: channel.id, client: client)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)

            loadMoreFooter(
                hasMore: hasMore,
                isLoadingMore: isLoadingMore,
                loadMoreError: loadMoreError,
                hasContent: !items.isEmpty,
                channel: channel
            )
        }
    }

    @ViewBuilder
    private func loadMoreFooter(
        hasMore: Bool,
        isLoadingMore: Bool,
        loadMoreError: ErrorDetail?,
        hasContent: Bool,
        channel: ChannelTab
    ) -> some View {
        if isLoadingMore {
            HStack(spacing: 8) {
                ProgressView()
                    .tint(accent)
                Text("加载更多…")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .padding(.vertical, 8)
        } else if let err = loadMoreError {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.warning)
                    Text(err.message)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 8) {
                    if err.code == "cursor_expired" {
                        Button("刷新列表") {
                            Task { await cacheStore.refreshFeed(mode: mode, channelId: channel.id, client: client) }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                    } else {
                        if err.action == .login {
                            Button("前往登录") {
                                onOpenLogin(mode)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                        }
                        if err.action == .proxy || err.action == .companion {
                            Button(err.action == .proxy ? "配置代理" : "配对伴侣") {
                                onOpenSettings()
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                        }
                        Button("重试加载") {
                            Task { await cacheStore.loadMore(mode: mode, channelId: channel.id, client: client) }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DuoTheme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(DuoTheme.warning.opacity(0.35), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 14)
        } else if hasMore {
            Button(mode.isHongguoDramaFeed(channelId: channel.id) ? "加载更多短剧" : "加载更多") {
                Task { await cacheStore.loadMore(mode: mode, channelId: channel.id, client: client) }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
        } else if !hasMore && hasContent {
            Text("已经到底啦")
                .font(.caption)
                .foregroundStyle(DuoTheme.textTertiary)
                .padding(.vertical, 6)
        }
    }

    public static func emptyFeedStateInfo(
        mode: CoreMode,
        channelId: String,
        filter: [String: String],
        signedIn: Bool
    ) -> (message: String, showFanqieLoginAction: Bool) {
        if mode == .live && channelId == "live" {
            return ("关注的主播暂未开播", false)
        }
        if mode == .live && channelId == "all" {
            return ("还没有关注主播", false)
        }
        if mode == .fanqie && channelId == "shelf" {
            let isComic = filter["kind"] == "comic"
            if isComic && !signedIn {
                return ("还没有同步番茄漫剧收藏。登录番茄小说账号可同步云端漫剧收藏。", true)
            }
            if isComic {
                return ("暂无番茄漫剧收藏", false)
            }
            if !signedIn {
                return ("书架还是空的。登录番茄小说账号可同步云端书架与阅读进度。", true)
            }
        }
        if mode == .bili && channelId == "dynamic" {
            let msg = filter["type"] == "video" ? "暂无关注 UP 主的新视频" : "暂无关注 UP 主的新动态"
            return (msg, false)
        }
        if mode == .douyin && channelId == "mine" {
            let tab = (filter["tab"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let msg: String
            switch tab {
            case "", "following": msg = "还没有关注的创作者"
            case "likes": msg = "还没有喜欢的视频"
            case "collect": msg = "还没有收藏的视频"
            case "mix": msg = "还没有收藏的合集"
            case "watch_later": msg = "稍后再看还是空的"
            case "public_posts": msg = "没有标记为公开的作品"
            case "posts": msg = "还没有发布作品"
            default: msg = "这里还没有内容"
            }
            return (msg, false)
        }
        return ("这里还没有内容", false)
    }

    @ViewBuilder
    private func emptyFeedState(channel: ChannelTab) -> some View {
        let info = Self.emptyFeedStateInfo(
            mode: mode,
            channelId: channel.id,
            filter: feedState.filter,
            signedIn: modeInfo.signedIn
        )
        VStack(spacing: 12) {
            Image(systemName: ModeGroup.symbolName(for: mode))
                .font(.largeTitle)
                .foregroundStyle(DuoTheme.textTertiary)
            Text(info.message)
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            if mode == .live, !["rec_bili", "rec_dy"].contains(channel.id), let onAddLiveRoom {
                Button("添加主播", action: onAddLiveRoom)
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
            }
            if info.showFanqieLoginAction {
                Button("前往登录") {
                    onOpenLogin(.fanqie)
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
            } else {
                Button("重新加载") {
                    Task { await cacheStore.refreshFeed(mode: mode, channelId: channel.id, client: client) }
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
            }
        }
    }

    private func centeredLoading(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(accent)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func centeredError(_ error: ErrorDetail, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            DuoErrorBanner(
                message: error.message,
                action: error.action,
                accent: accent,
                onRetry: retry,
                onOpenLogin: { onOpenLogin(mode) },
                onOpenSettings: onOpenSettings
            )
            if error.code == "need_source", let onOpenSources {
                Button("前往片源管理", action: onOpenSources)
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
