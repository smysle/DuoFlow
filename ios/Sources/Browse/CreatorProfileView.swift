import SwiftUI

/// Native creator profile screen showing author metadata, live-room shortcut, follow toggle,
/// and paginated works grid backed by `FeedCacheStore` (`GET /api/v1/modes/{source}/feed?channel=author:{authorId}`).
public struct CreatorProfileView: View {
    private static let splitRatio: CGFloat = 0.42

    private let card: MediaCard
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    @ObservedObject private var postureStore: DuoPostureStore
    @ObservedObject private var cacheStore: FeedCacheStore
    private let modeInfos: [ModeInfo]
    private let oledBlack: Bool
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    private let onToast: ((String) -> Void)?
    private let onDidFollowChanged: ((CoreMode) -> Void)?
    private let onClose: () -> Void

    @State private var optimisticFollowed: (authorId: String, value: Bool)?
    @State private var isFollowBusy: Bool = false

    public init(
        card: MediaCard,
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        postureStore: DuoPostureStore,
        cacheStore: FeedCacheStore,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onDidFollowChanged: ((CoreMode) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.card = card
        self.client = client
        self.imageLoader = imageLoader
        _postureStore = ObservedObject(wrappedValue: postureStore)
        _cacheStore = ObservedObject(wrappedValue: cacheStore)
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
        self.onDidFollowChanged = onDidFollowChanged
        self.onClose = onClose
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var splitGeometry: DuoSplitGeometry {
        DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: Self.splitRatio
        )
    }

    private var showsTwoPanes: Bool {
        splitGeometry.showsSecondary
    }

    private var accent: Color {
        DuoTheme.accentColor(for: card.source, modeInfos: modeInfos)
    }

    private var onAccent: Color {
        DuoTheme.onAccentColor(for: card.source, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var authorId: String {
        card.creatorAuthorId
    }

    private var channelId: String {
        card.creatorChannelId
    }

    private var feedState: CachedFeedState {
        guard !authorId.isEmpty else { return CachedFeedState() }
        return cacheStore.feedState(mode: card.source, channelId: channelId)
    }

    private var page: FeedPage? {
        feedState.page
    }

    private var hero: MediaCard? {
        page?.hero
    }

    private var liveCard: MediaCard? {
        page?.shelves.first(where: { $0.id == "live" })?.items.first
    }

    private var items: [MediaCard] {
        page?.items ?? []
    }

    private var displayName: String {
        Self.resolveDisplayName(heroTitle: hero?.title, cardTitle: card.title, cardAuthor: card.author)
    }

    private var avatarURL: String {
        if let cover = hero?.cover.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
            return cover
        }
        return card.cover.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var identityLine: String {
        let source = hero ?? card
        let handle = source.extra["handle"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let place = source.extra["place"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var parts: [String] = []
        if !handle.isEmpty {
            parts.append(card.source == .douyin ? "抖音号 \(handle)" : handle)
        }
        if !place.isEmpty {
            parts.append("IP属地：\(place)")
        }
        return parts.joined(separator: " · ")
    }

    private var statLine: String {
        let source = hero ?? card
        let followers = source.extra["followers"]?.intValue ?? 0
        let liked = source.extra["liked"]?.intValue ?? 0
        let works = source.extra["works"]?.intValue ?? 0
        let formatted = Self.formatStats(followers: followers, liked: liked, works: works)
        return formatted.isEmpty ? card.subtitle : formatted
    }

    private var signatureText: String {
        let source = hero ?? card
        return source.extra["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var canFollow: Bool {
        let source = hero ?? card
        return source.extra["canFollow"]?.boolValue == true && !authorId.isEmpty
    }

    private var isFollowed: Bool {
        if let hero {
            return hero.extra["followed"]?.boolValue == true
        }
        if let optimisticFollowed, optimisticFollowed.authorId == authorId {
            return optimisticFollowed.value
        }
        return card.extra["followed"]?.boolValue == true
    }

    public static func resolveDisplayName(heroTitle: String?, cardTitle: String, cardAuthor: String) -> String {
        for candidate in [heroTitle, cardTitle, cardAuthor] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return "创作者"
    }

    public static func resolveGridAspect(for items: [MediaCard], fallbackSource: CoreMode) -> String {
        let verticalCount = items.filter { $0.isVertical && !$0.isLive }.count
        let predominantlyVertical = !items.isEmpty && verticalCount * 2 >= items.count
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
        return fallbackSource.isShortFeedDefault ? "9:16" : "16:9"
    }

    public static func formatCompactCount(_ value: Int) -> String {
        guard value > 0 else { return "" }
        return DuoFormatters.count(Int64(value))
    }

    public static func formatStats(followers: Int, liked: Int, works: Int) -> String {
        var parts: [String] = []
        if followers > 0 {
            parts.append("\(formatCompactCount(followers)) 粉丝")
        }
        if liked > 0 {
            parts.append("\(formatCompactCount(liked)) 获赞")
        }
        if works > 0 {
            parts.append("\(works) 作品")
        }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        ZStack(alignment: .top) {
            canvasBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                topNavigationBar

                DuoSplitContainer(metrics: metrics, splitRatio: Self.splitRatio) {
                    primaryPane
                } secondary: {
                    secondaryPane
                }
            }
        }
        .duoEdgeSwipeBack(onDismiss: onClose)
        .environment(\.colorScheme, .dark)
        .task(id: cacheStore.feedInvalidationToken(for: card.source, channelId: channelId)) {
            guard !authorId.isEmpty else { return }
            await cacheStore.ensureFeed(mode: card.source, channelId: channelId, client: client)
        }
        // 游标推进但没有新增作品时，交给用户手动继续，避免连续空页无限补页。
        .task(id: "\(card.source.id)::\(authorId)::\(items.count):\(page?.hasMore ?? false)") {
            guard !authorId.isEmpty,
                  let page,
                  items.count < 6,
                  page.hasMore,
                  !page.nextCursor.isEmpty,
                  !feedState.isLoading,
                  !feedState.isLoadingMore,
                  feedState.loadMoreError == nil else {
                return
            }
            await cacheStore.loadMore(mode: card.source, channelId: channelId, client: client)
        }
    }

    // MARK: - Adaptive Panes

    private var primaryPane: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 18) {
                creatorHeaderCard
                    .padding(.horizontal, 14)

                if !showsTwoPanes {
                    worksContentSection
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
        .refreshable {
            await refreshCreatorFeed()
        }
    }

    private var secondaryPane: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 18) {
                worksContentSection
            }
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
        .background(DuoTheme.surface.opacity(0.42))
        .refreshable {
            await refreshCreatorFeed()
        }
    }

    @ViewBuilder
    private var worksContentSection: some View {
        let state = feedState
        if authorId.isEmpty {
            DuoErrorBanner(
                message: "缺少创作者 ID",
                action: .none,
                accent: accent
            )
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.top, 12)
        } else if let page = state.page {
            let hasMore = page.hasMore && !page.nextCursor.isEmpty

            if let refreshError = state.error {
                compactRefreshErrorBanner(refreshError)
                    .padding(.horizontal, 14)
            }

            if items.isEmpty {
                if hasMore {
                    if state.loadMoreError != nil {
                        loadMoreFooter(
                            hasMore: hasMore,
                            isLoadingMore: state.isLoadingMore,
                            loadMoreError: state.loadMoreError,
                            hasContent: false
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                    } else if state.isLoadingMore || state.isLoading {
                        loadingWorksState("正在加载创作者作品…")
                    } else {
                        VStack(spacing: 12) {
                            Text("本页暂无可播放的视频作品")
                                .font(.subheadline)
                                .foregroundStyle(DuoTheme.textSecondary)
                            Button("加载更多作品") {
                                Task { await loadMoreCreatorWorks() }
                            }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 36)
                    }
                } else if state.isLoading {
                    loadingWorksState("正在加载创作者作品…")
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "film.stack")
                            .font(.largeTitle)
                            .foregroundStyle(DuoTheme.textTertiary)
                        Text("该用户暂无可播放的视频作品")
                            .font(.subheadline)
                            .foregroundStyle(DuoTheme.textSecondary)
                        Button("重新加载") {
                            Task { await refreshCreatorFeed() }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 36)
                }
            } else {
                worksGrid(
                    hasMore: hasMore,
                    isLoading: state.isLoading,
                    isLoadingMore: state.isLoadingMore,
                    loadMoreError: state.loadMoreError
                )
            }
        } else if let error = state.error {
            DuoErrorBanner(
                message: error.message,
                action: error.action,
                accent: accent,
                onRetry: { Task { await refreshCreatorFeed() } },
                onOpenLogin: onOpenLogin.map { cb in { cb(card.source) } },
                onOpenSettings: onOpenSettings
            )
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 14)
            .padding(.top, 12)
        } else {
            loadingWorksState("正在加载创作者作品…")
        }
    }

    private func loadingWorksState(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().tint(accent)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 36)
    }

