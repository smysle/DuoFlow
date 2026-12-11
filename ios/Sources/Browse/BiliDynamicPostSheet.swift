import SwiftUI
import UIKit

/// Native rich viewer sheet for Bilibili non-video dynamic posts (text, multi-image gallery,
/// and forwarded posts / quoted videos), aligned with `internal/core/mode_bili.go` `dynamicPostCard`.
public struct BiliDynamicPostSheet: View {
    private struct LightboxRequest: Identifiable {
        let id = UUID()
        let images: [String]
        let initialIndex: Int
    }

    private let post: BiliDynamicPost
    private let imageLoader: any CoverImageLoaderProtocol
    private let accent: Color
    private let onAccent: Color
    private let oledBlack: Bool
    private let onOpenVideoCard: (MediaCard) -> Void
    private let onClose: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var lightboxRequest: LightboxRequest?
    @State private var copiedLink: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?

    public init(
        card: MediaCard,
        imageLoader: any CoverImageLoaderProtocol,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onOpenVideoCard: @escaping (MediaCard) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.post = BiliDynamicPost(card: card)
        self.imageLoader = imageLoader
        self.accent = DuoTheme.accentColor(for: .bili, modeInfos: modeInfos)
        self.onAccent = DuoTheme.onAccentColor(for: .bili, modeInfos: modeInfos)
        self.oledBlack = oledBlack
        self.onOpenVideoCard = onOpenVideoCard
        self.onClose = onClose
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var primaryBodyText: String {
        if post.isForward {
            if !post.forwardText.isEmpty { return post.forwardText }
            if !post.text.isEmpty { return post.text }
            return ""
        }
        return post.text
    }

    private var displayPrimaryImages: [String] {
        if post.origVideoCard != nil, !post.origCover.isEmpty, post.images == [post.origCover] {
            return []
        }
        return post.images
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerBar

                Divider()
                    .overlay(DuoTheme.stroke)
                    .ignoresSafeArea(edges: .horizontal)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        authorHeader

                        if !post.topic.isEmpty {
                            Text("# \(post.topic)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(accent.opacity(0.15))
                                        .overlay(Capsule().stroke(accent.opacity(0.35), lineWidth: 1))
                                )
                        }

                        if !post.postTitle.isEmpty {
                            Text(post.postTitle)
                                .font(.headline)
                                .foregroundStyle(DuoTheme.textPrimary)
                                .textSelection(.enabled)
                        }

                        if !primaryBodyText.isEmpty && primaryBodyText != post.postTitle {
                            Text(primaryBodyText)
                                .font(.body)
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if !displayPrimaryImages.isEmpty {
                            imageGallery(displayPrimaryImages)
                        }

                        if post.hasQuotedOriginal {
                            quotedOriginalSection
                        } else if post.isForward
                            && post.postTitle.isEmpty
                            && primaryBodyText.isEmpty
                            && displayPrimaryImages.isEmpty {
                            Text("转发了一条动态")
                                .font(.subheadline)
                                .foregroundStyle(DuoTheme.textSecondary)
                        }

                        if !post.link.isEmpty {
                            linkActionsRow
                        }
                    }
                    .padding(16)
                    .padding(.bottom, 24)
                }
            }

            if copiedLink {
                DuoToastBanner(text: "已复制动态链接")
                    .padding(.bottom, 20)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copiedLink)
        .background(canvasBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
        .fullScreenCover(item: $lightboxRequest) { req in
            BiliDynamicImageLightbox(
                images: req.images,
                initialIndex: req.initialIndex,
                imageLoader: imageLoader
            ) {
                lightboxRequest = nil
            }
        }
    }

