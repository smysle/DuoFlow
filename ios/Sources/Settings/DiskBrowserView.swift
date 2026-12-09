import SwiftUI

// MARK: - DiskEntry Convenience

public extension DiskEntry {
    /// Canonical `MediaCard` representation for playing a TVBox remote disk video or audio file.
    var asMediaCard: MediaCard {
        MediaCard(source: .tvbox, id: id, title: name, cover: cover)
    }

    /// True when this disk entry can be played directly (video or audio file).
    var isPlayableMedia: Bool {
        !isDir && (isVideo || isAudioFile)
    }
}

// MARK: - OpenList / WebDAV Disk Browser View

/// Lists configured remote disks from `client.tvboxSources()` and browses directories via
/// `client.diskList(sourceId:path:)` with breadcrumb navigation, back button, file size badges,
/// and folder-wide sibling playback queues.
public struct DiskBrowserView: View {
    private struct BreadcrumbNode: Identifiable, Equatable {
        let id: String
        let title: String
        let path: String
    }

    public let client: any CoreClientProtocol
    public let imageLoader: (any CoverImageLoaderProtocol)?
    public let initialDisk: SourceEntry?
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let onOpenSources: (() -> Void)?
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onOpenSettings: (() -> Void)?
    public let onClearInitialDisk: (() -> Void)?
    public let onToast: ((String) -> Void)?
    public let onPlayDiskEntries: (DiskEntry, [DiskEntry]) -> Void

    @State private var disks: [SourceEntry] = []
    @State private var isLoadingDisks: Bool = true
    @State private var disksError: Error?

    @State private var selectedDisk: SourceEntry?
    @State private var breadcrumbs: [BreadcrumbNode] = []
    @State private var entries: [DiskEntry] = []
    @State private var isLoadingEntries: Bool = false
    @State private var entriesError: Error?
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: Int = 0

    /// Primary initializer delivering the tapped `DiskEntry` together with all sibling playable files
    /// in the current directory so the player can step seamlessly through the folder.
    public init(
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        initialDisk: SourceEntry? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onClearInitialDisk: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onPlayDiskQueue: @escaping (DiskEntry, [DiskEntry]) -> Void
    ) {
        self.client = client
        self.imageLoader = imageLoader
        self.initialDisk = initialDisk
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onOpenSources = onOpenSources
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onClearInitialDisk = onClearInitialDisk
        self.onToast = onToast
        self.onPlayDiskEntries = onPlayDiskQueue
    }

    /// Convenience initializer converting tapped `DiskEntry` values and all sibling playable files
    /// in the current folder directly into `(MediaCard, [MediaCard])`.
    public init(
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        initialDisk: SourceEntry? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onClearInitialDisk: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onPlayCardWithQueue: @escaping (MediaCard, [MediaCard]) -> Void
    ) {
        self.init(
            client: client,
            imageLoader: imageLoader,
            initialDisk: initialDisk,
            modeInfos: modeInfos,
            oledBlack: oledBlack,
            onOpenSources: onOpenSources,
            onOpenLogin: onOpenLogin,
            onOpenSettings: onOpenSettings,
            onClearInitialDisk: onClearInitialDisk,
            onToast: onToast,
            onPlayDiskQueue: { entry, siblings in
                let card = entry.asMediaCard
                let queue = siblings.isEmpty ? [card] : siblings.map(\.asMediaCard)
                onPlayCardWithQueue(card, queue)
            }
        )
    }

    /// Backward-compatible single-entry initializer.
    public init(
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        initialDisk: SourceEntry? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onClearInitialDisk: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onPlayDiskEntry: @escaping (DiskEntry) -> Void
    ) {
        self.init(
            client: client,
            imageLoader: imageLoader,
            initialDisk: initialDisk,
            modeInfos: modeInfos,
            oledBlack: oledBlack,
            onOpenSources: onOpenSources,
            onOpenLogin: onOpenLogin,
            onOpenSettings: onOpenSettings,
            onClearInitialDisk: onClearInitialDisk,
            onToast: onToast,
            onPlayDiskQueue: { entry, _ in
                onPlayDiskEntry(entry)
            }
        )
    }

