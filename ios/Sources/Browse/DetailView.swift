import SwiftUI

public struct DetailEpisodeGroup: Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let episodes: [Episode]

    public init(id: String, label: String, episodes: [Episode]) {
        self.id = id
        self.label = label
        self.episodes = episodes
    }
}

public struct DetailEpisodeGroupDescriptor: Equatable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let startIndex: Int
    public let endIndex: Int

    public init(id: String, label: String, startIndex: Int, endIndex: Int) {
        self.id = id
        self.label = label
        self.startIndex = startIndex
        self.endIndex = endIndex
    }
}

public struct DetailView: View {
    public static let episodesPerChunk = 30

    /// Lightweight range descriptors for episode chunk pills so `DetailView` avoids copying
    /// and reversing thousands of unselected episodes on every `body` pass.
    public static func episodeGroupDescriptors(
        count episodeCount: Int,
        reversed: Bool,
        perGroup: Int = episodesPerChunk
    ) -> [DetailEpisodeGroupDescriptor] {
        guard episodeCount > 0, perGroup > 0 else { return [] }
        let groupCount = (episodeCount + perGroup - 1) / perGroup
        return (0..<groupCount).map { groupOffset in
            let origGroup = reversed ? (groupCount - 1 - groupOffset) : groupOffset
            let start = origGroup * perGroup
            let end = min(episodeCount - 1, start + perGroup - 1)
            if reversed {
                return DetailEpisodeGroupDescriptor(
                    id: "rev-\(origGroup)",
                    label: "\(end + 1)-\(start + 1)",
                    startIndex: start,
                    endIndex: end
                )
            } else {
                return DetailEpisodeGroupDescriptor(
                    id: "asc-\(origGroup)",
                    label: "\(start + 1)-\(end + 1)",
                    startIndex: start,
                    endIndex: end
                )
            }
        }
    }

    /// Slices and optionally reverses only the requested chunk `groupOffset` while keeping
    /// every `Episode.index` and `Episode.id` untouched.
    public static func episodeSlice(
        episodes: [Episode],
        groupOffset: Int,
        reversed: Bool,
        perGroup: Int = episodesPerChunk
    ) -> [Episode] {
        guard !episodes.isEmpty, perGroup > 0 else { return [] }
        let groupCount = (episodes.count + perGroup - 1) / perGroup
        guard groupOffset >= 0, groupOffset < groupCount else { return [] }
        let origGroup = reversed ? (groupCount - 1 - groupOffset) : groupOffset
        let start = origGroup * perGroup
        let end = min(episodes.count - 1, start + perGroup - 1)
        let slice = Array(episodes[start...end])
        return reversed ? slice.reversed() : slice
    }

    /// Splits `episodes` into range buckets of `perGroup`. When `reversed` is true, both the bucket
    /// order and the episodes inside each bucket are reversed while keeping every `Episode.index`
    /// and `Episode.id` untouched (aligned with upstream `DetailScreen.kt` `#559`).
    public static func buildEpisodeGroups(
        episodes: [Episode],
        reversed: Bool,
        perGroup: Int = episodesPerChunk
    ) -> [DetailEpisodeGroup] {
        episodeGroupDescriptors(count: episodes.count, reversed: reversed, perGroup: perGroup)
            .enumerated()
            .map { offset, descriptor in
                DetailEpisodeGroup(
                    id: descriptor.id,
                    label: descriptor.label,
                    episodes: episodeSlice(
                        episodes: episodes,
                        groupOffset: offset,
                        reversed: reversed,
                        perGroup: perGroup
                    )
                )
            }
    }

    private let card: MediaCard
    private let client: any CoreClientProtocol
    private let cachedAuth: AuthStatus?
    private let imageLoader: any CoverImageLoaderProtocol
    @ObservedObject private var postureStore: DuoPostureStore
    private let modeInfos: [ModeInfo]
    private let oledBlack: Bool
    public let onPlay: (MediaCard, PlayRequest, Double?) -> Void
    private let onRead: (MediaCard, String) -> Void
    private let onSelectRelated: ((MediaCard) -> Void)?
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    public let onToast: ((String) -> Void)?
    private let onDidMutateCollection: ((CoreMode) -> Void)?
    private let onClose: () -> Void

