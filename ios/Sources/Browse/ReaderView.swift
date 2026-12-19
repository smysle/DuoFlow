import CoreText
import SwiftUI
import UIKit

// MARK: - Book Spread Pagination Engine (Pure & Unit-Testable)

public enum ReaderPageBlock: Equatable, Identifiable, Sendable {
    case chapterHeader(title: String, notice: String)
    case paragraph(paragraphIndex: Int, sliceIndex: Int, text: String, indented: Bool)
    case image(ReadImage, height: CGFloat)
    case chapterEnd(hasNext: Bool)

    public var id: String {
        switch self {
        case .chapterHeader(let title, _):
            return "header::\(title)"
        case .paragraph(let pIdx, let sIdx, _, _):
            return "p::\(pIdx)::\(sIdx)"
        case .image(let image, _):
            return "image::\(image.index)"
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
        let safeHeight = max(60, columnHeight - 4)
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
            if let image = chapter.image(at: pIdx) {
                let height = min(safeHeight, safeWidth * image.heightToWidth)
                if !currentBlocks.isEmpty && currentY + paragraphSpacing + height > safeHeight {
                    flushPage()
                }
                if firstParagraphInPage == nil { firstParagraphInPage = pIdx }
                lastParagraphInPage = pIdx
                lastParagraphCharOffset = 0
                currentY += (currentBlocks.isEmpty ? 0 : paragraphSpacing) + height
                currentBlocks.append(.image(image, height: height))
                continue
            }
            let normalized = rawParagraph
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.isEmpty { continue }

            var sliceIndex = 0
            var charOffset = 0
            var currentText = normalized
            var currentIndex = currentText.startIndex
            var currentUTF16Offset = 0
            var currentTotalUTF16 = currentText.utf16.count
            var indentedFramesetter: CTFramesetter?
            var unindentedFramesetter: CTFramesetter?

            while currentIndex < currentText.endIndex {
                if isCancelled() { return [] }
                let indented = (sliceIndex == 0)
                let gapBefore: CGFloat = currentBlocks.isEmpty ? 0 : paragraphSpacing
                let availableHeight = safeHeight - currentY
                let maxHeight = max(1, availableHeight - gapBefore)

                if maxHeight < singleLineHeight && !currentBlocks.isEmpty {
                    flushPage()
                    continue
                }

                let framesetter: CTFramesetter
                let frameStartUTF16: Int
                let prefixUTF16Len: Int
                let totalUTF16InFS: Int

                if indented {
                    if let existing = indentedFramesetter {
                        framesetter = existing
                    } else {
                        let created = makeFramesetter(
                            "\u{3000}\u{3000}" + currentText,
                            font: bodyFont,
                            lineSpacing: lineSpacing
                        )
                        indentedFramesetter = created
                        framesetter = created
                    }
                    frameStartUTF16 = 0
                    prefixUTF16Len = 2
                    totalUTF16InFS = 2 + currentTotalUTF16
                } else {
                    if let existing = unindentedFramesetter {
                        framesetter = existing
                    } else {
                        let tail = String(currentText[currentIndex...])
                        currentText = tail
                        currentIndex = currentText.startIndex
                        currentUTF16Offset = 0
                        currentTotalUTF16 = currentText.utf16.count
                        let created = makeFramesetter(currentText, font: bodyFont, lineSpacing: lineSpacing)
                        unindentedFramesetter = created
                        framesetter = created
                    }
                    frameStartUTF16 = currentUTF16Offset
                    prefixUTF16Len = 0
                    totalUTF16InFS = currentTotalUTF16
                }

                let frameHeight = max(0, floor(maxHeight - 0.5))
                let visibleRange = fittingUTF16Range(
                    framesetter: framesetter,
                    startUTF16: frameStartUTF16,
                    width: safeWidth,
                    height: frameHeight
                )
                let visibleEndUTF16 = visibleRange.location + visibleRange.length
                let bodyUTF16Fit = max(0, visibleRange.length - prefixUTF16Len)

                if visibleEndUTF16 >= totalUTF16InFS && bodyUTF16Fit > 0 {
                    let measuredH = measureFramesetterHeight(
                        framesetter,
                        startUTF16: frameStartUTF16,
                        width: safeWidth
                    )
                    if currentY + gapBefore + measuredH <= safeHeight || currentBlocks.isEmpty {
                        let remainingSlice = currentText[currentIndex...]
                        let remainingCount = currentText.distance(from: currentIndex, to: currentText.endIndex)
                        let blockStart = charOffset
                        let blockEnd = charOffset + remainingCount
                        currentBlocks.append(
                            .paragraph(
                                paragraphIndex: pIdx,
                                sliceIndex: sliceIndex,
                                text: String(remainingSlice),
                                indented: indented
                            )
                        )
                        currentY += gapBefore + measuredH
                        if firstParagraphInPage == nil {
                            firstParagraphInPage = pIdx
                            firstParagraphCharOffset = blockStart
                        }
                        lastParagraphInPage = pIdx
                        lastParagraphCharOffset = blockEnd
                        currentIndex = currentText.endIndex
                        if currentY >= safeHeight {
                            flushPage()
                        }
                        continue
                    }
                    flushPage()
                    continue
                }

                if bodyUTF16Fit <= 0 {
                    if !currentBlocks.isEmpty {
                        flushPage()
                        continue
                    }
                    // Empty page fallback: advance by at least the first CoreText line or a short chunk
                    // so pagination always makes forward progress and terminates.
                    let tallHeight = max(safeHeight * 4, singleLineHeight * 4)
                    let firstLineUTF16 = firstLineUTF16Length(
                        framesetter: framesetter,
                        startUTF16: frameStartUTF16,
                        width: safeWidth,
                        height: tallHeight
                    )
                    let lineBodyUTF16 = max(0, firstLineUTF16 - prefixUTF16Len)
                    let splitIdx: String.Index
                    if lineBodyUTF16 > 0 {
                        splitIdx = graphemeAlignedIndex(
                            in: currentText,
                            from: currentIndex,
                            remainingUTF16: currentTotalUTF16 - currentUTF16Offset,
                            utf16Advance: lineBodyUTF16
                        )
                    } else {
                        splitIdx = fallbackChunkEndIndex(in: currentText, from: currentIndex)
                    }

                    let safeSplit = splitIdx > currentIndex ? splitIdx : currentText.index(after: currentIndex)
                    let rawChunk = currentText[currentIndex..<safeSplit]
                    let cleanChunk = trimTrailingWhitespaceAndNewlines(rawChunk)
                    let consumedChars = currentText.distance(from: currentIndex, to: safeSplit)
                    let blockStart = charOffset
                    let blockEnd = charOffset + consumedChars
                    if !cleanChunk.isEmpty {
                        currentBlocks.append(
                            .paragraph(
                                paragraphIndex: pIdx,
                                sliceIndex: sliceIndex,
                                text: String(cleanChunk),
                                indented: indented
                            )
                        )
                        if firstParagraphInPage == nil {
                            firstParagraphInPage = pIdx
                            firstParagraphCharOffset = blockStart
                        }
                        lastParagraphInPage = pIdx
                        lastParagraphCharOffset = blockEnd
                        flushPage()
                    }
                    let afterSplit = currentText[safeSplit...]
                    let nextStart = afterSplit.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) ?? afterSplit.endIndex
                    let skippedChars = afterSplit.distance(from: afterSplit.startIndex, to: nextStart)
                    let utf16Advanced = currentText.utf16.distance(from: currentIndex, to: nextStart)
                    charOffset = blockEnd + skippedChars
                    currentIndex = nextStart
                    currentUTF16Offset += utf16Advanced
                    sliceIndex += 1
                    continue
                }

                // Partial fit: CoreText already broke cleanly at a word / CJK line boundary.
                let splitIdx = graphemeAlignedIndex(
                    in: currentText,
                    from: currentIndex,
                    remainingUTF16: currentTotalUTF16 - currentUTF16Offset,
                    utf16Advance: bodyUTF16Fit
                )
                if splitIdx <= currentIndex && !currentBlocks.isEmpty {
                    flushPage()
                    continue
                }
                let safeSplit = splitIdx > currentIndex ? splitIdx : currentText.index(after: currentIndex)
                let rawChunk = currentText[currentIndex..<safeSplit]
                let cleanChunk = trimTrailingWhitespaceAndNewlines(rawChunk)
                let consumedChars = currentText.distance(from: currentIndex, to: safeSplit)
                let blockStart = charOffset
                let blockEnd = charOffset + consumedChars

                if !cleanChunk.isEmpty {
                    currentBlocks.append(
                        .paragraph(
                            paragraphIndex: pIdx,
                            sliceIndex: sliceIndex,
                            text: String(cleanChunk),
                            indented: indented
                        )
                    )
                    if firstParagraphInPage == nil {
                        firstParagraphInPage = pIdx
                        firstParagraphCharOffset = blockStart
                    }
                    lastParagraphInPage = pIdx
                    lastParagraphCharOffset = blockEnd
                    flushPage()
                }

                let afterSplit = currentText[safeSplit...]
                let nextStart = afterSplit.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) ?? afterSplit.endIndex
                let skippedChars = afterSplit.distance(from: afterSplit.startIndex, to: nextStart)
                let utf16Advanced = currentText.utf16.distance(from: currentIndex, to: nextStart)
                charOffset = blockEnd + skippedChars
                currentIndex = nextStart
                currentUTF16Offset += utf16Advanced
                sliceIndex += 1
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

    private static func makeFramesetter(
        _ text: String,
        font: UIFont,
        lineSpacing: CGFloat
    ) -> CTFramesetter {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        let attrStr = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .paragraphStyle: style,
            ]
        )
        return CTFramesetterCreateWithAttributedString(attrStr as CFAttributedString)
    }

    /// Single-pass exact paragraph height matching SwiftUI `Text(...).font(.system(size:)).lineSpacing(lineSpacing)`:
    /// CoreText with `NSParagraphStyle.lineSpacing` computes true PingFang/SF line heights with zero trailing lineSpacing.
    private static func measureTextHeight(
        _ text: String,
        width: CGFloat,
        font: UIFont,
        lineSpacing: CGFloat
    ) -> CGFloat {
        guard !text.isEmpty else { return ceil(font.lineHeight) }
        let framesetter = makeFramesetter(text, font: font, lineSpacing: lineSpacing)
        return measureFramesetterHeight(framesetter, startUTF16: 0, width: width)
    }

    private static func measureFramesetterHeight(
        _ framesetter: CTFramesetter,
        startUTF16: Int,
        width: CGFloat
    ) -> CGFloat {
        let constraint = CGSize(width: width, height: 100_000)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: startUTF16, length: 0),
            nil,
            constraint,
            nil
        )
        return ceil(suggested.height) + 0.5
    }

    private static func fittingUTF16Range(
        framesetter: CTFramesetter,
        startUTF16: Int,
        width: CGFloat,
        height: CGFloat
    ) -> CFRange {
        guard height > 0 else { return CFRange(location: startUTF16, length: 0) }
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: startUTF16, length: 0), path, nil)
        let lines = CTFrameGetLines(frame)
        let count = CFArrayGetCount(lines)
        guard count > 0 else { return CFRange(location: startUTF16, length: 0) }
        let firstLine = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
        let lastLine = unsafeBitCast(CFArrayGetValueAtIndex(lines, count - 1), to: CTLine.self)
        let firstRange = CTLineGetStringRange(firstLine)
        let lastRange = CTLineGetStringRange(lastLine)
        let totalLength = max(0, (lastRange.location + lastRange.length) - firstRange.location)
        return CFRange(location: firstRange.location, length: totalLength)
    }

    private static func firstLineUTF16Length(
        framesetter: CTFramesetter,
        startUTF16: Int,
        width: CGFloat,
        height: CGFloat
    ) -> Int {
        guard height > 0 else { return 0 }
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: startUTF16, length: 0), path, nil)
        let lines = CTFrameGetLines(frame)
        guard CFArrayGetCount(lines) > 0 else { return 0 }
        let firstLine = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
        return max(0, CTLineGetStringRange(firstLine).length)
    }

    private static func graphemeAlignedIndex(
        in text: String,
        from start: String.Index,
        remainingUTF16: Int,
        utf16Advance: Int
    ) -> String.Index {
        let clamped = min(max(0, utf16Advance), max(0, remainingUTF16))
        let raw = text.utf16.index(start, offsetBy: clamped)
        if raw == text.endIndex || raw == start { return raw }
        let composed = text.rangeOfComposedCharacterSequence(at: raw)
        if composed.lowerBound == raw {
            return raw
        }
        return composed.lowerBound > start ? composed.lowerBound : composed.upperBound
    }

    private static func fallbackChunkEndIndex(in text: String, from start: String.Index) -> String.Index {
        var idx = start
        var count = 0
        while idx < text.endIndex && count < 16 {
            idx = text.index(after: idx)
            count += 1
        }
        return idx
    }

    private static func trimTrailingWhitespaceAndNewlines(_ slice: Substring) -> Substring {
        var end = slice.endIndex
        while end > slice.startIndex {
            let prev = slice.index(before: end)
            if slice[prev].isWhitespace || slice[prev].isNewline {
                end = prev
            } else {
                break
            }
        }
        return slice[..<end]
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

// 微信读书的进度接口只接受段落，字符偏移仅供本机重新分页时定位。
struct WeReadBookmark: Codable, Equatable {
    let progress: ReadProgress
    let charOffset: Int
    var savedAt: Int64?

    static func capture(
        bookId: String, chapter: ReadChapter, paragraph: Int, charOffset: Int, confirmed: Bool
    ) -> WeReadBookmark? {
        guard confirmed, !chapter.locked, chapter.bookId == bookId, !chapter.itemId.isEmpty,
              chapter.paragraphs.indices.contains(paragraph) else { return nil }
        let progress = ReadProgress(bookId: bookId, itemId: chapter.itemId, paragraph: paragraph)
        return WeReadBookmark(progress: progress, charOffset: charOffset, savedAt: Int64(Date().timeIntervalSince1970 * 1000))
    }

    func shouldRestore(over remote: ReadChapter) -> Bool {
        guard remote.bookId == progress.bookId else { return false }
        // 云端只记录段落。同一段落继续使用本机精确到字符的书签。
        if remote.itemId == progress.itemId && remote.paragraph == progress.paragraph { return true }
        return remote.progressAt <= 0 || (savedAt ?? 0) >= remote.progressAt
    }

    func position(in chapter: ReadChapter) -> (paragraph: Int, offset: Int)? {
        guard chapter.bookId == progress.bookId, chapter.itemId == progress.itemId,
              !chapter.locked, !chapter.paragraphs.isEmpty else { return nil }
        let paragraph = min(max(0, progress.paragraph), chapter.paragraphs.count - 1)
        let text = chapter.paragraphs[paragraph].trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = paragraph == progress.paragraph ? min(max(0, charOffset), max(0, text.count - 1)) : 0
        return (paragraph, offset)
    }

    func apply(to detail: inout Detail) {
        guard detail.card.source == .weread, detail.card.id == progress.bookId else { return }
        for route in detail.routes {
            if let episode = route.episodes.first(where: { $0.id == progress.itemId }) {
                detail.resumeRouteId = route.id
                detail.resumeEpisodeIndex = episode.index
                return
            }
        }
    }
}

struct WeReadResumeStore {
    private let key: String
    private let bookId: String
    private let defaults: UserDefaults
    let accountId: String

    init?(book: MediaCard, auth: AuthStatus?, defaults: UserDefaults = .standard) {
        guard book.source == .weread, !book.id.isEmpty,
              let status = auth?.modes[book.source.id], status.signedIn else { return nil }
        let account = status.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return nil }
        self.defaults = defaults
        accountId = account
        bookId = book.id
        key = "duoflow.weread.resume.v1.\(Data(account.utf8).base64EncodedString()).\(book.id)"
    }

    static func resolve(book: MediaCard, cachedAuth: AuthStatus?, client: any CoreClientProtocol) async -> WeReadResumeStore? {
        // 正常打开详情及阅读器时复用启动时的账户资料，缺少稳定标识再尝试刷新。
        if let cached = Self(book: book, auth: cachedAuth) { return cached }
        return Self(book: book, auth: try? await client.authStatus())
    }

    func bookmark(for requestedItemId: String = "") -> WeReadBookmark? {
        guard requestedItemId.isEmpty, let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(WeReadBookmark.self, from: data),
              saved.progress.bookId == bookId, !saved.progress.itemId.isEmpty else { return nil }
        return saved
    }

    func save(_ bookmark: WeReadBookmark) {
        guard bookmark.progress.bookId == bookId, !bookmark.progress.itemId.isEmpty,
              let data = try? JSONEncoder().encode(bookmark) else { return }
        defaults.set(data, forKey: key)
    }
}