    /// Backward-compatible single-card initializer.
    public init(
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        initialDisk: SourceEntry? = nil,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenSources: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onClearInitialDisk: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onPlayCard: @escaping (MediaCard) -> Void
    ) {
        self.init(
            client: client,
            imageLoader: imageLoader,
            initialDisk: initialDisk,
            modeInfos: modeInfos,
            oledBlack: oledBlack,
            onOpenSources: onOpenSources,
            onOpenLogin: onOpenLogin,
            onOpenSettings: onOpenSettings,
            onClearInitialDisk: onClearInitialDisk,
            onToast: onToast,
            onPlayDiskQueue: { entry, _ in
                onPlayCard(entry.asMediaCard)
            }
        )
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: .tvbox, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var playableSiblingEntries: [DiskEntry] {
        entries.filter(\.isPlayableMedia)
    }

    public var body: some View {
        Group {
            if let disk = selectedDisk {
                directoryBrowserView(for: disk)
            } else {
                disksListView
            }
        }
        .background(canvasBackground)
        .tint(accentColor)
        .preferredColorScheme(.dark)
        .task {
            await loadDisks()
            reconcileInitialDisk()
        }
        .onChange(of: initialDisk?.id) { _, _ in
            if let disk = initialDisk {
                if !isLoadingDisks && disksError == nil {
                    if let matched = disks.first(where: { $0.id == disk.id }) {
                        if selectedDisk?.id != matched.id {
                            openDisk(matched)
                        }
                    } else {
                        // Requested initialDisk no longer exists -> clear and stay on disk list instead of 404.
                        returnToDiskList(clearInitialDisk: true)
                    }
                } else if selectedDisk?.id != disk.id {
                    openDisk(disk)
                }
            }
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
    }

    // MARK: - Disk List

    @ViewBuilder
    private var disksListView: some View {
        if isLoadingDisks && disks.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载网盘列表…")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let disksError, disks.isEmpty {
            VStack {
                DuoErrorBanner(
                    message: disksError.localizedDescription,
                    action: (disksError as? CoreAPIError)?.detail.action ?? .retry,
                    accent: accentColor,
                    onRetry: { Task { await loadDisks() } },
                    onOpenLogin: onOpenLogin.map { cb in { cb(.tvbox) } },
                    onOpenSettings: onOpenSettings
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)
        } else if disks.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 40))
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("还没有配置网盘")
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                Text("在「片源管理」中添加 OpenList 或 WebDAV 网盘后即可直接浏览与播放。")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                if let onOpenSources {
                    Button("前往片源管理", action: onOpenSources)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else {
            List {
                Section("已配置的网盘 · \(disks.count)") {
                    ForEach(disks) { disk in
                        Button {
                            openDisk(disk)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.fill")
                                    .font(.title3)
                                    .foregroundStyle(accentColor)
                                    .frame(width: 34, height: 34)
                                    .background(accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(disk.name.isEmpty ? disk.id : disk.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(DuoTheme.textPrimary)
                                            .lineLimit(1)
                                        if !disk.kind.isEmpty {
                                            Text(disk.kind.uppercased())
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(DuoTheme.textSecondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(DuoTheme.surfaceElevated))
                                        }
                                    }
                                    Text(disk.url)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(DuoTheme.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 0)

                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(DuoTheme.textTertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(canvasBackground)
            .refreshable {
                await loadDisks()
            }
        }
    }

    // MARK: - Directory Browser

    private func directoryBrowserView(for disk: SourceEntry) -> some View {
        VStack(spacing: 0) {
            breadcrumbBar(for: disk)
            Divider().overlay(DuoTheme.stroke)

            if isLoadingEntries && entries.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在读取目录…")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let entriesError, entries.isEmpty {
                VStack {
                    DuoErrorBanner(
                        message: entriesError.localizedDescription,
                        action: (entriesError as? CoreAPIError)?.detail.action ?? .retry,
                        accent: accentColor,
                        onRetry: {
                            scheduleCurrentDirectoryLoad(for: disk)
                        },
                        onOpenLogin: onOpenLogin.map { cb in { cb(.tvbox) } },
                        onOpenSettings: onOpenSettings
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
            } else if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "folder")
                        .font(.system(size: 36))
                        .foregroundStyle(DuoTheme.textTertiary)
                    Text("空文件夹")
                        .font(.subheadline)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(entries) { entry in
                        entryRow(entry, disk: disk)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(canvasBackground)
                .refreshable {
                    await reloadCurrentDirectoryAwaiting(for: disk)
                }
            }
        }
    }

    private func breadcrumbBar(for disk: SourceEntry) -> some View {
        HStack(spacing: 10) {
            Button {
                navigateUp(for: disk)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.backward")
                        .font(.caption.weight(.semibold))
                    Text(breadcrumbs.count > 1 ? "上一级" : "网盘")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                        let isCurrent = index == breadcrumbs.count - 1
                        Button {
                            guard !isCurrent else { return }
                            jumpToBreadcrumb(index: index, disk: disk)
                        } label: {
                            Text(node.title)
                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? DuoTheme.textPrimary : DuoTheme.textSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(isCurrent ? accentColor.opacity(0.24) : DuoTheme.surfaceElevated)
                                        .overlay(
                                            Capsule()
                                                .stroke(isCurrent ? accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DuoTheme.surface)
    }

    private func entryRow(_ entry: DiskEntry, disk: SourceEntry) -> some View {
        let canTap = entry.isDir || entry.isPlayableMedia
        return Button {
            guard canTap else { return }
            if entry.isDir {
                enterDirectory(entry, disk: disk)
            } else {
                let siblings = playableSiblingEntries
                let queue = siblings.contains(where: { $0.id == entry.id }) ? siblings : [entry]
                onPlayDiskEntries(entry, queue)
            }
        } label: {
            HStack(spacing: 12) {
                entryLeadingThumb(entry)

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.subheadline.weight(entry.isDir ? .semibold : .regular))
                        .foregroundStyle(canTap ? DuoTheme.textPrimary : DuoTheme.textTertiary)
                        .lineLimit(2)
                    if !entry.isDir && entry.size > 0 {
                        Text(DuoFormatters.bytes(entry.size))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(DuoTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(DuoTheme.surfaceElevated))
                    }
                }

                Spacer(minLength: 8)

                if entry.isDir {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textTertiary)
                } else if entry.isPlayableMedia {
                    Image(systemName: entry.isAudioFile && !entry.isVideo ? "waveform.circle.fill" : "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(accentColor)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canTap)
        .listRowBackground(DuoTheme.surface.opacity(0.45))
    }

    @ViewBuilder
    private func entryLeadingThumb(_ entry: DiskEntry) -> some View {
        if !entry.isDir, let imageLoader, !entry.cover.isEmpty {
            CoverAsyncImage(urlString: entry.cover, source: .tvbox, loader: imageLoader)
                .frame(width: 52, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            let iconName: String = {
                if entry.isDir { return "folder.fill" }
                if entry.isVideo { return "film.fill" }
                if entry.isAudioFile { return "music.note" }
                return "doc.fill"
            }()
            let iconColor: Color = entry.isDir ? .orange : (entry.isPlayableMedia ? accentColor : DuoTheme.textTertiary)
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(iconColor)
                .frame(width: 36, height: 36)
                .background(DuoTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Actions

    @MainActor
    private func loadDisks() async {
        isLoadingDisks = true
        disksError = nil
        do {
            let sources = try await client.tvboxSources()
            disks = sources.disks
            if let current = selectedDisk, !disks.contains(where: { $0.id == current.id }) {
                returnToDiskList(clearInitialDisk: true)
            }
        } catch {
            disksError = error
        }
        isLoadingDisks = false
    }

    @MainActor
    private func reconcileInitialDisk() {
        guard selectedDisk == nil, let initialDisk else { return }
        if let matched = disks.first(where: { $0.id == initialDisk.id }) {
            openDisk(matched)
        } else if disksError == nil {
            // Stale or deleted initialDisk -> clear it and fall back cleanly to disk list instead of 404.
            onClearInitialDisk?()
        }
    }

    @MainActor
    private func returnToDiskList(clearInitialDisk: Bool) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration += 1
        isLoadingEntries = false
        selectedDisk = nil
        breadcrumbs = []
        entries = []
        entriesError = nil
        if clearInitialDisk {
            onClearInitialDisk?()
        }
    }

    @MainActor
    private func openDisk(_ disk: SourceEntry) {
        selectedDisk = disk
        let rootTitle = disk.name.isEmpty ? disk.id : disk.name
        breadcrumbs = [BreadcrumbNode(id: "root::\(disk.id)", title: rootTitle, path: "")]
        entries = []
        scheduleCurrentDirectoryLoad(for: disk)
    }

    @MainActor
    private func enterDirectory(_ entry: DiskEntry, disk: SourceEntry) {
        let nextPath = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentPath = (breadcrumbs.last?.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if nextPath == currentPath {
            scheduleDirectoryLoad(for: disk, path: currentPath)
            return
        }
        if let existingIndex = breadcrumbs.lastIndex(where: { $0.path.trimmingCharacters(in: .whitespacesAndNewlines) == nextPath }) {
            breadcrumbs = Array(breadcrumbs.prefix(existingIndex + 1))
            entries = []
            scheduleDirectoryLoad(for: disk, path: entry.path)
            return
        }
        breadcrumbs.append(BreadcrumbNode(id: "\(breadcrumbs.count)::\(entry.path)", title: entry.name, path: entry.path))
        entries = []
        scheduleDirectoryLoad(for: disk, path: entry.path)
    }

    @MainActor
    private func navigateUp(for disk: SourceEntry) {
        if breadcrumbs.count > 1 {
            breadcrumbs.removeLast()
            entries = []
            scheduleCurrentDirectoryLoad(for: disk)
        } else {
            returnToDiskList(clearInitialDisk: true)
        }
    }

    @MainActor
    private func jumpToBreadcrumb(index: Int, disk: SourceEntry) {
        guard index >= 0, index < breadcrumbs.count else { return }
        breadcrumbs = Array(breadcrumbs.prefix(index + 1))
        entries = []
        scheduleCurrentDirectoryLoad(for: disk)
    }

    @MainActor
    private func scheduleCurrentDirectoryLoad(for disk: SourceEntry) {
        scheduleDirectoryLoad(for: disk, path: breadcrumbs.last?.path ?? "")
    }

    @MainActor
    private func scheduleDirectoryLoad(for disk: SourceEntry, path: String) {
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingEntries = true
        entriesError = nil

        loadTask = Task { @MainActor in
            await performDirectoryLoad(for: disk, path: path, generation: generation)
        }
    }

    @MainActor
    private func reloadCurrentDirectoryAwaiting(for disk: SourceEntry) async {
        let path = breadcrumbs.last?.path ?? ""
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingEntries = true
        entriesError = nil

        let task = Task { @MainActor in
            await performDirectoryLoad(for: disk, path: path, generation: generation)
        }
        loadTask = task
        await task.value
    }

    @MainActor
    private func performDirectoryLoad(for disk: SourceEntry, path: String, generation: Int) async {
        do {
            let fetched = try await client.diskList(sourceId: disk.id, path: path)
            guard !Task.isCancelled, loadGeneration == generation, selectedDisk?.id == disk.id else { return }
            let dirs = fetched.filter { $0.isDir }
            let files = fetched.filter { !$0.isDir }
            entries = dirs + files
            entriesError = nil
            isLoadingEntries = false
        } catch {
            guard !Task.isCancelled, loadGeneration == generation, selectedDisk?.id == disk.id else { return }
            if error is CancellationError { return }
            if let apiErr = error as? CoreAPIError, apiErr.status == 404 {
                await loadDisks()
                guard !Task.isCancelled else { return }
                if !disks.contains(where: { $0.id == disk.id }) {
                    returnToDiskList(clearInitialDisk: true)
                    onToast?("该网盘已移除，已返回网盘列表")
                    return
                }
            }
            entriesError = error
            isLoadingEntries = false
            onToast?("读取目录失败：\(error.localizedDescription)")
        }
    }
}
