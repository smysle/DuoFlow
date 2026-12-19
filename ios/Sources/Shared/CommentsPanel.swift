import SwiftUI

struct CommentsPanel<Header: View>: View {
    @ObservedObject var controller: CommentStore
    let imageLoader: any CoverImageLoaderProtocol
    let source: CoreMode
    let accent: Color
    var inline = false
    @ViewBuilder let header: () -> Header

    @State private var lightbox: PostImageLightbox.Request?
    @State private var searchText = ""
    @FocusState private var composing: Bool
    @State private var showEmotes = false
    @State private var packages: [EmotePackage] = []
    @State private var packageIndex = 0
    @State private var byHeat = false

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var commentSearch: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
            TextField("搜索已加载的评论和回复", text: $searchText)
                .foregroundStyle(DuoTheme.textPrimary)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("清除搜索")
            }
        }
        .font(.subheadline)
        .foregroundStyle(DuoTheme.textSecondary)
        .padding(10)
        .background(DuoTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 14)
    }

    var body: some View {
        VStack(spacing: 8) {
            if !inline { commentHeader }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if inline {
                        header()
                        commentHeader
                    }
                    commentBody
                }
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            if controller.canSubmitComment { composer }
        }
        .fullScreenCover(item: $lightbox) { request in
            PostImageLightbox(images: request.images, source: source, initialIndex: request.initialIndex,
                              imageLoader: imageLoader) { _ in lightbox = nil }
        }
        .task(id: controller.discussionGeneration) {
            guard controller.needsInitialLoad else { return }
            await controller.loadComments()
        }
        .onChange(of: controller.discussionID) { _, _ in
            lightbox = nil
            packages = []
            packageIndex = 0
            showEmotes = false
            searchText = ""
            composing = false
        }
    }

    @ViewBuilder
    private var commentHeader: some View {
        HStack(spacing: 10) {
            if let ep = controller.hongguoEpisode {
                Picker("讨论范围", selection: Binding(
                    get: { controller.episodeDiscussion },
                    set: { value in Task { await controller.switchDiscussion(episode: value) } }
                )) {
                    Text("剧评").tag(false)
                    Text("第 \(ep.index + 1) 集").tag(true)
                }.pickerStyle(.segmented)
            } else {
                Text(controller.commentTotal > 0 ? "评论 \(DuoFormatters.count(controller.commentTotal))" : "评论")
                    .font(.subheadline.bold())
                Spacer()
            }
            Button(byHeat ? "按热度" : "默认排序") { byHeat.toggle() }
                .font(.caption).foregroundStyle(accent)
                .accessibilityHint("切换已加载评论的排序")
        }.padding(.horizontal, 14)
        if !controller.comments.isEmpty { commentSearch }
    }

    private var composer: some View {
        VStack(spacing: 6) {
            if let reply = controller.replyRecipient {
                HStack {
                    Text("回复 " + reply.name).lineLimit(1)
                    Spacer()
                    Button("取消回复") { controller.replyRecipient = nil }
                }.font(.caption)
            }
            HStack(alignment: .center, spacing: 10) {
                Button {
                    showEmotes.toggle()
                    composing = !showEmotes
                } label: {
                    Image(systemName: showEmotes ? "keyboard" : "face.smiling").font(.title3)
                }.accessibilityLabel(showEmotes ? "键盘" : "表情")
                TextField("写评论…", text: $controller.commentDraft, axis: .vertical)
                    .lineLimit(1...4).focused($composing)
                    .padding(9).background(DuoTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12))
                    .onChange(of: composing) { _, active in if active { showEmotes = false } }
                Button {
                    Task {
                        if await controller.sendDraft() {
                            composing = false
                            showEmotes = false
                            searchText = ""
                        }
                    }
                } label: {
                    if controller.submittingComment { ProgressView() }
                    else { Image(systemName: "arrow.up.circle.fill").font(.title).foregroundStyle(accent) }
                }
                .disabled(controller.commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("发送")
            }
            if showEmotes { emotePanel }
        }
        .disabled(controller.submittingComment)
        .foregroundStyle(DuoTheme.textPrimary)
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private var emotePanel: some View {
        VStack(spacing: 6) {
            if !packages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(packages.indices, id: \.self) { idx in
                            Button(packages[idx].title) { packageIndex = idx }
                                .foregroundStyle(idx == packageIndex ? accent : DuoTheme.textSecondary)
                        }
                    }
                }.font(.caption)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 42))]) {
                    if packages.indices.contains(packageIndex), let items = packages[packageIndex].emotes {
                        ForEach(items.indices, id: \.self) { idx in
                            let item = items[idx]
                            Button { controller.commentDraft += item.text } label: {
                                if let url = item.url, !url.isEmpty {
                                    CoverAsyncImage(urlString: url, source: source, loader: imageLoader, contentMode: .fit)
                                        .frame(width: 36, height: 36)
                                } else { Text(item.text).font(.caption) }
                            }.accessibilityLabel(item.text)
                        }
                    } else {
                        ForEach(["😀","😆","🥹","👏","👍","❤️","🎉","🤔","😅","🌹","😂","🥰"], id: \.self) { emoji in
                            Button(emoji) { controller.commentDraft += emoji }.font(.title2)
                        }
                    }
                }
            }.frame(maxHeight: 128)
        }
        .task(id: controller.discussionID) {
            guard packages.isEmpty, source == .douyin || source == .bili || !source.isBuiltinMode else { return }
            let result = try? await controller.emotePackages()
            if !Task.isCancelled { packages = result ?? [] }
        }
    }

    @ViewBuilder
    private func interactions(_ item: Comment, parent: Comment? = nil) -> some View {
        if controller.canSubmitComment {
            Button("回复") {
                controller.replyRecipient = .init(parent: parent?.id ?? item.id,
                                                   child: parent == nil ? nil : item.id, name: item.author)
                composing = true
            }.foregroundStyle(accent).disabled(controller.submittingComment)
        }
        if source == .bili {
            Button { Task { await controller.toggleCommentLike(item, parent: parent?.id) } } label: {
                Label(DuoFormatters.count(item.likeCount), systemImage: item.liked ? "heart.fill" : "heart")
            }
            .disabled(controller.pendingLikes.contains(item.id))
            .foregroundStyle(item.liked ? accent : DuoTheme.textSecondary)
        } else if item.likeCount > 0 {
            Label(DuoFormatters.count(item.likeCount), systemImage: "heart").foregroundStyle(DuoTheme.textTertiary)
        }
    }

    @ViewBuilder
    private var commentBody: some View {
        if controller.comments.isEmpty && controller.isLoadingComments {
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("加载评论中…")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 140)
        } else if controller.comments.isEmpty && !controller.commentsHasMore {
            VStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.title2)
                    .foregroundStyle(DuoTheme.textTertiary)
                Text("暂无评论")
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                Button("刷新评论") {
                    Task { await controller.loadComments(reset: true) }
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
            }
            .frame(maxWidth: .infinity, minHeight: 140)
        } else {
            let filtered = query.isEmpty ? controller.comments : controller.comments.filter { controller.commentMatches($0, query: query) }
            let matches = byHeat ? filtered.sorted { $0.likeCount > $1.likeCount } : filtered
            if matches.isEmpty && !query.isEmpty {
                Text("已加载的评论和回复中没有匹配项")
                    .font(.footnote)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical)
            }
            ForEach(matches) { item in
                commentCard(item).padding(.horizontal, 14)
            }

            if controller.commentsHasMore {
                Button {
                    Task { await controller.loadComments(reset: false) }
                } label: {
                    HStack {
                        if controller.isLoadingComments {
                            ProgressView().tint(.white)
                        }
                        Text(controller.isLoadingComments ? "加载中…" :
                             (controller.commentPageFailed ? "评论加载失败，点此重试" : "加载更多评论"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                .disabled(controller.isLoadingComments)
                .padding(.horizontal, 14)
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func commentContent(_ item: Comment, font: Font) -> some View {
        if !item.text.isEmpty {
            Text(item.text)
                .font(font)
                .foregroundStyle(DuoTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !item.images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(item.images.indices, id: \.self) { index in
                        Button {
                            lightbox = .init(images: item.images, initialIndex: index)
                        } label: {
                            CoverAsyncImage(urlString: item.images[index], source: source, loader: imageLoader, contentMode: .fill)
                                .frame(width: 78, height: 78)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看评论图片 \(index + 1)")
                    }
                }
            }
        }
    }

    private func commentCard(_ item: Comment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if !item.avatar.isEmpty {
                CoverAsyncImage(
                    urlString: item.avatar,
                    source: source,
                    loader: imageLoader,
                    contentMode: .fill
                )
                .frame(width: 32, height: 32)
                .clipShape(Circle())
            } else {
                Circle()
                    .fill(DuoTheme.surfaceElevated)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Text(String(item.author.prefix(1)))
                            .font(.caption.bold())
                            .foregroundStyle(DuoTheme.textSecondary)
                    )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.author.isEmpty ? "匿名用户" : item.author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                    Spacer()
                    if !item.timeText.isEmpty {
                        Text(item.timeText)
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                    }
                }

                commentContent(item, font: .subheadline)

                HStack(spacing: 14) {
                    Group { interactions(item) }.font(.caption)
                    if !item.location.isEmpty {
                        Text(item.location).font(.caption2).foregroundStyle(DuoTheme.textTertiary)
                    }
                }
                replies(for: item)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surfaceElevated.opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private func replies(for item: Comment) -> some View {
        let thread = controller.replyThreads[item.id]
        let replies = thread?.items ?? item.replies
        let searching = !query.isEmpty
        let count = max(item.replyCount, Int64(replies.count))
        if (count > 0 || !item.replyCursor.isEmpty) && !searching {
            if !replies.isEmpty || controller.canFetchReplies(for: item) {
                Button {
                    Task { await controller.toggleReplies(for: item) }
                } label: {
                    let expand = count > 0 ? "展开 \(count) 条回复" : "展开回复"
                    Label(thread?.expanded == true ? "收起回复" : expand,
                          systemImage: thread?.expanded == true ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(accent)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            } else {
                Text("\(count) 条回复").font(.caption2).foregroundStyle(DuoTheme.textTertiary)
            }
        }
        if thread?.expanded == true || searching {
            ForEach(searching ? replies.filter { $0.matches(query) } : replies) { reply in
                let recipient = reply.replyTo.isEmpty ? "" : " 回复 " + reply.replyTo
                VStack(alignment: .leading, spacing: 3) {
                    Text((reply.author.isEmpty ? "匿名用户" : reply.author) + recipient)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DuoTheme.textSecondary)
                    commentContent(reply, font: .footnote)
                    HStack(spacing: 12) { interactions(reply, parent: item) }.font(.caption)
                }
                .padding(.leading, 10)
                .padding(.vertical, 4)
                .overlay(alignment: .leading) { Rectangle().fill(DuoTheme.stroke).frame(width: 2) }
            }
            if let thread, !searching {
                if thread.isLoading {
                    ProgressView().controlSize(.small)
                } else if thread.hasMore {
                    Button(thread.failed ? "加载失败，重试" : "加载更多回复") {
                        Task { await controller.loadMoreReplies(for: item) }
                    }
                    .font(.caption)
                    .foregroundStyle(accent)
                    .padding(.vertical, 5)
                } else if thread.items.isEmpty {
                    Text("暂无可见回复").font(.caption).foregroundStyle(DuoTheme.textSecondary)
                }
            }
        }
    }
}
