import AVFoundation
import SwiftUI
import XCTest
@testable import DuoFlow

final class DanmakuAndSubtitleTests: XCTestCase {
    // MARK: - Danmaku Buffering Freeze

    @MainActor
    func testDanmakuBufferingFreezePreservesTimeAndActiveBullets() {
        let engine = DanmakuEngine()
        engine.areaFraction = 0.5
        engine.ingest([
            DanmakuItem(id: "b1", timeSec: 10.0, text: "第一条滚动弹幕", color: "#FFFFFF", mode: 1, size: 25),
            DanmakuItem(id: "b2", timeSec: 10.2, text: "顶部居中弹幕", color: "#FF6600", mode: 5, size: 25),
            DanmakuItem(id: "b3", timeSec: 10.4, text: "底部居中弹幕", color: "#00FFAA", mode: 4, size: 25),
        ])

        let canvas = CGSize(width: 640, height: 360)

        // Advance smoothly during normal playback to spawn all 3 bullets.
        var lastTime: Double = 0
        var lastRenderClock: Double = 0
        var active: [DanmakuBullet] = []

        for step in 0...5 {
            let wall = 100.0 + Double(step) * 0.1
            let rawMedia = 10.0 + Double(step) * 0.1
            lastRenderClock = engine.advanceRenderClock(wallTime: wall, isAdvancing: true)
            lastTime = engine.smoothedTime(
                rawMediaTime: rawMedia,
                wallTime: wall,
                isPlaying: true,
                playbackRate: 1.0,
                isBuffering: false
            )
            active = engine.tick(
                at: lastTime,
                canvasSize: canvas,
                topInset: 10,
                bottomMargin: 10,
                playbackRate: 1.0,
                renderClockSec: lastRenderClock
            )
        }

        XCTAssertEqual(active.count, 3)
        let activeIDsBeforeBuffering = active.map(\.id)
        let frozenMediaTime = lastTime
        let frozenRenderClock = lastRenderClock

        // Simulate a 10-second buffering stall where isPlaying remains true, isBuffering is true,
        // and raw player time stays constant at 10.5s.
        var previousSmoothed = frozenMediaTime
        for step in 1...20 {
            let wall = 100.5 + Double(step) * 0.5
            let renderNow = engine.advanceRenderClock(wallTime: wall, isAdvancing: false)
            let mediaNow = engine.smoothedTime(
                rawMediaTime: 10.5,
                wallTime: wall,
                isPlaying: true,
                playbackRate: 1.0,
                isBuffering: true
            )
            XCTAssertGreaterThanOrEqual(mediaNow, previousSmoothed, "Smoothed time must never jump backwards during buffering")
            XCTAssertEqual(mediaNow, frozenMediaTime, accuracy: 0.0001)
            XCTAssertEqual(renderNow, frozenRenderClock, accuracy: 0.0001)
            previousSmoothed = mediaNow

            let bullets = engine.tick(
                at: mediaNow,
                canvasSize: canvas,
                topInset: 10,
                bottomMargin: 10,
                playbackRate: 1.0,
                renderClockSec: renderNow
            )
            XCTAssertEqual(bullets.map(\.id), activeIDsBeforeBuffering, "Active bullets must not be wiped during buffering")
        }

        // Resume playback after buffering completes: time advances cleanly without wiping active bullets.
        let resumedWall = 110.6
        let resumedRender = engine.advanceRenderClock(wallTime: resumedWall, isAdvancing: true)
        let resumedMedia = engine.smoothedTime(
            rawMediaTime: 10.6,
            wallTime: resumedWall,
            isPlaying: true,
            playbackRate: 1.0,
            isBuffering: false
        )
        XCTAssertGreaterThanOrEqual(resumedMedia, frozenMediaTime)
        let resumedBullets = engine.tick(
            at: resumedMedia,
            canvasSize: canvas,
            topInset: 10,
            bottomMargin: 10,
            playbackRate: 1.0,
            renderClockSec: resumedRender
        )
        XCTAssertEqual(resumedBullets.map(\.id), activeIDsBeforeBuffering)
    }

    // MARK: - Danmaku Zero-Overlap, Bottom Placement & Resize Preservation