    private func copyPostLink() {
        UIPasteboard.general.string = post.link
        withAnimation(.easeInOut(duration: 0.2)) {
            copiedLink = true
        }
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.2)) {
                    copiedLink = false
                }
            }
        }
    }

    // MARK: - Header & Author

    private var headerBar: some View {
        HStack(spacing: 10) {
            Text(post.kindLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(onAccent)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(accent))

            Text("哔哩哔哩动态")
                .font(.headline)
                .foregroundStyle(DuoTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                if !post.link.isEmpty {
                    Button {
                        copyPostLink()
                    } label: {
                        Image(systemName: copiedLink ? "checkmark" : "link")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(copiedLink ? DuoTheme.ok : DuoTheme.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(DuoTheme.surfaceElevated))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copiedLink ? "已复制动态链接" : "复制动态链接")
                }

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textSecondary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(DuoTheme.surfaceElevated))
                        .frame(minWidth: 40, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 13)
        .padding(.vertical, 9)
        .background(DuoTheme.surface.ignoresSafeArea(edges: .horizontal))
    }

    private var authorHeader: some View {
        HStack(spacing: 10) {
            avatarView(urlString: post.authorAvatar, size: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text(post.author.isEmpty ? "UP 主" : post.author)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textPrimary)
                    .lineLimit(1)

                if !post.pubTime.isEmpty {
                    Text(post.pubTime)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private func avatarView(urlString: String, size: CGFloat) -> some View {
        Group {
            if !urlString.isEmpty {
                CoverAsyncImage(
                    urlString: urlString,
                    source: .bili,
                    loader: imageLoader,
                    contentMode: .fill
                )
            } else {
                ZStack {
                    DuoTheme.surfaceElevated
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.44))
                        .foregroundStyle(DuoTheme.textTertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(DuoTheme.stroke, lineWidth: 1))
    }

    // MARK: - Image Gallery

    @ViewBuilder
    private func imageGallery(_ images: [String]) -> some View {
        if images.count == 1, let first = images.first {
            Button {
                lightboxRequest = LightboxRequest(images: images, initialIndex: 0)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    SingleDynamicImageView(urlString: first, imageLoader: imageLoader)

                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(Circle().fill(Color.black.opacity(0.62)))
                        .padding(8)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看第 1 张图片，共 1 张")
        } else {
            let columnCount = (images.count == 2 || images.count == 4) ? 2 : 3
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: columnCount)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(images.enumerated()), id: \.offset) { idx, url in
                    Button {
                        lightboxRequest = LightboxRequest(images: images, initialIndex: idx)
                    } label: {
                        Color.clear
                            .aspectRatio(1.0, contentMode: .fit)
                            .overlay {
                                CoverAsyncImage(
                                    urlString: url,
                                    source: .bili,
                                    loader: imageLoader,
                                    contentMode: .fill
                                )
                            }
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(DuoTheme.stroke, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看第 \(idx + 1) 张图片，共 \(images.count) 张")
                }
            }
        }
    }

    // MARK: - Quoted Original Post / Video

    private var quotedOriginalSection: some View {
        let videoCard = post.origVideoCard
        let shouldShowOrigText: Bool = {
            guard !post.origText.isEmpty else { return false }
            if let videoCard {
                return post.origText != videoCard.title && post.origText != post.origTitle
            }
            return post.origText != post.origTitle
        }()
        let filteredOrigImages: [String] = {
            guard let videoCard, !videoCard.cover.isEmpty else {
                return post.origImages
            }
            return post.origImages.filter { $0 != videoCard.cover }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            if !post.origAuthor.isEmpty {
                HStack(spacing: 8) {
                    avatarView(urlString: post.origAuthorAvatar, size: 24)
                    Text("@\(post.origAuthor)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }

            if let videoCard {
                Button {
                    onOpenVideoCard(videoCard)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        if !videoCard.cover.isEmpty {
                            Color.clear
                                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                .overlay {
                                    CoverAsyncImage(
                                        urlString: videoCard.cover,
                                        source: .bili,
                                        loader: imageLoader,
                                        contentMode: .fill
                                    )
                                }
                                .overlay {
                                    Circle()
                                        .fill(Color.black.opacity(0.62))
                                        .frame(width: 48, height: 48)
                                        .overlay(
                                            Image(systemName: "play.fill")
                                                .font(.title3)
                                                .foregroundStyle(.white)
                                                .offset(x: 2)
                                        )
                                }
                                .overlay(alignment: .topTrailing) {
                                    Text("原视频")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(onAccent)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(accent.opacity(0.92)))
                                        .padding(8)
                                }
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(DuoTheme.stroke, lineWidth: 1)
                                )
                        }

                        HStack(spacing: 8) {
                            Image(systemName: "play.rectangle.fill")
                                .foregroundStyle(accent)
                            Text(videoCard.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textTertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
            } else if !post.origTitle.isEmpty {
                Text(post.origTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DuoTheme.textPrimary)
                    .textSelection(.enabled)
            }

            if shouldShowOrigText {
                Text(post.origText)
                    .font(.subheadline)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .lineSpacing(3.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !filteredOrigImages.isEmpty {
                imageGallery(filteredOrigImages)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DuoTheme.surfaceElevated.opacity(0.76))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(DuoTheme.stroke, lineWidth: 1)
                )
        )
    }

    // MARK: - Link Actions

    private var linkActionsRow: some View {
        HStack(spacing: 10) {
            Button {
                copyPostLink()
            } label: {
                Label(
                    copiedLink ? "已复制链接" : "复制链接",
                    systemImage: copiedLink ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(
                DuoPillButtonStyle(
                    active: copiedLink,
                    accent: copiedLink ? DuoTheme.ok : accent,
                    compact: true
                )
            )

            if let url = URL(string: post.link),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http" {
                Button {
                    openURL(url)
                } label: {
                    Label("浏览器打开", systemImage: "safari")
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }
}

// MARK: - Aspect-Aware Single Gallery Image

private struct SingleDynamicImageView: View {
    let urlString: String
    let imageLoader: any CoverImageLoaderProtocol

    @State private var image: UIImage?
    @State private var loadedURL: String = ""

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 320)
                    .background(DuoTheme.surface)
            } else {
                ZStack {
                    DuoTheme.surface
                    Image(systemName: ModeGroup.symbolName(for: .bili))
                        .font(.title3)
                        .foregroundStyle(DuoTheme.textTertiary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 200)
            }
        }
        .clipped()
        .task(id: urlString) {
            guard !urlString.isEmpty else {
                image = nil
                loadedURL = ""
                return
            }
            if loadedURL == urlString, image != nil { return }
            if loadedURL != urlString {
                image = nil
            }
            let fetched = await imageLoader.loadImage(rawURL: urlString, source: .bili)
            if !Task.isCancelled {
                image = fetched
                loadedURL = fetched != nil ? urlString : ""
            }
        }
    }
}

// MARK: - Fullscreen Image Lightbox

private struct BiliDynamicImageLightbox: View {
    let images: [String]
    let imageLoader: any CoverImageLoaderProtocol
    let onClose: () -> Void

    @State private var currentIndex: Int

    init(
        images: [String],
        initialIndex: Int,
        imageLoader: any CoverImageLoaderProtocol,
        onClose: @escaping () -> Void
    ) {
        self.images = images
        self.imageLoader = imageLoader
        self.onClose = onClose
        let clamped = images.isEmpty ? 0 : min(max(0, initialIndex), images.count - 1)
        _currentIndex = State(initialValue: clamped)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(images.enumerated()), id: \.offset) { idx, url in
                    ZoomableDynamicImagePage(
                        urlString: url,
                        imageLoader: imageLoader,
                        isActive: idx == currentIndex,
                        shouldLoad: abs(idx - currentIndex) <= 1
                    )
                    .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            HStack {
                if images.count > 1 {
                    Text("\(currentIndex + 1) / \(images.count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.black.opacity(0.62)))
                }

                Spacer()

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.black.opacity(0.62)))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭大图")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .preferredColorScheme(.dark)
    }
}

private struct ZoomableDynamicImagePage: View {
    let urlString: String
    let imageLoader: any CoverImageLoaderProtocol
    let isActive: Bool
    let shouldLoad: Bool

    @State private var image: UIImage?
    @State private var loadedURL: String = ""
    @State private var loadFailed: Bool = false

    var body: some View {
        ZStack {
            Color.black

            ZoomableImageScrollView(image: image, isActive: isActive)

            if shouldLoad && image == nil {
                if loadFailed {
                    VStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(DuoTheme.textTertiary)
                        Text("图片加载失败")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
        }
        .task(id: "\(shouldLoad)|\(urlString)") {
            guard shouldLoad else {
                image = nil
                loadedURL = ""
                loadFailed = false
                return
            }
            if loadedURL == urlString, image != nil {
                loadFailed = false
                return
            }
            if loadedURL != urlString {
                image = nil
            }
            loadFailed = false
            let loaded = await imageLoader.loadImage(
                rawURL: urlString,
                source: .bili,
                maxPixelSize: CGFloat(CoverImageLoader.maxLightboxPixelSize)
            )
            if !Task.isCancelled {
                image = loaded
                loadedURL = loaded != nil ? urlString : ""
                loadFailed = (loaded == nil)
            }
        }
        .onDisappear {
            image = nil
            loadedURL = ""
            loadFailed = false
        }
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage?
    let isActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> CenteringZoomScrollView {
        let scrollView = CenteringZoomScrollView()
        scrollView.delegate = context.coordinator
        scrollView.setImage(image)
        return scrollView
    }

    func updateUIView(_ scrollView: CenteringZoomScrollView, context: Context) {
        scrollView.setImage(image)
        if !isActive && scrollView.zoomScale != scrollView.minimumZoomScale {
            scrollView.resetZoom(animated: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            guard let zoomView = scrollView as? CenteringZoomScrollView,
                  zoomView.currentImage != nil else {
                return nil
            }
            return zoomView.imageView
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            scrollView.panGestureRecognizer.isEnabled = true
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let zoomView = scrollView as? CenteringZoomScrollView else { return }
            zoomView.centerContent()
            if !scrollView.isZooming {
                zoomView.updatePanGestureState()
            } else if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.panGestureRecognizer.isEnabled = true
            }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            guard let zoomView = scrollView as? CenteringZoomScrollView else { return }
            if scale <= scrollView.minimumZoomScale + 0.01 && scrollView.zoomScale != scrollView.minimumZoomScale {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
            }
            zoomView.centerContent()
            zoomView.updatePanGestureState()
        }
    }
}

private final class CenteringZoomScrollView: UIScrollView {
    let imageView: UIImageView = {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.backgroundColor = .clear
        return view
    }()

    private var lastLayoutSize: CGSize = .zero
    private(set) var currentImage: UIImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        minimumZoomScale = 1.0
        maximumZoomScale = 4.0
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        panGestureRecognizer.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ image: UIImage?) {
        guard currentImage !== image else { return }
        currentImage = image
        imageView.image = image
        reconfigureLayout(resetZoom: true)
    }

    func resetZoom(animated: Bool) {
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: animated)
        }
        if !animated {
            centerContent()
            updatePanGestureState()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if size != lastLayoutSize {
            lastLayoutSize = size
            reconfigureLayout(resetZoom: true)
        } else {
            centerContent()
        }
    }

    private func reconfigureLayout(resetZoom shouldResetZoom: Bool) {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }

        if shouldResetZoom {
            zoomScale = minimumZoomScale
            contentOffset = .zero
        }

        let fittedSize: CGSize
        if let img = currentImage, img.size.width > 0, img.size.height > 0 {
            let fitScale = min(size.width / img.size.width, size.height / img.size.height)
            let displayScale = max(traitCollection.displayScale, 1.0)
            let w = min(size.width, floor(img.size.width * fitScale * displayScale) / displayScale)
            let h = min(size.height, floor(img.size.height * fitScale * displayScale) / displayScale)
            fittedSize = CGSize(width: max(1, w), height: max(1, h))
        } else {
            fittedSize = size
        }

        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        contentSize = fittedSize
        centerContent()
        updatePanGestureState()
    }

    func centerContent() {
        let boundsSize = bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        let offsetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
        let offsetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }

    func updatePanGestureState() {
        panGestureRecognizer.isEnabled = zoomScale > minimumZoomScale + 0.01
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard currentImage != nil, bounds.width > 0, bounds.height > 0 else { return }
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let targetScale = min(maximumZoomScale, 2.5)
            let pointInImage = gesture.location(in: imageView)
            let clampedX = min(max(pointInImage.x, 0), imageView.bounds.width)
            let clampedY = min(max(pointInImage.y, 0), imageView.bounds.height)
            let zoomWidth = bounds.width / targetScale
            let zoomHeight = bounds.height / targetScale
            let zoomRect = CGRect(
                x: clampedX - zoomWidth * 0.5,
                y: clampedY - zoomHeight * 0.5,
                width: zoomWidth,
                height: zoomHeight
            )
            panGestureRecognizer.isEnabled = true
            zoom(to: zoomRect, animated: true)
        }
    }
}
