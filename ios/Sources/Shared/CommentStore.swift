import Combine
import Foundation

/// 每个播放会话或图文详情独立持有评论、回复和草稿。切换布局时沿用同一份状态。
@MainActor
final class CommentStore: ObservableObject {
    private static let maxCommentsCount = 500
    private static let maxLoadedReplies = 1_000
    private let client: any CoreClientProtocol
    private var targetID: String
    private var episodeID = ""
    private var commentsCursor = ""
    private var commentsTask: Task<Void, Never>?
    private var source: CoreMode?
    private(set) var hongguoEpisode: Episode?
    private var supportsReplies = false
    var onToast: ((String) -> Void)?

    init(client: any CoreClientProtocol, card: MediaCard? = nil) {
        self.client = client
        source = card?.source
        targetID = card?.id ?? ""
        supportsReplies = card != nil
        commentsHasMore = !targetID.isEmpty
        commentTotal = max(0, Int64(card?.extra["commentCount"]?.intValue ?? card?.extra["comments"]?.intValue ?? 0))
    }

    deinit {
        commentsTask?.cancel()
    }

    struct ReplyThread {
        var items: [Comment]
        var nextCursor = ""
        var hasMore = true
        var requestID: UUID?
        var isLoading: Bool { requestID != nil }
        var failed = false
        var expanded = false
    }

    @Published private(set) var replyThreads: [String: ReplyThread] = [:]
    @Published var comments: [Comment] = []
    @Published var episodeDiscussion = false
    @Published private(set) var canSubmitComment = false
    @Published private(set) var commentTotal: Int64 = 0
    @Published private(set) var submittingComment = false
    @Published private(set) var pendingLikes: Set<String> = []
    @Published var searchText = ""
    @Published var byHeat = false
    @Published var commentDraft = ""
    @Published var replyRecipient: ReplyRecipient?
    struct ReplyRecipient: Equatable {
        let parent: String
        let child: String?
        let name: String
    }

    var discussionID: String { episodeDiscussion ? episodeID : targetID }

    private struct Discussion {
        let items: [Comment]
        let replies: [String: ReplyThread]
        let cursor: String
        let hasMore: Bool
        let failed: Bool
        let total: Int64
    }
    private var otherDiscussion: Discussion?
    private(set) var discussionGeneration = UUID()
    var needsInitialLoad: Bool {
        comments.isEmpty && commentsCursor.isEmpty && commentsHasMore && !commentPageFailed
    }
    @Published var commentsHasMore: Bool = false
    @Published var isLoadingComments: Bool = false
    @Published private(set) var commentPageFailed = false

    func bind(to session: PlaySession?) {
        cancelRequests()
        source = session?.source
        targetID = session?.commentTargetId ?? ""
        hongguoEpisode = session?.hongguoEpisode
        episodeID = session?.discussionID(episode: true) ?? ""
        supportsReplies = source.map { mode in
            [.douyin, .bili, .hongguo, .renren, .youtube].contains(mode) || !mode.isBuiltinMode
        } ?? false
        comments = []
        replyThreads = [:]
        commentsCursor = ""
        commentsHasMore = !targetID.isEmpty
        episodeDiscussion = false
        otherDiscussion = nil
        commentPageFailed = false
        canSubmitComment = false
        commentTotal = 0
        searchText = ""
        byHeat = false
        commentDraft = ""
        replyRecipient = nil
    }

    private func cancelRequests() {
        commentsTask?.cancel()
        commentsTask = nil
        discussionGeneration = UUID()
        isLoadingComments = false
        pendingLikes = []
        submittingComment = false
    }

    func switchDiscussion(episode: Bool) async {
        guard hongguoEpisode != nil, episode != episodeDiscussion else { return }
        cancelRequests()
        searchText = ""
        replyRecipient = nil
        let saved = otherDiscussion
        otherDiscussion = comments.isEmpty ? nil : Discussion(
            items: comments, replies: replyThreads.mapValues { value in
                var thread = value
                thread.requestID = nil
                return thread
            }, cursor: commentsCursor, hasMore: commentsHasMore, failed: commentPageFailed, total: commentTotal
        )
        episodeDiscussion = episode
        comments = saved?.items ?? []
        replyThreads = saved?.replies ?? [:]
        commentsCursor = saved?.cursor ?? ""
        commentsHasMore = saved?.hasMore ?? true
        commentPageFailed = saved?.failed ?? false
        commentTotal = saved?.total ?? 0
        if saved == nil { await loadComments() }
    }

