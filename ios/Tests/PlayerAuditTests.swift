import Foundation
import XCTest
@testable import DuoFlow

final class PlayerAuditTests: XCTestCase {
    @MainActor
    func testSuspendedAutoAdvanceResumesExactlyOnce() {
        var advance = PlaybackController.AutomaticEpisodeAdvance()
        advance.schedule(7, generation: 4, sessionId: "原集")
        XCTAssertNil(advance.take(generation: 4, sessionId: "原集", suspended: true))
        XCTAssertTrue(advance.isPending)
        XCTAssertEqual(advance.take(generation: 4, sessionId: "原集", suspended: false), 7)
        XCTAssertNil(advance.take(generation: 4, sessionId: "原集", suspended: false))
    }

    @MainActor
    func testCancelledOrStaleAutoAdvanceCannotResume() {
        var advance = PlaybackController.AutomaticEpisodeAdvance()
        advance.schedule(7, generation: 4, sessionId: "原集")
        advance.cancel()
        XCTAssertNil(advance.take(generation: 4, sessionId: "原集", suspended: false))

        advance.schedule(7, generation: 4, sessionId: "原集")
        XCTAssertNil(advance.take(generation: 5, sessionId: "原集", suspended: false))
        XCTAssertFalse(advance.isPending)

        advance.schedule(7, generation: 4, sessionId: "原集")
        XCTAssertNil(advance.take(generation: 4, sessionId: "其他集", suspended: false))
        XCTAssertFalse(advance.isPending)
    }

    func testSubtitleBlocksPreserveUnicodeTailAndStableOrder() {
        let input = "\u{FEFF}WEBVTT\r\n\r\n"
            + "00:05 --> 00:06\r\n🎬 片尾\r\n \t\r\n"
            + "无时间戳的块\n\n\n"
            + "00:01 --> 00:03\n甲\n\n"
            + "00:01 --> 00:04\n乙"

        XCTAssertEqual(SubtitleParser.parse(input), [
            SubtitleCue(id: 0, startSec: 1, endSec: 3, primary: "甲"),
            SubtitleCue(id: 1, startSec: 1, endSec: 4, primary: "乙"),
            SubtitleCue(id: 2, startSec: 5, endSec: 6, primary: "🎬 片尾")
        ])
    }

    func testSingleSubtitleBlockWithAndWithoutTrailingSeparator() {
        let block = "1\r00:00:01,500 --> 00:00:03,000\rHello\r你好"
        let expected = SubtitleCue(id: 0, startSec: 1.5, endSec: 3, primary: "Hello",
                                   secondary: "你好", isBilingual: true)
        XCTAssertEqual(SubtitleParser.parse(block), [expected])
        XCTAssertEqual(SubtitleParser.parse(block + "\r\r"), [expected])
    }

    @MainActor
    func testCancelledSubtitleTaskReturnsNoCues() async {
        // 同一主执行器上先取消再让出执行权，不依赖字幕长度或机器速度。
        let task = Task { @MainActor in
            SubtitleParser.parse("00:01 --> 00:02\n甲\n\n00:02 --> 00:03\n乙")
        }
        task.cancel()
        let cues = await task.value
        XCTAssertTrue(cues.isEmpty)
    }

    @MainActor
    func testPausedNarrationWaitsForResumeAfterFallback() async throws {
        let speech = RecordingSpeech()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let player = FanqieAudioPlayer(backend: UnavailableAudio(), systemPlayer: speech, defaults: defaults)
        defer { player.stop() }
        let fallback = expectation(description: "官方朗读失败后切换系统语音")
        player.onNotice = { _ in fallback.fulfill() }
        player.start(bookId: "book", itemId: "chapter", paragraphs: ["甲", "乙"], fromParagraph: 1)
        player.pause()
        await fulfillment(of: [fallback], timeout: 2)

        XCTAssertEqual(player.activeMode, .system)
        XCTAssertTrue(player.isPaused)
        XCTAssertTrue(speech.starts.isEmpty)
        player.resume()
        XCTAssertEqual(speech.starts, [1])
        player.pause()
        player.resume()
        XCTAssertFalse(speech.isPaused)
        XCTAssertEqual(speech.starts, [1], "已开始的段落应继续朗读，不能重头再读")
    }
}

private struct UnavailableAudio: FanqieAudioBackend {
    func fanqieAudioTones(book: String) async throws -> CoreFanqieAudioTones { throw URLError(.timedOut) }
    func fanqieAudioPlay(book: String, item: String, tone: Int64) async throws -> CoreFanqieAudioPlay {
        throw URLError(.timedOut)
    }
    func fanqieAudioStream(_ request: CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream {
        throw URLError(.timedOut)
    }
    func closePlay(sessionId: String) async throws {}
}

@MainActor
private final class RecordingSpeech: FanqieSystemSpeechPlaying {
    var onParagraphChanged: ((Int) -> Void)?
    var onChapterFinished: (() -> Void)?
    var starts: [Int] = []
    var currentParagraphIndex: Int { starts.last ?? 0 }
    var isSpeaking = false
    var isPaused = false

    func speak(_ paragraphs: [String], from index: Int) {
        starts.append(index)
        isSpeaking = true
        isPaused = false
    }
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func stop() { isSpeaking = false; isPaused = false }
    func setRate(_ newRate: Float) {}
}
