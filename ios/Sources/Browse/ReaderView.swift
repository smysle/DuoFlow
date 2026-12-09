import CoreText
import SwiftUI
import UIKit

// MARK: - Book Spread Pagination Engine (Pure & Unit-Testable)

public enum ReaderPageBlock: Equatable, Identifiable, Sendable {
    case chapterHeader(title: String, notice: String)
    case paragraph(paragraphIndex: Int, sliceIndex: Int, text: String, indented: Bool)
    case chapterEnd(hasNext: Bool)

    public var id: String {
        switch self {
        case .chapterHeader(let title, _):
            return "header::\(title)"
        case .paragraph(let pIdx, let sIdx, _, _):
            return "p::\(pIdx)::\(sIdx)"
        case .chapterEnd(let hasNext):
            return "end::\(hasNext)"
        }
    }
}

public struct ReaderPageSlice: Equatable, Identifiable, Sendable {
    public var id: Int { pageIndex }
    public let pageIndex: Int
    public let blocks: [ReaderPageBlock]
    public let firstParagraphIndex: Int
    public let lastParagraphIndex: Int
    public let firstParagraphCharOffset: Int
    public let lastParagraphCharOffset: Int

    public init(
        pageIndex: Int,
        blocks: [ReaderPageBlock],
        firstParagraphIndex: Int,
        lastParagraphIndex: Int,
        firstParagraphCharOffset: Int = 0,
        lastParagraphCharOffset: Int = 0
    ) {
        self.pageIndex = pageIndex
        self.blocks = blocks
        self.firstParagraphIndex = firstParagraphIndex
        self.lastParagraphIndex = lastParagraphIndex
        self.firstParagraphCharOffset = firstParagraphCharOffset
        self.lastParagraphCharOffset = lastParagraphCharOffset
    }
}

public struct ReaderSpreadGeometry: Equatable, Sendable {
    public let leftPaneWidth: CGFloat
    public let creaseWidth: CGFloat
    public let rightPaneWidth: CGFloat
    public let outerPadding: CGFloat
    public let innerSpinePadding: CGFloat
    public let columnTextWidth: CGFloat

    public static func resolve(
        containerSize: CGSize,
        originInRoot: CGPoint = .zero,
        divisionRegion: DuoCreaseRegion?,
        preferences: ReaderPreferences
    ) -> ReaderSpreadGeometry {
        let outer = preferences.horizontalPadding
        let inner = max(18, outer * 0.72)

        let leftWidth: CGFloat
        let crease: CGFloat
        let rightWidth: CGFloat

        if let region = divisionRegion,
           region.isActive,
           !region.isHorizontal,
           region.frame.width >= 0 {
            let localCrease = region.frame.offsetBy(dx: -originInRoot.x, dy: -originInRoot.y)
            let targetCrease = max(16, localCrease.width)
            let candidateLeft = max(120, localCrease.minX - (targetCrease - localCrease.width) / 2.0)
            let candidateRight = containerSize.width - candidateLeft - targetCrease
            if localCrease.minX > 120 && candidateRight >= 120 {
                crease = targetCrease
                leftWidth = candidateLeft
                rightWidth = max(120, candidateRight)
            } else {
                crease = min(28, max(0, containerSize.width))
                let half = max(120, (containerSize.width - crease) / 2.0)
                leftWidth = half
                rightWidth = max(120, containerSize.width - leftWidth - crease)
            }
        } else {
            crease = min(28, max(0, containerSize.width))
            let half = max(120, (containerSize.width - crease) / 2.0)
            leftWidth = half
            rightWidth = max(120, containerSize.width - leftWidth - crease)
        }

        let leftTextWidth = max(100, leftWidth - outer - inner)
        let rightTextWidth = max(100, rightWidth - outer - inner)
        let unifiedTextWidth = min(leftTextWidth, rightTextWidth)

        return ReaderSpreadGeometry(
            leftPaneWidth: leftWidth,
            creaseWidth: crease,
            rightPaneWidth: rightWidth,
            outerPadding: outer,
            innerSpinePadding: inner,
            columnTextWidth: unifiedTextWidth
        )
    }
}

private struct ReaderHorizontalSplitGeometry: Equatable {
    let topPaneHeight: CGFloat
    let creaseHeight: CGFloat
    let bottomPaneHeight: CGFloat

    static func resolve(
        containerSize: CGSize,
        originInRoot: CGPoint,
        divisionRegion: DuoCreaseRegion?
    ) -> ReaderHorizontalSplitGeometry {
        let totalH = max(0, containerSize.height)
        if let region = divisionRegion,
           region.isActive,
           region.isHorizontal,
           region.frame.height >= 0 {
            let localCrease = region.frame.offsetBy(dx: -originInRoot.x, dy: -originInRoot.y)
            let crease = max(12, localCrease.height)
            let padEachSide = max(0, (crease - localCrease.height) / 2.0)
            let candidateTop = localCrease.minY - padEachSide
            let candidateBottom = totalH - candidateTop - crease
            if candidateTop >= 140 && candidateBottom >= 120 {
                return ReaderHorizontalSplitGeometry(
                    topPaneHeight: candidateTop,
                    creaseHeight: crease,
                    bottomPaneHeight: candidateBottom
                )
            }
        }
        let crease: CGFloat = min(14, totalH)
        let usable = max(0, totalH - crease)
        let top = floor(usable * 0.54)
        let bottom = max(0, usable - top)
        return ReaderHorizontalSplitGeometry(
            topPaneHeight: top,
            creaseHeight: crease,
            bottomPaneHeight: bottom
        )
    }
}

public enum BookSpreadPaginator {
    public static func paginate(
        chapter: ReadChapter,
        columnWidth: CGFloat,
        columnHeight: CGFloat,
        preferences: ReaderPreferences,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> [ReaderPageSlice] {
        if isCancelled() { return [] }
        let safeWidth = max(120, columnWidth)
        let safeHeight = max(180, columnHeight - 4)
        let fontSize = max(14, min(32, preferences.fontSize))
        let lineSpacing = max(4, preferences.lineSpacing)
        let paragraphSpacing = fontSize * 0.55

        let bodyFont = UIFont.systemFont(ofSize: fontSize, weight: .regular)
        let titleFont = UIFont.systemFont(ofSize: fontSize + 6, weight: .bold)
        let noticeFont = UIFont.systemFont(ofSize: max(13, fontSize - 3), weight: .regular)
        let singleLineHeight = measureTextHeight("汉", width: safeWidth, font: bodyFont, lineSpacing: lineSpacing)

        var pages: [ReaderPageSlice] = []
        var currentBlocks: [ReaderPageBlock] = []
        var currentY: CGFloat = 0
        var firstParagraphInPage: Int?
        var firstParagraphCharOffset: Int = 0
        var lastParagraphInPage: Int = 0
        var lastParagraphCharOffset: Int = 0

        func flushPage() {
            guard !currentBlocks.isEmpty else { return }
            let startP = firstParagraphInPage ?? lastParagraphInPage
            let startOffset = firstParagraphInPage != nil ? firstParagraphCharOffset : 0
            let slice = ReaderPageSlice(
                pageIndex: pages.count,
                blocks: currentBlocks,
                firstParagraphIndex: startP,
                lastParagraphIndex: lastParagraphInPage,
                firstParagraphCharOffset: startOffset,
                lastParagraphCharOffset: lastParagraphCharOffset
            )
            pages.append(slice)
            currentBlocks = []
            currentY = 0
            firstParagraphInPage = nil
            firstParagraphCharOffset = 0
            lastParagraphCharOffset = 0
        }

        // Chapter header block — use exact measured height matching SwiftUI header layout.
        let headerTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let headerNotice = chapter.notice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !headerTitle.isEmpty || !headerNotice.isEmpty {
            var headerHeight: CGFloat = 12
            if !headerTitle.isEmpty {
                headerHeight += measureTextHeight(headerTitle, width: safeWidth, font: titleFont, lineSpacing: lineSpacing * 0.75)
            }
            if !headerTitle.isEmpty && !headerNotice.isEmpty {
                headerHeight += 10
            }
            if !headerNotice.isEmpty {
                headerHeight += measureTextHeight(headerNotice, width: max(80, safeWidth - 20), font: noticeFont, lineSpacing: 4) + 16
            }
            currentBlocks.append(.chapterHeader(title: headerTitle, notice: headerNotice))
            currentY = headerHeight
            firstParagraphInPage = 0
            firstParagraphCharOffset = 0
            lastParagraphInPage = 0
            lastParagraphCharOffset = 0
            if currentY >= safeHeight {
                flushPage()
            }
        }

        // Paragraphs
        for (pIdx, rawParagraph) in chapter.paragraphs.enumerated() {
            if isCancelled() { return [] }
            let trimmed = rawParagraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            var remaining: Substring = trimmed[...]
            var remainingCharCount = trimmed.count
            var sliceIndex = 0
            var charOffset = 0

            while !remaining.isEmpty {
                if isCancelled() { return [] }
                let indented = (sliceIndex == 0)
                let renderText = indented ? ("\u{3000}\u{3000}" + remaining) : String(remaining)
                let gapBefore: CGFloat = currentBlocks.isEmpty ? 0 : paragraphSpacing
                let textHeight = measureTextHeight(renderText, width: safeWidth, font: bodyFont, lineSpacing: lineSpacing)

                if currentY + gapBefore + textHeight <= safeHeight {
                    let blockStart = charOffset
                    let blockEnd = charOffset + remainingCharCount
                    currentBlocks.append(.paragraph(paragraphIndex: pIdx, sliceIndex: sliceIndex, text: String(remaining), indented: indented))
                    currentY += gapBefore + textHeight
                    if firstParagraphInPage == nil {
                        firstParagraphInPage = pIdx
                        firstParagraphCharOffset = blockStart
                    }
                    lastParagraphInPage = pIdx
                    lastParagraphCharOffset = blockEnd
                    remaining = trimmed[trimmed.endIndex...]
                    remainingCharCount = 0
                } else {
                    let availableHeight = safeHeight - currentY
                    let maxHeight = max(1, availableHeight - gapBefore)

                    if maxHeight < singleLineHeight && !currentBlocks.isEmpty {
                        flushPage()
                        continue
                    }

                    let (splitIndex, splitCount) = maxFittingPrefix(
                        in: remaining,
                        totalCharCount: remainingCharCount,
                        indented: indented,
                        width: safeWidth,
                        maxHeight: maxHeight,
                        font: bodyFont,
                        lineSpacing: lineSpacing,
                        isCancelled: isCancelled
                    )
                    if isCancelled() { return [] }

                    if splitCount <= 0 {
                        if !currentBlocks.isEmpty {
                            flushPage()
                            continue
                        }
                        // Force progress with at least one chunk on an empty page so pagination always terminates.
                        let fallbackCount = min(remainingCharCount, 16)
                        let fallbackIdx = remaining.index(remaining.startIndex, offsetBy: fallbackCount)
                        let chunk = String(remaining[..<fallbackIdx])
                        let blockStart = charOffset
                        let blockEnd = charOffset + fallbackCount
                        currentBlocks.append(.paragraph(paragraphIndex: pIdx, sliceIndex: sliceIndex, text: chunk, indented: indented))
                        if firstParagraphInPage == nil {
                            firstParagraphInPage = pIdx
                            firstParagraphCharOffset = blockStart
                        }
                        lastParagraphInPage = pIdx
                        lastParagraphCharOffset = blockEnd
                        flushPage()
                        let afterSplit = remaining[fallbackIdx...]
                        let nextStart = afterSplit.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) ?? afterSplit.endIndex
                        let skipped = afterSplit.distance(from: afterSplit.startIndex, to: nextStart)
                        charOffset = blockEnd + skipped
                        remaining = afterSplit[nextStart...]
                        remainingCharCount = max(0, remainingCharCount - fallbackCount - skipped)
                        sliceIndex += 1
                    } else if splitCount >= remainingCharCount {
                        let blockStart = charOffset
                        let blockEnd = charOffset + remainingCharCount
                        currentBlocks.append(.paragraph(paragraphIndex: pIdx, sliceIndex: sliceIndex, text: String(remaining), indented: indented))
                        currentY += gapBefore + textHeight
                        if firstParagraphInPage == nil {
                            firstParagraphInPage = pIdx
                            firstParagraphCharOffset = blockStart
                        }
                        lastParagraphInPage = pIdx
                        lastParagraphCharOffset = blockEnd
                        remaining = trimmed[trimmed.endIndex...]
                        remainingCharCount = 0
                        if currentY >= safeHeight {
                            flushPage()
                        }
                    } else {
                        let chunk = String(remaining[..<splitIndex])
                        let blockStart = charOffset
                        let blockEnd = charOffset + splitCount
                        currentBlocks.append(.paragraph(paragraphIndex: pIdx, sliceIndex: sliceIndex, text: chunk, indented: indented))
                        if firstParagraphInPage == nil {
                            firstParagraphInPage = pIdx
                            firstParagraphCharOffset = blockStart
                        }
                        lastParagraphInPage = pIdx
                        lastParagraphCharOffset = blockEnd
                        flushPage()
                        let afterSplit = remaining[splitIndex...]
                        let nextStart = afterSplit.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) ?? afterSplit.endIndex
                        let skipped = afterSplit.distance(from: afterSplit.startIndex, to: nextStart)
                        charOffset = blockEnd + skipped
                        remaining = afterSplit[nextStart...]
                        remainingCharCount = max(0, remainingCharCount - splitCount - skipped)
                        sliceIndex += 1
                    }
                }
            }
        }

