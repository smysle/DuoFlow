import SwiftUI

// MARK: - LiveChannel Convenience

public extension LiveChannel {
    /// Canonical `MediaCard` representation for playing a TVBox IPTV live channel.
    var asMediaCard: MediaCard {
        MediaCard(
            source: .tvbox,
            id: id,
            title: name,
            subtitle: group,
            cover: logo,
            aspect: "16:9",
            isLive: true
        )
    }
}

// MARK: - IPTV Live Groups & Channels View

/// Fetches `client.liveGroups()` and adapts to iPhone Duo posture without tearing down
/// search focus or channel scroll state across fold/unfold transitions:
/// - Unfolded Duo (`metrics.supportsSideBySide`): left groups sidebar (28%, non-crease-crushed) + adaptive channel grid
/// - Folded / compact / portrait: top horizontal scrollable group pills + adaptive channel grid
public struct LiveGroupsView: View {
    private struct StableGroupItem: Identifiable {
        let id: String
        let index: Int
        let group: LiveGroup
    }

    private struct StableChannelItem: Identifiable {
        let id: String
        let channel: LiveChannel
    }

    public let client: any CoreClientProtocol
    @ObservedObject public var postureStore: DuoPostureStore
    public let imageLoader: (any CoverImageLoaderProtocol)?
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let onOpenSources: (() -> Void)?
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onOpenSettings: (() -> Void)?
    public let onToast: ((String) -> Void)?
    public let onPlayChannel: (LiveChannel, [LiveChannel]) -> Void

    @State private var groups: [LiveGroup] = []
    @State private var stableGroups: [StableGroupItem] = []
    @State private var cachedAllChannels: [LiveChannel] = []
    @State private var selectedGroupIndex: Int = 0
    @State private var searchQuery: String = ""
    @State private var isLoading: Bool = true
    @State private var loadError: Error?
    @State private var actionError: String = ""

