import SwiftUI

private struct IdentifiableKeyword: Identifiable {
    let id: String
    let index: Int
    let word: String
}

private struct SearchAspectRun: Identifiable {
    let id: String
    let isPortrait: Bool
    let gridAspect: String
    let entries: [IdentifiableMediaCard]
}

public struct SearchView: View {
    public static let maxItemsPerSection = 200

    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    private let currentMode: CoreMode
    private let modeInfos: [ModeInfo]
    private let metrics: DuoLayoutMetrics
    private let oledBlack: Bool
    private let hiddenModes: Set<String>
    private let isActive: Bool
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenWebLogin: ((CoreMode, String?) -> Void)?
    private let onOpenSettings: (() -> Void)?
    private let onToast: ((String) -> Void)?

    @Binding private var requestedQuery: String?
    @State private var query: String = ""
    @State private var searchAllModes: Bool = false
    @State private var suggest: SuggestResponse = SuggestResponse()
    @State private var submittedQuery: String = ""
    @State private var submittedAllModes: Bool = false
    @State private var submittedModeLabel: String = ""
    @State private var sections: [SearchSection]?
    @State private var isSearching: Bool = false
    @State private var searchError: ErrorDetail?
    @State private var loadingMoreSections: Set<String> = []
    @State private var inlineErrorBanner: String?
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @State private var sectionPaginationTasks: [String: Task<Void, Never>] = [:]
    @State private var sectionPaginationTokens: [String: UUID] = [:]
    @State private var suppressNextSuggest: Bool = false
    @State private var lastSuggestMode: CoreMode?
    @State private var lastSearchMode: CoreMode?
    @State private var interruptedSearchQuery: String?
    @FocusState private var fieldFocused: Bool

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        currentMode: CoreMode,
        modeInfos: [ModeInfo] = [],
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        hiddenModes: Set<String> = [],
        isActive: Bool = true,
        requestedQuery: Binding<String?> = .constant(nil),
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenWebLogin: ((CoreMode, String?) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self.imageLoader = imageLoader
        self.currentMode = currentMode
        self.modeInfos = modeInfos
        self.metrics = metrics
        self.oledBlack = oledBlack
        self.hiddenModes = hiddenModes
        self.isActive = isActive
        _requestedQuery = requestedQuery
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
        self.onOpenWebLogin = onOpenWebLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
    }

    private var accent: Color {
        DuoTheme.accentColor(for: currentMode, modeInfos: modeInfos)
    }

    private var currentModeLabel: String {
        modeInfos.first(where: { $0.id == currentMode })?.label ?? currentMode.fallbackLabel
    }

