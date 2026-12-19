import SwiftUI
import UIKit
import XCTest
@testable import DuoFlow

final class DuoPostureTests: XCTestCase {
    func testIPhoneDuoCoverDisplayResolvesFolded() {
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .closed,
            hingeAngleRadians: 0,
            containerSize: CGSize(width: 466, height: 678),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(m.posture, .folded)
        XCTAssertFalse(m.supportsSideBySide)
        XCTAssertFalse(m.supportsBookSpread)
        XCTAssertFalse(m.isUnfoldedPortrait)
        XCTAssertFalse(m.isTabletop)
        XCTAssertEqual(m.gridColumns(forAspect: "2:3"), 2)
    }

    func testIPhoneDuoUnfoldedLandscapeResolvesSideBySideAndBookSpread() throws {
        let crease = DuoCreaseRegion(frame: CGRect(x: 470, y: 0, width: 11, height: 669), isHorizontal: false, isActive: true)
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: crease
        )
        XCTAssertEqual(m.posture, .unfolded)
        XCTAssertFalse(m.isUnfoldedPortrait)
        XCTAssertFalse(m.hasHorizontalCrease)
        XCTAssertTrue(m.supportsSideBySide)
        XCTAssertTrue(m.supportsBookSpread)
        XCTAssertGreaterThanOrEqual(m.gridColumns(forAspect: "2:3"), 4)

