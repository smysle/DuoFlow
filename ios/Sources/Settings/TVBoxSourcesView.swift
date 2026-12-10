import SwiftUI

// MARK: - TVBox Sources Management View

/// In-app MyTV / TVBox source manager for iPhone Duo:
/// manages subscriptions, OpenList/WebDAV disks, M3U live playlists, skipped Type-3 JAR notice,
/// and TMDB API key directly on iPhone without needing a TV phone-remote QR flow.
public struct TVBoxSourcesView: View {
    public let client: any CoreClientProtocol
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let onOpenDisk: ((SourceEntry) -> Void)?
    public let onOpenLive: (() -> Void)?
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onOpenSettings: (() -> Void)?
    public let onSourcesChanged: (() -> Void)?
    public let onToast: ((String) -> Void)?

    @State private var sources: TvboxSources = TvboxSources()
    @State private var isLoading: Bool = true
    @State private var loadError: Error?
    @State private var actionError: String = ""

    @State private var showAddSheet: Bool = false
    @State private var addDefaultKind: AddSourceKind = .sub
    @State private var tmdbKeyDraft: String = ""
    @State private var isSavingTMDB: Bool = false
    @State private var activatingSubId: String?
    @State private var showAllSites: Bool = false

    public init(
        client: any CoreClientProtocol,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenDisk: ((SourceEntry) -> Void)? = nil,
        onOpenLive: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onSourcesChanged: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onOpenDisk = onOpenDisk
        self.onOpenLive = onOpenLive
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onSourcesChanged = onSourcesChanged
        self.onToast = onToast
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: .tvbox, modeInfos: modeInfos)
    }

    private var onAccentColor: Color {
        DuoTheme.onAccentColor(for: .tvbox, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var hasAnySources: Bool {
        !sources.subscriptions.isEmpty || !sources.disks.isEmpty || !sources.lives.isEmpty
    }

    public var body: some View {
        contentView
            .background(canvasBackground)
            .tint(accentColor)
            .environment(\.colorScheme, .dark)
            .task {
                await loadSources()
            }
            .sheet(isPresented: $showAddSheet) {
                AddTVBoxSourceSheet(
                    client: client,
                    initialKind: addDefaultKind,
                    accent: accentColor,
                    onAccent: onAccentColor,
                    oledBlack: oledBlack,
                    onAdded: { added in
                        onToast?("已添加「\(added.name.isEmpty ? added.kind : added.name)」")
                        Task {
                            await loadSources()
                            onSourcesChanged?()
                        }
                    }
                )
            }
    }

    @ViewBuilder
    private var contentView: some View {
        if isLoading && !hasAnySources {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(accentColor)
                Text("正在加载片源配置…")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, !hasAnySources {
            VStack {
                DuoErrorBanner(
                    message: loadError.localizedDescription,
                    action: (loadError as? CoreAPIError)?.detail.action ?? .retry,
                    accent: accentColor,
                    onRetry: {
                        Task { await loadSources() }
                    },
                    onOpenLogin: onOpenLogin.map { cb in { cb(.tvbox) } },
                    onOpenSettings: onOpenSettings
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else {
            List {
                headerActionsSection

                if !actionError.isEmpty {
                    Section {
                        DuoInlineErrorBanner(message: actionError) {
                            actionError = ""
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                subscriptionsSection
                engineAndPolicySection
                disksSection
                livesSection

                if !sources.sites.isEmpty {
                    parsedSitesSection
                }

                if !sources.skippedType3.isEmpty {
                    skippedType3Section
                }

                tmdbSection
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(canvasBackground)
            .refreshable {
                await loadSources()
            }
        }
    }

    private var headerActionsSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    addDefaultKind = .sub
                    showAddSheet = true
                } label: {
                    Label("添加源", systemImage: "plus.circle.fill")
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))

                Button {
                    Task { await loadSources() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(DuoPillButtonStyle(active: false))

                Spacer(minLength: 0)
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
            .listRowBackground(Color.clear)
        }
    }

    private var subscriptionsSection: some View {
        Section {
            if sources.subscriptions.isEmpty {
                emptyRow(
                    text: "还没有订阅源",
                    buttonTitle: "添加订阅",
                    kind: .sub
                )
            } else {
                ForEach(sources.subscriptions) { sub in
                    let isActive = sub.active || sub.id == sources.activeSubId
                    Button {
                        if !isActive {
                            Task { await activateSubscription(sub) }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isActive ? accentColor : DuoTheme.textTertiary)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(sub.name.isEmpty ? sub.id : sub.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DuoTheme.textPrimary)
                                    .lineLimit(1)
                                Text(sub.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(DuoTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if isActive || !sub.userAgent.isEmpty {
                                    HStack(spacing: 6) {
                                        if isActive {
                                            DuoTagBadge(
                                                "当前启用",
                                                foreground: accentColor,
                                                background: accentColor.opacity(0.18),
                                                horizontalPadding: 6
                                            )
                                        }
                                        if !sub.userAgent.isEmpty {
                                            DuoTagBadge(
                                                "自定义 UA",
                                                font: .caption2.weight(.medium),
                                                horizontalPadding: 6
                                            )
                                        }
                                    }
                                }
                            }

                            Spacer(minLength: 0)

                            if activatingSubId == sub.id {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            Task { await deleteSource(id: sub.id, kind: "sub", label: sub.name.isEmpty ? sub.id : sub.name) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("订阅源 · \(sources.subscriptions.count)")
        } footer: {
            Text("轻点订阅源切换启用，左滑可删除。")
        }
    }

    private var disksSection: some View {
        Section {
            if sources.disks.isEmpty {
                emptyRow(
                    text: "还没有网盘（OpenList / WebDAV）",
                    buttonTitle: "添加网盘",
                    kind: .disk
                )
            } else {
                ForEach(sources.disks) { disk in
                    Button {
                        onOpenDisk?(disk)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "externaldrive.connected.to.line.below.fill")
                                .font(.title3)
                                .foregroundStyle(accentColor)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(disk.name.isEmpty ? disk.id : disk.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(DuoTheme.textPrimary)
                                        .lineLimit(1)
                                    if !disk.kind.isEmpty {
                                        DuoTagBadge(
                                            disk.kind.uppercased(),
                                            font: .caption2.weight(.medium),
                                            horizontalPadding: 6
                                        )
                                    }
                                }
                                Text(disk.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(DuoTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 0)

                            if onOpenDisk != nil {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(DuoTheme.textTertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            // Go RemoveSource expects explicit kind="disk" (not disk.kind openlist/webdav)
                            Task { await deleteSource(id: disk.id, kind: "disk", label: disk.name.isEmpty ? disk.id : disk.name) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("网盘 · \(sources.disks.count)")
        }
    }

    private var livesSection: some View {
        Section {
            if sources.lives.isEmpty {
                emptyRow(
                    text: "还没有直播源（M3U / TXT）",
                    buttonTitle: "添加直播源",
                    kind: .live
                )
            } else {
                ForEach(sources.lives) { live in
                    Button {
                        onOpenLive?()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.title3)
                                .foregroundStyle(DuoTheme.ok)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(live.name.isEmpty ? live.id : live.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DuoTheme.textPrimary)
                                    .lineLimit(1)
                                Text(live.url)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(DuoTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if live.fromSub || !live.userAgent.isEmpty {
                                    HStack(spacing: 6) {
                                        if live.fromSub {
                                            DuoTagBadge(
                                                "订阅自带",
                                                foreground: accentColor,
                                                background: accentColor.opacity(0.18),
                                                horizontalPadding: 6
                                            )
                                        }
                                        if !live.userAgent.isEmpty {
                                            DuoTagBadge(
                                                "自定义 UA",
                                                font: .caption2.weight(.medium),
                                                horizontalPadding: 6
                                            )
                                        }
                                    }
                                }
                            }

                            Spacer(minLength: 0)

                            if onOpenLive != nil {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(DuoTheme.textTertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: !live.fromSub) {
                        if !live.fromSub {
                            Button(role: .destructive) {
                                Task { await deleteSource(id: live.id, kind: "live", label: live.name.isEmpty ? live.id : live.name) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        } header: {
            Text("直播源 · \(sources.lives.count)")
        } footer: {
            if sources.lives.contains(where: \.fromSub) {
                Text("标注「订阅自带」的直播源随所属订阅自动管理，不可单独删除。")
            }
        }
    }

    private var engineAndPolicySection: some View {
        Section("解析引擎与策略") {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                    .font(.callout)
                    .foregroundStyle(sources.filterAds ? DuoTheme.ok : DuoTheme.textTertiary)
                Text("广告切片过滤")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Spacer(minLength: 8)
                DuoTagBadge(
                    sources.filterAds ? "已开启" : "已关闭",
                    foreground: sources.filterAds ? DuoTheme.ok : DuoTheme.textSecondary,
                    background: sources.filterAds ? DuoTheme.ok.opacity(0.16) : DuoTheme.surfaceElevated,
                    horizontalPadding: 8,
                    verticalPadding: 3
                )
            }

            if !sources.engineUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: "cpu.fill")
                            .font(.callout)
                            .foregroundStyle(accentColor)
                        Text("MyTV 外部解析引擎")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(DuoTheme.textPrimary)
                        Spacer(minLength: 4)
                        DuoTagBadge(
                            "已连接",
                            foreground: DuoTheme.ok,
                            background: DuoTheme.ok.opacity(0.16)
                        )
                    }
                    Text(sources.engineUrl)
                        .font(.caption.monospaced())
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var parsedSitesSection: some View {
        let allSites = sources.sites
        let visibleLimit = 10
        let displayed = (showAllSites || allSites.count <= visibleLimit)
            ? allSites
            : Array(allSites.prefix(visibleLimit))

        return Section {
            ForEach(Array(displayed.enumerated()), id: \.offset) { _, site in
                let displayName = site.name.isEmpty ? site.key : site.name
                let hasSubtitleKey = !site.key.isEmpty && site.key != displayName
                HStack(spacing: 10) {
                    Image(systemName: site.active ? "checkmark.circle.fill" : "globe")
                        .font(.callout)
                        .foregroundStyle(site.active ? accentColor : DuoTheme.textSecondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(displayName)
                                .font(.subheadline.weight(site.active ? .semibold : .regular))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if site.active {
                                DuoTagBadge(
                                    "当前",
                                    foreground: accentColor,
                                    background: accentColor.opacity(0.18),
                                    horizontalPadding: 6
                                )
                            }
                        }

                        if hasSubtitleKey || site.searchable || !site.type.isEmpty {
                            HStack(spacing: 6) {
                                if hasSubtitleKey {
                                    Text(site.key)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(DuoTheme.textTertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if site.searchable {
                                    DuoTagBadge(
                                        "可搜索",
                                        foreground: DuoTheme.ok,
                                        background: DuoTheme.ok.opacity(0.15),
                                        font: .caption2.weight(.medium),
                                        horizontalPadding: 6
                                    )
                                }
                                if !site.type.isEmpty {
                                    DuoTagBadge(
                                        site.type,
                                        font: .caption2.monospaced(),
                                        horizontalPadding: 6
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if allSites.count > visibleLimit {
                Button {
                    showAllSites.toggle()
                } label: {
                    HStack {
                        Spacer()
                        Text(showAllSites ? "收起站点列表" : "展开全部 \(allSites.count) 个站点")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accentColor)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("当前订阅站点 · \(allSites.count)")
        } footer: {
            Text("展示当前激活订阅中已解析的可用站点；标注「可搜索」的站点参与全局搜索。")
        }
    }

    private var skippedType3Section: some View {
        let names = sources.skippedType3
        let preview = names.prefix(6).joined(separator: "、") + (names.count > 6 ? " 等" : "")
        return Section("已跳过的 Type-3 安卓源") {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(DuoTheme.warning)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("已跳过 \(names.count) 个 Type-3 JAR 源：\(preview)")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(DuoTheme.textPrimary)
                    Text("iOS 本地不直接运行安卓 Type-3 JAR 爬虫；在设置中配对开启 MyTV 引擎的桌面端或 NAS 客厅伴侣后即可自动可用。")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var tmdbSection: some View {
        let saveDisabled = isSavingTMDB || tmdbKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Section {
            HStack(spacing: 8) {
                TextField("输入 TMDB API Key (v3)", text: $tmdbKeyDraft)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
                    .onSubmit {
                        Task { await saveTMDBKey() }
                    }

                Button {
                    Task { await saveTMDBKey() }
                } label: {
                    if isSavingTMDB {
                        ProgressView().controlSize(.small).tint(DuoTheme.textPrimary)
                    } else {
                        Text("保存")
                    }
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(saveDisabled)
                .opacity(saveDisabled ? 0.5 : 1.0)
            }

            if !sources.tmdbKey.isEmpty {
                HStack {
                    Label("TMDB 海报与评分已启用", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.ok)
                    Spacer()
                    Button("清除 Key", role: .destructive) {
                        Task { await clearTMDBKey() }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isSavingTMDB)
                }
            }
        } header: {
            Text("TMDB API Key")
        } footer: {
            Text(sources.tmdbKey.isEmpty ? "未设置 TMDB Key 时，海报与评分由片源本身提供。" : "已配置 TMDB Key，可用于增强影视元数据与海报匹配。")
        }
    }

    private func emptyRow(text: String, buttonTitle: String, kind: AddSourceKind) -> some View {
        HStack {
            Text(text)
                .font(.footnote)
                .foregroundStyle(DuoTheme.textTertiary)
            Spacer()
            Button(buttonTitle) {
                addDefaultKind = kind
                showAddSheet = true
            }
            .buttonStyle(DuoPillButtonStyle(active: false, compact: true))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Networking

    @MainActor
    private func loadSources() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let fetched = try await client.tvboxSources()
            guard !Task.isCancelled else { return }
            sources = fetched
            actionError = ""
            if !isSavingTMDB {
                tmdbKeyDraft = fetched.tmdbKey
            }
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            if hasAnySources {
                let message = "刷新片源配置失败：\(error.localizedDescription)"
                actionError = message
                onToast?(message)
            } else {
                loadError = error
            }
        }
    }

    @MainActor
    private func activateSubscription(_ sub: SourceEntry) async {
        guard activatingSubId == nil else { return }
        activatingSubId = sub.id
        actionError = ""
        defer { activatingSubId = nil }

        do {
            try await client.activateTVBoxSource(id: sub.id)
            onToast?("已切换到「\(sub.name.isEmpty ? sub.id : sub.name)」")
            await loadSources()
            onSourcesChanged?()
        } catch {
            actionError = "切换订阅失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func deleteSource(id: String, kind: String, label: String) async {
        actionError = ""
        do {
            try await client.deleteTVBoxSource(id: id, kind: kind)
            onToast?("已删除「\(label)」")
            await loadSources()
            onSourcesChanged?()
        } catch {
            actionError = "删除失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func saveTMDBKey() async {
        let key = tmdbKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !isSavingTMDB else { return }
        isSavingTMDB = true
        actionError = ""
        defer { isSavingTMDB = false }

        do {
            _ = try await client.addTVBoxSource(TVSourceInput(kind: "tmdb", url: key))
            onToast?("TMDB API Key 已保存")
            await loadSources()
            onSourcesChanged?()
        } catch {
            actionError = "保存 TMDB Key 失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func clearTMDBKey() async {
        guard !isSavingTMDB else { return }
        isSavingTMDB = true
        actionError = ""
        defer { isSavingTMDB = false }

        do {
            try await client.deleteTVBoxSource(id: "tmdb", kind: "tmdb")
            tmdbKeyDraft = ""
            onToast?("已清除 TMDB API Key")
            await loadSources()
            onSourcesChanged?()
        } catch {
            actionError = "清除 TMDB Key 失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Add Source Kind & Modal Sheet

private enum AddSourceKind: String, CaseIterable, Identifiable {
    case sub = "sub"
    case disk = "disk"
    case live = "live"
    case tmdb = "tmdb"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sub: return "订阅"
        case .disk: return "网盘"
        case .live: return "直播源"
        case .tmdb: return "TMDB"
        }
    }
}

private enum DiskBackendType: String, CaseIterable, Identifiable {
    case openlist = "openlist"
    case webdav = "webdav"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .openlist: return "OpenList / AList"
        case .webdav: return "WebDAV"
        }
    }
}

private struct AddTVBoxSourceSheet: View {
    private enum Field: Hashable {
        case name
        case url
        case userAgent
        case username
        case password
        case token
    }

    let client: any CoreClientProtocol
    let accent: Color
    let onAccent: Color
    let oledBlack: Bool
    let onAdded: (TVSourceAdded) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var kind: AddSourceKind
    @State private var name: String = ""
    @State private var url: String = ""
    @State private var userAgent: String = ""
    @State private var diskType: DiskBackendType = .openlist
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var token: String = ""

    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String = ""
    @FocusState private var focusedField: Field?

    init(
        client: any CoreClientProtocol,
        initialKind: AddSourceKind,
        accent: Color,
        onAccent: Color,
        oledBlack: Bool,
        onAdded: @escaping (TVSourceAdded) -> Void
    ) {
        self.client = client
        self._kind = State(initialValue: initialKind)
        self.accent = accent
        self.onAccent = onAccent
        self.oledBlack = oledBlack
        self.onAdded = onAdded
    }

    private var urlPlaceholder: String {
        switch kind {
        case .sub: return "https://example.com/tvbox.json"
        case .disk: return "http://192.168.1.10:5244"
        case .live: return "https://example.com/live.m3u"
        case .tmdb: return "输入 TMDB v3 API Key"
        }
    }

    private var canSubmit: Bool {
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("片源类型") {
                    Picker("类型", selection: $kind) {
                        ForEach(AddSourceKind.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section(kind == .tmdb ? "API 凭证" : "基本信息") {
                    if kind != .tmdb {
                        TextField("名称（可选）", text: $name)
                            .focused($focusedField, equals: .name)
                    }

                    TextField(urlPlaceholder, text: $url)
                        .font(.system(.callout, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(kind == .tmdb ? .asciiCapable : .URL)
                        .focused($focusedField, equals: .url)

                    if kind == .sub || kind == .live {
                        TextField("User-Agent（可选，留空默认）", text: $userAgent)
                            .font(.system(.callout, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.asciiCapable)
                            .submitLabel(.done)
                            .onSubmit {
                                Task { await submit() }
                            }
                            .focused($focusedField, equals: .userAgent)
                    }
                }

                if kind == .disk {
                    Section("网盘协议与鉴权") {
                        Picker("网盘类型", selection: $diskType) {
                            ForEach(DiskBackendType.allCases) { item in
                                Text(item.label).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)

                        TextField("用户名（可选）", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .focused($focusedField, equals: .username)

                        SecureField("密码（可选）", text: $password)
                            .focused($focusedField, equals: .password)

                        if diskType == .openlist {
                            SecureField("OpenList Token（可选）", text: $token)
                                .focused($focusedField, equals: .token)
                        }
                    }
                }

                if !errorMessage.isEmpty {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(DuoTheme.danger)
                    }
                }

                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSubmitting {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(onAccent)
                                Text("正在校验并添加…")
                            } else {
                                Text("确认添加")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(DuoSolidButtonStyle(accent: accent, onAccent: onAccent))
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1.0 : 0.5)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(DuoTheme.canvasBackground(oledBlack: oledBlack))
            .onChange(of: kind) { _, _ in
                focusedField = nil
                errorMessage = ""
            }
            .navigationTitle("添加片源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("添加") {
                            Task { await submit() }
                        }
                        .disabled(!canSubmit)
                    }
                }
            }
        }
        .tint(accent)
        .preferredColorScheme(.dark)
    }

    @MainActor
    private func submit() async {
        guard canSubmit else { return }
        focusedField = nil
        isSubmitting = true
        errorMessage = ""
        defer { isSubmitting = false }

        let input = TVSourceInput(
            kind: kind.rawValue,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            userAgent: (kind == .sub || kind == .live) ? userAgent.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            type: kind == .disk ? diskType.rawValue : "",
            username: kind == .disk ? username.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            password: kind == .disk ? password : "",
            token: (kind == .disk && diskType == .openlist) ? token.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        )

        do {
            let added = try await client.addTVBoxSource(input)
            onAdded(added)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
