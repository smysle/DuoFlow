import AVKit
import Combine
import SwiftUI

struct OfflineButton: View {
    let client: any CoreClientProtocol
    let request: DownloadRequest?
    var compact = false
    @State private var sending = false
    @State private var result: String?
    @State private var showCenter = false

    var body: some View {
        if let request {
            Button {
                guard !sending else { return }
                sending = true
                Task {
                    defer { sending = false }
                    do {
                        let item = try await client.enqueueDownload(request)
                        result = item.phase == .completed ? "已在离线下载中" : "已加入下载队列"
                    } catch {
                        result = browseErrorDetail(from: error).message
                    }
                }
            } label: {
                if sending { ProgressView().controlSize(.small) }
                else if compact { Image(systemName: "arrow.down.circle").font(.title3).frame(width: 34, height: 34) }
                else { Label("离线下载", systemImage: "arrow.down.circle") }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: DuoTheme.accent, compact: compact))
            .accessibilityLabel("离线下载")
            .disabled(sending)
            .alert("离线下载", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
                Button("查看任务") { showCenter = true }
                Button("关闭", role: .cancel) {}
            } message: { Text(result ?? "") }
            .sheet(isPresented: $showCenter) { DownloadCenter(client: client) }
        }
    }
}

struct PlayerDownloadButton: View {
    @ObservedObject var controller: PlaybackController
    var compact = false
    var body: some View {
        if let card = controller.currentCard, let request = controller.lastRequest, let session = controller.session {
            OfflineButton(client: controller.client, request: DownloadRequest(card: card, request: request, session: session), compact: compact)
        }
    }
}

struct DownloadCenter: View {
    let client: any CoreClientProtocol
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var jobs: [DownloadItem] = []
    @State private var search = ""
    @State private var loading = true
    @State private var message: String?
    @State private var pendingDelete: DownloadItem?
    @State private var playing: DownloadItem?
    @State private var busy: Set<String> = []
    @State private var revision = 0

