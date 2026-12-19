import Combine
import Foundation

struct PhotoNoteText {
    let title: String
    let body: AttributedString
    let topics: [String]
    let extraTopics: [String]

    // 同时识别站点的「#名称[话题]#」和普通话题。保留 C#、链接锚点等正文。
    private static let topicPattern = try? NSRegularExpression(
        pattern: #"#([^#\[\]\n]+?)\[话题\]#|(?<![A-Za-z0-9_&])#([^\s#\[\]，。！？、,.!?；;：:（）()【】「」“”"'@]+)"#
    )

    init(detail: Detail, canSearch: Bool) {
        let text = detail.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = text as NSString
        var content = AttributedString()
        var names: [String] = []
        var offset = 0
        let range = NSRange(location: 0, length: source.length)
        Self.topicPattern?.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match else { return }
            let marked = match.range(at: 1).location != NSNotFound
            let name = source.substring(with: match.range(at: marked ? 1 : 2)).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            content.append(AttributedString(source.substring(with: NSRange(location: offset, length: match.range.location - offset))))
            var topic = AttributedString("#" + name)
            if canSearch {
                topic.link = URL(string: "duoflow://topic/\(names.count)")
            }
            content.append(topic)
            names.append(name)
            offset = NSMaxRange(match.range)
            if marked, offset < source.length, let next = Unicode.Scalar(source.character(at: offset)),
               !CharacterSet.whitespacesAndNewlines.contains(next) {
                content.append(AttributedString(" "))
            }
        }
        content.append(AttributedString(source.substring(from: offset)))
        let heading = detail.card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        title = content.characters.starts(with: heading) ? "" : heading
        body = content
        topics = names
        var seen = Set(names)
        extraTopics = detail.tags.compactMap { tag in
            var name = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasSuffix("[话题]#") { name.removeLast("[话题]#".count) }
            name = String(name.drop { $0 == "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && seen.insert(name).inserted ? name : nil
        }
    }
}

@MainActor
final class PhotoNote: ObservableObject {
    let key: String
    let card: MediaCard
    let text: PhotoNoteText
    let images: [String]
    let metadata: String
    let canSearch: Bool
    let discussion: CommentStore?
    @Published private(set) var actions: PlayActions
    @Published private(set) var isInteracting = false

    private let client: any CoreClientProtocol
    private let onToast: ((String) -> Void)?
    private let onDidMutateCollection: ((CoreMode) -> Void)?
    private var interaction: Task<Void, Never>?

    init(
        key: String, detail: Detail, client: any CoreClientProtocol, mode: ModeInfo?,
        onToast: ((String) -> Void)?, onDidMutateCollection: ((CoreMode) -> Void)?
    ) {
        self.key = key
        self.client = client
        self.onToast = onToast
        self.onDidMutateCollection = onDidMutateCollection
        card = detail.card
        let extra = detail.card.extra
        canSearch = mode?.hasCapability("search") == true
        text = PhotoNoteText(detail: detail, canSearch: canSearch)
        images = detail.postBody?.images ?? []
        metadata = ["pubTime", "location"].compactMap { extra[$0]?.stringValue }
            .filter { !$0.isEmpty }.joined(separator: " · ")
        discussion = mode?.hasCapability("comments") == true
            ? CommentStore(client: client, card: detail.card) : nil
        actions = PlayActions(
            canLike: mode?.hasCapability("interact") == true, liked: extra["liked"]?.boolValue == true,
            canCollect: detail.canCollect, collected: detail.collected,
            canFollow: detail.canFollow && !detail.card.authorId.isEmpty, followed: detail.followed,
            likeCount: max(0, Int64(extra["likeCount"]?.intValue ?? extra["likes"]?.intValue ?? 0)),
            favoriteCount: max(0, Int64(extra["collectCount"]?.intValue ?? 0))
        )
        discussion?.onToast = { [weak self] in self?.onToast?($0) }
    }

    deinit { interaction?.cancel() }

    var authorCard: MediaCard? {
        let id = card.authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        var extra: [String: AnyCodableValue] = [
            "canFollow": .bool(actions.canFollow), "followed": .bool(actions.followed)
        ]
        extra["authorToken"] = card.extra["authorToken"]
        let author = MediaCard(source: card.source, id: "user:" + id, title: card.author,
                               authorId: id, cover: card.extra["authorAvatar"]?.stringValue ?? "", extra: extra)
        return author.supportsCreatorProfile ? author : nil
    }

    var shareText: String {
        let title = card.title.isEmpty ? String(text.body.characters.prefix(120)) : card.title
        for key in ["shareUrl", "webUrl", "url"] {
            guard let link = card.extra[key]?.stringValue, let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host != nil else { continue }
            return title + "\n" + link
        }
        return title
    }

    func toggle(_ action: InteractAction) {
        guard !isInteracting else { return }
        let previous = actions
        let desired: Bool
        switch action {
        case .like where actions.canLike:
            desired = !actions.liked
            actions.liked = desired
            actions.likeCount = Self.adjustedCount(previous.likeCount, adding: desired)
        case .collect where actions.canCollect:
            desired = !actions.collected
            actions.collected = desired
            actions.favoriteCount = Self.adjustedCount(previous.favoriteCount, adding: desired)
        case .follow where actions.canFollow:
            desired = !actions.followed
            actions.followed = desired
        default:
            return
        }
        isInteracting = true
        let request = InteractRequest(source: card.source, id: card.id, action: action, on: desired, authorId: card.authorId)
        interaction = Task { [weak self, client] in
            defer { self?.isInteracting = false }
            do {
                let result = try await client.interact(request)
                guard let self, !Task.isCancelled else { return }
                // 部分站点只返回当前操作的状态，避免覆盖其余按钮。
                switch action {
                case .like:
                    actions.liked = result.liked
                    actions.likeCount = max(0, result.likeCount)
                case .collect:
                    actions.collected = result.collected
                    actions.favoriteCount = max(0, result.favoriteCount)
                case .follow:
                    actions.followed = result.followed
                default:
                    return
                }
                if action != .like { onDidMutateCollection?(card.source) }
            } catch {
                guard let self else { return }
                actions = previous
                if !isCancellationError(error) { onToast?(browseErrorDetail(from: error).message) }
            }
        }
    }

    private static func adjustedCount(_ value: Int64, adding: Bool) -> Int64 {
        adding ? min(Int64.max - 1, value) + 1 : max(1, value) - 1
    }
}
