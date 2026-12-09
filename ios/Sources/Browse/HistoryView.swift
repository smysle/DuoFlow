import SwiftUI

public struct HistoryView: View {
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    private let modeInfos: [ModeInfo]
    private let metrics: DuoLayoutMetrics
    private let oledBlack: Bool
    public let refreshToken: Int
    private let onOpenCard: (MediaCard, [MediaCard]) -> Void
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    public let onToast: ((String) -> Void)?

    @State private var items: [MediaCard] = []
    @State private var isLoading: Bool = true
    @State private var error: ErrorDetail?
    @State private var selectedSource: CoreMode?
    @State private var isManaging: Bool = false
    @State private var showClearAllConfirmation: Bool = false
    @State private var isClearingAll: Bool = false

    public init(
        client: any CoreClientProtocol,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        refreshToken: Int = 0,
        onOpenCard: @escaping (MediaCard, [MediaCard]) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self.imageLoader = imageLoader
        self.modeInfos = modeInfos
        self.metrics = metrics
        self.oledBlack = oledBlack
        self.refreshToken = refreshToken
        self.onOpenCard = onOpenCard
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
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

    private var gridColumnCount: Int {
        metrics.gridColumns(forAspect: "16:9")
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            if availableSources.count > 1 {
                sourceFilterBar
            }
            Divider().overlay(DuoTheme.stroke)
            contentBody
        }
        .background(DuoTheme.canvasBackground(oledBlack: oledBlack).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task(id: refreshToken) {
            await loadHistory()
        }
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
                Text("长按卡片或点管理删除记录")
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textTertiary)
            }

            Spacer()

            if !items.isEmpty {
                Button("清空全部") {
                    showClearAllConfirmation = true
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: DuoTheme.danger))
                .disabled(isClearingAll)

                Button(isManaging ? "完成" : "管理") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isManaging.toggle()
                    }
                }
                .buttonStyle(DuoPillButtonStyle(active: isManaging, accent: DuoTheme.accent))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DuoTheme.surface.opacity(0.88))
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
        .background(DuoTheme.surface.opacity(0.5))
    }

    private func sourceChip(title: String, active: Bool, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(active ? accent.opacity(0.24) : DuoTheme.surfaceElevated)
                        .overlay(
                            Capsule().stroke(
                                active ? accent.opacity(0.65) : DuoTheme.stroke,
                                lineWidth: 1
                            )
                        )
                )
        }
        .buttonStyle(.plain)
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
            let isSingleColumn = gridColumnCount == 1
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: 14, alignment: .top),
                count: max(1, gridColumnCount)
            )
            // Unified ScrollView + LazyVGrid preserves scroll identity across folded/unfolded transitions.
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: columns, spacing: isSingleColumn ? 12 : 16) {
                    ForEach(entries) { entry in
                        Group {
                            if isSingleColumn {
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
                .padding(.horizontal, isSingleColumn ? 14 : 16)
                .padding(.vertical, isSingleColumn ? 12 : 16)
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
        let progress = progressFraction(for: card)

        return HStack(spacing: 12) {
            Button {
                onOpenCard(card, playbackQueue(for: card))
            } label: {
                HStack(spacing: 12) {
                    Color.clear
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .frame(width: 142)
                        .overlay {
                            CoverAsyncImage(
                                urlString: card.cover,
                                source: card.source,
                                loader: imageLoader,
                                contentMode: .fill
                            )
                        }
                        .overlay(alignment: .topLeading) {
                            Text(modeLabel(for: card.source))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DuoTheme.onAccentColor(for: card.source))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accent.opacity(0.9)))
                                .padding(5)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if let timeBadge = resumeTimestampText(for: card) {
                                Text(timeBadge)
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.black.opacity(0.75)))
                                    .padding(5)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if let progress {
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Rectangle().fill(Color.white.opacity(0.28))
                                        Rectangle().fill(accent).frame(width: geo.size.width * progress)
                                    }
                                }
                                .frame(height: 3)
                            }
                        }
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))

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
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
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

        return ZStack(alignment: .topTrailing) {
            MediaCardTile(
                card: card,
                aspect: "16:9",
                accent: accent,
                imageLoader: imageLoader,
                showSourceBadge: true,
                sourceLabel: modeLabel(for: card.source),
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
                        .foregroundStyle(.white, .red)
                        .shadow(color: .black.opacity(0.4), radius: 4)
                }
                .buttonStyle(.plain)
                .padding(6)
            }
        }
    }

    @ViewBuilder
    private func historyContextMenu(for card: MediaCard) -> some View {
        Button {
            onOpenCard(card, playbackQueue(for: card))
        } label: {
            Label(card.source.isReaderMode ? "继续阅读" : "继续观看", systemImage: card.source.isReaderMode ? "book.fill" : "play.fill")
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

    private func progressFraction(for card: MediaCard) -> CGFloat? {
        guard card.progressSec > 0, card.durationSec > 0 else { return nil }
        return min(1.0, max(0.03, CGFloat(card.progressSec) / CGFloat(card.durationSec)))
    }

    private func resumeEpisodeBadge(for card: MediaCard) -> String? {
        if card.episode > 0 && card.totalEpisodes > 0 {
            return card.source.isReaderMode
                ? "第\(card.episode)/\(card.totalEpisodes)章"
                : "第\(card.episode)/\(card.totalEpisodes)集"
        }
        if card.episode > 0 {
            return card.source.isReaderMode ? "第\(card.episode)章" : "第\(card.episode)集"
        }
        if !card.badge.isEmpty {
            return card.badge
        }
        return nil
    }

    private func resumeTimestampText(for card: MediaCard) -> String? {
        guard !card.source.isReaderMode else { return nil }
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
        if card.progressSec > 0 && !card.source.isReaderMode {
            let verb = card.source.isAudioMode ? "听到" : "看到"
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

    private func loadHistory() async {
        isLoading = true
        error = nil
        do {
            let fetched = try await client.history(limit: 80)
            guard !Task.isCancelled else { return }
            items = fetched
            if let selectedSource, !fetched.contains(where: { $0.source == selectedSource }) {
                self.selectedSource = nil
            }
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            let detail = browseErrorDetail(from: error)
            self.error = detail
            self.isLoading = false
            if !items.isEmpty {
                onToast?(detail.message)
            }
        }
    }

    private func deleteCard(_ card: MediaCard) async {
        let backupItems = items
        let backupSource = selectedSource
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
            onToast?("已删除「\(card.title)」")
        } catch {
            withAnimation(.easeInOut(duration: 0.2)) {
                items = backupItems
                selectedSource = backupSource
            }
            onToast?(browseErrorDetail(from: error).message)
        }
    }

    private func clearAllHistory() async {
        guard !isClearingAll else { return }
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