    @MainActor
    func testDanmakuZeroOverlapBottomPlacementAndResizeLanePreservation() {
        let engine = DanmakuEngine()
        engine.areaFraction = 0.5
        engine.density = 1.5
        engine.fontScale = 1.0

        let canvas = CGSize(width: 640, height: 360)
        let topInset: CGFloat = 10
        let bottomMargin: CGFloat = 10
        let rowHeight = DanmakuEngine.rowHeight(for: engine.fontScale)

        // Spawn simultaneous scroll, top, and bottom bullets including wide size-32 CJK text.
        engine.ingest([
            DanmakuItem(id: "s1", timeSec: 5.0, text: "前方高能预警名场面来袭弹幕护体全员起立", color: "#FFFFFF", mode: 1, size: 32),
            DanmakuItem(id: "t1", timeSec: 5.0, text: "顶部大字居中固定弹幕测试零重叠", color: "#FF3366", mode: 5, size: 32),
            DanmakuItem(id: "s2", timeSec: 5.0, text: "第二条宽体中文滚动弹幕不应该和顶部或第一条重合", color: "#00E5FF", mode: 1, size: 32),
            DanmakuItem(id: "b1", timeSec: 5.0, text: "底部居中弹幕应该渲染在画面下方区域", color: "#FFEA00", mode: 4, size: 32),
            DanmakuItem(id: "b2", timeSec: 5.0, text: "第二条底部居中弹幕位于上一行底部轨道", color: "#69F0AE", mode: 4, size: 25),
            // Arrive shortly after canvas resize / areaFraction expansion.
            DanmakuItem(id: "s3", timeSec: 5.15, text: "调整画布后新增的宽体滚动弹幕", color: "#FFFFFF", mode: 1, size: 32),
            DanmakuItem(id: "t2", timeSec: 5.15, text: "调整画布后新增的顶部居中弹幕", color: "#FFAA00", mode: 5, size: 32),
        ])

        let initialBullets = engine.tick(
            at: 5.0,
            canvasSize: canvas,
            topInset: topInset,
            bottomMargin: bottomMargin,
            playbackRate: 1.0,
            renderClockSec: 5.0
        )

        let scrolls = initialBullets.filter { $0.kind == .scroll }
        let tops = initialBullets.filter { $0.kind == .top }
        let bottoms = initialBullets.filter { $0.kind == .bottom }

        XCTAssertEqual(scrolls.count, 2)
        XCTAssertEqual(tops.count, 1)
        XCTAssertEqual(bottoms.count, 2)

        func renderedY(for bullet: DanmakuBullet, in size: CGSize) -> CGFloat {
            switch bullet.kind {
            case .scroll, .top:
                return topInset + (CGFloat(bullet.lane) + 0.5) * rowHeight
            case .bottom:
                return size.height - bottomMargin - (CGFloat(bullet.lane) + 0.5) * rowHeight
            }
        }

        // Verify .scroll and .top never collide on identical y (or identical lane).
        let topZoneBullets = scrolls + tops
        let topZoneYs = topZoneBullets.map { renderedY(for: $0, in: canvas) }
        XCTAssertEqual(Set(topZoneYs).count, topZoneBullets.count, "Simultaneous scroll and top bullets must occupy distinct vertical rows")
        for s in scrolls {
            for t in tops {
                XCTAssertNotEqual(s.lane, t.lane)
                XCTAssertNotEqual(renderedY(for: s, in: canvas), renderedY(for: t, in: canvas))
            }
        }

        // Verify .bottom bullets render in the bottom zone (not the top zone) and occupy distinct rows.
        let bottomYs = bottoms.map { renderedY(for: $0, in: canvas) }
        XCTAssertEqual(Set(bottomYs).count, bottoms.count)
        for by in bottomYs {
            XCTAssertGreaterThan(by, canvas.height * 0.5, "Bottom bullets must render in the lower half of the video frame")
            for ty in topZoneYs {
                XCTAssertGreaterThan(by, ty + rowHeight * 0.5, "Bottom bullets must not overlap top/scroll zone")
            }
        }

        // Wide size-32 CJK bullet has realistic measured width.
        XCTAssertGreaterThan(scrolls[0].widthPx, 150)

        let occupiedTopLanesBeforeResize = Set(topZoneBullets.map(\.lane))

        // Resize canvas AND increase areaFraction so laneCount grows; existing lane occupancy MUST be preserved.
        let resizedCanvas = CGSize(width: 951, height: 535)
        engine.areaFraction = 0.75
        let afterResizeBullets = engine.tick(
            at: 5.15,
            canvasSize: resizedCanvas,
            topInset: topInset,
            bottomMargin: bottomMargin,
            playbackRate: 1.0,
            renderClockSec: 5.15
        )

        let newlySpawnedTopZone = afterResizeBullets.filter { $0.text.hasPrefix("调整画布后") }
        XCTAssertEqual(newlySpawnedTopZone.count, 2, "Both post-resize bullets should spawn into free lanes")
        for newBullet in newlySpawnedTopZone {
            XCTAssertFalse(
                occupiedTopLanesBeforeResize.contains(newBullet.lane),
                "Post-resize bullet collided with preserved occupied lane \(newBullet.lane)"
            )
        }

        // Every active top-zone bullet after resize must still sit on a distinct lane.
        let allTopZoneAfterResize = afterResizeBullets.filter { $0.kind == .scroll || $0.kind == .top }
        XCTAssertEqual(Set(allTopZoneAfterResize.map(\.lane)).count, allTopZoneAfterResize.count)
    }

