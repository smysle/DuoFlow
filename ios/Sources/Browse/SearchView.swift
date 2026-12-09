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
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    private let currentMode: CoreMode
    private let modeInfos: [ModeInfo]
    private let metrics: DuoLayoutMetrics
    private let oledBlack: Bool
    private let hiddenModes: Set<String>
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    private let onToast: ((String) -> Void)?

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
    @State private var sectionLoadMoreErrors: [String: String] = [:]
    @State private var inlineErrorBanner: String?
    @State private var suggestTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @State private var sectionPaginationTasks: [String: Task<Void, Never>] = [:]
    @State private var suppressNextSuggest: Bool = false
    @FocusState private var fieldFocused: Bool

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        currentMode: CoreMode,
        modeInfos: [ModeInfo] = [],
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        hiddenModes: Set<String> = [],
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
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
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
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
            Divider().overlay(DuoTheme.stroke)
            searchBody
        }
        .background(DuoTheme.canvasBackground(oledBlack: oledBlack).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task(id: currentMode.id) {
            suggestTask?.cancel()
            suggest = SuggestResponse(suggestions: [], hot: [], recent: suggest.recent)
            await fetchSuggestions(for: query)
        }
        .onChange(of: currentMode) { _, _ in
            guard !searchAllModes else { return }
            cancelSectionPaginationTasks()
            let activeQuery = submittedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            sections = nil
            searchError = nil
            if !activeQuery.isEmpty {
                submitSearch(activeQuery, allModes: false)
            } else {
                submittedModeLabel = ""
            }
        }
        .onChange(of: query) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resetToLanding()
            }
            if suppressNextSuggest {
                suppressNextSuggest = false
            } else {
                scheduleSuggest(for: newValue)
            }
        }
        .onDisappear {
            suggestTask?.cancel()
            searchTask?.cancel()
            cancelSectionPaginationTasks()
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
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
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
        .background(DuoTheme.surface.opacity(0.88))
    }

    private func scopePill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(selected ? accent.opacity(0.24) : DuoTheme.surfaceElevated)
                        .overlay(
                            Capsule().stroke(
                                selected ? accent.opacity(0.65) : DuoTheme.stroke,
                                lineWidth: 1
                            )
                        )
                )
        }
        .buttonStyle(.plain)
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
                            .foregroundStyle(.orange)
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
                                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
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
                        DuoErrorBanner(
                            message: searchError.message,
                            action: searchError.action,
                            accent: accent,
                            onRetry: {
                                submitSearch(submittedQuery.isEmpty ? query : submittedQuery, allModes: searchAllModes)
                            },
                            onOpenLogin: onOpenLogin.map { cb in { cb(currentMode) } },
                            onOpenSettings: onOpenSettings
                        )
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
            }

            let columns = [GridItem(.adaptive(minimum: 112), spacing: 8, alignment: .leading)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(entries) { entry in
                    HStack(spacing: 6) {
                        Button {
                            selectSuggestionAndSearch(entry.word)
                        } label: {
                            Text(entry.word)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 2)

                        Button {
                            Task { await removeRecent(entry.word) }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(DuoTheme.textTertiary)
                                .padding(3)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 11)
                    .padding(.trailing, 7)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(DuoTheme.surfaceElevated)
                            .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                    )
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
        let displayedSections: [SearchSection] = {
            if submittedAllModes && !hiddenModes.isEmpty {
                return sections.filter { !hiddenModes.contains($0.source.id) }
            }
            return sections
        }()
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

    private func searchSectionBlock(section: SearchSection) -> some View {
        let sectionAccent = DuoTheme.accentColor(for: section.source, modeInfos: modeInfos)
        let entries = stableCardEntries(section.items)
        let aspectRuns = splitAspectRuns(entries)
        let isLoadingMore = loadingMoreSections.contains(section.id)
        let loadMoreErr = sectionLoadMoreErrors[section.id]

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

            if !section.error.isEmpty && section.items.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(section.error)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DuoTheme.surface)
                )
            } else if section.items.isEmpty {
                Text("该平台无匹配内容")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textTertiary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(aspectRuns) { run in
                        let columnCount = metrics.gridColumns(forAspect: run.gridAspect)
                        let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: columnCount)
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(run.entries) { entry in
                                let tileAspect = browseCardAspect(
                                    for: entry.card,
                                    modeIsVertical: entry.card.isVertical && !entry.card.isLive
                                )
                                MediaCardTile(
                                    card: entry.card,
                                    aspect: tileAspect,
                                    accent: sectionAccent,
                                    imageLoader: imageLoader
                                ) {
                                    onOpenCard(entry.card, section.items)
                                }
                                .onAppear {
                                    if !submittedAllModes,
                                       !section.nextCursor.isEmpty,
                                       !isLoadingMore,
                                       loadMoreErr == nil,
                                       section.items.count < 200,
                                       entry.index >= max(0, section.items.count - 4) {
                                        loadMoreSection(section)
                                    }
                                }
                            }
                        }
                    }

                    if isLoadingMore {
                        HStack(spacing: 8) {
                            ProgressView().tint(sectionAccent)
                            Text("正在加载更多 \(section.label) 结果…")
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    } else if let loadMoreErr {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(loadMoreErr)
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Button("重试") {
                                loadMoreSection(section)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: sectionAccent))
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(DuoTheme.surface)
                        )
                    } else if !section.nextCursor.isEmpty {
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
            let cardAspect = browseCardAspect(
                for: entry.card,
                modeIsVertical: entry.card.isVertical && !entry.card.isLive
            )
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
        loadingMoreSections.removeAll()
        sectionLoadMoreErrors.removeAll()
    }

    private func resetToLanding() {
        searchTask?.cancel()
        searchTask = nil
        cancelSectionPaginationTasks()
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
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await fetchSuggestions(for: text)
        }
    }

    private func fetchSuggestions(for text: String) async {
        let requestMode = currentMode
        do {
            let fetched = try await client.suggest(query: text, mode: requestMode)
            guard !Task.isCancelled, requestMode == currentMode else { return }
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
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        suggestTask?.cancel()
        searchTask?.cancel()
        cancelSectionPaginationTasks()
        fieldFocused = false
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
                guard !Task.isCancelled else { return }
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                let filteredSections = (allModes && !hiddenModes.isEmpty)
                    ? response.sections.filter { !hiddenModes.contains($0.source.id) }
                    : response.sections
                sections = filteredSections
                isSearching = false
                await fetchSuggestions(for: "")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                searchError = browseErrorDetail(from: error)
                isSearching = false
            }
        }
    }

    private func loadMoreSection(_ section: SearchSection) {
        let cursor = section.nextCursor
        let querySnapshot = submittedQuery
        guard !cursor.isEmpty,
              !querySnapshot.isEmpty,
              !loadingMoreSections.contains(section.id) else {
            return
        }

        let sectionId = section.id
        let sourceMode = section.source
        sectionPaginationTasks[sectionId]?.cancel()
        loadingMoreSections.insert(sectionId)
        sectionLoadMoreErrors.removeValue(forKey: sectionId)

        sectionPaginationTasks[sectionId] = Task {
            do {
                let response = try await client.search(query: querySnapshot, mode: sourceMode, cursor: cursor)
                guard !Task.isCancelled, submittedQuery == querySnapshot else {
                    loadingMoreSections.remove(sectionId)
                    sectionPaginationTasks.removeValue(forKey: sectionId)
                    return
                }
                loadingMoreSections.remove(sectionId)
                sectionPaginationTasks.removeValue(forKey: sectionId)

                guard var currentSections = sections,
                      let idx = currentSections.firstIndex(where: { $0.id == sectionId }) else {
                    return
                }

                if let nextSection = response.sections.first(where: { $0.id == sectionId })
                    ?? response.sections.first(where: { $0.source == sourceMode })
                    ?? response.sections.first
                {
                    let existingKeys = Set(currentSections[idx].items.map(\.uniqueKey))
                    let freshItems = nextSection.items.filter { !existingKeys.contains($0.uniqueKey) }
                    currentSections[idx].items.append(contentsOf: freshItems)
                    let cursorAdvanced = !nextSection.nextCursor.isEmpty && nextSection.nextCursor != cursor
                    currentSections[idx].nextCursor = cursorAdvanced ? nextSection.nextCursor : ""
                    if !nextSection.error.isEmpty {
                        sectionLoadMoreErrors[sectionId] = nextSection.error
                    }
                    sections = currentSections
                } else {
                    currentSections[idx].nextCursor = ""
                    sections = currentSections
                }
            } catch is CancellationError {
                loadingMoreSections.remove(sectionId)
                sectionPaginationTasks.removeValue(forKey: sectionId)
            } catch {
                loadingMoreSections.remove(sectionId)
                sectionPaginationTasks.removeValue(forKey: sectionId)
                guard submittedQuery == querySnapshot else { return }
                sectionLoadMoreErrors[sectionId] = browseErrorDetail(from: error).message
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