        if isCancelled() { return [] }

        // Only emit an explicit end-of-book footer when no next chapter exists; otherwise
        // chapters flow seamlessly into the next chapter without spawning an orphan button page.
        if chapter.nextId.isEmpty {
            let endBlockHeight: CGFloat = 36
            let endGapBefore: CGFloat = currentBlocks.isEmpty ? 0 : paragraphSpacing
            if !currentBlocks.isEmpty && currentY + endGapBefore + endBlockHeight > safeHeight {
                flushPage()
            }
            currentBlocks.append(.chapterEnd(hasNext: false))
        }
        flushPage()

        if pages.isEmpty {
            pages.append(
                ReaderPageSlice(
                    pageIndex: 0,
                    blocks: [.chapterEnd(hasNext: !chapter.nextId.isEmpty)],
                    firstParagraphIndex: 0,
                    lastParagraphIndex: 0
                )
            )
        }
        return pages
    }

    public static func pageIndex(
        forParagraph paragraph: Int,
        charOffset: Int = 0,
        in pages: [ReaderPageSlice]
    ) -> Int {
        guard !pages.isEmpty else { return 0 }
        if paragraph <= 0 && charOffset <= 0 { return 0 }
        let matching = pages.filter { paragraph >= $0.firstParagraphIndex && paragraph <= $0.lastParagraphIndex }
        if !matching.isEmpty {
            if charOffset > 0 && matching.count > 1 {
                for page in matching {
                    if page.firstParagraphIndex < paragraph && page.lastParagraphIndex > paragraph {
                        return page.pageIndex
                    }
                    if page.firstParagraphIndex < paragraph && page.lastParagraphIndex == paragraph {
                        if charOffset < page.lastParagraphCharOffset {
                            return page.pageIndex
                        }
                    } else if page.firstParagraphIndex == paragraph && page.lastParagraphIndex == paragraph {
                        if charOffset >= page.firstParagraphCharOffset && charOffset < page.lastParagraphCharOffset {
                            return page.pageIndex
                        }
                    } else if page.firstParagraphIndex == paragraph && page.lastParagraphIndex > paragraph {
                        if charOffset >= page.firstParagraphCharOffset {
                            return page.pageIndex
                        }
                    }
                }
                return matching.last?.pageIndex ?? matching[0].pageIndex
            }
            return matching[0].pageIndex
        }
        if let firstAfter = pages.first(where: { $0.firstParagraphIndex >= paragraph }) {
            return firstAfter.pageIndex
        }
        return max(0, pages.count - 1)
    }

    /// Measures exact paragraph height matching SwiftUI `Text(...).font(.system(size:)).lineSpacing(lineSpacing)`:
    /// CoreText computes true PingFang/SF line heights with zero trailing lineSpacing, then adds `(lines - 1) * lineSpacing`.
    private static func measureTextHeight(
        _ text: String,
        width: CGFloat,
        font: UIFont,
        lineSpacing: CGFloat
    ) -> CGFloat {
        guard !text.isEmpty else { return ceil(font.lineHeight) }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 0
        style.lineBreakMode = .byWordWrapping
        let attrStr = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .paragraphStyle: style,
            ]
        )
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
        let constraint = CGSize(width: width, height: 100_000)
        var fitRange = CFRange(location: 0, length: 0)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            &fitRange
        )
        let pathHeight = max(suggested.height + font.lineHeight * 2, 100)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: pathHeight), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let lineCount = max(1, CFArrayGetCount(CTFrameGetLines(frame)))
        return ceil(suggested.height) + CGFloat(lineCount - 1) * lineSpacing + 0.5
    }

    private static func maxFittingPrefix(
        in text: Substring,
        totalCharCount: Int,
        indented: Bool,
        width: CGFloat,
        maxHeight: CGFloat,
        font: UIFont,
        lineSpacing: CGFloat,
        isCancelled: () -> Bool
    ) -> (endIndex: String.Index, charCount: Int) {
        guard totalCharCount > 0 else { return (text.startIndex, 0) }
        var low = 1
        var high = totalCharCount
        var bestCount = 0
        var bestIndex = text.startIndex
        let prefixStr = indented ? "\u{3000}\u{3000}" : ""

        while low <= high {
            if isCancelled() { return (text.startIndex, 0) }
            let mid = (low + high) / 2
            let midIndex = text.index(text.startIndex, offsetBy: mid)
            let candidate = indented ? (prefixStr + text[..<midIndex]) : String(text[..<midIndex])
            let h = measureTextHeight(candidate, width: width, font: font, lineSpacing: lineSpacing)
            if h <= maxHeight {
                bestCount = mid
                bestIndex = midIndex
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return (bestIndex, bestCount)
    }
}

private final class PaginationCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

@MainActor
private final class ReaderScrollBox {
    var progressRatio: CGFloat = 0
}

private struct ReaderPaperPillButtonStyle: PrimitiveButtonStyle {
    let active: Bool
    let accent: Color
    let darkPaper: Bool
    let paperColor: Color
    let inkColor: Color

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = darkPaper
            ? (active ? accent.opacity(0.24) : DuoTheme.surfaceElevated)
            : (active ? accent.opacity(0.20) : inkColor.opacity(0.07))
        let stroke: Color = darkPaper
            ? (active ? accent.opacity(0.65) : DuoTheme.stroke)
            : (active ? accent.opacity(0.65) : inkColor.opacity(0.22))
        let foreground: Color = darkPaper ? DuoTheme.textPrimary : inkColor

        return Button(action: configuration.trigger) {
            configuration.label
                .font(.subheadline.weight(.medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(darkPaper ? fill : paperColor)
                        .overlay(Capsule().fill(darkPaper ? Color.clear : fill))
                        .overlay(Capsule().stroke(stroke, lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
    }
}

private struct ReaderScrollRatioPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct ReaderVisibleScrollAnchor: Equatable {
    let chapterOrder: Int
    let itemId: String
    let paragraphIndex: Int
}

private struct ReaderVisibleParagraphsPreferenceKey: PreferenceKey {
    static let defaultValue: ReaderVisibleScrollAnchor? = nil
    static func reduce(value: inout ReaderVisibleScrollAnchor?, nextValue: () -> ReaderVisibleScrollAnchor?) {
        guard let next = nextValue() else { return }
        if let current = value {
            if next.chapterOrder < current.chapterOrder ||
                (next.chapterOrder == current.chapterOrder && next.paragraphIndex < current.paragraphIndex)
            {
                value = next
            }
        } else {
            value = next
        }
    }
}

/// Backward-compatible persistence envelope extending `ReaderPreferences` with `useScrollModeInFolded`.
private struct PersistedReaderPreferences: Codable, Equatable {
    var fontSize: CGFloat
    var lineSpacing: CGFloat
    var marginPreset: Int
    var darkPaper: Bool
    var useScrollModeInFolded: Bool

    init(preferences: ReaderPreferences, useScrollModeInFolded: Bool) {
        self.fontSize = preferences.fontSize
        self.lineSpacing = preferences.lineSpacing
        self.marginPreset = preferences.marginPreset
        self.darkPaper = preferences.darkPaper
        self.useScrollModeInFolded = useScrollModeInFolded
    }

    var readerPreferences: ReaderPreferences {
        ReaderPreferences(
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            marginPreset: marginPreset,
            darkPaper: darkPaper
        )
    }

    enum CodingKeys: String, CodingKey {
        case fontSize, lineSpacing, marginPreset, darkPaper, useScrollModeInFolded
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ReaderPreferences()
        fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? defaults.fontSize
        lineSpacing = try c.decodeIfPresent(CGFloat.self, forKey: .lineSpacing) ?? defaults.lineSpacing
        marginPreset = try c.decodeIfPresent(Int.self, forKey: .marginPreset) ?? defaults.marginPreset
        darkPaper = try c.decodeIfPresent(Bool.self, forKey: .darkPaper) ?? defaults.darkPaper
        useScrollModeInFolded = try c.decodeIfPresent(Bool.self, forKey: .useScrollModeInFolded) ?? false
    }
}

// MARK: - Fanqie Novel Reader View (iPhone Duo Book Spread Showcase)

public struct ReaderView: View {
    private static let prefsStorageKey = "duoflow.duo.readerPrefs.v1"

    private let book: MediaCard
    private let initialItemId: String
    private let client: any CoreClientProtocol
    @ObservedObject private var postureStore: DuoPostureStore
    private let oledBlack: Bool
    private let onOpenTOC: (() -> Void)?
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    public let onToast: ((String) -> Void)?
    private let onClose: () -> Void

    @Environment(\.duoHasRootCoordinateSpace) private var hasRootCoordinateSpace
    @Environment(\.scenePhase) private var scenePhase

    @State private var preferences: ReaderPreferences
    @State private var useScrollModeInFolded: Bool
    @State private var chapter: ReadChapter?
    @State private var prefetchedNext: ReadChapter?
    @State private var scrollChapters: [ReadChapter] = []
    @State private var isAppendingScrollChapter: Bool = false
    @State private var isLoading: Bool = true
    @State private var error: ErrorDetail?
    @State private var pendingTargetItemId: String = ""
    @State private var pendingTargetAtEnd: Bool = false
    @State private var loadGeneration: Int = 0
    @State private var chapterAppliedGeneration: Int = 0
    @State private var currentParagraph: Int = 0
    @State private var currentParagraphCharOffset: Int = 0
    @State private var currentPageIndex: Int = 0
    @State private var pendingJumpToEnd: Bool = false
    @State private var scrollBox = ReaderScrollBox()
    @State private var pendingScrollRatioForPageSync: CGFloat?
    @State private var pages: [ReaderPageSlice] = []
    @State private var pagesChapterId: String = ""
    @State private var lastLayoutSignature: String = ""
    @State private var nextPages: [ReaderPageSlice] = []
    @State private var nextPagesChapterId: String = ""
    @State private var nextPagesLayoutSignature: String = ""
    @State private var lastColumnWidth: CGFloat = 0
    @State private var lastAvailableHeight: CGFloat = 0
    @State private var lastColumnLayoutKey: String = ""
    @State private var showMenu: Bool = false
    @State private var saveTask: Task<Void, Never>?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var paginationTask: Task<Void, Never>?
    @State private var paginationGeneration: Int = 0
    @State private var nextPaginationTask: Task<Void, Never>?
    @State private var nextPaginationGeneration: Int = 0
    @State private var chapterTurnTask: Task<Void, Never>?
    @State private var scrollAppendTask: Task<Void, Never>?

    public init(
        book: MediaCard,
        initialItemId: String = "",
        client: any CoreClientProtocol,
        postureStore: DuoPostureStore,
        oledBlack: Bool = false,
        onOpenTOC: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.book = book
        self.initialItemId = initialItemId
        self.client = client
        _postureStore = ObservedObject(wrappedValue: postureStore)
        self.oledBlack = oledBlack
        self.onOpenTOC = onOpenTOC
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
        self.onClose = onClose
        let saved = Self.loadSavedPreferences()
        _preferences = State(initialValue: saved.readerPreferences)
        _useScrollModeInFolded = State(initialValue: saved.useScrollModeInFolded)
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var canUseSpreadMode: Bool {
        metrics.supportsBookSpread
    }

    private var isSpreadMode: Bool {
        canUseSpreadMode && !useScrollModeInFolded
    }

    /// Only half-folded Tabletop flex stand uses the top-text / bottom-deck split;
    /// flat 180° Unfolded Portrait (669×951) gets the full vertical canvas.
    private var usesTabletopLayout: Bool {
        metrics.isTabletop
    }

    private var isContinuousScrollActive: Bool {
        useScrollModeInFolded
    }

    private var paperColor: Color {
        if preferences.darkPaper {
            return oledBlack ? DuoTheme.oledBackground : DuoTheme.readerDarkPaper
        }
        return DuoTheme.readerLightPaper
    }

    private var inkColor: Color {
        preferences.darkPaper ? DuoTheme.readerDarkInk : DuoTheme.readerLightInk
    }

    private var secondaryInkColor: Color {
        preferences.darkPaper ? DuoTheme.readerDarkMuted : DuoTheme.readerLightMuted
    }

    private func paperPillStyle(active: Bool) -> ReaderPaperPillButtonStyle {
        ReaderPaperPillButtonStyle(
            active: active,
            accent: accentColor,
            darkPaper: preferences.darkPaper,
            paperColor: paperColor,
            inkColor: inkColor
        )
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: .fanqie)
    }

    private var pagesReadyForCurrentChapter: Bool {
        guard let chapter else { return false }
        return pagesChapterId == chapter.itemId && !pages.isEmpty
    }

    private var nextChapterBridgeReady: Bool {
        guard let chapter,
              !chapter.nextId.isEmpty,
              let next = prefetchedNext,
              next.itemId == chapter.nextId,
              !next.locked,
              nextPagesChapterId == next.itemId,
              nextPagesLayoutSignature == lastColumnLayoutKey,
              !nextPages.isEmpty
        else {
            return false
        }
        return true
    }

    private var totalSpreads: Int {
        max(1, (pages.count + 1) / 2)
    }

    private var currentSpreadDisplayNumber: Int {
        min(totalSpreads, max(1, (currentPageIndex / 2) + 1))
    }

    private var typographySignature: String {
        "\(Int(preferences.fontSize))|\(Int(preferences.lineSpacing))|\(preferences.marginPreset)"
    }

    public var body: some View {
        GeometryReader { geo in
            let originInRoot: CGPoint = hasRootCoordinateSpace
                ? geo.frame(in: .named(DuoCoordinateSpace.rootName)).origin
                : .zero
            let geomSig = geometrySignature(size: geo.size, originInRoot: originInRoot)

            ZStack {
                paperColor.ignoresSafeArea()

                if isLoading && chapter == nil {
                    loadingCanvas
                } else if let error, chapter == nil {
                    errorCanvas(error)
                } else if let chapter {
                    if usesTabletopLayout {
                        horizontalCreaseReadingCanvas(chapter: chapter, viewportSize: geo.size, originInRoot: originInRoot)
                    } else if isSpreadMode {
                        bookSpreadCanvas(chapter: chapter, viewportSize: geo.size, originInRoot: originInRoot)
                    } else if useScrollModeInFolded {
                        foldedScrollCanvas(chapter: chapter, viewportSize: geo.size)
                    } else {
                        foldedSinglePageCanvas(chapter: chapter, viewportSize: geo.size)
                    }
                }

                // Non-blocking loading pill when turning chapters while an existing chapter is displayed.
                if isLoading && chapter != nil {
                    VStack {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(accentColor)
                            Text("正在加载章节…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DuoTheme.textPrimary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(DuoTheme.surface.opacity(0.94))
                                .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                        )
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .padding(.top, 14)
                        Spacer()
                    }
                    .environment(\.colorScheme, .dark)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Floating error banner when chapter-turn fails while an existing chapter is visible.
                if let error, chapter != nil {
                    floatingChapterErrorOverlay(error)
                        .transition(.opacity)
                }

                if showMenu {
                    readerMenuOverlay
                        .transition(.opacity)
                }
            }
            .onChange(of: geomSig) { _, _ in
                let debounce: UInt64 = pagesReadyForCurrentChapter ? 120_000_000 : 0
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: debounce)
            }
            .onChange(of: typographySignature) { _, _ in
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: 120_000_000)
            }
            .onChange(of: useScrollModeInFolded) { wasScroll, isScroll in
                Self.savePreferences(preferences, useScrollModeInFolded: isScroll)
                if wasScroll && !isScroll {
                    syncPageIndexFromScrollAndRepaginate(viewportSize: geo.size, originInRoot: originInRoot)
                } else if isScroll {
                    paginationTask?.cancel()
                    paginationTask = nil
                    nextPaginationTask?.cancel()
                    nextPaginationTask = nil
                    if let ch = chapter, !scrollChapters.contains(where: { $0.itemId == ch.itemId }) {
                        scrollChapters = [ch]
                    }
                }
            }
            .onChange(of: isSpreadMode) { _, _ in
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: 0)
            }
            .onAppear {
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: 0)
            }
        }
        .preferredColorScheme(preferences.darkPaper ? .dark : .light)
        .onChange(of: preferences) { _, newValue in
            Self.savePreferences(newValue, useScrollModeInFolded: useScrollModeInFolded)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                flushSaveProgressDetached()
            }
        }
        .task(id: "\(book.id)|\(initialItemId)") {
            await loadChapter(itemId: initialItemId, atEnd: false)
        }
        .onDisappear {
            prefetchTask?.cancel()
            prefetchTask = nil
            paginationTask?.cancel()
            paginationTask = nil
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            chapterTurnTask?.cancel()
            chapterTurnTask = nil
            scrollAppendTask?.cancel()
            scrollAppendTask = nil
            flushSaveProgressDetached()
        }
    }

    // MARK: - Unfolded iPhone Duo Book Spread Showcase

    private func bookSpreadCanvas(chapter: ReadChapter, viewportSize: CGSize, originInRoot: CGPoint) -> some View {
        let spreadGeo = ReaderSpreadGeometry.resolve(
            containerSize: viewportSize,
            originInRoot: originInRoot,
            divisionRegion: metrics.divisionRegion,
            preferences: preferences
        )
        let ready = pagesReadyForCurrentChapter
        let leftIdx = ready ? min(max(0, currentPageIndex), max(0, pages.count - 1)) : 0
        let rightIdx = leftIdx + 1
        let leftSlice: ReaderPageSlice? = (ready && leftIdx < pages.count) ? pages[leftIdx] : nil
        let rightSlice: ReaderPageSlice? = (ready && rightIdx < pages.count) ? pages[rightIdx] : nil
        let bridgedNext: ReadChapter? = (ready && rightSlice == nil && !(chapter.locked && chapter.paragraphs.isEmpty) && nextChapterBridgeReady)
            ? prefetchedNext
            : nil
        let bridgedNextFirstSlice: ReaderPageSlice? = bridgedNext != nil ? nextPages.first : nil
        let isWaitingForNextBridge = ready
            && rightSlice == nil
            && bridgedNext == nil
            && !(chapter.locked && chapter.paragraphs.isEmpty)
            && !chapter.nextId.isEmpty
            && (prefetchedNext == nil || (prefetchedNext?.itemId == chapter.nextId && prefetchedNext?.locked != true))

        return HStack(spacing: 0) {
            // Left Book Page
            VStack(alignment: .leading, spacing: 0) {
                spreadTopHeader(
                    text: book.title.isEmpty ? chapter.bookTitle : book.title,
                    alignment: .leading
                )
                .padding(.leading, spreadGeo.outerPadding)
                .padding(.trailing, spreadGeo.innerSpinePadding)

                Group {
                    if !ready && !(chapter.locked && chapter.paragraphs.isEmpty) {
                        chapterPaginatingPlaceholder(chapter: chapter)
                    } else {
                        pageSliceContent(slice: leftSlice, chapter: chapter, suppressChapterEnd: rightSlice == nil)
                    }
                }
                .padding(.leading, spreadGeo.outerPadding)
                .padding(.trailing, spreadGeo.innerSpinePadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()

                spreadFooter(
                    leadingText: "第 \(chapter.index + 1)/\(max(chapter.total, chapter.index + 1)) 章",
                    trailingText: ready ? "第 \(leftIdx + 1)/\(max(1, pages.count)) 页" : "排版中…"
                )
                .padding(.leading, spreadGeo.outerPadding)
                .padding(.trailing, spreadGeo.innerSpinePadding)
            }
            .frame(width: spreadGeo.leftPaneWidth, height: viewportSize.height)

            // Hinge Crease / Book Spine Gutter (Strictly text-free!)
            bookSpineGutter(width: spreadGeo.creaseWidth)

            // Right Book Page — seamlessly shows Next Chapter Page 1 when current chapter ends on Left!
            VStack(alignment: .leading, spacing: 0) {
                spreadTopHeader(
                    text: bridgedNext?.title ?? chapter.title,
                    alignment: .trailing
                )
                .padding(.leading, spreadGeo.innerSpinePadding)
                .padding(.trailing, spreadGeo.outerPadding)

                Group {
                    if !ready && !(chapter.locked && chapter.paragraphs.isEmpty) {
                        Color.clear
                    } else if let rightSlice {
                        pageSliceContent(slice: rightSlice, chapter: chapter, suppressChapterEnd: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if let nextCh = bridgedNext, let nextFirst = bridgedNextFirstSlice {
                        pageSliceContent(slice: nextFirst, chapter: nextCh, suppressChapterEnd: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if chapter.locked && chapter.paragraphs.isEmpty {
                        Color.clear
                    } else if isWaitingForNextBridge {
                        VStack(spacing: 10) {
                            ProgressView().tint(accentColor)
                            Text("正在衔接下一章…")
                                .font(.caption)
                                .foregroundStyle(secondaryInkColor)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        blankTrailingPageColophon(chapter: chapter)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .padding(.leading, spreadGeo.innerSpinePadding)
                .padding(.trailing, spreadGeo.outerPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()

                spreadFooter(
                    leadingText: {
                        if let nextCh = bridgedNext {
                            return "第 \(nextCh.index + 1)/\(max(nextCh.total, nextCh.index + 1)) 章"
                        }
                        return ready ? "跨页 \(currentSpreadDisplayNumber)/\(totalSpreads)" : "排版中…"
                    }(),
                    trailingText: {
                        if bridgedNext != nil {
                            return "第 1/\(max(1, nextPages.count)) 页"
                        }
                        if !ready { return "" }
                        return rightSlice != nil ? "第 \(rightIdx + 1)/\(max(1, pages.count)) 页" : "共 \(max(1, pages.count)) 页"
                    }()
                )
                .padding(.leading, spreadGeo.innerSpinePadding)
                .padding(.trailing, spreadGeo.outerPadding)
            }
            .frame(width: spreadGeo.rightPaneWidth, height: viewportSize.height)
        }
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture()
                .onEnded { value in
                    handleThreeZoneTap(atX: value.location.x, totalWidth: viewportSize.width)
                }
        )
        .simultaneousGesture(horizontalPageTurnGesture)
    }

    // MARK: - Tabletop / Horizontal Crease Reading Layout

    private func horizontalCreaseReadingCanvas(
        chapter: ReadChapter,
        viewportSize: CGSize,
        originInRoot: CGPoint
    ) -> some View {
        let hGeo = ReaderHorizontalSplitGeometry.resolve(
            containerSize: viewportSize,
            originInRoot: originInRoot,
            divisionRegion: metrics.divisionRegion
        )
        let upperSize = CGSize(width: viewportSize.width, height: hGeo.topPaneHeight)

        return VStack(spacing: 0) {
            // Upper pane strictly above the horizontal fold (never crosses crease!)
            Group {
                if useScrollModeInFolded {
                    foldedScrollCanvas(chapter: chapter, viewportSize: upperSize)
                } else {
                    foldedSinglePageCanvas(chapter: chapter, viewportSize: upperSize)
                }
            }
            .frame(width: viewportSize.width, height: hGeo.topPaneHeight)
            .clipped()

            // Strictly text-free horizontal hinge crease gutter
            ZStack {
                LinearGradient(
                    colors: [
                        Color.black.opacity(preferences.darkPaper ? 0.04 : 0.02),
                        Color.black.opacity(preferences.darkPaper ? 0.34 : 0.14),
                        Color.black.opacity(preferences.darkPaper ? 0.04 : 0.02),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Rectangle()
                    .fill(inkColor.opacity(preferences.darkPaper ? 0.12 : 0.14))
                    .frame(height: 1)
                Capsule()
                    .fill(inkColor.opacity(0.24))
                    .frame(width: 44, height: 3)
            }
            .frame(width: viewportSize.width, height: hGeo.creaseHeight)
            .allowsHitTesting(false)

            // Lower tabletop reading deck
            tabletopDeckPane(chapter: chapter)
                .frame(width: viewportSize.width, height: hGeo.bottomPaneHeight)
                .clipped()
        }
    }

    private func tabletopDeckPane(chapter: ReadChapter) -> some View {
        let ready = pagesReadyForCurrentChapter
        let safeIdx = min(max(0, currentPageIndex), max(0, pages.count - 1))

        return VStack(spacing: 14) {
            VStack(spacing: 4) {
                Text(book.title.isEmpty ? chapter.bookTitle : book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(inkColor)
                    .lineLimit(1)
                Text("\(chapter.title) · 第 \(chapter.index + 1)/\(max(chapter.total, chapter.index + 1)) 章" + (useScrollModeInFolded ? "" : (ready ? " · 第 \(safeIdx + 1)/\(max(1, pages.count)) 页" : "")))
                    .font(.caption)
                    .foregroundStyle(secondaryInkColor)
                    .lineLimit(1)
            }

            if !useScrollModeInFolded {
                HStack(spacing: 12) {
                    Button {
                        turnPage(-1)
                    } label: {
                        Label("上一页", systemImage: "chevron.left")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(paperPillStyle(active: false))

                    Button {
                        turnPage(+1)
                    } label: {
                        HStack(spacing: 4) {
                            Text("下一页")
                            Image(systemName: "chevron.right")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(paperPillStyle(active: true))
                }
                .frame(maxWidth: 420)
            }

            HStack(spacing: 10) {
                Button {
                    turnChapter(-1, atEnd: false)
                } label: {
                    Label("上一章", systemImage: "backward.end.fill")
                }
                .buttonStyle(paperPillStyle(active: false))
                .disabled(chapter.prevId.isEmpty)
                .opacity(chapter.prevId.isEmpty ? 0.45 : 1)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showMenu.toggle()
                    }
                } label: {
                    Label("菜单设置", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(paperPillStyle(active: false))

                if let onOpenTOC {
                    Button {
                        Task {
                            await flushSaveProgressImmediately()
                            onOpenTOC()
                        }
                    } label: {
                        Label("目录", systemImage: "list.bullet")
                    }
                    .buttonStyle(paperPillStyle(active: false))
                }

                Button {
                    turnChapter(+1, atEnd: false)
                } label: {
                    Label("下一章", systemImage: "forward.end.fill")
                }
                .buttonStyle(paperPillStyle(active: false))
                .disabled(chapter.nextId.isEmpty)
                .opacity(chapter.nextId.isEmpty ? 0.45 : 1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(paperColor.opacity(0.96))
    }

    private func chapterPaginatingPlaceholder(chapter: ReadChapter) -> some View {
        VStack(spacing: 10) {
            ProgressView().tint(accentColor)
            Text(chapter.title.isEmpty ? "正在排版…" : "正在排版 \(chapter.title)…")
                .font(.caption)
                .foregroundStyle(secondaryInkColor)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func bookSpineGutter(width: CGFloat) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.black.opacity(preferences.darkPaper ? 0.04 : 0.02),
                    Color.black.opacity(preferences.darkPaper ? 0.34 : 0.14),
                    Color.black.opacity(preferences.darkPaper ? 0.04 : 0.02),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            Rectangle()
                .fill(inkColor.opacity(preferences.darkPaper ? 0.10 : 0.12))
                .frame(width: 1)
        }
        .frame(width: width)
        .allowsHitTesting(false)
    }

    private func blankTrailingPageColophon(chapter: ReadChapter) -> some View {
        VStack(spacing: 14) {
            Image(systemName: chapter.nextId.isEmpty ? "checkmark.seal" : "book.pages")
                .font(.title2)
                .foregroundStyle(secondaryInkColor.opacity(0.65))
            if chapter.nextId.isEmpty {
                Text("全书完")
                    .font(.headline)
                    .foregroundStyle(secondaryInkColor)
            } else {
                Button {
                    turnChapter(+1, atEnd: false)
                } label: {
                    Label("本章完 · 进入下一章", systemImage: "arrow.right")
                }
                .buttonStyle(paperPillStyle(active: true))

                Text("或向左滑动继续阅读")
                    .font(.caption)
                    .foregroundStyle(secondaryInkColor.opacity(0.75))
            }
        }
    }

    // MARK: - Folded Single-Page Reader + Continuous Scroll Mode

    private func foldedSinglePageCanvas(chapter: ReadChapter, viewportSize: CGSize) -> some View {
        let ready = pagesReadyForCurrentChapter
        let safeIdx = min(max(0, currentPageIndex), max(0, pages.count - 1))
        let slice: ReaderPageSlice? = (ready && safeIdx < pages.count) ? pages[safeIdx] : nil

        return VStack(alignment: .leading, spacing: 0) {
            spreadTopHeader(
                text: [book.title.isEmpty ? chapter.bookTitle : book.title, chapter.title]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "),
                alignment: .leading
            )
            .padding(.horizontal, preferences.horizontalPadding)

            Group {
                if !ready && !(chapter.locked && chapter.paragraphs.isEmpty) {
                    chapterPaginatingPlaceholder(chapter: chapter)
                } else {
                    pageSliceContent(slice: slice, chapter: chapter, suppressChapterEnd: false)
                        .padding(.horizontal, preferences.horizontalPadding)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()

            spreadFooter(
                leadingText: "第 \(chapter.index + 1)/\(max(chapter.total, chapter.index + 1)) 章",
                trailingText: ready ? "\(safeIdx + 1) / \(max(1, pages.count)) 页 · 点击中间打开菜单" : "排版中…"
            )
            .padding(.horizontal, preferences.horizontalPadding)
        }
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture()
                .onEnded { value in
                    handleThreeZoneTap(atX: value.location.x, totalWidth: viewportSize.width)
                }
        )
        .simultaneousGesture(horizontalPageTurnGesture)
    }

    private func foldedScrollCanvas(chapter: ReadChapter, viewportSize: CGSize) -> some View {
        let scrollViewportHeight = max(1, viewportSize.height - 58)
        let activeList = scrollChapters.isEmpty ? [chapter] : scrollChapters
        let horizontalInset = canUseSpreadMode ? max(preferences.horizontalPadding, (viewportSize.width - 720) * 0.5) : preferences.horizontalPadding

        return VStack(alignment: .leading, spacing: 0) {
            spreadTopHeader(
                text: [book.title.isEmpty ? chapter.bookTitle : book.title, chapter.title]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "),
                alignment: .leading
            )
            .padding(.horizontal, horizontalInset)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: preferences.fontSize * 0.55) {
                        ForEach(Array(activeList.enumerated()), id: \.element.itemId) { chOrder, ch in
                            if chOrder > 0 {
                                Divider()
                                    .overlay(inkColor.opacity(0.14))
                                    .padding(.vertical, 18)
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                Text(ch.title)
                                    .font(.system(size: preferences.fontSize + 6, weight: .bold))
                                    .foregroundStyle(inkColor)
                                    .lineSpacing(preferences.lineSpacing * 0.75)

                                if !ch.notice.isEmpty {
                                    noticeBox(ch.notice)
                                }
                            }
                            .padding(.top, chOrder == 0 ? 6 : 2)
                            .padding(.bottom, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                toggleMenuOverlay()
                            }
                            .id("header::\(ch.itemId)")

                            if ch.locked && ch.paragraphs.isEmpty {
                                lockedChapterBanner(chapter: ch)
                            } else {
                                ForEach(Array(ch.paragraphs.enumerated()), id: \.offset) { idx, paragraph in
                                    let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty {
                                        Text("\u{3000}\u{3000}\(trimmed)")
                                            .font(.system(size: preferences.fontSize))
                                            .foregroundStyle(inkColor)
                                            .lineSpacing(preferences.lineSpacing)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                toggleMenuOverlay()
                                            }
                                            .background(
                                                GeometryReader { rowGeo in
                                                    let frame = rowGeo.frame(in: .named("readerScroll"))
                                                    let visible = frame.maxY > 12 && frame.minY < scrollViewportHeight
                                                    Color.clear.preference(
                                                        key: ReaderVisibleParagraphsPreferenceKey.self,
                                                        value: visible
                                                            ? ReaderVisibleScrollAnchor(
                                                                chapterOrder: chOrder,
                                                                itemId: ch.itemId,
                                                                paragraphIndex: idx
                                                            )
                                                            : nil
                                                    )
                                                }
                                            )
                                            .id("p::\(ch.itemId)::\(idx)")
                                    }
                                }
                            }
                        }

                        if let lastCh = activeList.last {
                            if isAppendingScrollChapter {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small).tint(accentColor)
                                    Text("正在加载下一章…")
                                        .font(.caption)
                                        .foregroundStyle(secondaryInkColor)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                            } else if !lastCh.nextId.isEmpty && !lastCh.locked && activeList.count < 12 {
                                Color.clear
                                    .frame(height: 24)
                                    .onAppear {
                                        appendNextScrollChapterIfNeeded()
                                    }
                            } else {
                                chapterEndFooterControls(chapter: lastCh)
                                    .padding(.vertical, 24)
                                    .id("chapter_end")
                            }
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 6)
                    .background(
                        GeometryReader { contentGeo in
                            let frame = contentGeo.frame(in: .named("readerScroll"))
                            let offsetY = max(0, -frame.minY)
                            let scrollable = max(1, frame.height - scrollViewportHeight)
                            let ratio = min(1, max(0, offsetY / scrollable))
                            Color.clear.preference(key: ReaderScrollRatioPreferenceKey.self, value: ratio)
                        }
                    )
                }
                .coordinateSpace(name: "readerScroll")
                .onPreferenceChange(ReaderScrollRatioPreferenceKey.self) { ratio in
                    scrollBox.progressRatio = ratio
                }
                .onPreferenceChange(ReaderVisibleParagraphsPreferenceKey.self) { anchor in
                    guard let anchor else { return }
                    if let visibleChapter = activeList.first(where: { $0.itemId == anchor.itemId }),
                       self.chapter?.itemId != visibleChapter.itemId
                    {
                        self.chapter = visibleChapter
                        self.currentParagraph = anchor.paragraphIndex
                        self.currentParagraphCharOffset = 0
                        scheduleDebouncedSave()
                    } else if anchor.paragraphIndex != currentParagraph {
                        currentParagraph = anchor.paragraphIndex
                        currentParagraphCharOffset = 0
                        scheduleDebouncedSave()
                    }
                }
                .onAppear {
                    if pendingJumpToEnd {
                        proxy.scrollTo("chapter_end", anchor: .bottom)
                        pendingJumpToEnd = false
                    } else if currentParagraph > 0 {
                        proxy.scrollTo("p::\(chapter.itemId)::\(currentParagraph)", anchor: .top)
                    }
                }
                .onChange(of: chapterAppliedGeneration) { _, _ in
                    scrollBox.progressRatio = 0
                    if let currentCh = self.chapter {
                        if pendingJumpToEnd {
                            proxy.scrollTo("chapter_end", anchor: .bottom)
                            pendingJumpToEnd = false
                        } else if currentParagraph > 0 {
                            proxy.scrollTo("p::\(currentCh.itemId)::\(currentParagraph)", anchor: .top)
                        } else {
                            proxy.scrollTo("header::\(currentCh.itemId)", anchor: .top)
                        }
                    }
                }
            }

            spreadFooter(
                leadingText: "第 \(chapter.index + 1)/\(max(chapter.total, chapter.index + 1)) 章",
                trailingText: "连续滚动 · 点击正文打开菜单"
            )
            .padding(.horizontal, horizontalInset)
        }
    }

    private func toggleMenuOverlay() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showMenu.toggle()
        }
    }

    // MARK: - Shared Page Rendering Blocks

    private func pageSliceContent(
        slice: ReaderPageSlice?,
        chapter: ReadChapter,
        suppressChapterEnd: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: preferences.fontSize * 0.55) {
            if chapter.locked && chapter.paragraphs.isEmpty {
                lockedChapterBanner(chapter: chapter)
            } else if let slice {
                ForEach(slice.blocks) { block in
                    switch block {
                    case .chapterHeader(let title, let notice):
                        VStack(alignment: .leading, spacing: 10) {
                            if !title.isEmpty {
                                Text(title)
                                    .font(.system(size: preferences.fontSize + 6, weight: .bold))
                                    .foregroundStyle(inkColor)
                                    .lineSpacing(preferences.lineSpacing * 0.75)
                            }
                            if !notice.isEmpty {
                                noticeBox(notice)
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 8)

                    case .paragraph(_, _, let text, let indented):
                        Text((indented ? "\u{3000}\u{3000}" : "") + text)
                            .font(.system(size: preferences.fontSize))
                            .foregroundStyle(inkColor)
                            .lineSpacing(preferences.lineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                    case .chapterEnd(let hasNext):
                        if !suppressChapterEnd {
                            if hasNext {
                                Button {
                                    turnChapter(+1, atEnd: false)
                                } label: {
                                    Label("本章完 · 进入下一章", systemImage: "arrow.right")
                                }
                                .buttonStyle(paperPillStyle(active: true))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 14)
                            } else {
                                Text("全书完")
                                    .font(.system(size: max(13, preferences.fontSize - 2), weight: .medium))
                                    .foregroundStyle(secondaryInkColor)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.top, 18)
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func noticeBox(_ notice: String) -> some View {
        Text(notice)
            .font(.system(size: max(13, preferences.fontSize - 3)))
            .foregroundStyle(DuoTheme.readerNotice)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DuoTheme.readerNotice.opacity(0.12))
            )
    }

    private func lockedChapterBanner(chapter: ReadChapter) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .foregroundStyle(DuoTheme.readerNotice)
            Text(chapter.notice.isEmpty ? "当前章节需要登录后解锁阅读" : chapter.notice)
                .font(.subheadline)
                .foregroundStyle(secondaryInkColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            HStack(spacing: 10) {
                if let onOpenLogin {
                    Button("前往登录") {
                        onOpenLogin(.fanqie)
                    }
                    .buttonStyle(paperPillStyle(active: true))
                }
                Button("重新加载") {
                    Task { await loadChapter(itemId: chapter.itemId, atEnd: false) }
                }
                .buttonStyle(paperPillStyle(active: onOpenLogin == nil))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private func chapterEndFooterControls(chapter: ReadChapter) -> some View {
        HStack(spacing: 12) {
            if !chapter.prevId.isEmpty {
                Button("上一章") {
                    turnChapter(-1, atEnd: false)
                }
                .buttonStyle(paperPillStyle(active: false))
            }
            Spacer()
            if !chapter.nextId.isEmpty {
                Button("下一章") {
                    turnChapter(+1, atEnd: false)
                }
                .buttonStyle(paperPillStyle(active: true))
            } else {
                Text("全书完")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(secondaryInkColor)
            }
        }
    }

    private func spreadTopHeader(text: String, alignment: Alignment) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(secondaryInkColor)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: alignment)
            .frame(height: 26)
            .padding(.top, 4)
    }

    private func spreadFooter(leadingText: String, trailingText: String) -> some View {
        HStack(spacing: 8) {
            Text(leadingText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(secondaryInkColor)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(trailingText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(secondaryInkColor)
                .lineLimit(1)
        }
        .frame(height: 24)
        .padding(.bottom, 4)
    }

    // MARK: - Reader Menu Overlay

    private var readerMenuOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showMenu = false
                    }
                }

            VStack(spacing: 0) {
                // Top Bar
                HStack(spacing: 12) {
                    Button {
                        Task {
                            await flushSaveProgressImmediately()
                            onClose()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text("退出阅读")
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(DuoTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(DuoTheme.surfaceElevated)
                                .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title.isEmpty ? (chapter?.bookTitle ?? "") : book.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)
                        if let ch = chapter {
                            Text("\(ch.title) · 第 \(ch.index + 1)/\(max(ch.total, ch.index + 1)) 章")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)

                    if let onOpenTOC {
                        Button {
                            Task {
                                await flushSaveProgressImmediately()
                                showMenu = false
                                onOpenTOC()
                            }
                        } label: {
                            Label("目录", systemImage: "list.bullet")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(DuoTheme.surfaceElevated)
                                        .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    DuoPostureBadge(postureStore: postureStore)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(DuoTheme.surface.opacity(0.96))
                .overlay(alignment: .bottom) {
                    Divider().overlay(DuoTheme.stroke)
                }

                Spacer()

                // Bottom Settings Sheet
                VStack(alignment: .leading, spacing: 16) {
                    // Chapter Prev / Next
                    HStack(spacing: 12) {
                        Button {
                            showMenu = false
                            turnChapter(-1, atEnd: false)
                        } label: {
                            Label("上一章", systemImage: "chevron.left")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
                        .disabled(chapter?.prevId.isEmpty ?? true)
                        .opacity((chapter?.prevId.isEmpty ?? true) ? 0.45 : 1.0)

                        if let ch = chapter {
                            Text("第 \(ch.index + 1) / \(max(ch.total, ch.index + 1)) 章")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(DuoTheme.textSecondary)
                                .lineLimit(1)
                        }

                        Button {
                            showMenu = false
                            turnChapter(+1, atEnd: false)
                        } label: {
                            HStack(spacing: 4) {
                                Text("下一章")
                                Image(systemName: "chevron.right")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
                        .disabled(chapter?.nextId.isEmpty ?? true)
                        .opacity((chapter?.nextId.isEmpty ?? true) ? 0.45 : 1.0)
                    }

                    // Font Size Slider (14-32pt)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("字号")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textSecondary)
                            Spacer()
                            Text("\(Int(preferences.fontSize)) pt")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                        }
                        HStack(spacing: 12) {
                            Button("A−") {
                                preferences.fontSize = max(14, preferences.fontSize - 1)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))

                            Slider(value: $preferences.fontSize, in: 14...32, step: 1)
                                .tint(accentColor)

                            Button("A+") {
                                preferences.fontSize = min(32, preferences.fontSize + 1)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
                        }
                    }

                    // Line Spacing Slider (4-20pt)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("行距")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DuoTheme.textSecondary)
                            Spacer()
                            Text("\(Int(preferences.lineSpacing)) pt")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                        }
                        HStack(spacing: 12) {
                            Button("−") {
                                preferences.lineSpacing = max(4, preferences.lineSpacing - 1)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))

                            Slider(value: $preferences.lineSpacing, in: 4...20, step: 1)
                                .tint(accentColor)

                            Button("+") {
                                preferences.lineSpacing = min(20, preferences.lineSpacing + 1)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
                        }
                    }

                    // Margin Presets (窄 / 中 / 宽)
                    HStack(spacing: 10) {
                        Text("页边距")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .frame(width: 48, alignment: .leading)

                        ForEach([(0, "窄"), (1, "中"), (2, "宽")], id: \.0) { preset, title in
                            Button {
                                preferences.marginPreset = preset
                            } label: {
                                Text(title)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DuoPillButtonStyle(active: preferences.marginPreset == preset, accent: accentColor))
                        }
                    }

                    // Paper Theme (夜间暖纸 / 日间米黄)
                    HStack(spacing: 10) {
                        Text("纸张")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .frame(width: 48, alignment: .leading)

                        paperThemeButton(title: "夜间暖纸", dark: true)
                        paperThemeButton(title: "日间米黄", dark: false)
                    }

                    // Reading Layout Mode (Paginated Book Spread / Single Page vs Continuous Multi-Chapter Scroll)
                    HStack(spacing: 10) {
                        Text("排版")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .frame(width: 48, alignment: .leading)

                        Button {
                            useScrollModeInFolded = false
                        } label: {
                            Text(canUseSpreadMode ? "双页翻页" : "单页翻页")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: !useScrollModeInFolded, accent: accentColor))

                        Button {
                            useScrollModeInFolded = true
                        } label: {
                            Text("连续滚动")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DuoPillButtonStyle(active: useScrollModeInFolded, accent: accentColor))
                    }
                }
                .padding(18)
                .frame(maxWidth: isSpreadMode ? 540 : .infinity)
                .background(
                    RoundedRectangle(cornerRadius: isSpreadMode ? 20 : 18, style: .continuous)
                        .fill(DuoTheme.surface.opacity(0.97))
                        .overlay(
                            RoundedRectangle(cornerRadius: isSpreadMode ? 20 : 18, style: .continuous)
                                .stroke(DuoTheme.stroke, lineWidth: 1)
                        )
                )
                .padding(.horizontal, isSpreadMode ? 24 : 10)
                .padding(.bottom, 14)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func paperThemeButton(title: String, dark: Bool) -> some View {
        let selected = preferences.darkPaper == dark
        let swatchPaper = dark ? (oledBlack ? DuoTheme.oledBackground : DuoTheme.readerDarkPaper) : DuoTheme.readerLightPaper
        let swatchInk = dark ? DuoTheme.readerDarkInk : DuoTheme.readerLightInk

        return Button {
            preferences.darkPaper = dark
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(swatchPaper)
                    .overlay(Circle().stroke(swatchInk.opacity(0.45), lineWidth: 1))
                    .frame(width: 16, height: 16)
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(DuoPillButtonStyle(active: selected, accent: accentColor, compact: true))
    }

    // MARK: - Loading & Error Canvases

    private var loadingCanvas: some View {
        VStack(spacing: 12) {
            ProgressView().tint(accentColor)
            Text("正在打开 \(book.title)…")
                .font(.subheadline)
                .foregroundStyle(secondaryInkColor)
        }
    }

    private func errorCanvas(_ error: ErrorDetail) -> some View {
        let retryItemId = pendingTargetItemId.isEmpty ? (chapter?.itemId ?? initialItemId) : pendingTargetItemId
        let retryAtEnd = pendingTargetAtEnd
        let effectiveAction: ErrorAction = (error.code == "need_login" || error.action == .login) ? .login : error.action

        return VStack(spacing: 16) {
            DuoErrorBanner(
                message: error.message,
                action: effectiveAction,
                accent: accentColor,
                onRetry: {
                    Task { await loadChapter(itemId: retryItemId, atEnd: retryAtEnd) }
                },
                onOpenLogin: onOpenLogin.map { cb in { cb(.fanqie) } },
                onOpenSettings: onOpenSettings
            )
            Button("退出阅读") {
                Task {
                    await flushSaveProgressImmediately()
                    onClose()
                }
            }
            .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
        }
        .padding(20)
        .environment(\.colorScheme, .dark)
    }

    private func floatingChapterErrorOverlay(_ error: ErrorDetail) -> some View {
        let retryItemId = pendingTargetItemId.isEmpty ? (chapter?.itemId ?? initialItemId) : pendingTargetItemId
        let retryAtEnd = pendingTargetAtEnd
        let effectiveAction: ErrorAction = (error.code == "need_login" || error.action == .login) ? .login : error.action

        return ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    self.error = nil
                }

            VStack(spacing: 12) {
                DuoErrorBanner(
                    message: error.message,
                    action: effectiveAction,
                    accent: accentColor,
                    onRetry: {
                        Task { await loadChapter(itemId: retryItemId, atEnd: retryAtEnd) }
                    },
                    onOpenLogin: onOpenLogin.map { cb in { cb(.fanqie) } },
                    onOpenSettings: onOpenSettings
                )
                Button("继续阅读当前章") {
                    self.error = nil
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: accentColor))
            }
            .padding(20)
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - Navigation Gestures & Page Turns

    private var horizontalPageTurnGesture: some Gesture {
        DragGesture(minimumDistance: 32)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > abs(dy) * 1.4, abs(dx) > 40 else { return }
                if dx < 0 {
                    turnPage(+1)
                } else {
                    turnPage(-1)
                }
            }
    }

    private func handleThreeZoneTap(atX x: CGFloat, totalWidth: CGFloat) {
        let third = totalWidth / 3.0
        if x < third {
            turnPage(-1)
        } else if x > third * 2.0 {
            turnPage(+1)
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                showMenu.toggle()
            }
        }
    }

    private func turnPage(_ delta: Int) {
        guard pagesReadyForCurrentChapter else { return }
        let step = isSpreadMode ? 2 : 1

        if delta > 0 {
            let nextIndex = currentPageIndex + step
            if nextIndex < pages.count {
                withAnimation(.easeOut(duration: 0.16)) {
                    currentPageIndex = nextIndex
                }
                syncParagraphFromCurrentPage()
            } else {
                let bridgedPage0 = isSpreadMode && (currentPageIndex + 1 == pages.count) && nextChapterBridgeReady
                if nextChapterBridgeReady {
                    promotePrefetchedNextChapter(startAtPage: bridgedPage0 ? 1 : 0)
                } else {
                    turnChapter(+1, atEnd: false)
                }
            }
        } else if delta < 0 {
            let prevIndex = currentPageIndex - step
            if prevIndex >= 0 {
                withAnimation(.easeOut(duration: 0.16)) {
                    currentPageIndex = prevIndex
                }
                syncParagraphFromCurrentPage()
            } else if isSpreadMode && currentPageIndex == 1 {
                withAnimation(.easeOut(duration: 0.16)) {
                    currentPageIndex = 0
                }
                syncParagraphFromCurrentPage()
            } else {
                turnChapter(-1, atEnd: true)
            }
        }
    }

    private func promotePrefetchedNextChapter(startAtPage: Int) {
        guard let next = prefetchedNext, nextChapterBridgeReady else {
            turnChapter(+1, atEnd: false)
            return
        }
        let adoptedPages = nextPages
        prefetchedNext = nil
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""

        // If the bridged right page was already the entire 1-page next chapter, advance straight to the following chapter.
        if startAtPage >= adoptedPages.count && !next.nextId.isEmpty {
            chapter = next
            scrollChapters = [next]
            pages = adoptedPages
            pagesChapterId = next.itemId
            currentPageIndex = 0
            currentParagraph = 0
            currentParagraphCharOffset = 0
            turnChapter(+1, atEnd: false)
            return
        }

        let targetIdx = min(max(0, startAtPage), max(0, adoptedPages.count - 1))
        loadGeneration += 1
        let gen = loadGeneration
        chapter = next
        scrollChapters = [next]
        pages = adoptedPages
        pagesChapterId = next.itemId
        lastLayoutSignature = ""
        isLoading = false
        error = nil
        pendingTargetItemId = next.itemId
        pendingTargetAtEnd = false
        pendingJumpToEnd = false
        pendingScrollRatioForPageSync = nil
        scrollBox.progressRatio = 0
        currentPageIndex = targetIdx
        let slice = adoptedPages[targetIdx]
        currentParagraph = slice.firstParagraphIndex
        currentParagraphCharOffset = slice.firstParagraphCharOffset
        scheduleDebouncedSave()
        startPrefetchNextChapter(for: next, generation: gen)
    }

    private func turnChapter(_ delta: Int, atEnd: Bool) {
        guard let ch = chapter else { return }
        let targetId = delta > 0 ? ch.nextId : ch.prevId
        if targetId.isEmpty {
            onToast?(delta > 0 ? "已经是最后一章了" : "已经是第一章了")
            return
        }
        if isLoading && pendingTargetItemId == targetId {
            return
        }
        chapterTurnTask?.cancel()
        chapterTurnTask = Task {
            await loadChapter(itemId: targetId, atEnd: atEnd)
        }
    }

    // MARK: - Background Pagination & Scroll Sync

    private func geometrySignature(size: CGSize, originInRoot: CGPoint) -> String {
        let creaseKey: String
        if let r = metrics.divisionRegion, r.isActive {
            let local = r.frame.offsetBy(dx: -originInRoot.x, dy: -originInRoot.y)
            if r.isHorizontal {
                creaseKey = "h:\(Int(local.minY)):\(Int(local.height))"
            } else {
                creaseKey = "v:\(Int(local.minX)):\(Int(local.width))"
            }
        } else {
            creaseKey = "none"
        }
        return "\(Int(size.width))x\(Int(size.height))|\(isSpreadMode)|\(usesTabletopLayout)|\(creaseKey)|\(chapter?.itemId ?? "")|\(chapterAppliedGeneration)"
    }

    private func fullLayoutSignature(size: CGSize, originInRoot: CGPoint) -> String {
        "\(geometrySignature(size: size, originInRoot: originInRoot))|\(typographySignature)"
    }

    private func effectiveScrollRatio() -> CGFloat {
        if scrollBox.progressRatio > 0.001 {
            return min(1, max(0, scrollBox.progressRatio))
        }
        let totalParagraphs = max(1, (chapter?.paragraphs.count ?? 1) - 1)
        return min(1, max(0, CGFloat(currentParagraph) / CGFloat(totalParagraphs)))
    }

    private func syncPageIndexFromScrollAndRepaginate(viewportSize: CGSize, originInRoot: CGPoint) {
        let ratio: CGFloat? = scrollChapters.count <= 1 ? effectiveScrollRatio() : nil
        let sig = fullLayoutSignature(size: viewportSize, originInRoot: originInRoot)
        if sig == lastLayoutSignature && pagesReadyForCurrentChapter {
            let targetIdx: Int
            if let ratio {
                let lastIdx = max(0, pages.count - 1)
                targetIdx = min(lastIdx, max(0, Int((CGFloat(lastIdx) * ratio).rounded())))
            } else {
                targetIdx = BookSpreadPaginator.pageIndex(
                    forParagraph: currentParagraph,
                    charOffset: currentParagraphCharOffset,
                    in: pages
                )
            }
            currentPageIndex = isSpreadMode ? (targetIdx / 2) * 2 : targetIdx
            syncParagraphFromCurrentPage()
        } else {
            pendingScrollRatioForPageSync = ratio
            lastLayoutSignature = ""
            schedulePagination(viewportSize: viewportSize, originInRoot: originInRoot, debounceNanoseconds: 0)
        }
    }

    private func schedulePagination(
        viewportSize: CGSize,
        originInRoot: CGPoint,
        debounceNanoseconds: UInt64
    ) {
        // Skip pagination completely in continuous scroll mode.
        if isContinuousScrollActive {
            paginationTask?.cancel()
            paginationTask = nil
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            return
        }

        guard let chapter, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let sig = fullLayoutSignature(size: viewportSize, originInRoot: originInRoot)
        if sig == lastLayoutSignature && pagesReadyForCurrentChapter {
            scheduleNextChapterPaginationIfNeeded()
            return
        }

        let effectiveHeight: CGFloat
        if usesTabletopLayout {
            let hGeo = ReaderHorizontalSplitGeometry.resolve(
                containerSize: viewportSize,
                originInRoot: originInRoot,
                divisionRegion: metrics.divisionRegion
            )
            effectiveHeight = hGeo.topPaneHeight
        } else {
            effectiveHeight = viewportSize.height
        }
        // Header (30) + Footer (28) + pageSliceContent vertical padding (8) = 66pt fixed chrome.
        let availableHeight = max(180, effectiveHeight - 66)

        let columnWidth: CGFloat
        if isSpreadMode {
            let spreadGeo = ReaderSpreadGeometry.resolve(
                containerSize: viewportSize,
                originInRoot: originInRoot,
                divisionRegion: metrics.divisionRegion,
                preferences: preferences
            )
            columnWidth = spreadGeo.columnTextWidth
        } else {
            columnWidth = max(120, viewportSize.width - preferences.horizontalPadding * 2)
        }

        let colKey = "\(Int(columnWidth))x\(Int(availableHeight))|\(typographySignature)"
        let colKeyChanged = (colKey != lastColumnLayoutKey)
        lastColumnWidth = columnWidth
        lastAvailableHeight = availableHeight
        lastColumnLayoutKey = colKey

        // If `chapter` was just promoted with pre-paginated slices matching the current geometry, keep them immediately!
        if !colKeyChanged && pagesChapterId == chapter.itemId && !pages.isEmpty && lastLayoutSignature.isEmpty && !pendingJumpToEnd && pendingScrollRatioForPageSync == nil {
            lastLayoutSignature = sig
            scheduleNextChapterPaginationIfNeeded()
            return
        }

        let chapterSnapshot = chapter
        let prefsSnapshot = preferences
        let spreadModeSnapshot = isSpreadMode

        paginationTask?.cancel()
        paginationGeneration += 1
        let gen = paginationGeneration
        let cancellationFlag = PaginationCancellationFlag()

        paginationTask = Task {
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                guard !Task.isCancelled else { return }
            }

            let computed = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    BookSpreadPaginator.paginate(
                        chapter: chapterSnapshot,
                        columnWidth: columnWidth,
                        columnHeight: availableHeight,
                        preferences: prefsSnapshot,
                        isCancelled: { cancellationFlag.isCancelled }
                    )
                }.value
            } onCancel: {
                cancellationFlag.cancel()
            }

            guard !Task.isCancelled, !cancellationFlag.isCancelled, gen == paginationGeneration else { return }
            guard self.chapter?.itemId == chapterSnapshot.itemId else { return }
            guard !isContinuousScrollActive else { return }

            lastLayoutSignature = sig
            pages = computed
            pagesChapterId = chapterSnapshot.itemId

            if pendingJumpToEnd {
                let lastIdx = max(0, computed.count - 1)
                currentPageIndex = spreadModeSnapshot ? (lastIdx / 2) * 2 : lastIdx
                pendingJumpToEnd = false
                pendingScrollRatioForPageSync = nil
                syncParagraphFromCurrentPage()
            } else if let ratio = pendingScrollRatioForPageSync {
                pendingScrollRatioForPageSync = nil
                let lastIdx = max(0, computed.count - 1)
                let targetIdx = min(lastIdx, max(0, Int((CGFloat(lastIdx) * ratio).rounded())))
                currentPageIndex = spreadModeSnapshot ? (targetIdx / 2) * 2 : targetIdx
                syncParagraphFromCurrentPage()
            } else {
                let matched = BookSpreadPaginator.pageIndex(
                    forParagraph: currentParagraph,
                    charOffset: currentParagraphCharOffset,
                    in: computed
                )
                currentPageIndex = spreadModeSnapshot ? (matched / 2) * 2 : matched
            }

            scheduleNextChapterPaginationIfNeeded()
        }
    }

    private func scheduleNextChapterPaginationIfNeeded() {
        guard !isContinuousScrollActive,
              let currentCh = chapter,
              !currentCh.nextId.isEmpty,
              let next = prefetchedNext,
              next.itemId == currentCh.nextId,
              !next.locked,
              !next.paragraphs.isEmpty,
              lastColumnWidth > 0,
              lastAvailableHeight > 0
        else {
            return
        }

        let colKey = lastColumnLayoutKey
        if nextPagesChapterId == next.itemId && nextPagesLayoutSignature == colKey && !nextPages.isEmpty {
            return
        }

        let width = lastColumnWidth
        let height = lastAvailableHeight
        let prefsSnapshot = preferences
        nextPaginationTask?.cancel()
        nextPaginationGeneration += 1
        let gen = nextPaginationGeneration
        let cancellationFlag = PaginationCancellationFlag()

        nextPaginationTask = Task {
            let computed = await withTaskCancellationHandler {
                await Task.detached(priority: .utility) {
                    BookSpreadPaginator.paginate(
                        chapter: next,
                        columnWidth: width,
                        columnHeight: height,
                        preferences: prefsSnapshot,
                        isCancelled: { cancellationFlag.isCancelled }
                    )
                }.value
            } onCancel: {
                cancellationFlag.cancel()
            }

            guard !Task.isCancelled, !cancellationFlag.isCancelled, gen == nextPaginationGeneration else { return }
            guard self.prefetchedNext?.itemId == next.itemId, self.lastColumnLayoutKey == colKey else { return }

            nextPages = computed
            nextPagesChapterId = next.itemId
            nextPagesLayoutSignature = colKey
        }
    }

    private func syncParagraphFromCurrentPage() {
        guard pagesReadyForCurrentChapter else { return }
        let idx = min(max(0, currentPageIndex), pages.count - 1)
        let slice = pages[idx]
        let para = slice.firstParagraphIndex
        let offset = slice.firstParagraphCharOffset
        if para != currentParagraph || offset != currentParagraphCharOffset {
            currentParagraph = para
            currentParagraphCharOffset = offset
            scheduleDebouncedSave()
        }
    }

    // MARK: - Chapter Loading, Prefetching & Saving

    private func loadChapter(itemId: String, atEnd: Bool) async {
        prefetchTask?.cancel()
        prefetchTask = nil
        paginationTask?.cancel()
        paginationTask = nil
        nextPaginationTask?.cancel()
        nextPaginationTask = nil
        scrollAppendTask?.cancel()
        scrollAppendTask = nil
        isAppendingScrollChapter = false

        if let existing = chapter, !itemId.isEmpty, existing.itemId != itemId {
            await flushSaveProgressImmediately()
        }

        loadGeneration += 1
        let gen = loadGeneration
        pendingTargetItemId = itemId
        pendingTargetAtEnd = atEnd

        if !itemId.isEmpty, let cached = prefetchedNext, cached.itemId == itemId {
            prefetchedNext = nil
            await applyLoadedChapter(cached, atEnd: atEnd, generation: gen)
            return
        }

        prefetchedNext = nil
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""
        isLoading = true
        error = nil

        do {
            let fetched = try await client.readChapter(bookId: book.id, itemId: itemId)
            guard gen == loadGeneration, !Task.isCancelled else { return }
            await applyLoadedChapter(fetched, atEnd: atEnd, generation: gen)
        } catch is CancellationError {
            if gen == loadGeneration {
                isLoading = false
            }
            return
        } catch {
            guard gen == loadGeneration else { return }
            self.error = browseErrorDetail(from: error)
            self.isLoading = false
        }
    }

    private func applyLoadedChapter(_ loaded: ReadChapter, atEnd: Bool, generation: Int) async {
        // Clear previous chapter's pages BEFORE switching chapter so stale pages never flash
        // and taps never write old paragraph indices onto the newly loaded chapter.
        pages = []
        pagesChapterId = ""
        lastLayoutSignature = ""
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""

        chapter = loaded
        scrollChapters = [loaded]
        chapterAppliedGeneration &+= 1
        isLoading = false
        error = nil
        pendingTargetItemId = loaded.itemId
        pendingTargetAtEnd = false
        pendingJumpToEnd = atEnd
        pendingScrollRatioForPageSync = nil
        scrollBox.progressRatio = 0
        currentParagraph = atEnd ? max(0, loaded.paragraphs.count - 1) : max(0, loaded.paragraph)
        currentParagraphCharOffset = 0
        currentPageIndex = 0

        await flushSaveProgressImmediately()
        startPrefetchNextChapter(for: loaded, generation: generation)
    }

    private func startPrefetchNextChapter(for loaded: ReadChapter, generation: Int) {
        prefetchTask?.cancel()
        prefetchTask = nil
        guard !loaded.nextId.isEmpty else { return }
        let nextId = loaded.nextId
        let bookId = loaded.bookId.isEmpty ? book.id : loaded.bookId
        prefetchTask = Task {
            guard !Task.isCancelled else { return }
            if let nextChapter = try? await client.readChapter(bookId: bookId, itemId: nextId),
               !Task.isCancelled,
               generation == loadGeneration
            {
                prefetchedNext = nextChapter
                scheduleNextChapterPaginationIfNeeded()
            }
        }
    }

    private func appendNextScrollChapterIfNeeded() {
        guard isContinuousScrollActive,
              !isAppendingScrollChapter,
              let lastCh = scrollChapters.last,
              !lastCh.nextId.isEmpty,
              !lastCh.locked,
              scrollChapters.count < 12
        else {
            return
        }

        let targetId = lastCh.nextId
        if scrollChapters.contains(where: { $0.itemId == targetId }) {
            return
        }

        let gen = loadGeneration
        if let cached = prefetchedNext, cached.itemId == targetId {
            prefetchedNext = nil
            scrollChapters.append(cached)
            startPrefetchNextChapter(for: cached, generation: gen)
            return
        }

        isAppendingScrollChapter = true
        let bookId = lastCh.bookId.isEmpty ? book.id : lastCh.bookId
        scrollAppendTask?.cancel()
        scrollAppendTask = Task {
            defer {
                if gen == loadGeneration {
                    isAppendingScrollChapter = false
                }
            }
            if let fetched = try? await client.readChapter(bookId: bookId, itemId: targetId),
               !Task.isCancelled,
               gen == loadGeneration,
               !scrollChapters.contains(where: { $0.itemId == fetched.itemId })
            {
                scrollChapters.append(fetched)
                startPrefetchNextChapter(for: fetched, generation: gen)
            }
        }
    }

    private func scheduleDebouncedSave() {
        saveTask?.cancel()
        guard let ch = chapter, !ch.locked else { return }
        let progress = ReadProgress(
            bookId: ch.bookId.isEmpty ? book.id : ch.bookId,
            itemId: ch.itemId,
            paragraph: currentParagraph
        )
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            _ = try? await client.saveReadProgress(progress)
        }
    }

    private func flushSaveProgressImmediately() async {
        saveTask?.cancel()
        saveTask = nil
        guard let ch = chapter, !ch.locked else { return }
        let progress = ReadProgress(
            bookId: ch.bookId.isEmpty ? book.id : ch.bookId,
            itemId: ch.itemId,
            paragraph: currentParagraph
        )
        _ = try? await client.saveReadProgress(progress)
    }

    private func flushSaveProgressDetached() {
        saveTask?.cancel()
        saveTask = nil
        guard let ch = chapter, !ch.locked else { return }
        let progress = ReadProgress(
            bookId: ch.bookId.isEmpty ? book.id : ch.bookId,
            itemId: ch.itemId,
            paragraph: currentParagraph
        )
        let apiClient = client
        Task {
            _ = try? await apiClient.saveReadProgress(progress)
        }
    }

    // MARK: - Preferences Persistence

    private static func loadSavedPreferences() -> PersistedReaderPreferences {
        guard let data = UserDefaults.standard.data(forKey: prefsStorageKey),
              let decoded = try? JSONDecoder().decode(PersistedReaderPreferences.self, from: data) else {
            return PersistedReaderPreferences(preferences: ReaderPreferences(), useScrollModeInFolded: false)
        }
        return decoded
    }

    private static func savePreferences(_ prefs: ReaderPreferences, useScrollModeInFolded: Bool) {
        let envelope = PersistedReaderPreferences(
            preferences: prefs,
            useScrollModeInFolded: useScrollModeInFolded
        )
        if let data = try? JSONEncoder().encode(envelope) {
            UserDefaults.standard.set(data, forKey: prefsStorageKey)
        }
    }
}
