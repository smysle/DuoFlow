import Foundation

public struct DownloadRequest: Encodable, Sendable {
    let source: CoreMode
    let id, title, subtitle, author, cover, aspect, routeId: String
    let episodeIndex: Int
    let episodeId, quality, audioQuality: String

    init?(card: MediaCard, request: PlayRequest, session: PlaySession? = nil) {
        guard !card.isLive, !card.isRadioCard, !card.isBook(), !card.isGalleryCard,
              session?.isLive != true, !request.id.isEmpty else { return nil }
        let ep = session?.episodes.first { $0.index == session?.currentEpisodeIndex }
        source = request.source
        id = request.id
        title = card.title
        subtitle = ep?.title ?? card.subtitle
        author = card.author
        cover = card.cover
        aspect = card.aspect
        routeId = session?.routes.first(where: \.active)?.id ?? request.routeId
        episodeIndex = ep?.index ?? request.episodeIndex
        episodeId = ep?.id ?? request.episodeId
        quality = session?.qualities.first(where: \.active)?.id ?? request.quality
        audioQuality = ""
    }
}

public enum DownloadAction: String, Sendable { case cancel, retry, delete }

public struct DownloadItem: Decodable, Sendable, Identifiable {
    public var id: String { jobId }
    let jobId: String
    let source: CoreMode
    let title, subtitle, author, status, fileUrl, error: String
    let bytesDone, bytesTotal: Int64
    let progress: Double

    enum Phase: String, CaseIterable {
        case active = "正在下载", completed = "已下载", failed = "失败与已取消"
    }

    var phase: Phase {
        switch status {
        case "queued", "downloading": return .active
        case "completed": return .completed
        default: return .failed
        }
    }

    func localURL(endpoint: CoreEndpoint) -> URL? {
        guard phase == .completed, let url = URL(string: fileUrl),
              CoreClient.isCoreURL(url, apiBaseURL: endpoint.apiBaseUrl),
              url.path.hasPrefix("/api/v1/downloads/\(jobId)/") else { return nil }
        return url
    }
}