    @State private var detail: Detail?
    @State private var isLoading: Bool = true
    @State private var error: ErrorDetail?
    @State private var selectedRouteId: String = ""
    @State private var selectedChunk: Int = 0
    @State private var episodesReversed: Bool = false
    @State private var isInteracting: Bool = false
    @State private var synopsisExpanded: Bool = false
    @State private var galleryIndex = 0
    @State private var showingGallery = false
    @State private var loadGeneration: Int = 0
    @State private var lastScrolledChunkKey: String?

    public init(
        card: MediaCard,
        client: any CoreClientProtocol,
        cachedAuth: AuthStatus? = nil,
        imageLoader: any CoverImageLoaderProtocol,
        postureStore: DuoPostureStore,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onPlay: @escaping (MediaCard, PlayRequest, Double?) -> Void,
        onRead: @escaping (MediaCard, String) -> Void,
        onSelectRelated: ((MediaCard) -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onDidMutateCollection: ((CoreMode) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.card = card
        self.client = client
        self.cachedAuth = cachedAuth
        self.imageLoader = imageLoader
        _postureStore = ObservedObject(wrappedValue: postureStore)
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onPlay = onPlay
        self.onRead = onRead
        self.onSelectRelated = onSelectRelated
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
        self.onDidMutateCollection = onDidMutateCollection
        self.onClose = onClose
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var displayCard: MediaCard {
        detail?.card ?? card
    }

    private var accent: Color {
        DuoTheme.accentColor(for: displayCard.source, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var isBook: Bool {
        displayCard.source.isReaderMode
    }

    private var isAudio: Bool {
        displayCard.source.isAudioMode
    }

    private var activeRoute: Route? {
        guard let detail, !detail.isGallery else { return nil }
        return detail.routes.first(where: { $0.id == selectedRouteId }) ?? detail.routes.first
    }

    private var episodes: [Episode] {
        activeRoute?.episodes ?? []
    }

    private var isReservationOnly: Bool {
        displayCard.isReservationOnly || card.isReservationOnly
    }

    private var showsTwoPanes: Bool {
        DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: metrics.containerSize,
            splitRatio: 0.45
        ).showsSecondary
    }

    private static func resolveResumeState(
        detail: Detail,
        episodes: [Episode],
        isBook: Bool
    ) -> (episode: Episode?, canResume: Bool) {
        guard let resumeEp = episodes.first(where: { $0.index == detail.resumeEpisodeIndex }) else {
            return (nil, false)
        }
        let canResume = isBook
            ? (!detail.resumeRouteId.isEmpty || detail.resumeEpisodeIndex > 0)
            : (detail.resumeEpisodeIndex > 0 || detail.resumePositionSec > 0)
        return (resumeEp, canResume)
    }

    private var resumeState: (episode: Episode?, canResume: Bool) {
        guard let detail else { return (nil, false) }
        return Self.resolveResumeState(detail: detail, episodes: episodes, isBook: isBook)
    }

    private var resumeEpisode: Episode? {
        resumeState.episode
    }

    private var canResume: Bool {
        resumeState.canResume
    }

    public var body: some View {
        ZStack(alignment: .top) {
            canvasBackground.ignoresSafeArea()

            cinematicBackdrop

            VStack(spacing: 0) {
                topNavigationBar

                if isLoading && detail == nil {
                    loadingState
                } else if let error, detail == nil {
                    errorState(error)
                } else if let detail {
                    DuoSplitContainer(metrics: metrics, splitRatio: 0.45) {
                        primaryDetailPane(detail: detail)
                    } secondary: {
                        secondaryDetailPane(detail: detail)
                    }
                }
            }
        }
        .duoEdgeSwipeBack(onDismiss: onClose)
        .environment(\.colorScheme, .dark)
        .fullScreenCover(isPresented: $showingGallery) {
            if let images = detail?.postBody?.images {
                gallery(images, fullScreen: true)
                    .background(DuoTheme.oledBackground.ignoresSafeArea())
            }
        }
        .task(id: card.uniqueKey) {
            // 关闭全屏大图时，保留同一篇图文的页码和互动状态。
            if let detail, detail.isGallery, detail.card.uniqueKey == card.uniqueKey { return }
            await loadDetail(for: card)
        }
    }

    // MARK: - Cinematic Top Backdrop & Gradient Scrim

    private var cinematicBackdrop: some View {
        GeometryReader { geo in
            let backdropHeight = min(geo.size.height * 0.62, metrics.supportsSideBySide ? 380 : 310)
            ZStack(alignment: .topTrailing) {
                if !displayCard.cover.isEmpty {
                    CoverAsyncImage(
                        urlString: displayCard.cover,
                        source: displayCard.source,
                        loader: imageLoader,
                        contentMode: .fill
                    )
                    .frame(
                        width: metrics.supportsSideBySide ? geo.size.width * 0.64 : geo.size.width,
                        height: backdropHeight
                    )
                    .clipped()
                    .opacity(0.46)
                }

                LinearGradient(
                    stops: [
                        .init(color: canvasBackground, location: 0.0),
                        .init(color: canvasBackground.opacity(metrics.supportsSideBySide ? 0.72 : 0.34), location: 0.46),
                        .init(color: Color.clear, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: backdropHeight)

                LinearGradient(
                    stops: [
                        .init(color: canvasBackground.opacity(0.24), location: 0.0),
                        .init(color: canvasBackground.opacity(0.76), location: 0.68),
                        .init(color: canvasBackground, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: backdropHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .ignoresSafeArea(edges: [.top, .horizontal])
        .allowsHitTesting(false)
    }

    // MARK: - Top Navigation Bar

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

            Text(displayCard.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DuoTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            DuoPostureBadge(postureStore: postureStore)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(canvasBackground.opacity(0.68).ignoresSafeArea(edges: [.top, .horizontal]))
        .overlay(alignment: .bottom) {
            Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
        }
    }

    // MARK: - Identity-Preserving Adaptive Detail Panes

    private func primaryDetailPane(detail: Detail) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: showsTwoPanes ? 18 : 20) {
                posterHeader(detail: detail, compact: !metrics.supportsSideBySide)
                if !detail.isGallery || detail.canCollect || detail.canFollow {
                    actionButtons(detail: detail)
                }
                metadataDetailsSection(detail: detail)
                if !showsTwoPanes {
                    detailContent(detail: detail)
                }
            }
            .padding(showsTwoPanes ? 18 : 16)
            .padding(.bottom, 28)
        }
    }

    private func secondaryDetailPane(detail: Detail) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                detailContent(detail: detail)

                let showsEpisodes = episodes.count > 1 || (isBook && !episodes.isEmpty)
                if !detail.isGallery && detail.routes.count <= 1 && !showsEpisodes && detail.related.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: ModeGroup.symbolName(for: displayCard.source))
                            .font(.title)
                            .foregroundStyle(DuoTheme.textTertiary)
                        Text("单集内容，点击\(metrics.supportsSideBySide ? "左侧" : "上方")主按钮即可开始\(isBook ? "阅读" : "播放")")
                            .font(.subheadline)
                            .foregroundStyle(DuoTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                }
            }
            .padding(18)
            .padding(.bottom, 28)
        }
        .background(DuoTheme.surface.opacity(0.42))
    }

    @ViewBuilder
    private func detailContent(detail: Detail) -> some View {
        if detail.isGallery {
            if let images = detail.postBody?.images, !images.isEmpty {
                gallery(images, fullScreen: false)
                    .aspectRatio(max(0.75, displayCard.aspectRatioValue), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if !detail.description.isEmpty {
                Text(detail.description)
                    .font(.body)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            routesSection(detail: detail)
            episodesSection(detail: detail)
        }
        relatedSection(detail: detail)
    }

    // 折叠、展开和全屏共用页码。仅保留相邻页的预览，全屏当前页才加载大图。
    private func gallery(_ images: [String], fullScreen: Bool) -> some View {
        TabView(selection: $galleryIndex) {
            ForEach(images.indices, id: \.self) { index in
                ZStack {
                    if fullScreen && index == galleryIndex {
                        DetailPhoto(url: images[index], source: displayCard.source, loader: imageLoader)
                    } else if abs(index - galleryIndex) <= 1 {
                        CoverAsyncImage(urlString: images[index], source: displayCard.source,
                                        loader: imageLoader, contentMode: .fit)
                            .onTapGesture {
                                galleryIndex = index
                                showingGallery = true
                            }
                            .accessibilityLabel("查看第 \(index + 1) 张图片，共 \(images.count) 张")
                            .accessibilityAddTraits(.isButton)
                    }
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .topTrailing) {
            HStack {
                if images.count > 1 {
                    Text("\(galleryIndex + 1) / \(images.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())
                }
                PlayerCircleIconButton(
                    systemName: fullScreen ? "xmark" : "arrow.up.left.and.arrow.down.right",
                    accessibilityLabel: fullScreen ? "关闭大图" : "查看大图"
                ) {
                    showingGallery = !fullScreen
                }
            }
            .padding(8)
        }
    }

    // MARK: - Poster Header & Metadata

    private func posterHeader(detail: Detail, compact: Bool) -> some View {
        let isPortraitCover = displayCard.aspect == "2:3" || displayCard.aspect == "3:4" || displayCard.aspect == "9:16" || displayCard.isVertical || isBook
        let posterRatio: CGFloat = isPortraitCover ? (2.0 / 3.0) : (16.0 / 9.0)
        let rootWidth = metrics.contentSize.width > 0 ? metrics.contentSize.width : metrics.containerSize.width
        let estimatedPaneWidth = metrics.supportsSideBySide ? max(220, rootWidth * 0.45 - 36) : max(260, rootWidth - 32)
        let stackLandscapeVertically = !isPortraitCover && estimatedPaneWidth < 370
        let posterWidth: CGFloat = isPortraitCover
            ? min(compact ? 112 : 124, max(88, estimatedPaneWidth * 0.30))
            : min(compact ? 148 : 156, max(116, estimatedPaneWidth * 0.35))

        let posterArtwork = Color.clear
            .aspectRatio(posterRatio, contentMode: .fit)
            .overlay {
                CoverAsyncImage(
                    urlString: displayCard.cover,
                    source: displayCard.source,
                    loader: imageLoader,
                    contentMode: .fill
                )
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(DuoTheme.stroke, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)

        let headerMeta = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(modeLabel(for: displayCard.source))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DuoTheme.onAccentColor(for: displayCard.source, modeInfos: modeInfos))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(accent))

                if isReservationOnly {
                    Text("预约中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DuoTheme.background)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(DuoTheme.warning))
                } else if !displayCard.badge.isEmpty {
                    Text(displayCard.badge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(DuoTheme.surfaceElevated))
                }
            }

            Text(displayCard.title)
                .font(.title3.weight(.bold))
                .foregroundStyle(DuoTheme.textPrimary)
                .lineLimit(3)

            let metaParts = buildMetaParts(detail: detail)
            if !metaParts.isEmpty {
                Text(metaParts.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .lineLimit(2)
            }

            if !displayCard.score.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.ratingGold)
                    Text(displayCard.score)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(DuoTheme.ratingGold)
                }
            }

            if canResume, let ep = resumeEpisode {
                let resumeLabel: String = {
                    let epName = ep.title.isEmpty ? (isBook ? "第\(ep.index + 1)章" : "第\(ep.index + 1)集") : ep.title
                    if isBook {
                        return "上次读到 \(epName)"
                    }
                    let verb = isAudio ? "听到" : "看到"
                    if detail.resumePositionSec > 0 {
                        return "上次\(verb) \(epName) · \(DuoFormatters.duration(detail.resumePositionSec))"
                    }
                    return "上次\(verb) \(epName)"
                }()
                Text(resumeLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return Group {
            if detail.isGallery && !showsTwoPanes && detail.postBody?.images.isEmpty == false {
                headerMeta
            } else if stackLandscapeVertically {
                VStack(alignment: .leading, spacing: 12) {
                    posterArtwork
                        .frame(maxWidth: .infinity)
                    headerMeta
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    posterArtwork
                        .frame(width: posterWidth)
                    headerMeta
                }
            }
        }
    }

    private func buildMetaParts(detail: Detail) -> [String] {
        var parts: [String] = []
        if !displayCard.author.isEmpty {
            parts.append(displayCard.author)
        }
        if !detail.year.isEmpty {
            parts.append(detail.year)
        }
        if !detail.area.isEmpty {
            parts.append(detail.area)
        }
        if episodes.count > 1 {
            parts.append(isBook ? "共 \(episodes.count) 章" : "共 \(episodes.count) 集")
        }
        return parts
    }

    /// Computes the primary play button and optional restart button labels for `DetailView`,
    /// including collection binge-playback labels for Douyin mixes (`mix:...`) and Bilibili
    /// collections / subscribed folders (`ugc_season:...` / `fav_folder:...`).
    public static func playActionLabels(
        detail: Detail,
        fallbackCard: MediaCard,
        episodes: [Episode],
        isBook: Bool
    ) -> (primaryTitle: String, secondaryRestartTitle: String?) {
        let targetCard = detail.card.id.isEmpty ? fallbackCard : detail.card
        let isCollection = (targetCard.isCollection || fallbackCard.isCollection) && episodes.count > 1
        let resume = resolveResumeState(detail: detail, episodes: episodes, isBook: isBook)
        let resumeEp = resume.episode
        let canResume = resume.canResume
        let hasResumePosition = canResume && detail.resumePositionSec > 0
        let hasResumeEpisode = resumeEp != nil && detail.resumeEpisodeIndex > 0

        let primaryTitle: String = {
            if isBook && canResume, let ep = resumeEp {
                let name = ep.title.isEmpty ? "第\(ep.index + 1)章" : ep.title
                return "继续阅读 \(name)"
            }
            if isBook {
                return "开始阅读"
            }
            if isCollection {
                if hasResumePosition, let ep = resumeEp {
                    return "继续播放 第\(ep.index + 1)集 \(DuoFormatters.duration(detail.resumePositionSec))"
                }
                if hasResumeEpisode, let ep = resumeEp {
                    return "从第\(ep.index + 1)集连播"
                }
                return "全部播放"
            }
            if canResume, let ep = resumeEp {
                let name = ep.title.isEmpty ? "第\(ep.index + 1)集" : ep.title
                if detail.resumePositionSec > 0 {
                    return "继续播放 \(name) \(DuoFormatters.duration(detail.resumePositionSec))"
                }
                return "继续播放 \(name)"
            }
            return "立即播放"
        }()

        let secondaryRestartTitle: String? = {
            guard canResume else { return nil }
            return isCollection ? "从头全部播放" : (isBook ? "从第一章读" : "从头播放")
        }()

        return (primaryTitle, secondaryRestartTitle)
    }

    // MARK: - Actions (Play / Resume / Collect / Follow)

    private func actionButtons(detail: Detail) -> some View {
        let labels = detail.isGallery ? nil : Self.playActionLabels(
            detail: detail,
            fallbackCard: card,
            episodes: episodes,
            isBook: isBook
        )
        let primarySymbol = isBook ? "book.pages.fill" : "play.fill"

        return VStack(alignment: .leading, spacing: 10) {
            if isReservationOnly && !detail.isGallery {
                HStack(spacing: 8) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.warning)
                    Text("该剧尚未上线（预约中），上线后即可播放")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DuoTheme.warning)
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DuoTheme.warning.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(DuoTheme.warning.opacity(0.42), lineWidth: 1)
                        )
                )
            } else if let labels {
                Button {
                    // 默认打开时由阅读器核对本机和云端进度。目录选章始终指定章节。
                    if displayCard.source == .weread {
                        onRead(displayCard, "")
                        return
                    }
                    let targetIndex = resumeEpisode?.index ?? episodes.first?.index ?? 0
                    launchEpisode(index: targetIndex, resume: canResume)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: primarySymbol)
                        Text(labels.primaryTitle)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(
                    DuoSolidButtonStyle(
                        accent: accent,
                        onAccent: DuoTheme.onAccentColor(for: displayCard.source, modeInfos: modeInfos)
                    )
                )
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if let restartTitle = labels?.secondaryRestartTitle, !isReservationOnly {
                        Button {
                            launchEpisode(index: episodes.first?.index ?? 0, resume: false)
                        } label: {
                            Label(restartTitle, systemImage: "gobackward")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                    }

                    if !detail.isGallery && !isReservationOnly && !isBook {
                        let ep = resumeEpisode ?? episodes.first
                        let target = PlayRequest(source: displayCard.source, id: displayCard.id,
                                                 routeId: activeRoute?.id ?? "", episodeIndex: ep?.index ?? 0,
                                                 episodeId: ep?.id ?? "")
                        OfflineButton(client: client, request: DownloadRequest(card: displayCard, request: target))
                    }
                    if detail.canCollect {
                        let collectLabel: String = {
                            if isBook { return detail.collected ? "已在书架" : "加入书架" }
                            if isAudio { return detail.collected ? "已订阅" : "订阅" }
                            return detail.collected ? "已收藏" : "收藏"
                        }()
                        Button {
                            Task { await toggleInteraction(.collect) }
                        } label: {
                            Label(collectLabel, systemImage: detail.collected ? "star.fill" : "star")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: detail.collected, accent: accent))
                        .disabled(isInteracting)
                    }

                    if detail.canFollow {
                        let followLabel: String = {
                            if detail.isGallery { return detail.followed ? "已关注" : "关注作者" }
                            if displayCard.source == .live {
                                return detail.followed ? "已关注" : "关注主播"
                            }
                            return detail.followed ? "已追剧" : "追剧"
                        }()
                        Button {
                            Task { await toggleInteraction(.follow) }
                        } label: {
                            Label(followLabel, systemImage: detail.followed ? "heart.fill" : "heart")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: detail.followed, accent: accent))
                        .disabled(isInteracting)
                    }
                }
            }
        }
    }

    // MARK: - Synopsis, Tags & Actors

    @ViewBuilder
    private func metadataDetailsSection(detail: Detail) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !detail.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(detail.tags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(DuoTheme.surfaceElevated)
                                        .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                                )
                        }
                    }
                }
            }

            if !detail.isGallery && !detail.actors.isEmpty {
                let roleTitle = isAudio ? "主播" : "主演"
                HStack(alignment: .top, spacing: 6) {
                    Text("\(roleTitle)：")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DuoTheme.textTertiary)
                    Text(detail.actors.prefix(10).joined(separator: " / "))
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(2)
                }
            }

            if !detail.isGallery && !detail.description.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("简介")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                    Text(detail.description)
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineSpacing(4)
                        .lineLimit(synopsisExpanded ? nil : 4)
                    if detail.description.count > 90 {
                        Button(synopsisExpanded ? "收起简介" : "展开全部") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                synopsisExpanded.toggle()
                            }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(accent)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DuoTheme.surface.opacity(0.92))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
                )
            }
        }
    }

    // MARK: - Routes & 30-Episode Chunk Grid

    @ViewBuilder
    private func routesSection(detail: Detail) -> some View {
        if detail.routes.count > 1 {
            VStack(alignment: .leading, spacing: 10) {
                Text(isAudio ? "选集区间" : "播放线路")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(detail.routes) { route in
                            let selected = route.id == activeRoute?.id
                            let title = "\(route.name.isEmpty ? route.id : route.name) (\(route.episodes.count))"
                            Button(title) {
                                selectedRouteId = route.id
                                selectedChunk = 0
                                episodesReversed = false
                            }
                            .buttonStyle(DuoPillButtonStyle(active: selected, accent: accent))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func episodesSection(detail: Detail) -> some View {
        if episodes.count > 1 || (isBook && !episodes.isEmpty) {
            let descriptors = Self.episodeGroupDescriptors(
                count: episodes.count,
                reversed: episodesReversed,
                perGroup: Self.episodesPerChunk
            )
            let safeChunk = min(selectedChunk, max(0, descriptors.count - 1))
            let slice = Self.episodeSlice(
                episodes: episodes,
                groupOffset: safeChunk,
                reversed: episodesReversed,
                perGroup: Self.episodesPerChunk
            )
            let activeChunkID = descriptors.indices.contains(safeChunk) ? descriptors[safeChunk].id : ""
            let chunkScrollTrigger = "\(selectedRouteId)|\(episodesReversed)|\(safeChunk)|\(activeChunkID)"

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(isBook ? "章节目录 · 共 \(episodes.count) 章" : "选集 · 共 \(episodes.count) 集")
                        .font(.headline)
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if episodes.count > 1 {
                        Button {
                            episodesReversed.toggle()
                            selectedChunk = 0
                        } label: {
                            Label(
                                episodesReversed ? "倒序" : "正序",
                                systemImage: episodesReversed ? "arrow.down" : "arrow.up"
                            )
                        }
                        .buttonStyle(DuoPillButtonStyle(active: episodesReversed, accent: accent, compact: true))
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }

                if descriptors.count > 1 {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 8) {
                                ForEach(Array(descriptors.enumerated()), id: \.element.id) { idx, group in
                                    Button(group.label) {
                                        selectedChunk = idx
                                    }
                                    .buttonStyle(DuoPillButtonStyle(active: idx == safeChunk, accent: accent))
                                }
                            }
                        }
                        .task(id: chunkScrollTrigger) {
                            guard !activeChunkID.isEmpty else { return }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            let shouldAnimate = lastScrolledChunkKey != nil && lastScrolledChunkKey != chunkScrollTrigger
                            lastScrolledChunkKey = chunkScrollTrigger
                            if shouldAnimate {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    proxy.scrollTo(activeChunkID, anchor: .center)
                                }
                            } else {
                                proxy.scrollTo(activeChunkID, anchor: .center)
                            }
                        }
                    }
                }

                let minCellWidth: CGFloat = isBook ? 148 : 94
                let gridColumns = [GridItem(.adaptive(minimum: minCellWidth), spacing: 8)]
                let resumeIndex = canResume ? detail.resumeEpisodeIndex : nil
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(slice) { ep in
                        let isResumeHere = ep.index == resumeIndex
                        let label = ep.title.isEmpty ? (isBook ? "第\(ep.index + 1)章" : "第\(ep.index + 1)集") : ep.title
                        Button {
                            launchEpisode(index: ep.index, resume: isResumeHere)
                        } label: {
                            HStack(spacing: 5) {
                                if isResumeHere {
                                    Image(systemName: isBook ? "bookmark.fill" : "play.fill")
                                        .font(.caption2)
                                        .foregroundStyle(accent)
                                }
                                Text(label)
                                    .font(.caption.weight(isResumeHere ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: isBook ? .leading : .center)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: isResumeHere, accent: accent))
                    }
                }
            }
        }
    }

    // MARK: - Related Shelf

    @ViewBuilder
    private func relatedSection(detail: Detail) -> some View {
        if !detail.related.isEmpty {
            let entries = stableCardEntries(detail.related)
            VStack(alignment: .leading, spacing: 10) {
                Text(displayCard.source == .hongguo ? "相关作品" : "相关推荐")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(entries) { entry in
                            let relatedCard = entry.card
                            let cardAspect = relatedCard.aspect == "16:9" ? "16:9" : "2:3"
                            let width: CGFloat = cardAspect == "16:9" ? 196 : 122
                            MediaCardTile(
                                card: relatedCard,
                                aspect: cardAspect,
                                accent: DuoTheme.accentColor(for: relatedCard.source, modeInfos: modeInfos),
                                imageLoader: imageLoader,
                                fixedWidth: width,
                                onAccentColor: DuoTheme.onAccentColor(for: relatedCard.source, modeInfos: modeInfos)
                            ) {
                                onSelectRelated?(relatedCard)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Loading & Error States

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView().tint(accent)
            Text("正在加载详情…")
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ error: ErrorDetail) -> some View {
        VStack {
            DuoErrorBanner(
                message: error.message,
                action: error.action,
                accent: accent,
                onRetry: {
                    Task { await loadDetail(for: card) }
                },
                onOpenLogin: onOpenLogin.map { cb in { cb(card.source) } },
                onOpenSettings: onOpenSettings
            )
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Networking & Actions

    private func loadDetail(for targetCard: MediaCard) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        error = nil
        detail = nil
        synopsisExpanded = false
        galleryIndex = 0
        showingGallery = false
        selectedChunk = 0
        episodesReversed = false
        lastScrolledChunkKey = nil

        do {
            var fetched = try await client.detail(card: targetCard)
            if fetched.card.source == .weread {
                let store = await WeReadResumeStore.resolve(book: fetched.card, cachedAuth: cachedAuth, client: client)
                store?.bookmark()?.apply(to: &fetched)
            }
            guard !Task.isCancelled, generation == loadGeneration else { return }
            detail = fetched
            if !fetched.resumeRouteId.isEmpty, fetched.routes.contains(where: { $0.id == fetched.resumeRouteId }) {
                selectedRouteId = fetched.resumeRouteId
            } else {
                selectedRouteId = fetched.routes.first?.id ?? ""
            }
            if let route = fetched.routes.first(where: { $0.id == selectedRouteId }) ?? fetched.routes.first,
               let resumePos = route.episodes.firstIndex(where: { $0.index == fetched.resumeEpisodeIndex }) {
                selectedChunk = resumePos / Self.episodesPerChunk
            } else {
                selectedChunk = 0
            }
            isLoading = false
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            self.error = browseErrorDetail(from: error)
            self.isLoading = false
        }
    }

    private func launchEpisode(index: Int, resume: Bool) {
        let targetCard = displayCard
        if isReservationOnly {
            onToast?("该剧尚未上线（预约中）")
            return
        }

        let route = activeRoute
        let episode = route?.episodes.first(where: { $0.index == index })

        if targetCard.source.isReaderMode {
            if targetCard.source == .weread {
                // 目录（包括标记为上次阅读的那一章）和从头读都明确从所选章首打开。
                guard let episode, !episode.id.isEmpty else {
                    onToast?("未找到章节，请刷新目录")
                    return
                }
                onRead(targetCard, episode.id)
                return
            }
            let itemId = resume ? "" : (episode?.id ?? "")
            onRead(targetCard, itemId)
            return
        }

        var mergedExtra = targetCard.extra
        if let epExtra = episode?.extra {
            for (k, v) in epExtra {
                mergedExtra[k] = v
            }
        }
        let request = PlayRequest(
            source: targetCard.source,
            id: targetCard.id,
            routeId: route?.id ?? "",
            episodeIndex: index,
            episodeId: episode?.id ?? "",
            extra: mergedExtra
        )
        let resumePositionSec = detail?.resumePositionSec ?? 0
        let startAtSec: Double? = resume && resumePositionSec > 0
            ? Double(resumePositionSec)
            : (resume ? nil : 0)
        onPlay(targetCard, request, startAtSec)
    }

    private func toggleInteraction(_ action: InteractAction) async {
        guard let current = detail, !isInteracting else { return }
        let targetCard = displayCard
        let desiredOn: Bool = {
            switch action {
            case .collect: return !current.collected
            case .follow: return !current.followed
            default: return true
            }
        }()

        isInteracting = true
        defer { isInteracting = false }

        do {
            let result = try await client.interact(
                InteractRequest(
                    source: targetCard.source,
                    id: targetCard.id,
                    action: action,
                    on: desiredOn,
                    authorId: targetCard.authorId
                )
            )
            guard var updated = detail, updated.card.uniqueKey == current.card.uniqueKey else { return }
            switch action {
            case .collect:
                updated.collected = result.collected
            case .follow:
                updated.followed = result.followed
            default:
                break
            }
            detail = updated
            if action == .collect || action == .follow {
                onDidMutateCollection?(targetCard.source)
            }

            let message: String = {
                switch action {
                case .collect:
                    if isBook { return result.collected ? "已加入书架" : "已移出书架" }
                    if isAudio { return result.collected ? "已订阅" : "已取消订阅" }
                    return result.collected ? "已收藏" : "已取消收藏"
                case .follow:
                    return result.followed ? "已关注" : "已取消关注"
                default:
                    return "操作成功"
                }
            }()
            onToast?(message)
        } catch {
            onToast?(browseErrorDetail(from: error).message)
        }
    }

    private func modeLabel(for mode: CoreMode) -> String {
        modeInfos.first(where: { $0.id == mode })?.label ?? mode.fallbackLabel
    }
}

private struct DetailPhoto: View {
    let url: String
    let source: CoreMode
    let loader: any CoverImageLoaderProtocol
    @State private var image: UIImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        ZStack {
            if let image {
                GeometryReader { proxy in
                    let zoom = min(4, max(1, scale * magnification))
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: proxy.size.width * zoom, height: proxy.size.height * zoom)
                    }
                    .defaultScrollAnchor(.center)
                    .scrollDisabled(zoom == 1)
                    .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2.5 }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($magnification) { value, state, _ in state = value.magnification }
                        .onEnded { scale = min(4, max(1, scale * $0.magnification)) })
                }
            } else if failed {
                Text("图片加载失败").foregroundStyle(DuoTheme.textSecondary)
            } else {
                ProgressView().tint(DuoTheme.textPrimary)
            }
        }
        .task(id: url) {
            failed = false
            let loaded = await loader.loadImage(
                rawURL: url, source: source, maxPixelSize: CGFloat(CoverImageLoader.maxLightboxPixelSize)
            )
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
        .onDisappear { image = nil }
    }
}
