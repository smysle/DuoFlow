import SwiftUI

public struct HistoryView: View {
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    private let modeInfos: [ModeInfo]
    private let metrics: DuoLayoutMetrics
    private let oledBlack: Bool
    public let refreshToken: Int
    private let isActive: Bool
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    public let onHistoryMutated: ((CoreMode?, String?) -> Void)?
    public let onToast: ((String) -> Void)?

    @State private var items: [MediaCard] = []
    @State private var isLoading: Bool = true
    @State private var error: ErrorDetail?
    @State private var selectedSource: CoreMode?
    @State private var isManaging: Bool = false
    @State private var showDownloads = false
    @State private var showClearAllConfirmation: Bool = false
    @State private var isClearingAll: Bool = false
    @State private var deletingKeys: Set<String> = []
    @State private var hasLoadedOnce: Bool = false
    @State private var dirtyWhileInactive: Bool = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        refreshToken: Int = 0,
        isActive: Bool = true,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onHistoryMutated: ((CoreMode?, String?) -> Void)? = nil,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self.imageLoader = imageLoader
        self.modeInfos = modeInfos
        self.metrics = metrics
        self.oledBlack = oledBlack
        self.refreshToken = refreshToken
        self.isActive = isActive
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onHistoryMutated = onHistoryMutated
        self.onToast = onToast
    }

    private var availableSources: [CoreMode] {
        var seen: Set<CoreMode> = []
        var ordered: [CoreMode] = []
        for card in items where seen.insert(card.source).inserted {
            ordered.append(card.source)
        }
        return ordered
    }

    private var filteredItems: [MediaCard] {
        guard let selectedSource else { return items }
        return items.filter { $0.source == selectedSource }
    }

    private var effectiveWidth: CGFloat {
        metrics.contentSize.width > 0 ? metrics.contentSize.width : metrics.containerSize.width
    }

    private var isSingleColumn: Bool {
        !metrics.supportsSideBySide && effectiveWidth < 520
    }

    private var gridColumnCount: Int {
        isSingleColumn ? 1 : max(2, metrics.gridColumns(forAspect: "16:9"))
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            if availableSources.count > 1 {
                sourceFilterBar
            }
            Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
            contentBody
        }
        .background(DuoTheme.canvasBackground(oledBlack: oledBlack).ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear {
            if isActive && (!hasLoadedOnce || dirtyWhileInactive) {
                reloadHistory()
            } else if !isActive {
                dirtyWhileInactive = true
            }
        }
        .onChange(of: refreshToken) { _, _ in
            if isActive {
                reloadHistory()
            } else {
                dirtyWhileInactive = true
            }
        }
        .onChange(of: isActive) { _, active in
            if active {
                if !hasLoadedOnce || dirtyWhileInactive {
                    reloadHistory()
                }
            } else {
                suspendHistoryLoad()
            }
        }
        .onDisappear {
            suspendHistoryLoad()
        }
        .sheet(isPresented: $showDownloads) { DownloadCenter(client: client) }
        .alert("清空全部观看历史？", isPresented: $showClearAllConfirmation) {
            Button("清空全部", role: .destructive) {
                Task { await clearAllHistory() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除所有平台的观看与阅读历史记录，此操作不可撤销。")
        }
    }

    // MARK: - Header & Source Filter

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("观看历史")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(1)
                Text("长按卡片或点管理删除记录")
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textTertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button { showDownloads = true } label: {
                Image(systemName: "arrow.down.circle").font(.title3).frame(width: 36, height: 44)
            }
            .accessibilityLabel("离线下载")
            .foregroundStyle(DuoTheme.accent)
            if !items.isEmpty {
                Button("清空全部") {
                    showClearAllConfirmation = true
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: DuoTheme.danger, compact: true, destructive: true))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isClearingAll || !deletingKeys.isEmpty)

                Button(isManaging ? "完成" : "管理") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isManaging.toggle()
                    }
                }
                .buttonStyle(DuoPillButtonStyle(active: isManaging, accent: DuoTheme.accent, compact: true))
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DuoTheme.surface.opacity(0.88).ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private var sourceFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                sourceChip(title: "全部 (\(items.count))", active: selectedSource == nil, accent: DuoTheme.accent) {
                    selectedSource = nil
                }
                ForEach(availableSources) { mode in
                    let count = items.filter { $0.source == mode }.count
                    let chipAccent = DuoTheme.accentColor(for: mode, modeInfos: modeInfos)
                    sourceChip(title: "\(modeLabel(for: mode)) (\(count))", active: selectedSource == mode, accent: chipAccent) {
                        selectedSource = mode
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(DuoTheme.surface.opacity(0.5).ignoresSafeArea(edges: .horizontal))
    }

    private func sourceChip(title: String, active: Bool, accent: Color, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(DuoPillButtonStyle(active: active, accent: accent, compact: true))
    }

    // MARK: - Content

    @ViewBuilder
    private var contentBody: some View {
        if isLoading && items.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(DuoTheme.accent)
                Text("正在同步观看历史…")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error, items.isEmpty {
            VStack {
                DuoErrorBanner(
                    message: error.message,
                    action: error.action,
                    accent: DuoTheme.accent,
                    onRetry: { Task { await loadHistory() } },
                    onOpenLogin: onOpenLogin.map { cb in { cb(selectedSource ?? .douyin) } },
                    onOpenSettings: onOpenSettings
                )
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredItems.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.largeTitle)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("还没有观看或阅读记录")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                Button("刷新") {
                    Task { await loadHistory() }
                }
                .buttonStyle(DuoPillButtonStyle(active: false))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let entries = stableCardEntries(filteredItems)
            let singleColumn = isSingleColumn
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: 14, alignment: .top),
                count: max(1, gridColumnCount)
            )
            // Unified ScrollView + LazyVGrid preserves scroll identity across folded/unfolded transitions.
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: columns, spacing: singleColumn ? 12 : 16) {
                    ForEach(entries) { entry in
                        Group {
                            if singleColumn {
                                historyListRow(card: entry.card)
                            } else {
                                historyGridCard(card: entry.card)
                            }
                        }
                        .contextMenu {
                            historyContextMenu(for: entry.card)
                        }
                    }
                }
                .padding(.horizontal, singleColumn ? 14 : 16)
                .padding(.vertical, singleColumn ? 12 : 16)
                .padding(.bottom, 24)
            }
            .refreshable {
                await loadHistory()
            }
        }
    }

    // MARK: - History Row (Folded List)

    private func historyListRow(card: MediaCard) -> some View {
        let accent = DuoTheme.accentColor(for: card.source, modeInfos: modeInfos)
        let isDeleting = deletingKeys.contains(card.uniqueKey)
        let thumbnailWidth: CGFloat = effectiveWidth < 400 ? 120 : 142

        return HStack(spacing: 12) {
            Button {
                onOpenCard(card, playbackQueue(for: card))
            } label: {
                HStack(spacing: 12) {
                    MediaCardCoverView(
                        card: card,
                        ratio: 16.0 / 9.0,
                        accent: accent,
                        imageLoader: imageLoader,
                        cornerRadius: 10,
                        showSourceBadge: true,
                        sourceLabel: modeLabel(for: card.source),
                        onAccentColor: DuoTheme.onAccentColor(for: card.source, modeInfos: modeInfos),
                        showTopTrailingBadge: false,
                        showBottomLeadingBadge: false,
                        bottomTrailingBadge: resumeTimestampText(for: card)
                    )
                    .frame(width: thumbnailWidth)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(card.title.isEmpty ? "未命名" : card.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(2)

                        if let resumeLine = resumeSummaryText(for: card) {
                            Text(resumeLine)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                        }

                        let sub = card.subtitle.isEmpty ? card.author : card.subtitle
                        if !sub.isEmpty {
                            Text(sub)
                                .font(.caption)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isManaging {
                Button {
                    Task { await deleteCard(card) }
                } label: {
                    Image(systemName: "trash.circle.fill")
                        .font(.title3)
                        .foregroundStyle(DuoTheme.danger)
                        .frame(minWidth: 40, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDeleting || isClearingAll)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DuoTheme.surface)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
        )
    }

    // MARK: - History Grid Card (Unfolded, Reusing MediaCardTile)

    private func historyGridCard(card: MediaCard) -> some View {
        let accent = DuoTheme.accentColor(for: card.source, modeInfos: modeInfos)
        let isDeleting = deletingKeys.contains(card.uniqueKey)

        return ZStack(alignment: .topTrailing) {
            MediaCardTile(
                card: card,
                aspect: "16:9",
                accent: accent,
                imageLoader: imageLoader,
                showSourceBadge: true,
                sourceLabel: modeLabel(for: card.source),
                onAccentColor: DuoTheme.onAccentColor(for: card.source, modeInfos: modeInfos),
                showTopTrailingBadge: !isManaging,
                showBottomLeadingBadge: false,
                subtitleOverride: resumeSummaryText(for: card),
                bottomTrailingBadgeOverride: resumeTimestampText(for: card)
            ) {
                onOpenCard(card, playbackQueue(for: card))
            }

            if isManaging {
                Button {
                    Task { await deleteCard(card) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(DuoTheme.textPrimary, DuoTheme.danger)
                        .shadow(color: .black.opacity(0.4), radius: 4)
                        .padding(6)
                        .frame(minWidth: 36, minHeight: 36, alignment: .topTrailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDeleting || isClearingAll)
            }
        }
    }

    @ViewBuilder
    private func historyContextMenu(for card: MediaCard) -> some View {
        let isAudio = card.isRadioCard || card.source.isAudioMode(modeInfos: modeInfos)
        let actionTitle = card.isBook(in: modeInfos) ? "继续阅读" : (isAudio ? "继续收听" : "继续观看")
        let actionIcon = card.isBook(in: modeInfos) ? "book.fill" : (isAudio ? "headphones" : "play.fill")
        Button {
            onOpenCard(card, playbackQueue(for: card))
        } label: {
            Label(actionTitle, systemImage: actionIcon)
        }

        Button(role: .destructive) {
            Task { await deleteCard(card) }
        } label: {
            Label("删除此条记录", systemImage: "trash")
        }
    }

    // MARK: - Queue & Formatting Helpers

    /// Returns a same-source vertical short-feed queue only for single-episode short videos;
    /// returns `[]` for all other items so mixed-platform history entries never merge into one queue.
    private func playbackQueue(for card: MediaCard) -> [MediaCard] {
        guard card.source.isShortFeedDefault && card.isVertical && card.totalEpisodes <= 1 else {
            return []
        }
        return filteredItems.filter {
            $0.source == card.source && $0.isVertical && $0.totalEpisodes <= 1
        }
    }

    private func resumeEpisodeBadge(for card: MediaCard) -> String? {
        if card.isRadioCard || card.isLive {
            return card.badge.isEmpty ? nil : card.badge
        }
        if card.episode > 0 && card.totalEpisodes > 0 {
            return card.isBook(in: modeInfos)
                ? "第\(card.episode)/\(card.totalEpisodes)章"
                : "第\(card.episode)/\(card.totalEpisodes)集"
        }
        if card.episode > 0 {
            return card.isBook(in: modeInfos) ? "第\(card.episode)章" : "第\(card.episode)集"
        }
        if !card.badge.isEmpty {
            return card.badge
        }
        return nil
    }

    private func resumeTimestampText(for card: MediaCard) -> String? {
        guard !card.isBook(in: modeInfos) && !card.isRadioCard && !card.isLive else { return nil }
        if card.progressSec > 0 && card.durationSec > 0 {
            return "\(DuoFormatters.duration(card.progressSec)) / \(DuoFormatters.duration(card.durationSec))"
        }
        if card.progressSec > 0 {
            return DuoFormatters.duration(card.progressSec)
        }
        if card.durationSec > 0 {
            return DuoFormatters.duration(card.durationSec)
        }
        return nil
    }

    private func resumeSummaryText(for card: MediaCard) -> String? {
        var parts: [String] = []
        if let ep = resumeEpisodeBadge(for: card) {
            parts.append(ep)
        }
        if card.progressSec > 0 && !card.isBook(in: modeInfos) && !card.isRadioCard && !card.isLive {
            let verb = (card.source.isAudioMode(modeInfos: modeInfos) || card.isRadioCard) ? "听到" : "看到"
            parts.append("\(verb) \(DuoFormatters.duration(card.progressSec))")
        }
        if parts.isEmpty, !card.subtitle.isEmpty {
            return card.subtitle
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func modeLabel(for mode: CoreMode) -> String {
        modeInfos.first(where: { $0.id == mode })?.label ?? mode.fallbackLabel
    }

    // MARK: - Networking

    private func reloadHistory() {
        loadTask?.cancel()
        loadTask = Task {
            await loadHistory()
        }
    }

    private func suspendHistoryLoad() {
        if isLoading { dirtyWhileInactive = true }
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    private func loadHistory() async {
        guard !Task.isCancelled, !isClearingAll else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        // 下拉刷新和自动刷新可能并发，只接收最后一次请求，排除仍在删除的记录。
        let pendingDeletes = deletingKeys
        dirtyWhileInactive = false
        isLoading = true
        error = nil
        defer {
            if generation == loadGeneration {
                isLoading = false
                if Task.isCancelled { dirtyWhileInactive = true }
            }
        }
        do {
            let response = try await client.history(limit: 80)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let fetched = response.filter { !pendingDeletes.contains($0.uniqueKey) }
            items = fetched
            hasLoadedOnce = true
            if let selectedSource, !fetched.contains(where: { $0.source == selectedSource }) {
                self.selectedSource = nil
            }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let detail = browseErrorDetail(from: error)
            self.error = detail
            if !items.isEmpty {
                onToast?(detail.message)
            }
        }
    }

    private func deleteCard(_ card: MediaCard) async {
        let key = card.uniqueKey
        guard !deletingKeys.contains(key), !isClearingAll else { return }
        suspendHistoryLoad()
        deletingKeys.insert(key)

        withAnimation(.easeInOut(duration: 0.2)) {
            items.removeAll { $0.source == card.source && $0.id == card.id }
            if let activeSource = selectedSource, !items.contains(where: { $0.source == activeSource }) {
                selectedSource = nil
            }
            if items.isEmpty {
                isManaging = false
            }
        }
        do {
            try await client.deleteHistory(source: card.source, id: card.id)
            deletingKeys.remove(key)
            onHistoryMutated?(card.source, card.id)
            onToast?("已删除「\(card.title)」")
        } catch {
            deletingKeys.remove(key)
            onToast?(browseErrorDetail(from: error).message)
            await loadHistory()
        }
    }

    private func clearAllHistory() async {
        guard !isClearingAll, deletingKeys.isEmpty else { return }
        suspendHistoryLoad()
        isClearingAll = true
        defer { isClearingAll = false }

        let backupItems = items
        let backupSource = selectedSource
        withAnimation(.easeInOut(duration: 0.2)) {
            items.removeAll()
            selectedSource = nil
            isManaging = false
        }
        do {
            try await client.clearAllHistory()
            onHistoryMutated?(nil, nil)
            onToast?("已清空全部观看历史")
        } catch {
            withAnimation(.easeInOut(duration: 0.2)) {
                items = backupItems
                selectedSource = backupSource
            }
            onToast?(browseErrorDetail(from: error).message)
        }
    }
}
