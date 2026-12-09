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
/// - Folded / compact / portrait: top horizontal scrollable group pills + 2-column channel grid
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
    public let onPlayChannel: (LiveChannel, [LiveChannel]) -> Void

    @State private var groups: [LiveGroup] = []
    @State private var selectedGroupIndex: Int = 0
    @State private var searchQuery: String = ""
    @State private var isLoading: Bool = true
    @State private var loadError: Error?

    public init(
        client: any CoreClientProtocol,
        postureStore: DuoPostureStore,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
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

    private var stableGroups: [StableGroupItem] {
        var counts: [String: Int] = [:]
        return groups.enumerated().map { index, group in
            let base = group.name.isEmpty ? "__default__" : group.name
            let seen = counts[base, default: 0]
            counts[base] = seen + 1
            let stableId = seen == 0 ? base : "\(base)#\(seen)"
            return StableGroupItem(id: stableId, index: index, group: group)
        }
    }

    /// Full flattened channel list across all groups so channel stepping crosses group boundaries seamlessly.
    private var allChannels: [LiveChannel] {
        groups.flatMap(\.channels)
    }

    private var activeChannels: [LiveChannel] {
        guard !groups.isEmpty else { return [] }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return groups[clampedGroupIndex].channels
        }
        return allChannels.filter { channel in
            channel.name.localizedCaseInsensitiveContains(query)
                || channel.group.localizedCaseInsensitiveContains(query)
        }
    }

    private var gridColumns: [GridItem] {
        if metrics.supportsSideBySide {
            return [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 12)]
        }
        return [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]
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
        .preferredColorScheme(.dark)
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
                    .buttonStyle(
                        DuoSolidButtonStyle(
                            accent: accentColor,
                            onAccent: DuoTheme.onAccentColor(for: .tvbox)
                        )
                    )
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
        let sideBySide = metrics.supportsSideBySide
        return LiveGroupsAdaptiveLayout(isSideBySide: sideBySide, sidebarRatio: 0.28) {
            // Slot 0: ALWAYS Search + Channel Grid -> stable identity across fold/unfold transitions.
            VStack(spacing: 0) {
                searchBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                channelGrid(columns: gridColumns)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(canvasBackground)

            // Slot 1: Unfolded left groups sidebar (28% width, never snapped/crushed by physical crease).
            ZStack {
                if sideBySide {
                    groupsSidebar
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .opacity(sideBySide ? 1 : 0)
            .allowsHitTesting(sideBySide)
            .accessibilityHidden(!sideBySide)

            // Slot 2: Hairline divider.
            Rectangle()
                .fill(DuoTheme.stroke)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            // Slot 3: Folded/compact top horizontal group pills strip.
            ZStack {
                if !sideBySide {
                    foldedGroupPillsBar
                }
            }
            .opacity(sideBySide ? 0 : 1)
            .allowsHitTesting(!sideBySide)
            .accessibilityHidden(sideBySide)
        }
        .animation(.easeInOut(duration: 0.2), value: sideBySide)
    }

    private var groupsSidebar: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(stableGroups) { item in
                    let selected = item.index == clampedGroupIndex
                        && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                            RoundedRectangle(cornerRadius: 10)
                                .fill(selected ? accentColor.opacity(0.24) : Color.clear)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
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
        .background(DuoTheme.surface.opacity(0.7))
    }

    private var foldedGroupPillsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(stableGroups) { item in
                    let selected = item.index == clampedGroupIndex
                        && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button {
                        searchQuery = ""
                        selectedGroupIndex = item.index
                    } label: {
                        Text("\(item.group.name.isEmpty ? "默认" : item.group.name) \(item.group.channels.count)")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: selected, accent: accentColor))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(DuoTheme.surface.opacity(0.7))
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
        .background(RoundedRectangle(cornerRadius: 10).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private func channelGrid(columns: [GridItem]) -> some View {
        let channels = activeChannels
        let queueChannels = allChannels.isEmpty ? channels : allChannels
        if channels.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "tv.slash")
                    .font(.title2)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text(searchQuery.isEmpty ? "该分组暂无频道" : "没有匹配的频道")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = stableChannelItems(from: channels)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(items) { item in
                        channelCard(item.channel, queue: queueChannels)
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

    private func channelCard(_ channel: LiveChannel, queue: [LiveChannel]) -> some View {
        let card = channel.asMediaCard
        return Button {
            onPlayChannel(channel, queue)
        } label: {
            HStack(spacing: 10) {
                if let imageLoader, !card.cover.isEmpty {
                    CoverAsyncImage(urlString: card.cover, source: card.source, loader: imageLoader, contentMode: .fit)
                        .frame(width: 48, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Image(systemName: "tv.fill")
                        .font(.callout)
                        .foregroundStyle(accentColor)
                        .frame(width: 38, height: 34)
                        .background(accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)
                    if channel.urls.count > 1 {
                        Text("\(channel.urls.count) 条线路")
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                    } else if !searchQuery.isEmpty && !card.subtitle.isEmpty {
                        Text(card.subtitle)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(DuoTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(DuoTheme.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Networking

    @MainActor
    private func loadGroups() async {
        isLoading = true
        loadError = nil
        do {
            let fetched = try await client.liveGroups()
            groups = fetched
            if selectedGroupIndex >= fetched.count {
                selectedGroupIndex = 0
            }
        } catch {
            loadError = error
        }
        isLoading = false
    }
}

// MARK: - Identity-Preserving Adaptive Master-Detail Layout

private struct LiveGroupsAdaptiveLayout: Layout {
    let isSideBySide: Bool
    let sidebarRatio: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        if let w = proposal.width, let h = proposal.height {
            return CGSize(width: max(0, w), height: max(0, h))
        }
        let fallback = subviews.first?.sizeThatFits(proposal) ?? .zero
        let resolved = proposal.replacingUnspecifiedDimensions(by: fallback)
        return CGSize(width: max(0, resolved.width), height: max(0, resolved.height))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count >= 4 else {
            for view in subviews {
                view.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
            }
            return
        }

        if isSideBySide {
            let dividerW: CGFloat = min(1, max(0, bounds.width))
            let availableW = max(0, bounds.width - dividerW)
            let desiredSidebar = floor(availableW * sidebarRatio)
            let minSidebar = min(168, availableW * 0.35)
            let maxSidebar = min(280, availableW * 0.42)
            let sidebarW = min(max(desiredSidebar, minSidebar), maxSidebar)
            let detailW = max(0, availableW - sidebarW)

            // Slot 1: Left sidebar
            subviews[1].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: sidebarW, height: bounds.height)
            )
            // Slot 2: Vertical hairline
            subviews[2].place(
                at: CGPoint(x: bounds.minX + sidebarW, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerW, height: bounds.height)
            )
            // Slot 0: Right detail (always index 0)
            subviews[0].place(
                at: CGPoint(x: bounds.minX + sidebarW + dividerW, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: detailW, height: bounds.height)
            )
            // Slot 3: Hidden compact bar
            subviews[3].place(at: .zero, anchor: .topLeading, proposal: .zero)
        } else {
            let topBarMeasured = subviews[3].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let topBarH = min(max(0, topBarMeasured.height), bounds.height * 0.35)
            let dividerH: CGFloat = topBarH > 0 ? min(1, max(0, bounds.height - topBarH)) : 0
            let detailH = max(0, bounds.height - topBarH - dividerH)

            // Slot 3: Top pills bar
            subviews[3].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: topBarH)
            )
            // Slot 2: Horizontal hairline
            subviews[2].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + topBarH),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: dividerH)
            )
            // Slot 0: Bottom detail (always index 0)
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + topBarH + dividerH),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: detailH)
            )
            // Slot 1: Hidden sidebar
            subviews[1].place(at: .zero, anchor: .topLeading, proposal: .zero)
        }
    }
}