// 同一本书的视图共享写入顺序和最后成功的位置，视图或写入任务存活时才持有实例。
@MainActor
final class ReaderProgressWriter {
    struct Key: Hashable {
        let client: ObjectIdentifier
        let source: CoreMode
        let bookId: String
        var accountId: String?
    }

    private struct WeakWriter {
        weak var writer: ReaderProgressWriter?
    }

    private static var writers: [Key: WeakWriter] = [:]
    private let write: @MainActor (ReadProgress) async throws -> Void
    private var saved: ReadProgress?
    private var pending: ReadProgress?
    private(set) var task: Task<Void, Never>?

    static func open(_ key: Key, write: @escaping @MainActor (ReadProgress) async throws -> Void) -> ReaderProgressWriter {
        if let existing = writers[key]?.writer { return existing }
        writers = writers.filter { $0.value.writer != nil }
        let writer = ReaderProgressWriter(write: write)
        writers[key] = WeakWriter(writer: writer)
        return writer
    }

    private init(write: @escaping @MainActor (ReadProgress) async throws -> Void) {
        self.write = write
    }

    func submit(_ progress: ReadProgress) {
        // 等待中的位置优先于去重，允许请求期间翻回上次保存的段落。
        guard task != nil || progress != saved else { return }
        pending = progress
        guard task == nil else { return }
        task = Task {
            defer { task = nil }
            while let next = pending {
                pending = nil
                guard next != saved else { continue }
                do {
                    try await write(next)
                    saved = next
                } catch {
                    // 写入结果未知，下次刷新进度时允许重试。
                    saved = nil
                }
            }
        }
    }
}