    func emotePackages() async throws -> [EmotePackage] {
        guard let mode = source, canSubmitComment else { return [] }
        return try await client.emotePackages(mode: mode)
    }

    @discardableResult
    func sendDraft() async -> Bool {
        let draft = commentDraft
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mode = source, canSubmitComment, !submittingComment, !text.isEmpty else { return false }
        let token = discussionGeneration
        let recipient = replyRecipient
        let submission = CommentSubmission(id: discussionID, text: text, replyId: recipient?.parent, replyToReplyId: recipient?.child)
        submittingComment = true
        defer { if token == discussionGeneration { submittingComment = false } }
        do {
            var posted = try await client.submitComment(mode: mode, submission: submission)
            guard token == discussionGeneration, discussionID == submission.id else { return false }
            if let recipient, let i = comments.firstIndex(where: { $0.id == recipient.parent }) {
                var thread = replyThreads[recipient.parent] ?? newThread(for: comments[i])
                if posted.replyTo.isEmpty { posted.replyTo = recipient.name }
                if !thread.items.contains(where: { $0.id == posted.id }) {
                    thread.items.insert(posted, at: 0)
                    if thread.items.count > Self.maxCommentsCount { thread.items.removeLast() }
                    if comments[i].replyCount < .max { comments[i].replyCount += 1 }
                }
                thread.expanded = true
                saveThread(thread, for: recipient.parent)
            } else if recipient == nil && !comments.contains(where: { $0.id == posted.id }) {
                comments.insert(posted, at: 0)
                if comments.count > Self.maxCommentsCount {
                    let removed = comments.removeLast()
                    replyThreads[removed.id] = nil
                }
                if comments.count == Self.maxCommentsCount { commentsHasMore = false }
                if commentTotal < .max { commentTotal = max(commentTotal + 1, Int64(comments.count)) }
            }
            if commentDraft == draft && replyRecipient == recipient {
                commentDraft = ""
                replyRecipient = nil
            }
            onToast?("已发送")
            return true
        } catch {
            if token == discussionGeneration { onToast?(browseErrorDetail(from: error).message) }
            return false
        }
    }

    func toggleCommentLike(_ item: Comment, parent: String?) async {
        guard source == .bili, pendingLikes.insert(item.id).inserted else { return }
        let token = discussionGeneration
        defer { if token == discussionGeneration { pendingLikes.remove(item.id) } }
        do {
            let liked = try await client.likeComment(mode: .bili, id: discussionID, commentId: item.id, like: !item.liked)
            guard token == discussionGeneration, liked != item.liked else { return }
            var updated = item
            updated.liked = liked
            updated.likeCount = liked ? min(Int64.max - 1, max(0, item.likeCount)) + 1 : max(1, item.likeCount) - 1
            if let parent, let i = comments.firstIndex(where: { $0.id == parent }) {
                if let j = replyThreads[parent]?.items.firstIndex(where: { $0.id == item.id }) {
                    replyThreads[parent]?.items[j] = updated
                }
                if let j = comments[i].replies.firstIndex(where: { $0.id == item.id }) {
                    comments[i].replies[j] = updated
                }
            } else if let i = comments.firstIndex(where: { $0.id == item.id }) {
                comments[i].liked = liked
                comments[i].likeCount = updated.likeCount
            }
        } catch {
            if token == discussionGeneration { onToast?(browseErrorDetail(from: error).message) }
        }
    }

    func commentMatches(_ comment: Comment, query: String) -> Bool {
        if comment.matches(query) { return true }
        let replies = replyThreads[comment.id]?.items ?? comment.replies
        return replies.contains { $0.matches(query) }
    }

    func canFetchReplies(for comment: Comment) -> Bool {
        supportsReplies && !comment.id.isEmpty
    }