    // MARK: - Danmaku Video-Rect Fitting

    func testDanmakuFittedVideoRectCentersInsideLetterboxedContainer() {
        let stage = CGSize(width: 470, height: 669)
        let rect = DanmakuOverlay.fittedVideoRect(
            in: stage,
            videoAspectRatio: 16.0 / 9.0,
            videoGravity: .resizeAspect
        )

        XCTAssertEqual(rect.origin.x, 0, accuracy: 0.5)
        XCTAssertEqual(rect.width, 470, accuracy: 0.5)
        XCTAssertEqual(rect.height, 264.375, accuracy: 1.0)
        XCTAssertEqual(rect.origin.y, 202.3125, accuracy: 1.0)
        XCTAssertEqual(rect.midY, stage.height * 0.5, accuracy: 0.5)

        // Pillarboxed vertical video in landscape stage centers horizontally.
        let landscapeStage = CGSize(width: 951, height: 669)
        let verticalRect = DanmakuOverlay.fittedVideoRect(
            in: landscapeStage,
            videoAspectRatio: 9.0 / 16.0,
            videoGravity: .resizeAspect
        )
        XCTAssertEqual(verticalRect.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(verticalRect.height, 669, accuracy: 0.5)
        XCTAssertGreaterThan(verticalRect.origin.x, 200)
        XCTAssertEqual(verticalRect.midX, landscapeStage.width * 0.5, accuracy: 0.5)

        // resizeAspectFill fills the entire stage bounds.
        let fillRect = DanmakuOverlay.fittedVideoRect(
            in: stage,
            videoAspectRatio: 16.0 / 9.0,
            videoGravity: .resizeAspectFill
        )
        XCTAssertEqual(fillRect, CGRect(origin: .zero, size: stage))
    }

    // MARK: - Subtitle Parser

    func testSubtitleParserOverlappingVTTAndSRTCuesReturnAllActive() {
        let vtt = """
        WEBVTT

        00:00:01.000 --> 00:00:06.000
        [注释] 东京塔

        00:00:02.000 --> 00:00:04.500
        第一句对白

        00:00:03.000 --> 00:00:05.000
        第二句同时重叠对白
        """

        let cues = SubtitleParser.parse(vtt)
        XCTAssertEqual(cues.count, 3)

        let at3_5 = SubtitleParser.activeCues(in: cues, at: 3.5)
        XCTAssertEqual(at3_5.map(\.primary), ["[注释] 东京塔", "第一句对白", "第二句同时重叠对白"])

        let at4_8 = SubtitleParser.activeCues(in: cues, at: 4.8)
        XCTAssertEqual(at4_8.map(\.primary), ["[注释] 东京塔", "第二句同时重叠对白"])

        let at5_5 = SubtitleParser.activeCues(in: cues, at: 5.5)
        XCTAssertEqual(at5_5.map(\.primary), ["[注释] 东京塔"])

        XCTAssertTrue(SubtitleParser.activeCues(in: cues, at: 6.0).isEmpty)

        // Overlapping SRT cues also return every simultaneous cue.
        let srt = """
        1
        00:00:10,000 --> 00:00:15,000
        屏幕标牌翻译

        2
        00:00:11,000 --> 00:00:13,000
        主角台词
        """
        let srtCues = SubtitleParser.parse(srt)
        XCTAssertEqual(SubtitleParser.activeCues(in: srtCues, at: 12.0).map(\.primary), ["屏幕标牌翻译", "主角台词"])
    }

    func testSubtitleParserMillisecondlessTimestamps() {
        let vtt = """
        WEBVTT

        00:01:02 --> 00:01:05
        带小时无毫秒时间戳

        01:02 --> 01:05
        分秒无毫秒时间戳
        """
        let cues = SubtitleParser.parse(vtt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].startSec, 62.0, accuracy: 0.001)
        XCTAssertEqual(cues[0].endSec, 65.0, accuracy: 0.001)
        XCTAssertEqual(cues[1].startSec, 62.0, accuracy: 0.001)
        XCTAssertEqual(cues[1].endSec, 65.0, accuracy: 0.001)

        XCTAssertEqual(SubtitleParser.parseTimestamp("00:01:02"), 62.0)
        XCTAssertEqual(SubtitleParser.parseTimestamp("01:02"), 62.0)
    }

