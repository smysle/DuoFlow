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
                while !Task.isCancelled && phase == .active && jobs.contains(where: { $0.phase == .active }) {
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
                if let url = job.localURL(endpoint: client.endpoint) {
                    OfflinePlayer(url: url)
                } else {
                    Button("地址已更新，返回下载列表") { playing = nil; Task { await refresh() } }
                }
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

private struct OfflinePlayer: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()

    var body: some View {
        VideoPlayer(player: player)
            .background(.black)
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").padding(13).background(.ultraThinMaterial, in: Circle())
                }.foregroundStyle(.white).padding().accessibilityLabel("关闭播放")
            }
            .onAppear {
                NotificationCenter.default.post(name: .duoPlaybackWillStart, object: player)
                PlaybackController.activateAuxiliaryAudio(mode: .moviePlayback)
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                player.play()
            }
            .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }
}