    // MARK: - Top Bar & Creator Header

    private var topNavigationBar: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                    Text("返回")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(DuoTheme.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(DuoTheme.surfaceElevated.opacity(0.86))
                        .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                )
                .frame(minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)

            Text(displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DuoTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            DuoPostureBadge(postureStore: postureStore)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(canvasBackground.opacity(0.76).ignoresSafeArea(edges: [.top, .horizontal]))
        .overlay(alignment: .bottom) {
            Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
        }
    }

    private var creatorHeaderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Group {
                    if !avatarURL.isEmpty {
                        CoverAsyncImage(
                            urlString: avatarURL,
                            source: card.source,
                            loader: imageLoader,
                            contentMode: .fill
                        )
                    } else {
                        ZStack {
                            DuoTheme.surfaceElevated
                            Image(systemName: "person.fill")
                                .font(.title2)
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(Circle())
                .overlay(Circle().stroke(DuoTheme.stroke, lineWidth: 1))

                VStack(alignment: .leading, spacing: 4) {
                    Text(displayName)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)

                    if !identityLine.isEmpty {
                        Text(identityLine)
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .lineLimit(1)
                    }

                    if !statLine.isEmpty {
                        Text(statLine)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !signatureText.isEmpty {
                Text(signatureText)
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .lineSpacing(3)
                    .lineLimit(3)
            }

            if liveCard != nil || canFollow {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        if let liveCard {
                            Button {
                                onOpenCard(liveCard, [liveCard])
                            } label: {
                                Label("正在直播 · 进入直播间", systemImage: "dot.radiowaves.left.and.right")
                            }
                            .buttonStyle(DuoSolidButtonStyle(accent: DuoTheme.danger, onAccent: .white))
                        }

                        if canFollow {
                            Button {
                                Task { await toggleFollow() }
                            } label: {
                                Label(
                                    isFollowBusy ? "处理中…" : (isFollowed ? "已关注" : "关注"),
                                    systemImage: isFollowed ? "person.fill.checkmark" : "person.badge.plus"
                                )
                            }
                            .buttonStyle(DuoPillButtonStyle(active: isFollowed, accent: accent))
                            .disabled(isFollowBusy)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(DuoTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
        )
    }

    // MARK: - Refresh Error Banner & Works Grid

    private func compactRefreshErrorBanner(_ error: ErrorDetail) -> some View {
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
                if error.action == .login, let onOpenLogin {
                    Button("前往登录") {
                        onOpenLogin(card.source)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if (error.action == .proxy || error.action == .companion), let onOpenSettings {
                    Button(error.action == .proxy ? "配置代理" : "配对伴侣", action: onOpenSettings)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                Button("重试") {
                    Task { await refreshCreatorFeed() }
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

    private func worksGridColumns(forAspect aspect: String) -> Int {
        guard splitGeometry.mode == .sideBySide,
              let secondaryWidth = splitGeometry.secondaryFrame?.width,
              secondaryWidth > 0 else {
            return metrics.gridColumns(forAspect: aspect)
        }
        let isPortraitCard = (aspect == "2:3" || aspect == "3:4" || aspect == "9:16")
        let targetWidth: CGFloat = isPortraitCard ? 156 : 205
        let raw = Int((secondaryWidth - 24) / targetWidth)
        if isPortraitCard {
            return min(max(raw, 2), 6)
        }
        let minCols = secondaryWidth >= 360 ? 2 : 1
        return min(max(raw, minCols), 4)
    }

    private func worksGrid(
        hasMore: Bool,
        isLoading: Bool,
        isLoadingMore: Bool,
        loadMoreError: ErrorDetail?
    ) -> some View {
        let gridAspect = Self.resolveGridAspect(for: items, fallbackSource: card.source)
        let columnsCount = worksGridColumns(forAspect: gridAspect)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columnsCount)
        let entries = stableCardEntries(items)

        return VStack(spacing: 14) {
            HStack {
                Text("TA 的作品（\(items.count)\(hasMore ? "+" : "")）")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 14)

            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(entries) { entry in
                    MediaCardTile(
                        card: entry.card,
                        aspect: browseCardAspect(for: entry.card),
                        accent: accent,
                        imageLoader: imageLoader,
                        onAccentColor: onAccent
                    ) {
                        onOpenCard(entry.card, items)
                    }
                    .onAppear {
                        if hasMore && loadMoreError == nil && !isLoading && !isLoadingMore && entry.index >= max(0, items.count - 4) {
                            Task { await loadMoreCreatorWorks() }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)

            loadMoreFooter(
                hasMore: hasMore,
                isLoadingMore: isLoadingMore,
                loadMoreError: loadMoreError,
                hasContent: !items.isEmpty
            )
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func loadMoreFooter(
        hasMore: Bool,
        isLoadingMore: Bool,
        loadMoreError: ErrorDetail?,
        hasContent: Bool
    ) -> some View {
        if isLoadingMore {
            HStack(spacing: 8) {
                ProgressView().tint(accent)
                Text("加载更多作品…")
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
                            Task { await refreshCreatorFeed() }
                        }
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                    } else {
                        if err.action == .login, let onOpenLogin {
                            Button("前往登录") {
                                onOpenLogin(card.source)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                        }
                        if (err.action == .proxy || err.action == .companion), let onOpenSettings {
                            Button(err.action == .proxy ? "配置代理" : "配对伴侣", action: onOpenSettings)
                                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                        }
                        Button("重试加载") {
                            Task { await loadMoreCreatorWorks() }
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
            Button("加载更多作品") {
                Task { await loadMoreCreatorWorks() }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
            .padding(.vertical, 6)
        } else if hasContent {
            Text("已经到底啦")
                .font(.caption)
                .foregroundStyle(DuoTheme.textTertiary)
                .padding(.vertical, 6)
        }
    }

    // MARK: - Actions

    private func refreshCreatorFeed() async {
        guard !authorId.isEmpty else { return }
        await cacheStore.refreshFeed(mode: card.source, channelId: channelId, client: client)
    }

    private func loadMoreCreatorWorks() async {
        guard !authorId.isEmpty else { return }
        await cacheStore.loadMore(mode: card.source, channelId: channelId, client: client)
    }

    private func toggleFollow() async {
        let targetAuthorId = authorId
        guard !isFollowBusy, !targetAuthorId.isEmpty else { return }
        isFollowBusy = true
        defer { isFollowBusy = false }
        let targetOn = !isFollowed
        let targetSource = card.source
        let targetName = displayName
        do {
            let result = try await client.interact(
                InteractRequest(
                    source: targetSource,
                    id: "user:\(targetAuthorId)",
                    action: .follow,
                    on: targetOn,
                    authorId: targetAuthorId
                )
            )
            guard targetAuthorId == authorId else { return }
            if hero == nil {
                optimisticFollowed = (targetAuthorId, result.followed)
            } else {
                optimisticFollowed = nil
            }
            cacheStore.updateHeroExtra(
                mode: targetSource,
                channelId: channelId,
                key: "followed",
                value: .bool(result.followed)
            )
            onDidFollowChanged?(targetSource)
            onToast?(result.followed ? "已关注 \(targetName)" : "已取消关注")
        } catch {
            guard !isCancellationError(error), targetAuthorId == authorId else { return }
            let err = browseErrorDetail(from: error)
            onToast?(err.message)
        }
    }
}