    public var body: some View {
        VStack(spacing: 0) {
            searchHeader
            Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
            searchBody
        }
        .background(DuoTheme.canvasBackground(oledBlack: oledBlack).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard isActive else { return }
            syncOnBecomeActive()
        }
        .onChange(of: isActive) { _, active in
            if active {
                syncOnBecomeActive()
            } else {
                suspendSearch()
            }
        }
        .task(id: isActive ? requestedQuery : nil) {
            guard isActive, !Task.isCancelled, let word = requestedQuery else { return }
            requestedQuery = nil
            lastSuggestMode = currentMode
            suggest = SuggestResponse()
            searchAllModes = false
            selectSuggestionAndSearch(word)
        }
        .onChange(of: currentMode) { _, _ in
            guard isActive, requestedQuery == nil, lastSearchMode != currentMode else { return }
            lastSuggestMode = currentMode
            suggestTask?.cancel()
            suggest = SuggestResponse(suggestions: [], hot: [], recent: suggest.recent)
            startSuggestFetch(for: query)

            lastSearchMode = currentMode
            guard !searchAllModes else { return }
            handleModeChangedWhileActive()
        }
        .onChange(of: query) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resetToLanding()
            }
            if suppressNextSuggest {
                suppressNextSuggest = false
            } else if isActive {
                scheduleSuggest(for: newValue)
            }
        }
        .onDisappear {
            suspendSearch()
        }
    }

    // MARK: - Search Bar & Scope Toggle

    private var searchHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)

                    TextField("搜索视频、剧集、小说或作者", text: $query)
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($fieldFocused)
                        .onSubmit {
                            submitSearch(query, allModes: searchAllModes)
                        }

                    if !query.isEmpty {
                        Button {
                            resetToLanding()
                            query = ""
                            fieldFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 4)
                .frame(minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DuoTheme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(fieldFocused ? accent.opacity(0.75) : DuoTheme.stroke, lineWidth: 1)
                        )
                )

                Button("搜索") {
                    submitSearch(query, allModes: searchAllModes)
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                .fixedSize(horizontal: true, vertical: false)

                if fieldFocused {
                    Button {
                        fieldFocused = false
                    } label: {
                        Text("取消")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            HStack(spacing: 8) {
                scopePill(title: "仅搜当前模式 · \(currentModeLabel)", selected: !searchAllModes) {
                    guard searchAllModes else { return }
                    searchAllModes = false
                    if !submittedQuery.isEmpty {
                        submitSearch(submittedQuery, allModes: false)
                    }
                }
                scopePill(title: "全平台搜索", selected: searchAllModes) {
                    guard !searchAllModes else { return }
                    searchAllModes = true
                    if !submittedQuery.isEmpty {
                        submitSearch(submittedQuery, allModes: true)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(DuoTheme.surface.opacity(0.88).ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private func scopePill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .lineLimit(1)
        }
        .buttonStyle(DuoPillButtonStyle(active: selected, accent: accent, compact: true))
    }

    // MARK: - Search Body

    @ViewBuilder
    private var searchBody: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 20) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

                if let banner = inlineErrorBanner, !banner.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.warning)
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            inlineErrorBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(DuoTheme.textSecondary)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DuoTheme.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(DuoTheme.warning.opacity(0.45), lineWidth: 1)
                            )
                    )
                }

                if !trimmed.isEmpty && !suggest.suggestions.isEmpty && (sections == nil || fieldFocused) {
                    liveSuggestionsSection(words: suggest.suggestions)
                }

                if isSearching {
                    HStack(spacing: 10) {
                        ProgressView().tint(accent)
                        Text("正在搜索「\(submittedQuery)」…")
                            .font(.subheadline)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                } else if let searchError {
                    VStack {
                        if !submittedAllModes && currentMode == .douyin && searchError.code == "need_companion" {
                            sectionErrorBlock(
                                section: SearchSection(
                                    source: .douyin,
                                    label: currentModeLabel,
                                    items: [],
                                    error: searchError.message,
                                    errorCode: searchError.code,
                                    nextCursor: ""
                                ),
                                sectionAccent: accent,
                                isLoadingMore: false
                            )
                            .frame(maxWidth: 380)
                        } else {
                            DuoErrorBanner(
                                message: searchError.message,
                                action: searchError.action,
                                accent: accent,
                                onRetry: {
                                    submitSearch(activeSearchQuery, allModes: searchAllModes)
                                },
                                onOpenLogin: onOpenLogin.map { cb in { cb(currentMode) } },
                                onOpenSettings: onOpenSettings
                            )
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 32)
                } else if let sections {
                    resultsView(sections: sections)
                } else {
                    discoverySuggestionsView
                }
            }
            .padding(14)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Live Suggestions, Recent & Hot Chips

    private func liveSuggestionsSection(words: [String]) -> some View {
        let entries = stableKeywordEntries(Array(words.prefix(8)))
        return VStack(alignment: .leading, spacing: 8) {
            Text("猜你想搜")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DuoTheme.textTertiary)

            VStack(spacing: 0) {
                ForEach(entries) { entry in
                    Button {
                        selectSuggestionAndSearch(entry.word)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textTertiary)
                            Text(entry.word)
                                .font(.subheadline)
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "arrow.up.left")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if entry.index < entries.count - 1 {
                        Divider().overlay(DuoTheme.stroke).padding(.leading, 34)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DuoTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
            )
        }
    }

    @ViewBuilder
    private var discoverySuggestionsView: some View {
        let hasRecent = !suggest.recent.isEmpty
        let hasHot = !suggest.hot.isEmpty

        if !hasRecent && !hasHot {
            VStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("输入关键词搜索\(searchAllModes ? "全平台" : currentModeLabel)内容")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 56)
        } else if metrics.supportsSideBySide && hasRecent && hasHot {
            HStack(alignment: .top, spacing: 20) {
                recentQueriesBlock
                    .frame(maxWidth: .infinity, alignment: .leading)
                hotQueriesBlock
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 20) {
                if hasRecent {
                    recentQueriesBlock
                }
                if hasHot {
                    hotQueriesBlock
                }
            }
        }
    }

    private var recentQueriesBlock: some View {
        let entries = stableKeywordEntries(suggest.recent)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("最近搜索", systemImage: "clock")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                Spacer()
                Button("清空全部") {
                    Task { await removeRecent("") }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(DuoTheme.textTertiary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }

            let columns = [GridItem(.adaptive(minimum: 138), spacing: 8, alignment: .leading)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(entries) { entry in
                    Button {
                        selectSuggestionAndSearch(entry.word)
                    } label: {
                        Text(entry.word)
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.trailing, 24)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
                    .overlay(alignment: .trailing) {
                        Button {
                            Task { await removeRecent(entry.word) }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(DuoTheme.textTertiary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 4)
                    }
                }
            }
        }
    }

    private var hotQueriesBlock: some View {
        let entries = stableKeywordEntries(suggest.hot)
        return VStack(alignment: .leading, spacing: 10) {
            Label("热门搜索", systemImage: "flame.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DuoTheme.textSecondary)

            let columns = [GridItem(.adaptive(minimum: 120), spacing: 8, alignment: .leading)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(entries) { entry in
                    let isTopThree = entry.index < 3
                    Button {
                        selectSuggestionAndSearch(entry.word)
                    } label: {
                        HStack(spacing: 6) {
                            Text("\(entry.index + 1)")
                                .font(.caption2.monospacedDigit().weight(.bold))
                                .foregroundStyle(isTopThree ? accent : DuoTheme.textTertiary)
                                .frame(width: 14)
                            Text(entry.word)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(DuoTheme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(isTopThree ? accent.opacity(0.35) : DuoTheme.stroke, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Grouped Search Results

    @ViewBuilder
    private func resultsView(sections: [SearchSection]) -> some View {
        let displayedSections = filterVisibleSections(sections, allModes: submittedAllModes)
        let totalCount = displayedSections.reduce(0) { $0 + $1.items.count }
        let scopeTitle = submittedModeLabel.isEmpty
            ? (submittedAllModes ? "全平台" : currentModeLabel)
            : submittedModeLabel

        HStack {
            Text("「\(submittedQuery)」 · \(scopeTitle)")
                .font(.headline)
                .foregroundStyle(DuoTheme.textPrimary)
                .lineLimit(1)
            Spacer()
            Text("共 \(totalCount) 条")
                .font(.caption.monospacedDigit())
                .foregroundStyle(DuoTheme.textSecondary)
        }

        if displayedSections.isEmpty || (totalCount == 0 && displayedSections.allSatisfy(\.error.isEmpty)) {
            VStack(spacing: 12) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("没有找到相关结果")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                if !submittedAllModes {
                    Button("尝试全平台搜索") {
                        searchAllModes = true
                        submitSearch(submittedQuery, allModes: true)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            ForEach(displayedSections) { section in
                searchSectionBlock(section: section)
            }
        }
    }

    private var activeSearchQuery: String {
        let submitted = submittedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return submitted.isEmpty ? query.trimmingCharacters(in: .whitespacesAndNewlines) : submitted
    }

    private func searchSectionBlock(section: SearchSection) -> some View {
        let sectionAccent = DuoTheme.accentColor(for: section.source, modeInfos: modeInfos)
        let entries = stableCardEntries(section.items)
        let isUserSection = section.kind == "user" || (!section.items.isEmpty && section.items.allSatisfy(\.isUserCard))
        let useHorizontalRow = submittedAllModes || section.kind == "live"
        let isLoadingMore = loadingMoreSections.contains(section.id)
        let canLoadMore = !isUserSection
            && section.error.isEmpty
            && !section.nextCursor.isEmpty
            && section.items.count < Self.maxItemsPerSection

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(sectionAccent)
                    .frame(width: 8, height: 8)
                Text(section.label)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(DuoTheme.textPrimary)
                Text("\(section.items.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(DuoTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(DuoTheme.surfaceElevated))
                Spacer()
            }

            if section.items.isEmpty {
                if section.error.isEmpty {
                    Text("该平台无匹配内容")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textTertiary)
                        .padding(.vertical, 4)
                }
            } else if isUserSection {
                userCreatorStrip(entries: entries, sectionAccent: sectionAccent)
            } else {
                let userEntries = entries.filter { $0.card.isUserCard }
                let mediaEntries = userEntries.isEmpty ? entries : entries.filter { !$0.card.isUserCard }
                let mediaItems = userEntries.isEmpty ? section.items : mediaEntries.map(\.card)

                VStack(alignment: .leading, spacing: 14) {
                    if !userEntries.isEmpty {
                        userCreatorStrip(entries: userEntries, sectionAccent: sectionAccent)
                    }

                    if useHorizontalRow {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(mediaEntries) { entry in
                                    let tileAspect = browseCardAspect(for: entry.card)
                                    let tileIsPortrait = tileAspect == "2:3" || tileAspect == "3:4" || tileAspect == "9:16"
                                    let tileWidth: CGFloat = tileIsPortrait
                                        ? (metrics.supportsSideBySide ? 148 : 126)
                                        : (metrics.supportsSideBySide ? 248 : 204)

                                    MediaCardTile(
                                        card: entry.card,
                                        aspect: tileAspect,
                                        accent: sectionAccent,
                                        imageLoader: imageLoader,
                                        fixedWidth: tileWidth,
                                        onAccentColor: DuoTheme.onAccentColor(for: entry.card.source, modeInfos: modeInfos)
                                    ) {
                                        fieldFocused = false
                                        onOpenCard(entry.card, mediaItems)
                                    }
                                }
                            }
                        }
                    } else {
                        let aspectRuns = splitAspectRuns(mediaEntries)
                        ForEach(aspectRuns) { run in
                            let columnCount = metrics.gridColumns(forAspect: run.gridAspect)
                            let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columnCount)
                            LazyVGrid(columns: columns, spacing: 14) {
                                ForEach(run.entries) { entry in
                                    let tileAspect = browseCardAspect(for: entry.card)
                                    MediaCardTile(
                                        card: entry.card,
                                        aspect: tileAspect,
                                        accent: sectionAccent,
                                        imageLoader: imageLoader,
                                        onAccentColor: DuoTheme.onAccentColor(for: entry.card.source, modeInfos: modeInfos)
                                    ) {
                                        fieldFocused = false
                                        onOpenCard(entry.card, mediaItems)
                                    }
                                    .onAppear {
                                        if !submittedAllModes,
                                           section.kind != "user",
                                           section.kind != "live",
                                           section.error.isEmpty,
                                           !section.nextCursor.isEmpty,
                                           !isLoadingMore,
                                           section.items.count < Self.maxItemsPerSection,
                                           entry.index >= max(0, section.items.count - 4) {
                                            loadMoreSection(section)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if section.error.isEmpty {
                        if isLoadingMore {
                            HStack(spacing: 8) {
                                ProgressView().tint(sectionAccent)
                                Text("正在加载更多 \(section.label) 结果…")
                                    .font(.caption)
                                    .foregroundStyle(DuoTheme.textSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        } else if canLoadMore {
                            HStack {
                                Spacer()
                                Button {
                                    loadMoreSection(section)
                                } label: {
                                    Label("加载更多", systemImage: "arrow.down.circle")
                                }
                                .buttonStyle(DuoPillButtonStyle(active: false, accent: sectionAccent))
                                Spacer()
                            }
                            .padding(.top, 2)
                        }
                    }
                }
            }

            if !section.error.isEmpty {
                sectionErrorBlock(
                    section: section,
                    sectionAccent: sectionAccent,
                    isLoadingMore: isLoadingMore
                )
            }
        }
    }

    private func sectionErrorBlock(
        section: SearchSection,
        sectionAccent: Color,
        isLoadingMore: Bool
    ) -> some View {
        let isDouyinVerify = section.source == .douyin && section.errorCode == "need_companion"
        let showsDouyinVerifyAction = isDouyinVerify && (onOpenWebLogin != nil || onOpenLogin != nil)
        let showsLoginAction = !isDouyinVerify && section.errorCode == "need_login" && onOpenLogin != nil
        let showsSettingsAction = !isDouyinVerify
            && (section.errorCode == "need_proxy" || section.errorCode == "need_companion")
            && onOpenSettings != nil
        let hasPrimaryAction = showsDouyinVerifyAction || showsLoginAction || showsSettingsAction
        let displayMessage = isDouyinVerify
            ? "请在抖音网页完成登录或验证，点「完成并导入」后重试。"
            : section.error

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.warning)
                Text(displayMessage)
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                if showsDouyinVerifyAction {
                    Button("去抖音验证") {
                        openDouyinVerification(query: activeSearchQuery)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: sectionAccent, compact: true))
                } else if showsLoginAction, let onOpenLogin {
                    Button("前往登录") {
                        onOpenLogin(section.source)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: sectionAccent, compact: true))
                } else if showsSettingsAction, let onOpenSettings {
                    Button("前往设置") {
                        onOpenSettings()
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: sectionAccent, compact: true))
                }

                if isLoadingMore {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(sectionAccent)
                        Text("正在加载更多…")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                } else {
                    Button("重试加载") {
                        retrySection(section)
                    }
                    .buttonStyle(
                        DuoPillButtonStyle(
                            active: !hasPrimaryAction,
                            accent: sectionAccent,
                            compact: true
                        )
                    )
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.warning.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func openDouyinVerification(query rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryParam = trimmed.isEmpty ? nil : trimmed
        if let onOpenWebLogin {
            onOpenWebLogin(.douyin, queryParam)
        } else {
            onOpenLogin?(.douyin)
        }
    }

    private func retrySection(_ section: SearchSection) {
        if section.nextCursor.isEmpty || section.errorCode == "cursor_expired" {
            submitSearch(activeSearchQuery, allModes: submittedAllModes)
        } else {
            loadMoreSection(section)
        }
    }

    private func userCreatorStrip(entries: [IdentifiableMediaCard], sectionAccent: Color) -> some View {
        let cardWidth: CGFloat = metrics.supportsSideBySide ? 176 : 158
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(entries) { entry in
                    let card = entry.card
                    let displayName = card.title.isEmpty ? (card.author.isEmpty ? "创作者" : card.author) : card.title
                    let followers = followerCount(for: card)
                    let isLiveBadge = !card.badge.isEmpty && card.badge.contains("直播")

                    Button {
                        fieldFocused = false
                        onOpenCard(card, [card])
                    } label: {
                        VStack(spacing: 8) {
                            ZStack(alignment: .bottom) {
                                CoverAsyncImage(
                                    urlString: card.cover,
                                    source: card.source,
                                    loader: imageLoader,
                                    contentMode: .fill
                                )
                                .frame(width: 56, height: 56)
                                .clipShape(Circle())
                                .overlay(
                                    Circle().stroke(
                                        isLiveBadge ? DuoTheme.danger : DuoTheme.stroke,
                                        lineWidth: isLiveBadge ? 2 : 1
                                    )
                                )

                                if !card.badge.isEmpty {
                                    Text(card.badge)
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(isLiveBadge ? .white : DuoTheme.onAccentColor(for: card.source, modeInfos: modeInfos))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(isLiveBadge ? DuoTheme.danger : sectionAccent))
                                        .offset(y: 4)
                                }
                            }
                            .padding(.bottom, card.badge.isEmpty ? 0 : 4)

                            Text(displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)

                            if let followers {
                                Text("\(DuoFormatters.count(followers)) 粉丝")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(sectionAccent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(sectionAccent.opacity(0.16)))
                            }

                            if !card.subtitle.isEmpty {
                                Text(card.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(DuoTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(12)
                        .frame(width: cardWidth)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(DuoTheme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(DuoTheme.stroke, lineWidth: 1)
                                )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func followerCount(for card: MediaCard) -> Int64? {
        switch card.extra["followers"] {
        case .int(let value) where value > 0:
            return value
        case .double(let value) where value > 0:
            return Int64(value)
        case .string(let text):
            if let value = Int64(text), value > 0 { return value }
            return nil
        default:
            return nil
        }
    }

    private func splitAspectRuns(_ entries: [IdentifiableMediaCard]) -> [SearchAspectRun] {
        var runs: [SearchAspectRun] = []
        var currentIsPortrait: Bool?
        var currentAspect = "16:9"
        var currentEntries: [IdentifiableMediaCard] = []

        func flush() {
            guard !currentEntries.isEmpty, let isPortrait = currentIsPortrait else { return }
            let runId = "\(runs.count):\(isPortrait ? "p" : "l"):\(currentEntries.first?.id ?? "")"
            runs.append(
                SearchAspectRun(
                    id: runId,
                    isPortrait: isPortrait,
                    gridAspect: currentAspect,
                    entries: currentEntries
                )
            )
            currentEntries = []
        }

        for entry in entries {
            let cardAspect = browseCardAspect(for: entry.card)
            let isPortrait = cardAspect == "2:3" || cardAspect == "3:4" || cardAspect == "9:16"
            if currentIsPortrait == nil {
                currentIsPortrait = isPortrait
                currentAspect = cardAspect
                currentEntries = [entry]
            } else if currentIsPortrait == isPortrait {
                currentEntries.append(entry)
            } else {
                flush()
                currentIsPortrait = isPortrait
                currentAspect = cardAspect
                currentEntries = [entry]
            }
        }
        flush()
        return runs
    }

    // MARK: - Helpers & Networking

    private func filterVisibleSections(_ rawSections: [SearchSection], allModes: Bool) -> [SearchSection] {
        guard allModes, !hiddenModes.isEmpty else { return rawSections }
        return rawSections.filter { !hiddenModes.contains($0.source.id) }
    }

    /// Merges a paginated `SearchSection` page into `base`, deduplicating intra-page duplicates,
    /// clearing `nextCursor`/`error`/`errorCode` at `maxItems`, and preserving the retry cursor
    /// (`next.nextCursor.isEmpty ? base.nextCursor : next.nextCursor`) whenever `next.error` is non-empty.
    public static func mergeSectionPage(
        _ base: SearchSection,
        next: SearchSection,
        maxItems: Int = maxItemsPerSection
    ) -> SearchSection {
        var merged = base
        let clampedMax = max(0, maxItems)
        let canMergeItems = base.kind.isEmpty || next.kind == base.kind
        let remainingCapacity = max(0, clampedMax - merged.items.count)
        if canMergeItems && remainingCapacity > 0 && !next.items.isEmpty {
            var existingKeys = Set(merged.items.map(\.uniqueKey))
            var added = 0
            for item in next.items {
                if added >= remainingCapacity { break }
                if existingKeys.insert(item.uniqueKey).inserted {
                    merged.items.append(item)
                    added += 1
                }
            }
        }

        if merged.items.count >= clampedMax {
            merged.items = Array(merged.items.prefix(clampedMax))
            merged.nextCursor = ""
            merged.error = ""
            merged.errorCode = ""
        } else if !next.error.isEmpty {
            merged.error = next.error
            merged.errorCode = next.errorCode
            merged.nextCursor = next.nextCursor.isEmpty ? base.nextCursor : next.nextCursor
        } else {
            merged.error = ""
            merged.errorCode = ""
            let cursorAdvanced = !next.nextCursor.isEmpty && next.nextCursor != base.nextCursor
            merged.nextCursor = cursorAdvanced ? next.nextCursor : ""
        }
        return merged
    }

    private func clampSection(_ section: SearchSection) -> SearchSection {
        var clamped = section
        if clamped.items.count > Self.maxItemsPerSection {
            clamped.items = Array(clamped.items.prefix(Self.maxItemsPerSection))
            clamped.nextCursor = ""
            clamped.error = ""
            clamped.errorCode = ""
        } else if clamped.items.count >= Self.maxItemsPerSection {
            clamped.nextCursor = ""
            clamped.error = ""
            clamped.errorCode = ""
        }
        return clamped
    }

    private func suspendSearch() {
        suggestTask?.cancel()
        suggestTask = nil
        searchTask?.cancel()
        searchTask = nil
        cancelSectionPaginationTasks()
        if isSearching {
            isSearching = false
            interruptedSearchQuery = submittedQuery
        }
        fieldFocused = false
    }

    private func syncOnBecomeActive() {
        guard requestedQuery == nil else { return }
        if lastSuggestMode != currentMode {
            lastSuggestMode = currentMode
            suggestTask?.cancel()
            suggest = SuggestResponse(suggestions: [], hot: [], recent: suggest.recent)
            startSuggestFetch(for: query)
        }

        if let prevMode = lastSearchMode, prevMode != currentMode {
            lastSearchMode = currentMode
            if !searchAllModes {
                handleModeChangedWhileActive()
                return
            }
        } else if lastSearchMode == nil {
            lastSearchMode = currentMode
        }

        if let pending = interruptedSearchQuery, !pending.isEmpty {
            interruptedSearchQuery = nil
            submitSearch(pending, allModes: submittedAllModes)
        }
    }

    private func handleModeChangedWhileActive() {
        cancelSectionPaginationTasks()
        interruptedSearchQuery = nil
        let activeQuery = submittedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        sections = nil
        searchError = nil
        if !activeQuery.isEmpty {
            submitSearch(activeQuery, allModes: false)
        } else {
            submittedModeLabel = ""
        }
    }

    private func startSuggestFetch(for text: String) {
        suggestTask?.cancel()
        suggestTask = Task {
            await fetchSuggestions(for: text)
        }
    }

    private func stableKeywordEntries(_ words: [String]) -> [IdentifiableKeyword] {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(words.count)
        return words.enumerated().map { idx, word in
            let seen = counts[word, default: 0]
            counts[word] = seen + 1
            let uniqueId = seen == 0 ? word : "\(word)#\(seen)"
            return IdentifiableKeyword(id: uniqueId, index: idx, word: word)
        }
    }

    private func cancelSectionPaginationTasks() {
        for task in sectionPaginationTasks.values {
            task.cancel()
        }
        sectionPaginationTasks.removeAll()
        sectionPaginationTokens.removeAll()
        loadingMoreSections.removeAll()
    }

    private func resetToLanding() {
        searchTask?.cancel()
        searchTask = nil
        cancelSectionPaginationTasks()
        interruptedSearchQuery = nil
        isSearching = false
        sections = nil
        searchError = nil
        submittedQuery = ""
        submittedModeLabel = ""
    }

    private func selectSuggestionAndSearch(_ word: String) {
        suggestTask?.cancel()
        suppressNextSuggest = (query != word)
        query = word
        submitSearch(word, allModes: searchAllModes)
    }

    private func scheduleSuggest(for text: String) {
        suggestTask?.cancel()
        guard isActive else { return }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, isActive else { return }
            await fetchSuggestions(for: text)
        }
    }

    private func fetchSuggestions(for text: String) async {
        guard isActive else { return }
        let requestMode = currentMode
        do {
            let fetched = try await client.suggest(query: text, mode: requestMode)
            guard !Task.isCancelled, isActive, requestMode == currentMode else { return }
            var merged = fetched
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               merged.hot.isEmpty,
               !suggest.hot.isEmpty {
                merged.hot = suggest.hot
            }
            suggest = merged
        } catch {
            // Keep previous suggestions on transient suggest error.
        }
    }

    private func submitSearch(_ rawQuery: String, allModes: Bool) {
        guard isActive else { return }
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        suggestTask?.cancel()
        searchTask?.cancel()
        cancelSectionPaginationTasks()
        interruptedSearchQuery = nil
        fieldFocused = false
        lastSearchMode = currentMode
        submittedQuery = trimmed
        submittedAllModes = allModes
        submittedModeLabel = allModes ? "全平台" : currentModeLabel
        isSearching = true
        searchError = nil
        inlineErrorBanner = nil

        let modeParam: CoreMode? = allModes ? nil : currentMode
        searchTask = Task {
            do {
                let response = try await client.search(query: trimmed, mode: modeParam, cursor: "")
                guard !Task.isCancelled, isActive else { return }
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                sections = filterVisibleSections(response.sections, allModes: allModes).map(clampSection)
                isSearching = false
                await fetchSuggestions(for: "")
            } catch {
                guard !Task.isCancelled, isActive else { return }
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                searchError = browseErrorDetail(from: error)
                isSearching = false
            }
        }
    }

    private func loadMoreSection(_ section: SearchSection) {
        let cursor = section.nextCursor
        let querySnapshot = submittedQuery
        guard isActive,
              !cursor.isEmpty,
              !querySnapshot.isEmpty,
              section.items.count < Self.maxItemsPerSection,
              !loadingMoreSections.contains(section.id) else {
            return
        }

        let sectionId = section.id
        let sectionKind = section.kind
        let sourceMode = section.source
        let token = UUID()
        sectionPaginationTasks[sectionId]?.cancel()
        sectionPaginationTokens[sectionId] = token
        loadingMoreSections.insert(sectionId)

        sectionPaginationTasks[sectionId] = Task {
            do {
                let response = try await client.search(query: querySnapshot, mode: sourceMode, cursor: cursor)
                guard sectionPaginationTokens[sectionId] == token else { return }
                guard !Task.isCancelled, isActive, submittedQuery == querySnapshot else {
                    sectionPaginationTokens.removeValue(forKey: sectionId)
                    loadingMoreSections.remove(sectionId)
                    sectionPaginationTasks.removeValue(forKey: sectionId)
                    return
                }
                sectionPaginationTokens.removeValue(forKey: sectionId)
                loadingMoreSections.remove(sectionId)
                sectionPaginationTasks.removeValue(forKey: sectionId)

                guard var currentSections = sections,
                      let idx = currentSections.firstIndex(where: { $0.id == sectionId }) else {
                    return
                }

                let matchedSection: SearchSection? = {
                    if let exact = response.sections.first(where: { $0.id == sectionId }) {
                        return exact
                    }
                    if !sectionKind.isEmpty {
                        // Never merge items of a different non-empty kind; only surface an untyped error section.
                        return response.sections.first(where: {
                            $0.kind.isEmpty && !$0.error.isEmpty && ($0.source == sourceMode || response.sections.count == 1)
                        })
                    }
                    return response.sections.first(where: { $0.source == sourceMode && $0.kind.isEmpty })
                        ?? response.sections.first(where: { $0.kind.isEmpty })
                        ?? response.sections.first
                }()

                let nextSection = matchedSection ?? SearchSection(
                    source: sourceMode,
                    kind: sectionKind,
                    label: currentSections[idx].label,
                    items: [],
                    error: "未收到下一页，请重试",
                    errorCode: "",
                    nextCursor: ""
                )
                currentSections[idx] = Self.mergeSectionPage(
                    currentSections[idx],
                    next: nextSection,
                    maxItems: Self.maxItemsPerSection
                )
                sections = currentSections
            } catch {
                guard sectionPaginationTokens[sectionId] == token else { return }
                sectionPaginationTokens.removeValue(forKey: sectionId)
                loadingMoreSections.remove(sectionId)
                sectionPaginationTasks.removeValue(forKey: sectionId)
                guard !isCancellationError(error), isActive, submittedQuery == querySnapshot else {
                    return
                }
                guard var currentSections = sections,
                      let idx = currentSections.firstIndex(where: { $0.id == sectionId }) else {
                    return
                }
                let errDetail = browseErrorDetail(from: error)
                let failedSection = SearchSection(
                    source: sourceMode,
                    kind: sectionKind,
                    label: currentSections[idx].label,
                    items: [],
                    error: errDetail.message,
                    errorCode: errDetail.code,
                    nextCursor: ""
                )
                currentSections[idx] = Self.mergeSectionPage(
                    currentSections[idx],
                    next: failedSection,
                    maxItems: Self.maxItemsPerSection
                )
                sections = currentSections
            }
        }
    }

    private func removeRecent(_ word: String) async {
        let backup = suggest.recent
        inlineErrorBanner = nil
        if word.isEmpty {
            suggest.recent.removeAll()
        } else {
            suggest.recent.removeAll { $0 == word }
        }
        do {
            try await client.deleteRecent(query: word)
            await fetchSuggestions(for: query)
        } catch {
            suggest.recent = backup
            let message = "删除搜索记录失败：\(browseErrorDetail(from: error).message)"
            inlineErrorBanner = message
            onToast?(message)
            await fetchSuggestions(for: query)
        }
    }
}