    private var shouldPoll: Bool {
        phase == .active && jobs.contains { $0.phase == .active }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(DownloadItem.Phase.allCases, id: \.self) { group in
                    let filtered = jobs.filter {
                        $0.phase == group && (search.isEmpty ||
                            [$0.title, $0.author, $0.subtitle].joined(separator: " ").localizedCaseInsensitiveContains(search))
                    }
                    if !filtered.isEmpty {
                        Section("\(group.rawValue) · \(filtered.count)") {
                            ForEach(filtered) { job in row(job) }
                        }
                    }
                }
            }
            .navigationTitle("离线下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .searchable(text: $search, prompt: "片名、作者或剧集")
            .overlay {
                if loading { ProgressView() }
                else if jobs.isEmpty {
                    ContentUnavailableView("暂无下载", systemImage: "arrow.down.circle",
                        description: Text("在详情页或播放器中点「离线下载」加入任务"))
                } else if !search.isEmpty && !jobs.contains(where: {
                    [$0.title, $0.author, $0.subtitle].joined(separator: " ").localizedCaseInsensitiveContains(search)
                }) { ContentUnavailableView.search(text: search) }
            }
            .refreshable { await refresh() }
            .task(id: phase) {
                // 首次显示时窗口可能还未激活，先读取本地任务，后台停掉轮询。
                guard loading || phase == .active else { return }
                await refresh()
            }
            // 空闲后重试也要恢复轮询，避免错过完成通知时列表一直停在下载中。
            .task(id: shouldPoll) {
                while shouldPoll && !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    await refresh()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .downloadListChanged)
                .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)) { _ in
                guard phase == .active else { return }
                Task { await refresh() }
            }
            .alert("下载任务", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("关闭", role: .cancel) {}
            } message: { Text(message ?? "") }
            .confirmationDialog("删除下载任务及已保存的文件？", isPresented: Binding(
                get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
            ), titleVisibility: .visible, presenting: pendingDelete) { job in
                Button("删除「\(job.title)」", role: .destructive) { perform(.delete, job) }
                Button("取消", role: .cancel) {}
            }
            .fullScreenCover(item: $playing) { job in
                OfflinePlayer(client: client, jobID: job.jobId)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func row(_ job: DownloadItem) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(job.title.isEmpty ? job.source.fallbackLabel : job.title).font(.headline).lineLimit(2)
                Text([job.source.fallbackLabel, job.subtitle, job.author].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if job.phase == .active {
                    ProgressView(value: min(1, max(0, job.progress)))
                }
                Text(job.status == "queued" ? "排队中" : job.phase == .failed
                     ? (job.error.isEmpty ? "已取消" : job.error)
                     : ByteCountFormatter.string(fromByteCount: job.bytesDone, countStyle: .file)
                        + (job.phase == .active ? " · \(Int(job.progress * 100))%" : ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            Spacer()
            if busy.contains(job.jobId) { ProgressView() }
            else {
                switch job.phase {
                case .completed:
                    Button("播放") { playing = job }
                case .active:
                    Button("取消") { perform(.cancel, job) }
                case .failed:
                    Button("重试") { perform(.retry, job) }
                }
                Button(role: .destructive) { pendingDelete = job } label: {
                    Image(systemName: "trash").frame(width: 32, height: 40)
                }.accessibilityLabel("删除下载")
            }
        }.buttonStyle(.borderless)
    }

    private func perform(_ action: DownloadAction, _ job: DownloadItem) {
        guard busy.insert(job.jobId).inserted else { return }
        Task {
            defer { busy.remove(job.jobId) }
            do {
                try await client.updateDownload(jobId: job.jobId, action: action)
                await refresh()
            } catch { message = browseErrorDetail(from: error).message }
        }
    }

    private func refresh() async {
        revision += 1
        let token = revision
        defer { if token == revision { loading = false } }
        do {
            let current = try await client.downloads()
            if !Task.isCancelled && token == revision { jobs = current }
        } catch {
            if !Task.isCancelled && token == revision { message = browseErrorDetail(from: error).message }
        }
    }
}

extension Notification.Name {
    static let downloadListChanged = Notification.Name("DuoFlow.downloadListChanged")
    static let duoPlaybackWillStart = Notification.Name("DuoFlow.playbackWillStart")
}

struct DownloadRecovery {
    var position: CMTime = .zero
    var wantsPlayback = true

    mutating func remember(time: CMTime, status: AVPlayer.TimeControlStatus? = nil) {
        // 失效播放项可能已归零，只有主动记录播放状态时才接受从头播放。
        if time.isNumeric && (time > .zero || (time == .zero && status != nil)) { position = time }
        if let status { wantsPlayback = status != .paused }
    }

    // 场景激活早于内核恢复完成，重试时必须重新读取任务和端点，不能拼接旧地址。
    @MainActor
    static func playbackURL(
        jobID: String, endpoint: () -> CoreEndpoint,
        retryDelays: [Duration] = [.milliseconds(200), .milliseconds(500), .seconds(1), .seconds(2)],
        downloads: @MainActor () async throws -> [DownloadItem]
    ) async throws -> URL {
        for delay in [.zero] + retryDelays {
            if delay > .zero { try await Task.sleep(for: delay) }
            try Task.checkCancellation()
            let current = endpoint()
            let jobs = try? await downloads()
            try Task.checkCancellation()
            if current == endpoint(), let job = jobs?.first(where: { $0.jobId == jobID }),
               let url = job.localURL(endpoint: current) { return url }
        }
        throw CoreClientError.invalidResponse
    }
}

private struct OfflinePlayer: View {
    private enum Stage { case loading, ready, failed }

    let client: any CoreClientProtocol
    let jobID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var player = AVPlayer()
    @State private var recovery = DownloadRecovery()
    @State private var stage = Stage.loading
    @State private var attempt = 0

    var body: some View {
        VideoPlayer(player: player)
            .disabled(stage != .ready)
            .background(.black)
            .overlay {
                if stage == .failed {
                    Button("离线播放失败，点此重试") { attempt += 1 }
                        .buttonStyle(.borderedProminent)
                } else if stage == .loading { ProgressView().tint(.white) }
            }
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").padding(13).background(.ultraThinMaterial, in: Circle())
                }.foregroundStyle(.white).padding().accessibilityLabel("关闭播放")
            }
            .task(id: phase == .active ? attempt : nil) {
                guard phase == .active else { return }
                await restore()
            }
            .onChange(of: phase) { previous, next in
                // 先记录意图，避免系统进入后台时的自动暂停覆盖用户选择。
                guard next != .active else { return }
                if stage == .ready {
                    recovery.remember(time: player.currentTime(),
                                      status: previous == .active ? player.timeControlStatus : nil)
                }
                if next == .background || stage == .loading { detach() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .duoPlaybackWillStart)) { note in
                guard (note.object as? AVPlayer) !== player else { return }
                recovery.wantsPlayback = false
                player.pause()
            }
            .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { _ in
                guard phase == .active, stage == .ready, player.currentItem?.status == .readyToPlay else { return }
                let playing = player.timeControlStatus != .paused
                guard playing != recovery.wantsPlayback else { return }
                recovery.wantsPlayback = playing
                if playing { claimAudio() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)
                .receive(on: DispatchQueue.main)) { note in
                guard let item = note.object as? AVPlayerItem, item === player.currentItem else { return }
                fail()
            }
            .onDisappear { detach() }
    }

    private func restore() async {
        do {
            let item: AVPlayerItem
            if stage == .ready, let current = player.currentItem {
                // 控制中心等短暂失焦不会挂起内核，继续观察原播放项。
                item = current
            } else {
                stage = .loading
                let url = try await DownloadRecovery.playbackURL(
                    jobID: jobID, endpoint: { client.endpoint }, downloads: { try await client.downloads() }
                )
                try Task.checkCancellation()
                if player.status == .failed { player = AVPlayer() }
                item = AVPlayerItem(url: url)
                player.replaceCurrentItem(with: item)
            }
            for await status in item.publisher(for: \.status).filter({ $0 != .unknown }).values {
                guard !Task.isCancelled, item === player.currentItem else { return }
                if status == .failed { fail(); return }
                guard status == .readyToPlay, stage == .loading else { continue }
                if recovery.position > .zero {
                    let finished = await player.seek(to: recovery.position, toleranceBefore: .zero, toleranceAfter: .zero)
                    guard !Task.isCancelled, item === player.currentItem else { return }
                    guard finished, item.status != .failed else { fail(); return }
                }
                stage = .ready
                if recovery.wantsPlayback {
                    claimAudio()
                    player.play()
                }
            }
        } catch {
            if !Task.isCancelled { fail() }
        }
    }

    private func claimAudio() {
        NotificationCenter.default.post(name: .duoPlaybackWillStart, object: player)
        PlaybackController.activateAuxiliaryAudio(mode: .moviePlayback)
    }

    private func fail() {
        if stage == .ready { recovery.remember(time: player.currentTime()) }
        detach()
        stage = .failed
    }

    private func detach() {
        stage = .loading
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}
