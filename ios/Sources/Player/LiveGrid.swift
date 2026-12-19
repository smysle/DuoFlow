import AVFoundation
import SwiftUI

enum LiveGridLayout: String, CaseIterable {
    case single, split, quad

    static let storageKey = "duoflow.ios.liveGridLayout"

    var title: String {
        switch self {
        case .single: "单画面"
        case .split: "1+2 主辅"
        case .quad: "2×2 四宫格"
        }
    }

    static func liveRooms(in queue: [MediaCard], excluding currentID: String? = nil) -> [MediaCard] {
        var seen = Set<String>()
        var rooms: [MediaCard] = []
        for card in queue where card.source == .live && card.isLive && !card.id.isEmpty && card.id != currentID {
            if let state = card.extra["state"]?.stringValue, state != "live" { continue }
            guard seen.insert(card.id).inserted else { continue }
            rooms.append(card)
            if rooms.count == 4 { break }
        }
        return rooms
    }

    func frames(size: CGSize, roomCount: Int) -> [CGRect] {
        let full = CGRect(origin: .zero, size: size)
        guard self != .single, roomCount >= 2 else { return [full] }
        let wide = size.width >= size.height
        let edge: CGRectEdge = wide ? .minXEdge : .minYEdge
        let cross: CGRectEdge = wide ? .minYEdge : .minXEdge
        let length = wide ? size.width : size.height
        let half = (wide ? size.height : size.width) / 2
        if roomCount == 2 {
            let (main, other) = full.divided(atDistance: length / 2, from: edge)
            return [main, other]
        }
        if self == .quad && roomCount >= 4 {
            let (top, bottom) = full.divided(atDistance: size.height / 2, from: .minYEdge)
            let (a, b) = top.divided(atDistance: size.width / 2, from: .minXEdge)
            let (c, d) = bottom.divided(atDistance: size.width / 2, from: .minXEdge)
            return [a, b, c, d]
        }
        let (main, side) = full.divided(atDistance: length * 2 / 3, from: edge)
        let (first, second) = side.divided(atDistance: half, from: cross)
        return [main, first, second]
    }
}

struct LiveRoomPreview: View {
    let room: MediaCard
    let controller: PlaybackController
    let imageLoader: any CoverImageLoaderProtocol
    let playing: Bool
    let onSelect: () -> Void

    @State private var player: AVPlayer?
    @State private var sessionID: String?
    @State private var failed = false
    @State private var ready = false

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .bottomLeading) {
                Color.black
                if !ready {
                    CoverAsyncImage(urlString: room.cover, source: room.source, loader: imageLoader, contentMode: .fit)
                        .opacity(0.55)
                }
                if let player, let item = player.currentItem {
                    AVPlayerSurface(
                        player: player,
                        allowsPictureInPicture: false,
                        onReadyForDisplayChanged: { visible in
                            if self.player === player { ready = visible }
                        }
                    )
                    .opacity(ready ? 1 : 0)
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed && self.player === player { fail() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)) { _ in
                        if self.player === player { fail() }
                    }
                }
                if !ready && !failed {
                    ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text(failed ? "切换到\(name)" : name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .padding(6)
            }
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换到\(name)")
        .task { await load() }
        .onChange(of: playing) { _, play in
            if play { player?.play() } else { player?.pause() }
        }
        .onDisappear { release() }
    }

    private var name: String { room.author.isEmpty ? room.title : room.author }

    private func load() async {
        guard sessionID == nil else { return }
        failed = false
        ready = false
        let request = PlayRequest(source: .live, id: room.id, extra: room.extra, keepLive: true)
        do {
            try Task.checkCancellation()
            let session = try await controller.client.play(request: request)
            guard !Task.isCancelled else {
                controller.closeCoreSession(session.sessionId)
                return
            }
            sessionID = session.sessionId
            guard let item = controller.livePreviewItem(for: session) else { return fail() }
            let preview = AVPlayer(playerItem: item)
            preview.isMuted = true
            preview.allowsExternalPlayback = false
            player = preview
            if controller.showsPauseControl { preview.play() }
        } catch {
            if !Task.isCancelled { fail() }
        }
    }

    private func fail() {
        failed = true
        release()
    }

    private func release() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        controller.closeCoreSession(sessionID)
        sessionID = nil
        ready = false
    }
}