    func testSubtitleParserASSEscapesAndNumericHTMLEntities() {
        let input = """
        1
        00:00:01,000 --> 00:00:04,000
        {\\an8}第一行\\N第二行

        2
        00:00:05,000 --> 00:00:08,000
        Line\\nBreak\\hSpace

        3
        00:00:09,000 --> 00:00:12,000
        &#34;It&#x27;s&#34; &amp; &lt;b&gt;OK&lt;/b&gt; &amp;lt;literal&amp;gt;
        """

        let cues = SubtitleParser.parse(input)
        XCTAssertEqual(cues.count, 3)
        XCTAssertEqual(cues[0].primary, "第一行\n第二行")
        XCTAssertEqual(cues[1].primary, "Line\nBreak\u{00A0}Space")
        XCTAssertEqual(cues[2].primary, "\"It's\" & <b>OK</b> &lt;literal&gt;")
    }

    func testSubtitleParserBilingualAndMonolingualHandling() {
        let bilingualSRT = """
        1
        00:00:01,500 --> 00:00:04,250
        <i>Hello Duo</i>
        你好折叠屏
        """
        let biCues = SubtitleParser.parse(bilingualSRT)
        XCTAssertEqual(biCues.count, 1)
        XCTAssertEqual(biCues[0].primary, "Hello Duo")
        XCTAssertEqual(biCues[0].secondary, "你好折叠屏")
        XCTAssertTrue(biCues[0].isBilingual)

        let monoSRT = """
        1
        00:00:01,000 --> 00:00:03,000
        第一行中文字幕
        第二行延续中文字幕
        """
        let monoCues = SubtitleParser.parse(monoSRT)
        XCTAssertEqual(monoCues.count, 1)
        XCTAssertFalse(monoCues[0].isBilingual)
        XCTAssertEqual(monoCues[0].primary, "第一行中文字幕\n第二行延续中文字幕")
        XCTAssertTrue(monoCues[0].secondary.isEmpty)
    }

    func testDanmakuEffectiveVerticalMarginsClearsDynamicIslandAndHomeIndicator() {
        // 1. Full-bleed 9:16 video on iPhone Pro (393×852) -> clears 59pt Dynamic Island & 34pt Home Indicator.
        let proStage = CGSize(width: 393, height: 852)
        let proInsets = EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0)
        let fullBleedRect = CGRect(origin: .zero, size: proStage)
        let fullBleed = DanmakuOverlay.effectiveVerticalMargins(
            topInset: 12,
            bottomMargin: 10,
            videoRect: fullBleedRect,
            containerSize: proStage,
            safeAreaInsets: proInsets
        )
        XCTAssertEqual(fullBleed.top, 65, accuracy: 0.5)
        XCTAssertEqual(fullBleed.bottom, 40, accuracy: 0.5)

        // 2. Letterboxed 16:9 clip centered inside 393×852 portrait -> zero overlap with top/bottom insets.
        let letterboxRect = DanmakuOverlay.fittedVideoRect(
            in: proStage,
            videoAspectRatio: 16.0 / 9.0,
            videoGravity: .resizeAspect
        )
        let letterbox = DanmakuOverlay.effectiveVerticalMargins(
            topInset: 12,
            bottomMargin: 10,
            videoRect: letterboxRect,
            containerSize: proStage,
            safeAreaInsets: proInsets
        )
        XCTAssertEqual(letterbox.top, 12, accuracy: 0.5)
        XCTAssertEqual(letterbox.bottom, 10, accuracy: 0.5)

        // 3. Fullscreen 16:9 landscape on iPhone Pro (852×393, bottom 21pt) -> clears 21pt home bar.
        let landStage = CGSize(width: 852, height: 393)
        let landInsets = EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59)
        let landRect = DanmakuOverlay.fittedVideoRect(
            in: landStage,
            videoAspectRatio: 16.0 / 9.0,
            videoGravity: .resizeAspect
        )
        let landscape = DanmakuOverlay.effectiveVerticalMargins(
            topInset: 10,
            bottomMargin: 10,
            videoRect: landRect,
            containerSize: landStage,
            safeAreaInsets: landInsets
        )
        XCTAssertEqual(landscape.top, 10, accuracy: 0.5)
        XCTAssertEqual(landscape.bottom, 27, accuracy: 0.5)
    }
}