    private func newThread(for comment: Comment) -> ReplyThread {
        ReplyThread(
            items: comment.replies,
            nextCursor: comment.replyCursor,
            hasMore: canFetchReplies(for: comment)
                && (!comment.replyCursor.isEmpty || comment.replyCount > Int64(comment.replies.count))
        )
    }

    func toggleReplies(for comment: Comment) async {
        guard comments.contains(where: { $0.id == comment.id }) else { return }
        var thread = replyThreads[comment.id] ?? newThread(for: comment)
        thread.expanded.toggle()
        saveThread(thread, for: comment.id)
        if thread.expanded && thread.items.isEmpty {
            await loadMoreReplies(for: comment)
        }
    }

    func loadMoreReplies(for comment: Comment) async {
        guard let source, var thread = replyThreads[comment.id],
              thread.hasMore, !thread.isLoading else { return }
        let generation = discussionGeneration
        let target = discussionID
        let cursor = thread.nextCursor
        let requestID = UUID()
        thread.requestID = requestID
        thread.failed = false
        replyThreads[comment.id] = thread
        let result: CommentPage?
        do {
            result = try await client.commentReplies(
                mode: source, id: target, replyId: comment.id, cursor: cursor
            )
        } catch {
            result = nil
        }
        guard generation == discussionGeneration,
              discussionID == target,
              var updated = replyThreads[comment.id], updated.requestID == requestID else { return }
        updated.requestID = nil
        if let page = result {
            Self.appendUnique(page.items, to: &updated.items)
            updated.nextCursor = page.nextCursor
            updated.hasMore = page.hasMore && !page.nextCursor.isEmpty && page.nextCursor != cursor
                && updated.items.count < Self.maxCommentsCount
        } else {
            updated.failed = true
        }
        saveThread(updated, for: comment.id)
    }

    // 多个楼层共用回复预算。优先回收已收起的楼层，原评论仍保留首屏预览和分页游标。
    private func saveThread(_ thread: ReplyThread, for id: String) {
        var threads = replyThreads
        threads[id] = thread
        var count = threads.values.reduce(0) { $0 + $1.items.count }
        if count > Self.maxLoadedReplies {
            for expanded in [false, true] {
                for comment in comments where comment.id != id && threads[comment.id]?.expanded == expanded {
                    guard count > Self.maxLoadedReplies else { break }
                    count -= threads.removeValue(forKey: comment.id)?.items.count ?? 0
                }
            }
        }
        replyThreads = threads
    }

    private static func appendUnique(_ page: [Comment], to items: inout [Comment]) {
        var ids = Set(items.map(\.id))
        for item in page {
            guard items.count < maxCommentsCount else { break }
            if ids.insert(item.id).inserted { items.append(item) }
        }
    }

    func loadComments(reset: Bool = false) async {
        guard let source, !discussionID.isEmpty else { return }
        if reset {
            cancelRequests()
            replyThreads = [:]
            comments = []
            commentsCursor = ""
            commentsHasMore = true
            replyRecipient = nil
        }
        guard !isLoadingComments, commentsHasMore, comments.count < Self.maxCommentsCount else { return }
        let target = discussionID
        let cursor = commentsCursor
        let generation = discussionGeneration
        isLoadingComments = true
        commentPageFailed = false
        let task = Task { [weak self, client] in
            do {
                let page = try await client.comments(mode: source, id: target, cursor: cursor)
                guard let self, !Task.isCancelled, self.discussionGeneration == generation else { return }
                if cursor.isEmpty {
                    if page.total > 0 { self.commentTotal = page.total }
                    self.canSubmitComment = page.canPost && source != .hongguo
                }
                Self.appendUnique(page.items, to: &self.comments)
                self.commentsCursor = page.nextCursor
                self.commentsHasMore = page.hasMore && !page.nextCursor.isEmpty
                    && page.nextCursor != cursor && self.comments.count < Self.maxCommentsCount
            } catch {
                guard let self, !Task.isCancelled, self.discussionGeneration == generation else { return }
                // 翻页失败时保留已有评论和游标，允许原页重试。
                self.commentPageFailed = true
            }
        }
        commentsTask = task
        await task.value
        if discussionGeneration == generation {
            isLoadingComments = false
            commentsTask = nil
        }
    }
}
