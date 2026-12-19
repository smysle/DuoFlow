import SwiftUI

struct PhotoNoteView<Related: View>: View {
    @ObservedObject var note: PhotoNote
    let metrics: DuoLayoutMetrics
    let imageLoader: any CoverImageLoaderProtocol
    let accent: Color
    let onSelectAuthor: ((MediaCard) -> Void)?
    let onSearchTopic: ((String) -> Void)?
    @ViewBuilder let related: () -> Related

    @State private var galleryIndex = 0
    @State private var showingGallery = false

    var body: some View {
        GeometryReader { proxy in
            let split = DuoSplitGeometry.resolve(metrics: metrics, containerSize: proxy.size, splitRatio: 0.52)
            if let discussion = note.discussion {
                DuoSplitContainer(metrics: metrics) {
                    if split.showsSecondary {
                        ScrollView { article }
                    } else {
                        CommentsPanel(controller: discussion, imageLoader: imageLoader,
                                      source: note.card.source, accent: accent, inline: true) {
                            article
                        }
                    }
                } secondary: {
                    CommentsPanel(controller: discussion, imageLoader: imageLoader,
                                  source: note.card.source, accent: accent) {
                        EmptyView()
                    }
                    .padding(.top, 14)
                    .background(DuoTheme.surface.opacity(0.42))
                }
            } else {
                ScrollView { article }
            }
        }
        .fullScreenCover(isPresented: $showingGallery) {
            PostImageLightbox(
                images: note.images, source: note.card.source, initialIndex: galleryIndex, imageLoader: imageLoader
            ) { index in
                galleryIndex = index
                showingGallery = false
            }
        }
    }

    private var article: some View {
        VStack(alignment: .leading, spacing: 14) {
            authorBar
            if !note.images.isEmpty {
                let ratio = note.card.pluginPosterRatio ?? note.card.aspectRatioValue
                gallery(note.images)
                    .aspectRatio(min(1.62, max(0.75, ratio)), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if !note.text.title.isEmpty {
                Text(note.text.title).font(.title3.bold())
            }
            if !note.text.body.characters.isEmpty {
                Text(note.text.body)
                    .font(.body)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .tint(accent)
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == "duoflow", url.host == "topic",
                              let index = Int(url.lastPathComponent), note.text.topics.indices.contains(index),
                              let onSearchTopic else { return .discarded }
                        onSearchTopic(note.text.topics[index])
                        return .handled
                    })
            }
            if !note.text.extraTopics.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(note.text.extraTopics, id: \.self) { topic in
                            if note.canSearch, let onSearchTopic {
                                Button("#" + topic) { onSearchTopic(topic) }
                                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                            } else {
                                Text("#" + topic).font(.subheadline).foregroundStyle(DuoTheme.textSecondary)
                            }
                        }
                    }
                }
            }
            if !note.metadata.isEmpty {
                Text(note.metadata).font(.caption).foregroundStyle(DuoTheme.textSecondary)
            }
            interactionBar
            related()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(DuoTheme.textPrimary)
        .padding(14)
    }

    private var authorBar: some View {
        HStack(spacing: 10) {
            if let author = note.authorCard, let onSelectAuthor {
                Button { onSelectAuthor(author) } label: {
                    authorLabel
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看作者主页")
            } else if !note.card.author.isEmpty {
                authorLabel
            }
            Spacer(minLength: 0)
            if note.actions.canFollow {
                Button(note.actions.followed ? "已关注" : "关注") { note.toggle(.follow) }
                    .buttonStyle(DuoPillButtonStyle(active: note.actions.followed, accent: accent))
                    .disabled(note.isInteracting)
            }
            if !note.shareText.isEmpty {
                ShareLink(item: note.shareText) {
                    Image(systemName: "square.and.arrow.up").frame(width: 36, height: 40)
                }
                .accessibilityLabel("分享图文")
            }
        }
    }

    private var authorLabel: some View {
        HStack(spacing: 9) {
            if let avatar = note.card.extra["authorAvatar"]?.stringValue, !avatar.isEmpty {
                CoverAsyncImage(urlString: avatar, source: note.card.source, loader: imageLoader, contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.crop.circle.fill").font(.title).foregroundStyle(DuoTheme.textSecondary)
            }
            Text(note.card.author.isEmpty ? "作者" : note.card.author)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var interactionBar: some View {
        let state = note.actions
        if state.canLike || state.canCollect {
            HStack(spacing: 10) {
                if state.canLike {
                    Button { note.toggle(.like) } label: {
                        Label(state.likeCount > 0 ? DuoFormatters.count(state.likeCount) : "点赞",
                              systemImage: state.liked ? "heart.fill" : "heart")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: state.liked, accent: accent))
                    .accessibilityLabel(state.liked ? "取消点赞" : "点赞")
                    .accessibilityValue(String(state.likeCount))
                }
                if state.canCollect {
                    Button { note.toggle(.collect) } label: {
                        Label(state.favoriteCount > 0 ? DuoFormatters.count(state.favoriteCount) : "收藏",
                              systemImage: state.collected ? "star.fill" : "star")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: state.collected, accent: accent))
                    .accessibilityLabel(state.collected ? "取消收藏" : "收藏")
                    .accessibilityValue(String(state.favoriteCount))
                }
            }
            .disabled(note.isInteracting)
        }
    }

    private func gallery(_ images: [String]) -> some View {
        TabView(selection: $galleryIndex) {
            ForEach(images.indices, id: \.self) { index in
                ZStack {
                    if abs(index - galleryIndex) <= 1 {
                        CoverAsyncImage(urlString: images[index], source: note.card.source,
                                        loader: imageLoader, contentMode: .fit)
                            .onTapGesture {
                                galleryIndex = index
                                showingGallery = true
                            }
                            .accessibilityLabel("查看第 \(index + 1) 张图片，共 \(images.count) 张")
                            .accessibilityAddTraits(.isButton)
                    }
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .topTrailing) {
            HStack {
                if images.count > 1 {
                    Text("\(galleryIndex + 1) / \(images.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())
                }
                PlayerCircleIconButton(
                    systemName: "arrow.up.left.and.arrow.down.right",
                    accessibilityLabel: "查看大图"
                ) {
                    showingGallery = true
                }
            }
            .padding(8)
        }
    }
}