    public init(
        client: any CoreClientProtocol,
        postureStore: DuoPostureStore,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onPlayChannel: @escaping (LiveChannel, [LiveChannel]) -> Void
    ) {
        self.client = client
        self._postureStore = ObservedObject(wrappedValue: postureStore)
        self.imageLoader = imageLoader
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onOpenSources = onOpenSources
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
        self.onPlayChannel = onPlayChannel
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: .tvbox, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var clampedGroupIndex: Int {
        guard !groups.isEmpty else { return 0 }
        return min(max(selectedGroupIndex, 0), groups.count - 1)
    }

    private static func makeStableGroups(from groups: [LiveGroup]) -> [StableGroupItem] {
        var counts: [String: Int] = [:]
        return groups.enumerated().map { index, group in
            let base = group.name.isEmpty ? "__default__" : group.name
            let seen = counts[base, default: 0]
            counts[base] = seen + 1
            let stableId = seen == 0 ? base : "\(base)#\(seen)"
            return StableGroupItem(id: stableId, index: index, group: group)
        }
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeChannels: [LiveChannel] {
        guard !groups.isEmpty else { return [] }
        let query = trimmedSearchQuery
        if query.isEmpty {
            return groups[clampedGroupIndex].channels
        }
        return cachedAllChannels.filter { channel in
            channel.name.localizedCaseInsensitiveContains(query)
                || channel.group.localizedCaseInsensitiveContains(query)
        }
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 164), spacing: 10)]
    }

    private var selectedStableGroupID: String? {
        guard clampedGroupIndex >= 0, clampedGroupIndex < stableGroups.count else { return nil }
        return stableGroups[clampedGroupIndex].id
    }

    private func stableChannelItems(from channels: [LiveChannel]) -> [StableChannelItem] {
        var counts: [String: Int] = [:]
        return channels.map { channel in
            let base = "\(channel.group)|\(channel.id)"
            let seen = counts[base, default: 0]
            counts[base] = seen + 1
            let stableId = seen == 0 ? base : "\(base)#\(seen)"
            return StableChannelItem(id: stableId, channel: channel)
        }
    }

    public var body: some View {
        Group {
            if isLoading && groups.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(accentColor)
                    Text("正在加载直播频道…")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                emptyOrErrorStateView
            } else {
                adaptiveGroupsContent
            }
        }
        .background(canvasBackground)
        .tint(accentColor)
        .environment(\.colorScheme, .dark)
        .task {
            await loadGroups()
        }
    }

    // MARK: - Empty / Error State (Always exposes "前往片源管理" CTA when 0 groups)

    private var emptyOrErrorStateView: some View {
        VStack(spacing: 16) {
            if let loadError {
                DuoErrorBanner(
                    message: loadError.localizedDescription,
                    action: (loadError as? CoreAPIError)?.detail.action ?? .retry,
                    accent: accentColor,
                    onRetry: { Task { await loadGroups() } },
                    onOpenLogin: onOpenLogin.map { cb in { cb(.tvbox) } },
                    onOpenSettings: onOpenSettings
                )
            } else {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 40))
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("还没有直播频道")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Text("在「片源管理」中添加 M3U/TXT 直播源或含直播列表的订阅源后即可观看。")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            HStack(spacing: 10) {
                if let onOpenSources {
                    Button {
                        onOpenSources()
                    } label: {
                        Label("前往片源管理", systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))
                }

                if loadError == nil {
                    Button {
                        Task { await loadGroups() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Identity-Preserving Adaptive Layout

    private var adaptiveGroupsContent: some View {
        DuoAdaptiveSidebarLayout(
            isSideBySide: metrics.supportsSideBySide,
            sidebarRatio: 0.28,
            minSidebarWidth: 168,
            maxSidebarWidth: 280,
            maxTopBarHeightRatio: 0.35
        ) {
            groupsSidebar
        } topBar: {
            foldedGroupPillsBar
        } detail: {
            VStack(spacing: 0) {
                if !actionError.isEmpty {
                    refreshErrorBanner
                }
                searchBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                channelGrid(columns: gridColumns)
            }
            .background(canvasBackground)
        }
    }

    private var refreshErrorBanner: some View {
        DuoInlineErrorBanner(message: actionError) {
            actionError = ""
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    private var groupsSidebar: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(stableGroups) { item in
                    let selected = item.index == clampedGroupIndex && trimmedSearchQuery.isEmpty
                    Button {
                        searchQuery = ""
                        selectedGroupIndex = item.index
                    } label: {
                        HStack(spacing: 8) {
                            Text(item.group.name.isEmpty ? "默认分组" : item.group.name)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("\(item.group.channels.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(selected ? accentColor : DuoTheme.textTertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(selected ? accentColor.opacity(0.24) : Color.clear)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(selected ? accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
                                )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var foldedGroupPillsBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(stableGroups) { item in
                        let selected = item.index == clampedGroupIndex && trimmedSearchQuery.isEmpty
                        Button {
                            searchQuery = ""
                            selectedGroupIndex = item.index
                        } label: {
                            Text("\(item.group.name.isEmpty ? "默认" : item.group.name) \(item.group.channels.count)")
                        }
                        .buttonStyle(DuoPillButtonStyle(active: selected, accent: accentColor, compact: true))
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .onAppear {
                if let targetID = selectedStableGroupID {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
            .onChange(of: selectedStableGroupID) { _, targetID in
                guard let targetID else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(DuoTheme.textTertiary)
            TextField("筛选频道名称…", text: $searchQuery)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(DuoTheme.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private func channelGrid(columns: [GridItem]) -> some View {
        let channels = activeChannels
        let queryEmpty = trimmedSearchQuery.isEmpty
        let queueChannels = cachedAllChannels.isEmpty ? channels : cachedAllChannels
        if channels.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "tv.slash")
                    .font(.title2)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text(queryEmpty ? "该分组暂无频道" : "没有匹配的频道")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = stableChannelItems(from: channels)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(items) { item in
                        channelCard(item.channel, queue: queueChannels, isSearching: !queryEmpty)
                    }
                }
                .padding(14)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await loadGroups()
            }
        }
    }

    private func channelCard(_ channel: LiveChannel, queue: [LiveChannel], isSearching: Bool) -> some View {
        let card = channel.asMediaCard
        return Button {
            onPlayChannel(channel, queue)
        } label: {
            HStack(spacing: 8) {
                if let imageLoader, !card.cover.isEmpty {
                    CoverAsyncImage(urlString: card.cover, source: card.source, loader: imageLoader, contentMode: .fit)
                        .frame(width: 40, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Image(systemName: "tv.fill")
                        .font(.footnote)
                        .foregroundStyle(accentColor)
                        .frame(width: 40, height: 28)
                        .background(accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if channel.urls.count > 1 {
                        Text("\(channel.urls.count) 条线路")
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                    } else if isSearching && !card.subtitle.isEmpty {
                        Text(card.subtitle)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Networking

    @MainActor
    private func loadGroups() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let fetched = try await client.liveGroups()
            guard !Task.isCancelled else { return }
            groups = fetched
            stableGroups = Self.makeStableGroups(from: fetched)
            cachedAllChannels = fetched.flatMap(\.channels)
            actionError = ""
            if selectedGroupIndex >= fetched.count {
                selectedGroupIndex = 0
            }
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            if !groups.isEmpty {
                let message = "刷新直播频道失败：\(error.localizedDescription)"
                actionError = message
                onToast?(message)
            } else {
                loadError = error
            }
        }
    }
}