        let split = DuoSplitGeometry.resolve(
            metrics: m,
            containerSize: CGSize(width: 951, height: 669),
            originInRoot: .zero,
            splitRatio: 0.52
        )
        XCTAssertEqual(split.mode, .sideBySide)
        XCTAssertTrue(split.usesPhysicalCrease)
        XCTAssertLessThanOrEqual(split.primaryFrame.maxX, crease.frame.minX + 1)
        let secondaryFrame = try XCTUnwrap(split.secondaryFrame)
        XCTAssertGreaterThanOrEqual(secondaryFrame.minX, crease.frame.maxX - 1)
    }

    func testIPhoneDuoLandscapePartiallyOpenWithoutDivisionResolvesUnfoldedNotTabletop() {
        // On iPhone Duo, 951×669 landscape has a vertical hinge (book posture), NOT a horizontal tabletop hinge.
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: .pi / 2,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: nil
        )
        XCTAssertEqual(m.posture, .unfolded)
        XCTAssertFalse(m.isTabletop)
        XCTAssertFalse(m.hasHorizontalCrease)
        XCTAssertFalse(m.isUnfoldedPortrait)
        XCTAssertTrue(m.supportsSideBySide)
        XCTAssertTrue(m.supportsBookSpread)
    }

    func testIPhoneDuoPortraitPartiallyOpenWithoutDivisionResolvesTabletop() {
        // On iPhone Duo, 669×951 portrait has a horizontal hinge, so partiallyOpen activates tabletop mode.
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: .pi / 2,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(m.posture, .tabletop)
        XCTAssertTrue(m.isTabletop)
        XCTAssertTrue(m.hasHorizontalCrease)
        XCTAssertFalse(m.supportsSideBySide)
        XCTAssertFalse(m.supportsBookSpread)
    }

    func testIPhoneDuoUnfoldedPortraitDisablesSideBySideAndBookSpread() {
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(m.posture, .unfolded)
        XCTAssertTrue(m.isUnfoldedPortrait)
        XCTAssertTrue(m.hasHorizontalCrease)
        XCTAssertFalse(m.supportsSideBySide)
        XCTAssertFalse(m.supportsBookSpread)
    }

    func testStandardIPhoneLandscapeUnknownHingeResolvesFolded() {
        // iPhone 15/16 Pro landscape (852×393, compact width) -> folded.
        let compactPhone = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 852, height: 393),
            isRegularWidth: false,
            isRegularHeight: false,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(compactPhone.posture, .folded)
        XCTAssertFalse(compactPhone.supportsSideBySide)
        XCTAssertFalse(compactPhone.supportsBookSpread)

        // iPhone Pro Max landscape (932×430, regular width size class) -> STILL folded because short edge < 550 pt.
        let maxPhone = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 932, height: 430),
            isRegularWidth: true,
            isRegularHeight: false,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(maxPhone.posture, .folded)
        XCTAssertFalse(maxPhone.supportsSideBySide)
        XCTAssertFalse(maxPhone.supportsBookSpread)
    }

    func testIPhoneDuoHalfFoldedHorizontalCreaseResolvesTabletop() {
        let crease = DuoCreaseRegion(frame: CGRect(x: 0, y: 330, width: 951, height: 10), isHorizontal: true, isActive: true)
        let m = DuoLayoutMetrics.resolve(
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: .pi / 2,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: false,
            verticalBarEdge: .unspecified,
            divisionRegion: crease
        )
        XCTAssertEqual(m.posture, .tabletop)
        XCTAssertTrue(m.isTabletop)
    }

    func testSplitGeometryHonorsAsymmetricSidebarRatiosAndNeverCrushesSecondaryPane() throws {
        let crease = DuoCreaseRegion(frame: CGRect(x: 475, y: 0, width: 10, height: 669), isHorizontal: false, isActive: true)
        let metrics = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: crease
        )
        let contentSize = CGSize(width: 862, height: 669)

        // Settings sidebar ratio (0.34) — both direct and rail-offset root origin, even with respectsCrease: true.
        for origin in [CGPoint.zero, CGPoint(x: 89, y: 0)] {
            let settingsSplit = DuoSplitGeometry.resolve(
                metrics: metrics,
                containerSize: contentSize,
                originInRoot: origin,
                splitRatio: 0.34,
                respectsCrease: true
            )
            XCTAssertEqual(settingsSplit.mode, .sideBySide)
            XCTAssertFalse(settingsSplit.usesPhysicalCrease)
            let secondary = try XCTUnwrap(settingsSplit.secondaryFrame)
            XCTAssertGreaterThanOrEqual(secondary.width, 320)
            XCTAssertEqual(settingsSplit.primaryFrame.width / (contentSize.width - 1), 0.34, accuracy: 0.02)
            XCTAssertEqual(
                settingsSplit.primaryFrame.width + (settingsSplit.dividerFrame?.width ?? 0) + secondary.width,
                contentSize.width,
                accuracy: 0.5
            )
        }

        // Live groups sidebar ratio (0.28) — honors narrower sidebar and leaves generous secondary pane.
        for origin in [CGPoint.zero, CGPoint(x: 89, y: 0)] {
            let liveSplit = DuoSplitGeometry.resolve(
                metrics: metrics,
                containerSize: contentSize,
                originInRoot: origin,
                splitRatio: 0.28,
                respectsCrease: true
            )
            XCTAssertEqual(liveSplit.mode, .sideBySide)
            XCTAssertFalse(liveSplit.usesPhysicalCrease)
            let secondary = try XCTUnwrap(liveSplit.secondaryFrame)
            XCTAssertGreaterThanOrEqual(secondary.width, 320)
            XCTAssertEqual(liveSplit.primaryFrame.width / (contentSize.width - 1), 0.28, accuracy: 0.02)
            XCTAssertEqual(
                liveSplit.primaryFrame.width + (liveSplit.dividerFrame?.width ?? 0) + secondary.width,
                contentSize.width,
                accuracy: 0.5
            )
        }
    }

    func testSplitGeometryUnfoldedPortraitWithHorizontalCreaseStacksVertically() throws {
        let horizontalCrease = DuoCreaseRegion(frame: CGRect(x: 0, y: 470, width: 669, height: 11), isHorizontal: true, isActive: true)
        let metrics = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: horizontalCrease
        )
        XCTAssertTrue(metrics.isUnfoldedPortrait)
        XCTAssertFalse(metrics.supportsSideBySide)

        let split = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: CGSize(width: 669, height: 951),
            originInRoot: .zero,
            splitRatio: 0.52,
            respectsCrease: true
        )
        XCTAssertEqual(split.mode, .stackedVertical)
        XCTAssertTrue(split.isHorizontalDivider)
        XCTAssertTrue(split.usesPhysicalCrease)
        XCTAssertEqual(split.primaryFrame.width, 669, accuracy: 0.5)
        XCTAssertLessThanOrEqual(split.primaryFrame.maxY, horizontalCrease.frame.minY + 1)

        let divider = try XCTUnwrap(split.dividerFrame)
        let secondary = try XCTUnwrap(split.secondaryFrame)
        XCTAssertEqual(secondary.width, 669, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(secondary.minY, horizontalCrease.frame.maxY - 1)
        XCTAssertEqual(
            split.primaryFrame.height + divider.height + secondary.height,
            951,
            accuracy: 0.5
        )
    }

    func testReaderSpreadGeometryZeroOverflowForNarrowAndSeamlessCreases() {
        let containerSize = CGSize(width: 951, height: 669)
        let prefs = ReaderPreferences()

        // Narrow 8pt physical crease -> padded cleanly to spine minimum with exact width conservation.
        let narrowCrease = DuoCreaseRegion(frame: CGRect(x: 471, y: 0, width: 8, height: 669), isHorizontal: false, isActive: true)
        let narrowSpread = ReaderSpreadGeometry.resolve(
            containerSize: containerSize,
            originInRoot: .zero,
            divisionRegion: narrowCrease,
            preferences: prefs
        )
        XCTAssertEqual(
            narrowSpread.leftPaneWidth + narrowSpread.creaseWidth + narrowSpread.rightPaneWidth,
            containerSize.width,
            accuracy: 0.001
        )
        XCTAssertGreaterThanOrEqual(narrowSpread.creaseWidth, 16)
        XCTAssertGreaterThan(narrowSpread.columnTextWidth, 100)

        // Seamless 0pt crease -> still sums exactly to containerSize.width with zero overflow.
        let seamlessCrease = DuoCreaseRegion(frame: CGRect(x: 475, y: 0, width: 0, height: 669), isHorizontal: false, isActive: true)
        let seamlessSpread = ReaderSpreadGeometry.resolve(
            containerSize: containerSize,
            originInRoot: .zero,
            divisionRegion: seamlessCrease,
            preferences: prefs
        )
        XCTAssertEqual(
            seamlessSpread.leftPaneWidth + seamlessSpread.creaseWidth + seamlessSpread.rightPaneWidth,
            containerSize.width,
            accuracy: 0.001
        )
        XCTAssertGreaterThanOrEqual(seamlessSpread.creaseWidth, 16)
        XCTAssertGreaterThan(seamlessSpread.columnTextWidth, 100)

        // Nil crease fallback also conserves width exactly.
        let fallbackSpread = ReaderSpreadGeometry.resolve(
            containerSize: containerSize,
            originInRoot: .zero,
            divisionRegion: nil,
            preferences: prefs
        )
        XCTAssertEqual(
            fallbackSpread.leftPaneWidth + fallbackSpread.creaseWidth + fallbackSpread.rightPaneWidth,
            containerSize.width,
            accuracy: 0.001
        )
    }

    func testLiveGridSizesAndRoomLimit() throws {
        let live = (0..<7).map { MediaCard(source: .live, id: "r\($0)", isLive: true) }
        let offline = MediaCard(source: .live, id: "offline", isLive: true, extra: ["state": .string("offline")])
        let queue = [offline, live[1]] + live
        let rooms = LiveGridLayout.liveRooms(in: queue, excluding: "r0")
        XCTAssertEqual(rooms.map(\.id), ["r1", "r2", "r3", "r4"])
        for size in [CGSize(width: 640, height: 360), CGSize(width: 375, height: 812)] {
            for layout in LiveGridLayout.allCases {
                for count in 1...5 {
                    let frames = layout.frames(size: size, roomCount: count)
                    let limit = layout == .single ? 1 : (layout == .split ? 3 : 4)
                    XCTAssertEqual(frames.count, min(count, limit))
                    let area = frames.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
                    XCTAssertEqual(area, size.width * size.height, accuracy: 0.01)
                    for (index, frame) in frames.enumerated() {
                        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame))
                        for other in frames.dropFirst(index + 1) {
                            XCTAssertTrue(frame.intersection(other).isEmpty)
                        }
                    }
                }
            }
        }
        let encoder = JSONEncoder()
        let main = PlayRequest(source: .live, id: "a")
        let preview = PlayRequest(source: .live, id: "b", keepLive: true)
        let primaryBody = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(main)) as? [String: Any])
        let previewBody = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(preview)) as? [String: Any])
        XCTAssertNil(primaryBody["keepLive"])
        XCTAssertEqual(previewBody["keepLive"] as? Bool, true)
    }

    func testReaderIllustrationsKeepOriginalParagraphNumbers() throws {
        let data = Data(#"""
        {"bookId":"b","itemId":"ch","paragraphs":["开头","","","结尾"],"images":[
            {"index":1,"url":"a","ratio":2.0},{"index":1,"url":"重复"},
            {"index":2,"url":"b"},{"index":3,"url":"正文"},{"index":7,"url":"越界"}]}
        """#.utf8)
        let chapter = try JSONDecoder().decode(ReadChapter.self, from: data)
        XCTAssertEqual(chapter.images.map(\.index), [1, 2])
        let pages = BookSpreadPaginator.paginate(
            chapter: chapter, columnWidth: 300, columnHeight: 404, preferences: ReaderPreferences()
        )
        for image in chapter.images {
            let page = BookSpreadPaginator.pageIndex(forParagraph: image.index, in: pages)
            XCTAssertTrue(pages[page].blocks.contains(.image(image, height: 400)))
        }
    }

    func testBookSpreadPaginatorNoOrphanNextButtonAndEndOfBookMarker() throws {
        let sampleParagraphs = (1...24).map { idx in
            "第\(idx)段：这是一段用于校验中文分页排版密度的正文测试段落，确保每一页都能充分利用底部空间而不会产生大段空白或孤立按钮页。"
        }
        let withNextJSON: [String: Any] = [
            "bookId": "b1",
            "bookTitle": "测试书",
            "itemId": "ch1",
            "title": "第1章 开始",
            "index": 0,
            "total": 10,
            "prevId": "",
            "nextId": "ch2",
            "paragraphs": sampleParagraphs,
            "paragraph": 0,
            "locked": false,
            "notice": "",
        ]
        let withNextData = try JSONSerialization.data(withJSONObject: withNextJSON)
        let withNextChapter = try JSONDecoder().decode(ReadChapter.self, from: withNextData)
        let prefs = ReaderPreferences(fontSize: 19, lineSpacing: 10, marginPreset: 1, darkPaper: true)

        let pagesWithNext = BookSpreadPaginator.paginate(
            chapter: withNextChapter,
            columnWidth: 410,
            columnHeight: 603,
            preferences: prefs
        )
        XCTAssertGreaterThanOrEqual(pagesWithNext.count, 2)
        // Must NOT emit a bulky chapterEnd button block when nextId exists so next chapter bridges cleanly.
        let hasAnyChapterEnd = pagesWithNext.contains { slice in
            slice.blocks.contains { if case .chapterEnd = $0 { return true }; return false }
        }
        XCTAssertFalse(hasAnyChapterEnd)

        var finalJSON = withNextJSON
        finalJSON["nextId"] = ""
        let finalData = try JSONSerialization.data(withJSONObject: finalJSON)
        let finalChapter = try JSONDecoder().decode(ReadChapter.self, from: finalData)
        let finalPages = BookSpreadPaginator.paginate(
            chapter: finalChapter,
            columnWidth: 410,
            columnHeight: 603,
            preferences: prefs
        )
        XCTAssertTrue(
            finalPages.last?.blocks.contains(.chapterEnd(hasNext: false)) == true,
            "Final chapter without nextId should display end-of-book marker"
        )
    }

    func testGridColumnsRespectsSafeAreaInsetsViaContentSize() {
        let fullWidth = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets()
        )
        let insetWidth = DuoLayoutMetrics.resolve(
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 0, leading: 100, bottom: 0, trailing: 100)
        )

        XCTAssertEqual(fullWidth.contentSize.width, 951, accuracy: 0.5)
        XCTAssertEqual(insetWidth.contentSize.width, 751, accuracy: 0.5)
        XCTAssertEqual(fullWidth.gridColumns(forAspect: "2:3"), 5)
        XCTAssertEqual(insetWidth.gridColumns(forAspect: "2:3"), 4)
        XCTAssertLessThan(insetWidth.gridColumns(forAspect: "2:3"), fullWidth.gridColumns(forAspect: "2:3"))
        XCTAssertLessThan(insetWidth.gridColumns(forAspect: "16:9"), fullWidth.gridColumns(forAspect: "16:9"))
    }

    @MainActor
    func testSimulatedUnfoldedOnCompactWidthEnablesSideBySideAndSpread() {
        let store = DuoPostureStore(
            initial: DuoLayoutMetrics(
                posture: .folded,
                containerSize: CGSize(width: 390, height: 844),
                isRegularWidth: false,
                isRegularHeight: true
            )
        )
        XCTAssertFalse(store.effectiveMetrics.supportsSideBySide)
        store.simulatedPostureOverride = .unfolded
        XCTAssertTrue(store.effectiveMetrics.supportsSideBySide)
        XCTAssertTrue(store.effectiveMetrics.supportsBookSpread)
    }

    func testModeGroupMemoryRoundTrip() {
        var mem = ModeGroupMemory()
        mem = mem.remembering(.tiktok)
        mem = mem.remembering(.youtube)
        let decoded = ModeGroupMemory.decode(mem.encode())
        XCTAssertEqual(decoded.primaryMode(for: .shortVideo, currentMode: .bili), .tiktok)
        XCTAssertEqual(decoded.primaryMode(for: .videoCommunity, currentMode: .douyin), .youtube)
    }

    func testDuoCreaseRegionResolvePrimaryFiltersInvalidAndInfersOrientation() {
        let bounds = CGSize(width: 951, height: 669)
        let regions: [(frame: CGRect, isActive: Bool)] = [
            (CGRect(x: 0, y: 330, width: 951, height: 12), false), // inactive -> ignored
            (CGRect.null, true),
            (CGRect.infinite, true),
            (CGRect(x: 470, y: 0, width: 11, height: 669), true), // vertical crease
            (CGRect(x: 100, y: 100, width: 10, height: 20), true), // smaller secondary region
        ]
        let resolved = DuoCreaseRegion.resolvePrimary(from: regions, in: bounds)
        XCTAssertEqual(resolved?.frame, CGRect(x: 470, y: 0, width: 11, height: 669))
        XCTAssertEqual(resolved?.isHorizontal, false)
        XCTAssertEqual(resolved?.isActive, true)

        let horizontal = DuoCreaseRegion.resolvePrimary(
            from: [(CGRect(x: 0, y: 470, width: 669, height: 11), true)],
            in: CGSize(width: 669, height: 951)
        )
        XCTAssertEqual(horizontal?.isHorizontal, true)
        XCTAssertNil(DuoCreaseRegion.resolvePrimary(from: [], in: bounds))
        XCTAssertNil(DuoCreaseRegion.resolvePrimary(from: regions, in: .zero))
    }

    func testHingeAngleQuantizationAbsorbsSubDegreeSensorJitter() {
        let deg89_7 = CGFloat(89.7) * .pi / 180.0
        let deg90_0 = CGFloat(90.0) * .pi / 180.0
        let deg90_3 = CGFloat(90.3) * .pi / 180.0
        let deg90_7 = CGFloat(90.7) * .pi / 180.0

        let q1 = DuoLayoutMetrics.quantizedHingeAngleRadians(deg89_7)
        let q2 = DuoLayoutMetrics.quantizedHingeAngleRadians(deg90_0)
        let q3 = DuoLayoutMetrics.quantizedHingeAngleRadians(deg90_3)
        let q4 = DuoLayoutMetrics.quantizedHingeAngleRadians(deg90_7)

        XCTAssertEqual(q1, q2)
        XCTAssertEqual(q2, q3)
        XCTAssertNotEqual(q2, q4)

        let m1 = DuoLayoutMetrics.resolve(
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: q1,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        let m2 = DuoLayoutMetrics.resolve(
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: q3,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(m1, m2)

        XCTAssertEqual(DuoLayoutMetrics.quantizedHingeAngleRadians(0), 0)
        XCTAssertEqual(DuoLayoutMetrics.quantizedHingeAngleRadians(.pi), .pi)
        XCTAssertNil(DuoLayoutMetrics.quantizedHingeAngleRadians(nil))
        XCTAssertNil(DuoLayoutMetrics.quantizedHingeAngleRadians(-0.1))
        XCTAssertNil(DuoLayoutMetrics.quantizedHingeAngleRadians(.nan))
        XCTAssertNil(DuoLayoutMetrics.quantizedHingeAngleRadians(.infinity))
    }

    @MainActor
    func testDuoOrientationLockTracksPreferenceMasks() {
        defer { DuoOrientationLock.setPreference(.automatic) }

        DuoOrientationLock.setPreference(.landscape)
        XCTAssertEqual(DuoOrientationLock.supportedInterfaceOrientations, .landscape)

        DuoOrientationLock.setPreference(.portrait)
        XCTAssertEqual(DuoOrientationLock.supportedInterfaceOrientations, .portrait)

        DuoOrientationLock.setPreference(.automatic)
        XCTAssertEqual(DuoOrientationLock.supportedInterfaceOrientations, .allButUpsideDown)
    }

    @MainActor
    func testStandardIPhonesAndIPadReportNonFoldableHardwareAndGridColumns() {
        let sePortrait = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 375, height: 667),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0)
        )
        XCTAssertEqual(sePortrait.posture, .folded)
        XCTAssertFalse(sePortrait.isFoldableHardware)
        XCTAssertEqual(sePortrait.gridColumns(forAspect: "16:9"), 2)
        XCTAssertEqual(sePortrait.gridColumns(forAspect: "2:3"), 2)

        let proPortrait = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 393, height: 852),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
        )
        XCTAssertEqual(proPortrait.posture, .folded)
        XCTAssertFalse(proPortrait.isFoldableHardware)
        XCTAssertEqual(proPortrait.gridColumns(forAspect: "16:9"), 2)

        let proMaxPortrait = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 430, height: 932),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
        )
        XCTAssertFalse(proMaxPortrait.isFoldableHardware)
        XCTAssertEqual(proMaxPortrait.gridColumns(forAspect: "16:9"), 2)

        let proLandscape = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 852, height: 393),
            isRegularWidth: false,
            isRegularHeight: false,
            verticalBarEdge: .unspecified,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59)
        )
        XCTAssertEqual(proLandscape.posture, .folded)
        XCTAssertFalse(proLandscape.isFoldableHardware)
        XCTAssertEqual(proLandscape.gridColumns(forAspect: "16:9"), 3)

        let proMaxLandscape = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 932, height: 430),
            isRegularWidth: true,
            isRegularHeight: false,
            verticalBarEdge: .unspecified,
            divisionRegion: nil,
            safeAreaInsets: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59)
        )
        XCTAssertEqual(proMaxLandscape.posture, .folded)
        XCTAssertFalse(proMaxLandscape.isFoldableHardware)
        XCTAssertEqual(proMaxLandscape.gridColumns(forAspect: "16:9"), 3)

        // Simulated tabletop injects a synthetic division region, yet hardware remains non-foldable.
        let simStore = DuoPostureStore(initial: proPortrait)
        simStore.simulatedPostureOverride = .tabletop
        XCTAssertTrue(simStore.effectiveMetrics.isTabletop)
        XCTAssertTrue(simStore.effectiveMetrics.isSimulatedPosture)
        XCTAssertNotNil(simStore.effectiveMetrics.divisionRegion)
        XCTAssertFalse(simStore.effectiveMetrics.isFoldableHardware)

        // Standard iPad Portrait (768×1024) must NOT be misclassified as isUnfoldedPortrait.
        let iPadPortrait = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 768, height: 1024),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(iPadPortrait.posture, .unfolded)
        XCTAssertFalse(iPadPortrait.isFoldableHardware)
        XCTAssertFalse(iPadPortrait.isUnfoldedPortrait)
        XCTAssertTrue(iPadPortrait.supportsSideBySide)
        XCTAssertTrue(iPadPortrait.supportsBookSpread)

        // Explicit hasHardwareHinge flag marks foldable hardware even while hingeStatus == .unknown,
        // and aligns hasHorizontalCrease with isUnfoldedPortrait on unfolded portrait canvases.
        let hingeOnly = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertTrue(hingeOnly.isFoldableHardware)
        XCTAssertTrue(hingeOnly.isUnfoldedPortrait)
        XCTAssertTrue(hingeOnly.hasHorizontalCrease)
        XCTAssertFalse(hingeOnly.isCompactLandscape)
        XCTAssertTrue(proLandscape.isCompactLandscape)
        XCTAssertFalse(proPortrait.isCompactLandscape)
    }

    func testDuoChromePreferencesStatusBarStylePropagation() {
        var reduced = DuoChromePreferencesKey.defaultValue
        XCTAssertEqual(reduced.statusBarStyle, .lightContent)

        let daytimeReader = DuoChromePreferences(
            prefersHomeIndicatorAutoHidden: true,
            statusBarStyle: .darkContent
        )
        DuoChromePreferencesKey.reduce(value: &reduced) { daytimeReader }
        XCTAssertEqual(reduced.statusBarStyle, .darkContent)
        XCTAssertTrue(reduced.prefersHomeIndicatorAutoHidden)

        // Default preference does not clobber explicit child preference in reduce().
        DuoChromePreferencesKey.reduce(value: &reduced) { .default }
        XCTAssertEqual(reduced.statusBarStyle, .darkContent)
    }

    func testSplitAndSpreadGeometryAlignWithGlobalWindowOrigins() throws {
        let crease = DuoCreaseRegion(frame: CGRect(x: 470, y: 0, width: 11, height: 669), isHorizontal: false, isActive: true)
        let metrics = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: crease
        )

        // Container offset in window .global space by (89, 20) (e.g. beside navigation rail + top inset).
        let origin = CGPoint(x: 89, y: 20)
        let split = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: CGSize(width: 862, height: 649),
            originInRoot: origin,
            splitRatio: 0.52,
            respectsCrease: true
        )
        XCTAssertTrue(split.usesPhysicalCrease)
        XCTAssertLessThanOrEqual(origin.x + split.primaryFrame.maxX, crease.frame.minX + 1)
        let secondary = try XCTUnwrap(split.secondaryFrame)
        XCTAssertGreaterThanOrEqual(origin.x + secondary.minX, crease.frame.maxX - 1)

        // RTL horizontal crease mirroring keeps physical hinge alignment when asymmetrically offset.
        let rtlSplit = DuoSplitGeometry.resolve(
            metrics: metrics,
            containerSize: CGSize(width: 862, height: 649),
            originInRoot: origin,
            splitRatio: 0.52,
            respectsCrease: true,
            layoutDirection: .rightToLeft
        )
        XCTAssertTrue(rtlSplit.usesPhysicalCrease)
        let rtlDivider = try XCTUnwrap(rtlSplit.dividerFrame)
        let physicalDividerMinXInRTL = origin.x + (862 - rtlDivider.maxX)
        XCTAssertEqual(physicalDividerMinXInRTL, crease.frame.minX, accuracy: 1.5)

        // Horizontal tabletop crease with non-zero top safe-area originInRoot.y (e.g. 59pt).
        let hCrease = DuoCreaseRegion(frame: CGRect(x: 0, y: 470, width: 669, height: 11), isHorizontal: true, isActive: true)
        let tabletopMetrics = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: .pi / 2,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: hCrease
        )
        let tabletopOrigin = CGPoint(x: 0, y: 59)
        let tabletopSplit = DuoSplitGeometry.resolve(
            metrics: tabletopMetrics,
            containerSize: CGSize(width: 669, height: 858),
            originInRoot: tabletopOrigin,
            splitRatio: 0.52,
            respectsCrease: true
        )
        XCTAssertEqual(tabletopSplit.mode, .tabletop)
        XCTAssertTrue(tabletopSplit.usesPhysicalCrease)
        XCTAssertLessThanOrEqual(tabletopOrigin.y + tabletopSplit.primaryFrame.maxY, hCrease.frame.minY + 1)
        let tabletopSecondary = try XCTUnwrap(tabletopSplit.secondaryFrame)
        XCTAssertGreaterThanOrEqual(tabletopOrigin.y + tabletopSecondary.minY, hCrease.frame.maxY - 1)

        let spread = ReaderSpreadGeometry.resolve(
            containerSize: CGSize(width: 892, height: 649),
            originInRoot: CGPoint(x: 59, y: 20),
            divisionRegion: crease,
            preferences: ReaderPreferences()
        )
        XCTAssertEqual(
            spread.leftPaneWidth + spread.creaseWidth + spread.rightPaneWidth,
            892,
            accuracy: 0.001
        )
        XCTAssertEqual(59 + spread.leftPaneWidth + spread.creaseWidth * 0.5, crease.frame.midX, accuracy: 2.0)
    }

    func testDuoOrientationPreferenceCasesLabelsAndEffectiveBaseOrientation() {
        XCTAssertEqual(DuoOrientationPreference.allCases, [.automatic, .portrait, .landscape])
        XCTAssertEqual(DuoOrientationPreference.automatic.id, "automatic")
        XCTAssertEqual(DuoOrientationPreference.portrait.id, "portrait")
        XCTAssertEqual(DuoOrientationPreference.landscape.id, "landscape")
        XCTAssertEqual(DuoOrientationPreference.automatic.label, "自动")
        XCTAssertEqual(DuoOrientationPreference.portrait.label, "默认竖屏")
        XCTAssertEqual(DuoOrientationPreference.landscape.label, "默认横屏")

        // Standard folded iPhone honors all explicit orientation preferences.
        let standardIPhone = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 393, height: 852),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(standardIPhone.posture, .folded)
        XCTAssertFalse(standardIPhone.isFoldableHardware)
        for pref in DuoOrientationPreference.allCases {
            XCTAssertEqual(pref.effectiveBaseOrientation(for: standardIPhone), pref)
        }

        // Folded iPhone Duo cover screen also honors explicit orientation preferences.
        let foldedDuo = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .closed,
            hingeAngleRadians: 0,
            containerSize: CGSize(width: 466, height: 678),
            isRegularWidth: false,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(foldedDuo.posture, .folded)
        XCTAssertTrue(foldedDuo.isFoldableHardware)
        for pref in DuoOrientationPreference.allCases {
            XCTAssertEqual(pref.effectiveBaseOrientation(for: foldedDuo), pref)
        }

        // Unfolded iPhone Duo hardware stays `.automatic` so physical hinge layouts are never locked.
        let unfoldedDuoLandscape = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: nil
        )
        XCTAssertEqual(unfoldedDuoLandscape.posture, .unfolded)
        XCTAssertTrue(unfoldedDuoLandscape.isFoldableHardware)
        for pref in DuoOrientationPreference.allCases {
            XCTAssertEqual(pref.effectiveBaseOrientation(for: unfoldedDuoLandscape), .automatic)
        }

        // Tabletop iPhone Duo hardware also stays `.automatic`.
        let tabletopDuo = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .partiallyOpen,
            hingeAngleRadians: .pi / 2,
            containerSize: CGSize(width: 669, height: 951),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        XCTAssertEqual(tabletopDuo.posture, .tabletop)
        XCTAssertTrue(tabletopDuo.isFoldableHardware)
        for pref in DuoOrientationPreference.allCases {
            XCTAssertEqual(pref.effectiveBaseOrientation(for: tabletopDuo), .automatic)
        }

        // `effectiveBaseOrientation(for:)` is a pure posture helper: non-foldable `.unfolded` canvases
        // (such as iPad) pass explicit preferences through here, while `SettingsView` hides the
        // orientation picker on iPad because `UIRequiresFullScreen = false` multitasking ignores
        // app-level orientation locks.
        let standardIPadPortrait = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 768, height: 1024),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        let standardIPadLandscape = DuoLayoutMetrics.resolve(
            hingeStatus: .unknown,
            hingeAngleRadians: nil,
            containerSize: CGSize(width: 1024, height: 768),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .unspecified,
            divisionRegion: nil
        )
        for iPadMetrics in [standardIPadPortrait, standardIPadLandscape] {
            XCTAssertEqual(iPadMetrics.posture, .unfolded)
            XCTAssertFalse(iPadMetrics.isFoldableHardware)
            for pref in DuoOrientationPreference.allCases {
                XCTAssertEqual(pref.effectiveBaseOrientation(for: iPadMetrics), pref)
            }
        }
    }

    func testDuoOrientationLockGeometryUpdateMask() {
        // Unlocking `.landscape` -> `.automatic` while window is landscape and device is upright/flat/unknown
        // requests a one-shot `.portrait` snap on non-unfolded hardware.
        for interfaceOrientation in [UIInterfaceOrientation.landscapeLeft, .landscapeRight] {
            for deviceOrientation in [
                UIDeviceOrientation.portrait,
                .portraitUpsideDown,
                .faceUp,
                .faceDown,
                .unknown,
            ] {
                XCTAssertEqual(
                    DuoOrientationLock.geometryUpdateMask(
                        from: .landscape,
                        to: .automatic,
                        currentInterfaceOrientation: interfaceOrientation,
                        deviceOrientation: deviceOrientation,
                        isUnfoldedFoldable: false
                    ),
                    .portrait
                )
            }
        }

        // Physically sideways device stays `.allButUpsideDown` when unlocking `.landscape` -> `.automatic`.
        for deviceOrientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight] {
            XCTAssertEqual(
                DuoOrientationLock.geometryUpdateMask(
                    from: .landscape,
                    to: .automatic,
                    currentInterfaceOrientation: .landscapeLeft,
                    deviceOrientation: deviceOrientation,
                    isUnfoldedFoldable: false
                ),
                .allButUpsideDown
            )
        }

        // Unfolded foldable hardware never snaps back to `.portrait`.
        XCTAssertEqual(
            DuoOrientationLock.geometryUpdateMask(
                from: .landscape,
                to: .automatic,
                currentInterfaceOrientation: .landscapeLeft,
                deviceOrientation: .portrait,
                isUnfoldedFoldable: true
            ),
            .allButUpsideDown
        )

        // Already-portrait window stays `.allButUpsideDown`.
        XCTAssertEqual(
            DuoOrientationLock.geometryUpdateMask(
                from: .landscape,
                to: .automatic,
                currentInterfaceOrientation: .portrait,
                deviceOrientation: .portrait,
                isUnfoldedFoldable: false
            ),
            .allButUpsideDown
        )

        // Unlocking `.portrait` -> `.automatic` never forces landscape (respects Control Center Portrait Lock).
        for deviceOrientation in [UIDeviceOrientation.portrait, .landscapeLeft, .landscapeRight, .unknown] {
            XCTAssertEqual(
                DuoOrientationLock.geometryUpdateMask(
                    from: .portrait,
                    to: .automatic,
                    currentInterfaceOrientation: .portrait,
                    deviceOrientation: deviceOrientation,
                    isUnfoldedFoldable: false
                ),
                .allButUpsideDown
            )
        }

        // Explicit locks always return their target mask.
        XCTAssertEqual(
            DuoOrientationLock.geometryUpdateMask(
                from: .automatic,
                to: .landscape,
                currentInterfaceOrientation: .portrait,
                deviceOrientation: .portrait,
                isUnfoldedFoldable: false
            ),
            .landscape
        )
        XCTAssertEqual(
            DuoOrientationLock.geometryUpdateMask(
                from: .automatic,
                to: .portrait,
                currentInterfaceOrientation: .landscapeLeft,
                deviceOrientation: .landscapeLeft,
                isUnfoldedFoldable: false
            ),
            .portrait
        )
    }

    @MainActor
    func testDuoPostureStoreHasLiveMetricsMarksFirstSnapshotEvenWhenUnchanged() {
        let defaultMetrics = DuoLayoutMetrics()
        let store = DuoPostureStore(initial: defaultMetrics)
        XCTAssertFalse(store.hasLiveMetrics)

        // First live snapshot flips `hasLiveMetrics` to true even when identical to the synthetic default.
        store.update(defaultMetrics)
        XCTAssertTrue(store.hasLiveMetrics)
        XCTAssertEqual(store.metrics, defaultMetrics)

        let unfolded = DuoLayoutMetrics.resolve(
            hasHardwareHinge: true,
            hingeStatus: .fullyOpen,
            hingeAngleRadians: .pi,
            containerSize: CGSize(width: 951, height: 669),
            isRegularWidth: true,
            isRegularHeight: true,
            verticalBarEdge: .leading,
            divisionRegion: nil
        )
        let secondStore = DuoPostureStore()
        XCTAssertFalse(secondStore.hasLiveMetrics)
        secondStore.update(unfolded)
        XCTAssertTrue(secondStore.hasLiveMetrics)
        XCTAssertEqual(secondStore.metrics, unfolded)
    }
}