struct ReaderScrollAppendRequest {
    let generation: Int
    let targetId: String

    func isCurrent(generation: Int, nextId: String?) -> Bool {
        self.generation == generation && targetId == nextId
    }
}

@MainActor
private final class ReaderScrollBox {
    var progressRatio: CGFloat = 0
    var userScrolled = false
}

private struct ReaderPaperPillButtonStyle: PrimitiveButtonStyle {
    let active: Bool
    let accent: Color
    let darkPaper: Bool
    let paperColor: Color
    let inkColor: Color
    var compact: Bool = false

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
                .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, compact ? 10 : 14)
                .padding(.vertical, compact ? 7 : 8)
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
    private struct GeometrySignature: Equatable {
        let width: Int
        let height: Int
        let isSpreadMode: Bool
        let usesTabletopLayout: Bool
        let creaseKey: String
        let chapterItemId: String
        let chapterAppliedGeneration: Int

        var stringValue: String {
            "\(width)x\(height)|\(isSpreadMode)|\(usesTabletopLayout)|\(creaseKey)|\(chapterItemId)|\(chapterAppliedGeneration)"
        }
    }

    private static let prefsStorageKey = "duoflow.duo.readerPrefs.v1"

    private let book: MediaCard
    private let initialItemId: String
    private let client: any CoreClientProtocol
    private let imageLoader: any CoverImageLoaderProtocol
    @State private var previewImage: ReadImage?
    private let cachedAuth: AuthStatus?
    @ObservedObject private var postureStore: DuoPostureStore
    private let oledBlack: Bool
    private let onOpenTOC: (() -> Void)?
    private let onOpenLogin: ((CoreMode) -> Void)?
    private let onOpenSettings: (() -> Void)?
    public let onToast: ((String) -> Void)?
    private let onClose: () -> Void
    private let defaultOrientation: DuoOrientationPreference

    @Environment(\.duoHasRootCoordinateSpace) private var hasRootCoordinateSpace
    @Environment(\.scenePhase) private var scenePhase

    @State private var preferences: ReaderPreferences
    @State private var useScrollModeInFolded: Bool
    private let onNarrationActivity: (Bool) -> Void
    @State private var continuingNarration = false
    @StateObject private var narration: FanqieAudioPlayer
    @State private var spokenItemID: String?
    @State private var spokenIndex: Int?
    @State private var chapter: ReadChapter?
    @State private var weReadStore: WeReadResumeStore?
    @State private var pendingWeReadBookmark: WeReadBookmark?
    @State private var unconfirmedWeReadStart = false
    @State private var prefetchedNext: ReadChapter?
    @State private var isPrefetchingNext: Bool = false
    @State private var prefetchingItemId: String = ""
    @State private var isPaginatingNext: Bool = false
    @State private var scrollChapters: [ReadChapter] = []
    @State private var isAppendingScrollChapter: Bool = false
    @State private var scrollAppendError: String?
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
    @State private var saveDebounceTask: Task<Void, Never>?
    @State private var progressWriter: ReaderProgressWriter?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var prefetchGeneration: Int = 0
    @State private var paginationTask: Task<Void, Never>?
    @State private var paginationGeneration: Int = 0
    @State private var inFlightPaginationSignature: String = ""
    @State private var inFlightPaginationDebounce: UInt64 = 0
    @State private var nextPaginationTask: Task<Void, Never>?
    @State private var nextPaginationGeneration: Int = 0
    @State private var chapterTurnTask: Task<Void, Never>?
    @State private var scrollAppendTask: Task<Void, Never>?
    @State private var scrollAppendGeneration: Int = 0
    @State private var isClosing: Bool = false

    public init(
        book: MediaCard,
        initialItemId: String = "",
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        cachedAuth: AuthStatus? = nil,
        postureStore: DuoPostureStore,
        oledBlack: Bool = false,
        onOpenTOC: (() -> Void)? = nil,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onToast: ((String) -> Void)? = nil,
        onClose: @escaping () -> Void,
        onNarrationActivity: @escaping (Bool) -> Void = { _ in },
        defaultOrientation: DuoOrientationPreference = .automatic
    ) {
        self.book = book
        self.onNarrationActivity = onNarrationActivity
        self.initialItemId = initialItemId
        self.client = client
        self.imageLoader = imageLoader ?? CoverImageLoader(client: client)
        self.cachedAuth = cachedAuth
        _narration = StateObject(wrappedValue: FanqieAudioPlayer(
            backend: book.source == .fanqie ? client as? any FanqieAudioBackend : nil
        ))
        _postureStore = ObservedObject(wrappedValue: postureStore)
        self.oledBlack = oledBlack
        self.onOpenTOC = onOpenTOC
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
        self.onToast = onToast
        self.onClose = onClose
        self.defaultOrientation = defaultOrientation
        let saved = Self.loadSavedPreferences()
        _preferences = State(initialValue: saved.readerPreferences)
        _useScrollModeInFolded = State(initialValue: saved.useScrollModeInFolded)
    }

    private var metrics: DuoLayoutMetrics {
        postureStore.effectiveMetrics
    }

    private var effectiveDefaultOrientation: DuoOrientationPreference {
        defaultOrientation.effectiveBaseOrientation(for: postureStore.metrics)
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

    private var allowsEdgeSwipeBack: Bool {
        useScrollModeInFolded
            && !usesTabletopLayout
            && !showMenu
            && !(error != nil && chapter != nil)
    }

    private func singleColumnHorizontalInset(for viewportWidth: CGFloat) -> CGFloat {
        let maxLineWidth: CGFloat = canUseSpreadMode ? 720 : 620
        return max(preferences.horizontalPadding, floor((viewportWidth - maxLineWidth) * 0.5))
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

    private func paperPillStyle(active: Bool, compact: Bool = false) -> ReaderPaperPillButtonStyle {
        ReaderPaperPillButtonStyle(
            active: active,
            accent: accentColor,
            darkPaper: preferences.darkPaper,
            paperColor: paperColor,
            inkColor: inkColor,
            compact: compact
        )
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: book.source)
    }

    private var pagesReadyForCurrentChapter: Bool {
        guard let chapter else { return false }
        return pagesChapterId == chapter.itemId && !pages.isEmpty
    }

    private var nextChapterBridgeReady: Bool {
        guard paginationTask == nil, let chapter,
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
                ? geo.frame(in: .global).origin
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
                    readerMenuOverlay(viewportSize: geo.size)
                        .transition(.opacity)
                }
            }
            .overlay {
                if let previewImage {
                    PostImageLightbox(
                        images: [previewImage.url], source: book.source, initialIndex: 0, imageLoader: imageLoader
                    ) { _ in self.previewImage = nil }
                }
            }
            .duoEdgeSwipeBack(enabled: allowsEdgeSwipeBack && previewImage == nil) {
                closeReader()
            }
            .onChange(of: geomSig) { oldSig, newSig in
                let immediate = pages.isEmpty
                    || !pagesReadyForCurrentChapter
                    || oldSig.isSpreadMode != newSig.isSpreadMode
                let debounce: UInt64 = immediate ? 0 : 120_000_000
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: debounce)
            }
            .onChange(of: typographySignature) { _, _ in
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: 120_000_000)
            }
            .onChange(of: useScrollModeInFolded) { wasScroll, isScroll in
                Self.savePreferences(preferences, useScrollModeInFolded: isScroll)
                cancelScrollAppend()
                if wasScroll && !isScroll {
                    syncPageIndexFromScrollAndRepaginate(viewportSize: geo.size, originInRoot: originInRoot)
                } else if isScroll {
                    cancelCurrentPagination()
                    nextPaginationTask?.cancel()
                    nextPaginationTask = nil
                    nextPaginationGeneration &+= 1
                    isPaginatingNext = false
                    if let ch = chapter {
                        scrollChapters = [ch]
                    }
                }
            }
            .onAppear {
                schedulePagination(viewportSize: geo.size, originInRoot: originInRoot, debounceNanoseconds: 0)
            }
        }
        .environment(\.colorScheme, preferences.darkPaper ? .dark : .light)
        .duoChromePreferences(
            DuoChromePreferences(
                prefersHomeIndicatorAutoHidden: !showMenu,
                orientation: effectiveDefaultOrientation,
                statusBarStyle: (!preferences.darkPaper && !showMenu && !(error != nil && chapter != nil))
                    ? .darkContent
                    : .lightContent
            )
        )
        .onChange(of: preferences) { _, newValue in
            Self.savePreferences(newValue, useScrollModeInFolded: useScrollModeInFolded)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background && !isClosing {
                flushSaveProgress()
            }
        }
        .task(id: "\(book.source.id)|\(book.id)|\(initialItemId)") {
            guard !Task.isCancelled, !isClosing else { return }
            if book.source == .weread {
                let store = await WeReadResumeStore.resolve(book: book, cachedAuth: cachedAuth, client: client)
                guard !Task.isCancelled, !isClosing else { return }
                weReadStore = store
                pendingWeReadBookmark = weReadStore?.bookmark(for: initialItemId)
            }
            let key = ReaderProgressWriter.Key(
                client: ObjectIdentifier(client), source: book.source, bookId: book.id, accountId: weReadStore?.accountId
            )
            let writer = ReaderProgressWriter.open(key) { [client, source = book.source] progress in
                try await client.saveReadProgress(progress, mode: source)
            }
            progressWriter = writer
            if initialItemId.isEmpty {
                await writer.task?.value
                guard !Task.isCancelled, !isClosing else { return }
            }
            await loadChapter(itemId: initialItemId, atEnd: false)
        }
        .onChange(of: continuingNarration || (narration.isActive && !narration.isPaused)) { _, active in
            onNarrationActivity(active)
        }
        .onChange(of: chapter?.itemId) { _, current in
            if let spokenItemID, current != spokenItemID { stopNarration() }
        }
        .onDisappear {
            loadGeneration &+= 1
            stopNarration()
            continuingNarration = false
            onNarrationActivity(false)
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetchGeneration &+= 1
            isPrefetchingNext = false
            prefetchingItemId = ""
            cancelCurrentPagination()
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            nextPaginationGeneration &+= 1
            isPaginatingNext = false
            chapterTurnTask?.cancel()
            chapterTurnTask = nil
            cancelScrollAppend()
            if !isClosing { flushSaveProgress() }
            progressWriter = nil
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
            && (isPrefetchingNext || isPaginatingNext)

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
                        Label("上一页", systemImage: "chevron.backward")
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

            let deckActions = HStack(spacing: 8) {
                Button {
                    turnChapter(-1, atEnd: false, from: chapter)
                } label: {
                    Label("上一章", systemImage: "backward.end.fill")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(paperPillStyle(active: false, compact: true))
                .disabled(chapter.prevId.isEmpty)
                .opacity(chapter.prevId.isEmpty ? 0.45 : 1)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showMenu.toggle()
                    }
                } label: {
                    Label("菜单设置", systemImage: "slider.horizontal.3")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(paperPillStyle(active: false, compact: true))

                if let onOpenTOC {
                    Button {
                        Task {
                            await flushSaveProgress()?.value
                            guard !isClosing, progressWriter != nil else { return }
                            onOpenTOC()
                        }
                    } label: {
                        Label("目录", systemImage: "list.bullet")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(paperPillStyle(active: false, compact: true))
                }

                Button {
                    turnChapter(+1, atEnd: false, from: chapter)
                } label: {
                    Label("下一章", systemImage: "forward.end.fill")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(paperPillStyle(active: false, compact: true))
                .disabled(chapter.nextId.isEmpty)
                .opacity(chapter.nextId.isEmpty ? 0.45 : 1)
            }

            ViewThatFits(in: .horizontal) {
                deckActions
                ScrollView(.horizontal, showsIndicators: false) {
                    deckActions
                        .padding(.horizontal, 2)
                }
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
                    turnChapter(+1, atEnd: false, from: chapter)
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
        let horizontalInset = singleColumnHorizontalInset(for: viewportSize.width)

        return VStack(alignment: .leading, spacing: 0) {
            spreadTopHeader(
                text: [book.title.isEmpty ? chapter.bookTitle : book.title, chapter.title]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "),
                alignment: .leading
            )
            .padding(.horizontal, horizontalInset)

            Group {
                if !ready && !(chapter.locked && chapter.paragraphs.isEmpty) {
                    chapterPaginatingPlaceholder(chapter: chapter)
                } else {
                    pageSliceContent(slice: slice, chapter: chapter, suppressChapterEnd: false)
                        .padding(.horizontal, horizontalInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()

            spreadFooter(
                leadingText: "第 \(chapter.index + 1)/\(max(chapter.total, chapter.index + 1)) 章",
                trailingText: ready ? "\(safeIdx + 1) / \(max(1, pages.count)) 页 · 点中间开菜单" : "排版中…"
            )
            .padding(.horizontal, horizontalInset)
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
        let horizontalInset = singleColumnHorizontalInset(for: viewportSize.width)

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
                            .id("header::\(ch.itemId)")

                            if ch.locked && ch.paragraphs.isEmpty {
                                lockedChapterBanner(chapter: ch)
                            } else {
                                ForEach(ch.paragraphs.indices, id: \.self) { idx in
                                    let trimmed = ch.paragraphs[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                                    let picture = ch.image(at: idx)
                                    if picture != nil || !trimmed.isEmpty {
                                        Group {
                                            if let picture {
                                                let width = max(1, viewportSize.width - 2 * horizontalInset)
                                                chapterImage(picture, height: width * picture.heightToWidth)
                                            } else {
                                                Text("\u{3000}\u{3000}\(trimmed)")
                                                    .font(.system(size: preferences.fontSize))
                                                    .foregroundStyle(inkColor)
                                                    .lineSpacing(preferences.lineSpacing)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .background(spokenHighlight(item: ch.itemId, index: idx))
                                            }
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
                            } else if let appendErr = scrollAppendError {
                                VStack(spacing: 10) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(.caption)
                                            .foregroundStyle(DuoTheme.readerNotice(darkPaper: preferences.darkPaper))
                                        Text("下一章加载失败：\(appendErr)")
                                            .font(.caption)
                                            .foregroundStyle(secondaryInkColor)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                    }
                                    HStack(spacing: 10) {
                                        Button("重试加载") {
                                            scrollAppendError = nil
                                            appendNextScrollChapterIfNeeded()
                                        }
                                        .buttonStyle(paperPillStyle(active: true, compact: true))

                                        if !lastCh.nextId.isEmpty {
                                            Button("直接跳转下一章") {
                                                scrollAppendError = nil
                                                turnChapter(+1, atEnd: false, from: lastCh)
                                            }
                                            .buttonStyle(paperPillStyle(active: false, compact: true))
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                                .padding(.horizontal, 12)
                            } else if !lastCh.nextId.isEmpty && !lastCh.locked && activeList.count < 12 {
                                if !isLoading {
                                    Color.clear
                                        .frame(height: 24)
                                        .id("append::\(lastCh.itemId)")
                                        .onAppear { appendNextScrollChapterIfNeeded() }
                                }
                            } else {
                                chapterEndFooterControls(chapter: lastCh)
                                    .padding(.vertical, 24)
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("chapter_end")
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: scrollViewportHeight, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        toggleMenuOverlay()
                    }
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
                .simultaneousGesture(DragGesture().onChanged { _ in
                    scrollBox.userScrolled = true
                }, including: book.source == .weread ? .all : .subviews)
                .onPreferenceChange(ReaderScrollRatioPreferenceKey.self) { ratio in
                    scrollBox.progressRatio = ratio
                }
                .onPreferenceChange(ReaderVisibleParagraphsPreferenceKey.self) { anchor in
                    guard let anchor else { return }
                    // 程序定位期间，首屏的临时锚点不能覆盖续读段落。
                    guard book.source != .weread || scrollBox.userScrolled else { return }
                    if let visibleChapter = activeList.first(where: { $0.itemId == anchor.itemId }),
                       self.chapter?.itemId != visibleChapter.itemId
                    {
                        self.chapter = visibleChapter
                        self.currentParagraph = anchor.paragraphIndex
                        self.currentParagraphCharOffset = 0
                        ensurePrefetchedNextMatchesCurrentChapter()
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
                .onChange(of: spokenIndex) { _, index in
                    if let index, let id = spokenItemID, id == self.chapter?.itemId {
                        proxy.scrollTo("p::\(id)::\(index)", anchor: .top)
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
                trailingText: "连续滚动 · 点屏幕开菜单"
            )
            .padding(.horizontal, horizontalInset)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            toggleMenuOverlay()
        }
    }

    private func toggleMenuOverlay() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showMenu.toggle()
        }
    }

    // MARK: - Shared Page Rendering Blocks

    private func chapterImage(_ image: ReadImage, height: CGFloat) -> some View {
        Button { previewImage = image } label: {
            CoverAsyncImage(urlString: image.url, source: book.source, loader: imageLoader, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看章节插图")
    }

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

                    case .image(let image, let height):
                        chapterImage(image, height: height)

                    case .paragraph(let index, _, let text, let indented):
                        Text((indented ? "\u{3000}\u{3000}" : "") + text)
                            .font(.system(size: preferences.fontSize))
                            .foregroundStyle(inkColor)
                            .lineSpacing(preferences.lineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(spokenHighlight(item: chapter.itemId, index: index))

                    case .chapterEnd(let hasNext):
                        if !suppressChapterEnd {
                            if hasNext {
                                Button {
                                    turnChapter(+1, atEnd: false, from: chapter)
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
        let noticeColor = DuoTheme.readerNotice(darkPaper: preferences.darkPaper)
        return Text(notice)
            .font(.system(size: max(13, preferences.fontSize - 3)))
            .foregroundStyle(noticeColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(noticeColor.opacity(0.12))
            )
    }

    private func lockedChapterBanner(chapter: ReadChapter) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .foregroundStyle(DuoTheme.readerNotice(darkPaper: preferences.darkPaper))
            Text(chapter.notice.isEmpty ? "当前章节需要登录后解锁阅读" : chapter.notice)
                .font(.subheadline)
                .foregroundStyle(secondaryInkColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            HStack(spacing: 10) {
                if let onOpenLogin {
                    Button("前往登录") {
                        onOpenLogin(book.source)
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

    private func chapterEndFooterControls(chapter targetChapter: ReadChapter) -> some View {
        HStack(spacing: 12) {
            if !targetChapter.prevId.isEmpty {
                Button("上一章") {
                    turnChapter(-1, atEnd: false, from: targetChapter)
                }
                .buttonStyle(paperPillStyle(active: false))
            }
            Spacer()
            if !targetChapter.nextId.isEmpty {
                Button("下一章") {
                    turnChapter(+1, atEnd: false, from: targetChapter)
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

    private func spokenHighlight(item: String, index: Int) -> Color {
        spokenItemID == item && spokenIndex == index ? accentColor.opacity(0.22) : .clear
    }

    private func stopNarration() {
        narration.onChapterFinished = nil
        narration.onParagraphChanged = nil
        narration.onNotice = nil
        if spokenItemID != nil { narration.stop() }
        spokenItemID = nil
        spokenIndex = nil
    }

    private func startNarration(_ ch: ReadChapter, at index: Int) {
        guard ch.itemId == chapter?.itemId, !ch.paragraphs.isEmpty, !isClosing else { return }
        spokenItemID = ch.itemId
        narration.onNotice = onToast
        narration.onParagraphChanged = { index in
            guard ch.itemId == chapter?.itemId, ch.paragraphs.indices.contains(index) else { return }
            spokenIndex = index
            currentParagraph = index
            currentParagraphCharOffset = 0
            if !isContinuousScrollActive, pagesChapterId == ch.itemId, !pages.isEmpty {
                let page = BookSpreadPaginator.pageIndex(forParagraph: index, charOffset: 0, in: pages)
                currentPageIndex = isSpreadMode ? (page / 2) * 2 : page
            }
            scheduleDebouncedSave()
        }
        narration.onChapterFinished = {
            guard ch.itemId == chapter?.itemId else { return }
            stopNarration()
            guard !ch.nextId.isEmpty, ch.nextId != ch.itemId, !isClosing else { return }
            continuingNarration = true
            chapterTurnTask?.cancel()
            chapterTurnTask = Task {
                defer { continuingNarration = false }
                await loadChapter(itemId: ch.nextId, atEnd: false)
                guard !Task.isCancelled, let next = chapter, next.itemId == ch.nextId else { return }
                startNarration(next, at: 0)
            }
        }
        narration.start(bookId: book.id, itemId: ch.itemId, paragraphs: ch.paragraphs, fromParagraph: index)
    }

    private func narrationControls(_ ch: ReadChapter) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    if narration.isPaused { narration.resume() }
                    else if narration.isActive { narration.pause(); return }
                    else { startNarration(ch, at: currentParagraph) }
                    showMenu = false
                } label: {
                    Label(narration.isLoading ? "加载中" : narration.isPaused ? "继续" : narration.isActive ? "暂停" : "朗读",
                          systemImage: narration.isPlaying ? "pause.fill" : "headphones")
                }
                .disabled(narration.isLoading || isLoading)
                .buttonStyle(DuoPillButtonStyle(active: narration.isPlaying, accent: accentColor, compact: true))
                if narration.isActive {
                    Button { narration.stepParagraph(-1) } label: { Image(systemName: "backward.end.fill") }
                        .accessibilityLabel("上一段")
                    Button { narration.stepParagraph(1) } label: { Image(systemName: "forward.end.fill") }
                        .accessibilityLabel("下一段")
                    Button { stopNarration() } label: { Image(systemName: "stop.fill") }
                        .accessibilityLabel("结束朗读")
                }
                Spacer(minLength: 0)
                Menu {
                    if book.source == .fanqie {
                        Picker("语音来源", selection: Binding(get: { narration.provider }, set: narration.setProvider)) {
                            Text("官方朗读").tag(FanqieTTSProvider.official)
                            Text("系统离线语音").tag(FanqieTTSProvider.system)
                        }
                        Toggle("优先逐句合成", isOn: Binding(get: { narration.preferStreamTTS }, set: narration.setPreferStreamTTS))
                        Menu("官方音色") {
                            ForEach(narration.availableTones, id: \.id) { tone in
                                Button { narration.selectTone(tone.id) } label: {
                                    if tone.id == narration.toneId { Label(tone.displayLabel, systemImage: "checkmark") }
                                    else { Text(tone.displayLabel) }
                                }
                            }
                        }
                    }
                    Picker("语速", selection: Binding(get: { narration.speed }, set: narration.setSpeed)) {
                        ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                            Text(FanqieAudioPlayer.formatSpeed(rate)).tag(rate)
                        }
                    }
                } label: {
                    Label(FanqieAudioPlayer.formatSpeed(narration.speed), systemImage: "waveform")
                }.accessibilityLabel("音色与语速")
            }
            if narration.isActive {
                Text(narration.bannerText).font(.caption).foregroundStyle(DuoTheme.textSecondary)
            }
        }
        .task(id: book.id) {
            if book.source == .fanqie { await narration.loadTones(bookId: book.id).value }
        }
    }

    private func readerMenuOverlay(viewportSize: CGSize) -> some View {
        let isShortViewport = viewportSize.height < 460
        let maxSheetHeight = max(160, min(viewportSize.height - 88, viewportSize.height * 0.68))

        return ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showMenu = false
                    }
                }

            VStack(spacing: 0) {
                // Top Bar
                HStack(spacing: 10) {
                    Button {
                        closeReader()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.backward")
                                .font(.subheadline.weight(.semibold))
                            Text("返回")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(DuoTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(DuoTheme.surfaceElevated)
                                .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                        )
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)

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
                                await flushSaveProgress()?.value
                                guard !isClosing, progressWriter != nil else { return }
                                showMenu = false
                                onOpenTOC()
                            }
                        } label: {
                            Label("目录", systemImage: "list.bullet")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(DuoTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(DuoTheme.surfaceElevated)
                                        .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
                                )
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    DuoPostureBadge(postureStore: postureStore)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(DuoTheme.surface.opacity(0.96).ignoresSafeArea(edges: [.top, .horizontal]))
                .overlay(alignment: .bottom) {
                    Divider().overlay(DuoTheme.stroke).ignoresSafeArea(edges: .horizontal)
                }

                Spacer(minLength: 12)

                // Bottom Settings Sheet (bounded & scrollable on short landscape viewports)
                let controlsCard = VStack(alignment: .leading, spacing: isShortViewport ? 10 : 16) {
                    if let ch = chapter, !ch.paragraphs.isEmpty {
                        narrationControls(ch)
                    }
                    // Chapter Prev / Next
                    HStack(spacing: 12) {
                        Button {
                            showMenu = false
                            turnChapter(-1, atEnd: false)
                        } label: {
                            Label("上一章", systemImage: "chevron.backward")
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
                    VStack(alignment: .leading, spacing: isShortViewport ? 4 : 6) {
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
                    VStack(alignment: .leading, spacing: isShortViewport ? 4 : 6) {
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
                            .lineLimit(1)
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
                            .lineLimit(1)
                            .frame(width: 48, alignment: .leading)

                        paperThemeButton(title: "夜间暖纸", dark: true)
                        paperThemeButton(title: "日间米黄", dark: false)
                    }

                    // Reading Layout Mode (Paginated Book Spread / Single Page vs Continuous Multi-Chapter Scroll)
                    HStack(spacing: 10) {
                        Text("排版")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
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
                .padding(isShortViewport ? 12 : 18)

                ViewThatFits(in: .vertical) {
                    controlsCard
                    ScrollView(.vertical, showsIndicators: true) {
                        controlsCard
                    }
                }
                .frame(maxWidth: isSpreadMode ? 540 : .infinity)
                .frame(maxHeight: maxSheetHeight)
                .background(
                    RoundedRectangle(cornerRadius: isSpreadMode ? 20 : 18, style: .continuous)
                        .fill(DuoTheme.surface.opacity(0.97))
                        .overlay(
                            RoundedRectangle(cornerRadius: isSpreadMode ? 20 : 18, style: .continuous)
                                .stroke(DuoTheme.stroke, lineWidth: 1)
                        )
                )
                .clipShape(RoundedRectangle(cornerRadius: isSpreadMode ? 20 : 18, style: .continuous))
                .padding(.horizontal, isSpreadMode ? 24 : 10)
                .padding(.bottom, isShortViewport ? 8 : 14)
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
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            Button {
                closeReader()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                    Text("返回")
                        .lineLimit(1)
                }
            }
            .buttonStyle(paperPillStyle(active: false))
            .fixedSize(horizontal: true, vertical: false)
            .padding(.leading, 16)
            .padding(.top, 12)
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
                onOpenLogin: onOpenLogin.map { cb in { cb(book.source) } },
                onOpenSettings: onOpenSettings
            )
            Button("返回") {
                closeReader()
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
            Color.black.opacity(0.55)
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
                    onOpenLogin: onOpenLogin.map { cb in { cb(book.source) } },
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

    private func closeReader() {
        guard !isClosing else { return }
        isClosing = true
        loadGeneration &+= 1
        // 先同步捕获本地进度，退出不等待远端保存，也不在消失时重复提交。
        flushSaveProgress()
        progressWriter = nil
        onClose()
    }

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

        // If the bridged right page was already the entire 1-page next chapter:
        // - Final chapter: stay on the bridge spread and toast instead of shifting Page 0 to Left.
        // - Non-final chapter: load `next.nextId` directly without flashing Page 0 onto Left.
        if startAtPage >= adoptedPages.count {
            if next.nextId.isEmpty {
                onToast?("已经是最后一章了")
                return
            }
            let targetId = next.nextId
            if isLoading && pendingTargetItemId == targetId {
                return
            }
            chapterTurnTask?.cancel()
            chapterTurnTask = Task {
                await loadChapter(itemId: targetId, atEnd: false)
            }
            return
        }

        chapterTurnTask?.cancel()
        chapterTurnTask = nil
        cancelCurrentPagination()
        nextPaginationTask?.cancel()
        nextPaginationTask = nil
        nextPaginationGeneration &+= 1
        isPaginatingNext = false
        cancelScrollAppend()
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchGeneration &+= 1
        isPrefetchingNext = false
        prefetchingItemId = ""

        prefetchedNext = nil
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""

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

    private func turnChapter(_ delta: Int, atEnd: Bool, from baseChapter: ReadChapter? = nil) {
        guard let ch = baseChapter ?? chapter else { return }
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

    private func geometrySignature(size: CGSize, originInRoot: CGPoint) -> GeometrySignature {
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
        return GeometrySignature(
            width: Int(size.width),
            height: Int(size.height),
            isSpreadMode: isSpreadMode,
            usesTabletopLayout: usesTabletopLayout,
            creaseKey: creaseKey,
            chapterItemId: chapter?.itemId ?? "",
            chapterAppliedGeneration: chapterAppliedGeneration
        )
    }

    private func fullLayoutSignature(size: CGSize, originInRoot: CGPoint) -> String {
        "\(geometrySignature(size: size, originInRoot: originInRoot).stringValue)|\(typographySignature)"
    }

    private func effectiveScrollRatio() -> CGFloat {
        if scrollBox.progressRatio > 0.001 {
            return min(1, max(0, scrollBox.progressRatio))
        }
        let totalParagraphs = max(1, (chapter?.paragraphs.count ?? 1) - 1)
        return min(1, max(0, CGFloat(currentParagraph) / CGFloat(totalParagraphs)))
    }

    private func syncPageIndexFromScrollAndRepaginate(viewportSize: CGSize, originInRoot: CGPoint) {
        ensurePrefetchedNextMatchesCurrentChapter()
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
            scheduleNextChapterPaginationIfNeeded()
        } else {
            pendingScrollRatioForPageSync = ratio
            lastLayoutSignature = ""
            schedulePagination(viewportSize: viewportSize, originInRoot: originInRoot, debounceNanoseconds: 0)
        }
    }

    private func ensurePrefetchedNextMatchesCurrentChapter() {
        guard let currentCh = chapter else { return }
        if currentCh.nextId.isEmpty {
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetchGeneration &+= 1
            isPrefetchingNext = false
            prefetchingItemId = ""
            prefetchedNext = nil
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            nextPaginationGeneration &+= 1
            isPaginatingNext = false
            nextPages = []
            nextPagesChapterId = ""
            nextPagesLayoutSignature = ""
            return
        }

        if prefetchedNext?.itemId == currentCh.nextId {
            if !isContinuousScrollActive {
                scheduleNextChapterPaginationIfNeeded()
            }
            return
        }

        // In continuous scroll mode, keep `prefetchedNext` aligned with `scrollChapters.last`
        // unless `currentCh.nextId` is already loaded in `scrollChapters`, avoiding redundant
        // network prefetches while scrolling back and forth across already-loaded chapters.
        if let loadedNext = scrollChapters.first(where: { $0.itemId == currentCh.nextId }) {
            prefetchTask?.cancel()
            prefetchTask = nil
            prefetchGeneration &+= 1
            isPrefetchingNext = false
            prefetchingItemId = ""
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            nextPaginationGeneration &+= 1
            isPaginatingNext = false
            nextPages = []
            nextPagesChapterId = ""
            nextPagesLayoutSignature = ""
            prefetchedNext = loadedNext
            if !isContinuousScrollActive {
                scheduleNextChapterPaginationIfNeeded()
            }
            return
        }

        if isPrefetchingNext && prefetchingItemId == currentCh.nextId {
            return
        }

        nextPaginationTask?.cancel()
        nextPaginationTask = nil
        nextPaginationGeneration &+= 1
        isPaginatingNext = false
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""
        prefetchedNext = nil
        startPrefetchNextChapter(for: currentCh, generation: loadGeneration)
    }

    private func cancelCurrentPagination() {
        paginationTask?.cancel()
        paginationTask = nil
        paginationGeneration &+= 1
        inFlightPaginationSignature = ""
        inFlightPaginationDebounce = 0
    }

    private func schedulePagination(
        viewportSize: CGSize,
        originInRoot: CGPoint,
        debounceNanoseconds: UInt64
    ) {
        // Skip pagination completely in continuous scroll mode.
        if isContinuousScrollActive {
            cancelCurrentPagination()
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            nextPaginationGeneration &+= 1
            isPaginatingNext = false
            return
        }

        guard let chapter, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let sig = fullLayoutSignature(size: viewportSize, originInRoot: originInRoot)
        // 字号或尺寸快速调回原值时，必须先取代仍在计算的中间布局。
        if sig == lastLayoutSignature && pagesReadyForCurrentChapter {
            if paginationTask != nil { cancelCurrentPagination() }
            scheduleNextChapterPaginationIfNeeded()
            return
        }
        if paginationTask != nil,
           inFlightPaginationSignature == sig,
           debounceNanoseconds >= inFlightPaginationDebounce {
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
        let availableHeight = max(60, effectiveHeight - 66)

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
            let inset = singleColumnHorizontalInset(for: viewportSize.width)
            columnWidth = max(120, viewportSize.width - inset * 2)
        }

        let colKey = "\(Int(columnWidth))x\(Int(availableHeight))|\(typographySignature)"
        let colKeyChanged = (colKey != lastColumnLayoutKey)

        // If `chapter` was just promoted with pre-paginated slices matching the current geometry, keep them immediately!
        if !colKeyChanged && pagesChapterId == chapter.itemId && !pages.isEmpty && lastLayoutSignature.isEmpty && !pendingJumpToEnd && pendingScrollRatioForPageSync == nil {
            if paginationTask != nil { cancelCurrentPagination() }
            lastLayoutSignature = sig
            scheduleNextChapterPaginationIfNeeded()
            return
        }

        let chapterSnapshot = chapter
        let prefsSnapshot = preferences
        let spreadModeSnapshot = isSpreadMode

        paginationTask?.cancel()
        paginationGeneration &+= 1
        let gen = paginationGeneration
        let cancellationFlag = PaginationCancellationFlag()
        inFlightPaginationSignature = sig
        inFlightPaginationDebounce = debounceNanoseconds

        paginationTask = Task {
            defer {
                if gen == paginationGeneration {
                    paginationTask = nil
                    inFlightPaginationSignature = ""
                    inFlightPaginationDebounce = 0
                }
            }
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

            // 只提交实际生效的布局，取消的分页不能改变下一章使用的列宽和高度。
            lastColumnWidth = columnWidth
            lastAvailableHeight = availableHeight
            lastColumnLayoutKey = colKey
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
              pagesReadyForCurrentChapter,
              inFlightPaginationSignature.isEmpty || inFlightPaginationSignature == lastLayoutSignature,
              let currentCh = chapter,
              !currentCh.nextId.isEmpty,
              let next = prefetchedNext,
              next.itemId == currentCh.nextId,
              !next.locked,
              !next.paragraphs.isEmpty,
              lastColumnWidth > 0,
              lastAvailableHeight > 0
        else {
            nextPaginationTask?.cancel()
            nextPaginationTask = nil
            nextPaginationGeneration &+= 1
            isPaginatingNext = false
            return
        }

        let colKey = lastColumnLayoutKey
        if nextPagesChapterId == next.itemId && nextPagesLayoutSignature == colKey && !nextPages.isEmpty {
            isPaginatingNext = false
            return
        }

        let width = lastColumnWidth
        let height = lastAvailableHeight
        let prefsSnapshot = preferences
        nextPaginationTask?.cancel()
        nextPaginationGeneration &+= 1
        let gen = nextPaginationGeneration
        let cancellationFlag = PaginationCancellationFlag()
        isPaginatingNext = true

        nextPaginationTask = Task {
            defer {
                if gen == nextPaginationGeneration {
                    isPaginatingNext = false
                }
            }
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

    private func fetchChapter(bookId: String, itemId: String) async throws -> ReadChapter {
        let result = try await client.readChapter(mode: book.source, bookId: bookId, itemId: itemId)
        if book.source == .weread,
           result.bookId != book.id || result.itemId.isEmpty || (!itemId.isEmpty && result.itemId != itemId) {
            throw CoreAPIError(status: 409, detail: ErrorDetail(message: "返回的章节与请求不符，请重试或从目录重新选择", action: .retry))
        }
        return result
    }

    private func openingChapter(itemId: String) async throws -> ReadChapter {
        guard itemId.isEmpty, let bookmark = pendingWeReadBookmark else {
            return try await fetchChapter(bookId: book.id, itemId: itemId)
        }
        let remote = try? await fetchChapter(bookId: book.id, itemId: "")
        try Task.checkCancellation()
        if let remote, !bookmark.shouldRestore(over: remote) || remote.itemId == bookmark.progress.itemId {
            return remote
        }
        do {
            return try await fetchChapter(bookId: book.id, itemId: bookmark.progress.itemId)
        } catch {
            try Task.checkCancellation()
            // 旧书签指向已下架的章节时，仍可从服务端记录继续。
            if let remote, remote.progressAt > 0 { return remote }
            throw error
        }
    }

    private func loadChapter(itemId: String, atEnd: Bool) async {
        guard !Task.isCancelled, !isClosing else { return }
        // 保存进度会挂起，先登记请求顺序，防止早先的重试覆盖后选章节。
        loadGeneration &+= 1
        let gen = loadGeneration
        pendingTargetItemId = itemId
        pendingTargetAtEnd = atEnd
        isLoading = true
        error = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchGeneration &+= 1
        isPrefetchingNext = false
        prefetchingItemId = ""
        nextPaginationTask?.cancel()
        nextPaginationTask = nil
        nextPaginationGeneration &+= 1
        isPaginatingNext = false
        cancelScrollAppend()

        if let existing = chapter, !itemId.isEmpty, existing.itemId != itemId {
            await flushSaveProgress()?.value
        }
        guard !Task.isCancelled, gen == loadGeneration, !isClosing else { return }

        if !itemId.isEmpty, let cached = prefetchedNext, cached.itemId == itemId {
            prefetchedNext = nil
            await applyLoadedChapter(cached, atEnd: atEnd, generation: gen)
            return
        }

        do {
            let fetched = try await openingChapter(itemId: itemId)
            guard gen == loadGeneration, !Task.isCancelled else { return }
            await applyLoadedChapter(fetched, atEnd: atEnd, generation: gen)
        } catch {
            guard gen == loadGeneration, !Task.isCancelled else { return }
            self.error = browseErrorDetail(from: error)
            self.isLoading = false
        }
    }

    private func applyLoadedChapter(_ loaded: ReadChapter, atEnd: Bool, generation: Int) async {
        // 换章成功后才停止当前排版，加载失败时旧章节仍可正常阅读。
        cancelCurrentPagination()
        // Clear previous chapter's pages BEFORE switching chapter so stale pages never flash
        // and taps never write old paragraph indices onto the newly loaded chapter.
        pages = []
        pagesChapterId = ""
        lastLayoutSignature = ""
        prefetchedNext = nil
        nextPages = []
        nextPagesChapterId = ""
        nextPagesLayoutSignature = ""
        isPrefetchingNext = false
        prefetchingItemId = ""
        isPaginatingNext = false
        // 换章等待期间旧列表仍可能触底，替换列表时再次作废旧的追加请求。
        cancelScrollAppend()
        chapter = loaded
        scrollChapters = [loaded]
        chapterAppliedGeneration &+= 1
        isLoading = false
        error = nil
        pendingTargetAtEnd = false
        pendingJumpToEnd = atEnd
        pendingScrollRatioForPageSync = nil
        scrollBox.progressRatio = 0
        currentParagraph = atEnd ? max(0, loaded.paragraphs.count - 1) : max(0, loaded.paragraph)
        currentParagraphCharOffset = 0
        if book.source == .weread {
            // 默认打开时先恢复位置，用户实际翻页后再写进度，避免覆盖另一台设备的新记录。
            unconfirmedWeReadStart = pendingTargetItemId.isEmpty
            scrollBox.userScrolled = false
            if !atEnd, pendingTargetItemId.isEmpty, let bookmark = pendingWeReadBookmark,
               bookmark.shouldRestore(over: loaded), let position = bookmark.position(in: loaded) {
                currentParagraph = position.paragraph
                currentParagraphCharOffset = position.offset
            }
            if !loaded.locked { pendingWeReadBookmark = nil }
        }
        pendingTargetItemId = loaded.itemId
        currentPageIndex = 0

        await flushSaveProgress()?.value
        guard generation == loadGeneration, !Task.isCancelled else { return }
        startPrefetchNextChapter(for: loaded, generation: generation)
    }

    private func startPrefetchNextChapter(for loaded: ReadChapter, generation: Int) {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchGeneration &+= 1
        let pGen = prefetchGeneration
        guard !loaded.nextId.isEmpty else {
            isPrefetchingNext = false
            prefetchingItemId = ""
            return
        }
        let nextId = loaded.nextId
        let bookId = loaded.bookId.isEmpty ? book.id : loaded.bookId
        isPrefetchingNext = true
        prefetchingItemId = nextId
        prefetchTask = Task {
            defer {
                if pGen == prefetchGeneration {
                    isPrefetchingNext = false
                    prefetchingItemId = ""
                }
            }
            guard !Task.isCancelled else { return }
            if let nextChapter = try? await fetchChapter(bookId: bookId, itemId: nextId),
               !Task.isCancelled,
               pGen == prefetchGeneration,
               generation == loadGeneration
            {
                prefetchedNext = nextChapter
                scheduleNextChapterPaginationIfNeeded()
            }
        }
    }

    private func cancelScrollAppend() {
        scrollAppendTask?.cancel()
        scrollAppendTask = nil
        scrollAppendGeneration &+= 1
        isAppendingScrollChapter = false
        scrollAppendError = nil
    }

    private func appendNextScrollChapterIfNeeded() {
        guard isContinuousScrollActive,
              !isLoading, !isClosing,
              !isAppendingScrollChapter,
              scrollAppendError == nil,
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
        scrollAppendError = nil
        let bookId = lastCh.bookId.isEmpty ? book.id : lastCh.bookId
        scrollAppendTask?.cancel()
        scrollAppendGeneration &+= 1
        let request = ReaderScrollAppendRequest(generation: scrollAppendGeneration, targetId: targetId)
        scrollAppendTask = Task {
            defer {
                if request.generation == scrollAppendGeneration && gen == loadGeneration {
                    isAppendingScrollChapter = false
                }
            }
            do {
                let fetched = try await fetchChapter(bookId: bookId, itemId: targetId)
                guard !Task.isCancelled, gen == loadGeneration,
                      request.isCurrent(generation: scrollAppendGeneration, nextId: scrollChapters.last?.nextId) else { return }
                guard fetched.itemId == targetId else {
                    scrollAppendError = "返回的章节与请求不符，请重试"
                    return
                }
                if !scrollChapters.contains(where: { $0.itemId == fetched.itemId }) {
                    scrollChapters.append(fetched)
                    startPrefetchNextChapter(for: fetched, generation: gen)
                }
            } catch {
                guard !Task.isCancelled, gen == loadGeneration,
                      request.isCurrent(generation: scrollAppendGeneration, nextId: scrollChapters.last?.nextId) else { return }
                scrollAppendError = browseErrorDetail(from: error).message
            }
        }
    }

    private func captureProgress() -> ReadProgress? {
        guard let ch = chapter, !ch.locked else { return nil }
        if book.source == .weread {
            guard let bookmark = WeReadBookmark.capture(
                bookId: book.id, chapter: ch, paragraph: currentParagraph,
                charOffset: currentParagraphCharOffset, confirmed: !unconfirmedWeReadStart
            ) else { return nil }
            weReadStore?.save(bookmark)
            return bookmark.progress
        }
        return ReadProgress(
            bookId: ch.bookId.isEmpty ? book.id : ch.bookId,
            itemId: ch.itemId,
            paragraph: currentParagraph
        )
    }

    private func scheduleDebouncedSave() {
        guard !isClosing, let progressWriter else { return }
        saveDebounceTask?.cancel()
        if unconfirmedWeReadStart { unconfirmedWeReadStart = false }
        guard let progress = captureProgress() else { return }
        saveDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            progressWriter.submit(progress)
        }
    }

    @discardableResult
    private func flushSaveProgress() -> Task<Void, Never>? {
        saveDebounceTask?.cancel()
        saveDebounceTask = nil
        guard let progressWriter else { return nil }
        if let progress = captureProgress() { progressWriter.submit(progress) }
        return progressWriter.task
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
