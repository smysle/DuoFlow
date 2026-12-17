// 源自 MyDouyin mobile-v0.4.0（Apache-2.0），已适配 DuoFlow 的接口、音频会话和设置。
import os
import XCTest
@testable import DuoFlow

@MainActor
final class FanqieAudioPlayerTests: XCTestCase {

    func testFanqieAudioWireModelsDecodeAndDefaultNulls() throws {
        let tones = try JSONDecoder().decode(CoreFanqieAudioTones.self, from: Data("""
        {"bookId":"7143038691944959011","defaultToneId":80,"ttsStatus":"ok","tones":[
          {"id":80,"title":"多角色","displayName":"多角色升级版","description":null,"badge":"热门","multiTone":true,"gender":0},
          {"id":51,"title":"经典多角色"}
        ]}
        """.utf8))
        XCTAssertEqual(tones.bookId, "7143038691944959011")
        XCTAssertEqual(tones.defaultToneId, 80)
        XCTAssertEqual(tones.tones.count, 2)
        XCTAssertEqual(tones.tones[0].displayLabel, "多角色升级版")
        XCTAssertEqual(tones.tones[0].description, "")
        XCTAssertEqual(tones.tones[0].badge, "热门")
        XCTAssertTrue(tones.tones[0].multiTone)
        XCTAssertEqual(tones.tones[1].displayLabel, "经典多角色")

        let play = try JSONDecoder().decode(CoreFanqieAudioPlay.self, from: Data("""
        {"sessionId":"s-1","bookId":"b1","itemId":"i1","toneId":80,"toneTitle":"多角色升级版",
         "streamUrl":"http://127.0.0.1:43211/media/1","durationMs":496000,"codec":"opus","bitrate":64000,"size":1024,"expiresAt":null}
        """.utf8))
        XCTAssertEqual(play.sessionId, "s-1")
        XCTAssertEqual(play.durationMs, 496_000)
        XCTAssertEqual(play.codec, "opus")
        XCTAssertNil(play.expiresAt)

        let stream = try JSONDecoder().decode(CoreFanqieAudioStream.self, from: Data("""
        {"sessionId":"s-2","bookId":"b1","itemId":"i1","toneId":80,"toneTitle":"多角色升级版",
         "offAudio":null,"taskId":"t-1","segments":[
           {"partNo":1,"sentenceIndex":0,"durationMs":3200,"streamUrl":"http://127.0.0.1:43211/seg/1","paraIndex":2,"hasParaIndex":true,"startOffset":0,"endOffset":12,"text":"第一句"}
         ],"isEnd":false,"reqGapMs":800,"predictDurationMs":64000}
        """.utf8))
        XCTAssertNil(stream.offAudio)
        XCTAssertEqual(stream.taskId, "t-1")
        XCTAssertEqual(stream.segments.count, 1)
        XCTAssertEqual(stream.segments[0].paraIndex, 2)
        XCTAssertTrue(stream.segments[0].hasParaIndex)
        XCTAssertEqual(stream.reqGapMs, 800)

        let emptyNulls = try JSONDecoder().decode(CoreFanqieAudioStream.self, from: Data(#"{"segments":null}"#.utf8))
        XCTAssertEqual(emptyNulls.segments, [])
        XCTAssertFalse(emptyNulls.isEnd)
    }

    func testTimelineMapsWeightedParagraphsAndSkipsBlanks() {

        let paragraphs = [
            "   ",
            "一二三四五六",
            "\u{3000}\n",
            "一二三四五六七八九十甲乙丙丁戊己",
            "天地玄黄宇宙",
        ]
        let timeline = FanqieAudioTimeline(paragraphs: paragraphs, durationMs: 100_000)
        XCTAssertEqual(timeline.entries.map(\.paragraphIndex), [1, 3, 4])
        XCTAssertEqual(timeline.startMs(forParagraph: 0), 0)
        XCTAssertEqual(timeline.startMs(forParagraph: 1), 0)
        XCTAssertEqual(timeline.startMs(forParagraph: 2), 25_000, "midpoint blank paragraph picks next speakable paragraph like Go ChapterTimeline")
        XCTAssertEqual(timeline.startMs(forParagraph: 3), 25_000)
        XCTAssertEqual(timeline.startMs(forParagraph: 4), 75_000)
        XCTAssertEqual(timeline.startMs(forParagraph: 99), 75_000)

        XCTAssertEqual(timeline.paragraph(atMs: -100), 1)
        XCTAssertEqual(timeline.paragraph(atMs: 0), 1)
        XCTAssertEqual(timeline.paragraph(atMs: 24_999), 1)
        XCTAssertEqual(timeline.paragraph(atMs: 25_000), 3)
        XCTAssertEqual(timeline.paragraph(atMs: 74_999), 3)
        XCTAssertEqual(timeline.paragraph(atMs: 75_000), 4)
        XCTAssertEqual(timeline.paragraph(atMs: 200_000), 4)

        let empty = FanqieAudioTimeline(paragraphs: ["", "  "], durationMs: 10_000)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.startMs(forParagraph: 0), 0)
        XCTAssertEqual(empty.paragraph(atMs: 5_000), 0)
    }

    func testWholeChapterPlaySeekStepToneSwitchAndClosePlay() async {
        let backend = FakeFanqieAudioBackend()
        backend.tonesHandler = { book in
            CoreFanqieAudioTones(bookId: book, defaultToneId: 80, tones: [
                CoreFanqieAudioTone(id: 80, title: "多角色", displayName: "多角色升级版", multiTone: true),
                CoreFanqieAudioTone(id: 51, title: "经典", displayName: "经典多角色", multiTone: true),
            ])
        }
        backend.playHandler = { book, item, tone in
            CoreFanqieAudioPlay(
                sessionId: "sess-\(tone)",
                bookId: book,
                itemId: item,
                toneId: tone,
                toneTitle: tone == 51 ? "经典多角色" : "多角色升级版",
                streamUrl: "http://127.0.0.1:43211/audio/\(tone)",
                durationMs: 496_000
            )
        }

        let streamPlayer = FakeStreamPlayback()
        let systemPlayer = FakeSystemSpeech()
        let defaults = makeDefaults()
        let player = FanqieAudioPlayer(
            backend: backend,
            streamPlayer: streamPlayer,
            systemPlayer: systemPlayer,
            defaults: defaults
        )

        var highlighted: [Int] = []
        player.onParagraphChanged = { highlighted.append($0) }

        await player.loadTones(bookId: "b1").value
        await player.loadTones(bookId: "b1").value
        XCTAssertEqual(backend.tonesCalls, ["b1"], "loadTones caches per book")
        XCTAssertEqual(player.tones.map(\.id), [80, 51])

        let paragraphs = ["第一段正文内容。", "第二段正文内容。", "第三段正文内容。"]
        player.start(bookId: "b1", itemId: "c1", paragraphs: paragraphs, fromParagraph: 1)
        await waitUntil { player.activeMode == .officialChapter(toneTitle: "多角色升级版") }

        let timeline = FanqieAudioTimeline(paragraphs: paragraphs, durationMs: 496_000)
        XCTAssertEqual(streamPlayer.playedURLs.last?.absoluteString, "http://127.0.0.1:43211/audio/80")
        XCTAssertEqual(streamPlayer.playedStartMs.last, timeline.startMs(forParagraph: 1))
        XCTAssertEqual(highlighted.last, 1)

        streamPlayer.emitTime(posMs: 84_000, durMs: 496_000)
        XCTAssertEqual(player.bannerText, "♪ 多角色升级版 · 01:24/08:16 · 1.0x")

        player.pause()
        XCTAssertTrue(player.isPaused)
        XCTAssertEqual(player.bannerText, "‖ 已暂停 · 多角色升级版")

        player.resume()
        XCTAssertFalse(player.isPaused)
        XCTAssertEqual(streamPlayer.resumeRates.last, 1.0)

        player.setSpeed(1.25)
        XCTAssertEqual(player.speed, 1.25)
        XCTAssertEqual(streamPlayer.lastSetRate?.rate, 1.25)
        XCTAssertEqual(player.bannerText, "♪ 多角色升级版 · 01:24/08:16 · 1.25x")

        let beforeStep = player.spokenParagraph
        player.stepParagraph(1)
        let expectedTarget = min(paragraphs.count - 1, beforeStep + 1)
        XCTAssertEqual(player.spokenParagraph, expectedTarget)
        XCTAssertEqual(streamPlayer.seeksMs.last, timeline.startMs(forParagraph: expectedTarget))

        player.selectTone(51)
        await waitUntil { player.activeMode == .officialChapter(toneTitle: "经典多角色") }
        await waitUntil { backend.closedSessions.contains("sess-80") }
        XCTAssertEqual(streamPlayer.playedURLs.last?.absoluteString, "http://127.0.0.1:43211/audio/51")
        XCTAssertEqual(streamPlayer.playedStartMs.last, timeline.startMs(forParagraph: expectedTarget))

        player.stop()
        await waitUntil { backend.closedSessions.contains("sess-51") }
        XCTAssertFalse(player.isActive)
        XCTAssertEqual(player.bannerText, "")
    }

    func testStreamTTSPollingDeduplicationNativeParaIndexAndFinish() async {
        let backend = FakeFanqieAudioBackend()
        let sleepRecorder = SleepRecorder()
        let pageCounter = OSAllocatedUnfairLock(initialState: 0)

        backend.streamHandler = { req in
            let call = pageCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if call == 1 {
                return CoreFanqieAudioStream(
                    sessionId: "sess-stream-1",
                    bookId: req.bookId,
                    itemId: req.itemId,
                    toneId: 80,
                    toneTitle: "多角色升级版",
                    taskId: "task-abc",
                    segments: [
                        CoreFanqieAudioStreamSegment(
                            partNo: 1, sentenceIndex: 1, durationMs: 3200,
                            streamUrl: "http://127.0.0.1:43211/seg/1",
                            paraIndex: 0, hasParaIndex: true
                        ),
                        CoreFanqieAudioStreamSegment(
                            partNo: 2, sentenceIndex: 2, durationMs: 1000,
                            streamUrl: "",
                            paraIndex: 1, hasParaIndex: true
                        ),
                    ],
                    isEnd: false,
                    reqGapMs: 100,
                    predictDurationMs: 12_000
                )
            }
            return CoreFanqieAudioStream(
                sessionId: req.sessionId,
                bookId: req.bookId,
                itemId: req.itemId,
                toneId: 80,
                toneTitle: "多角色升级版",
                taskId: req.taskId,
                segments: [

                    CoreFanqieAudioStreamSegment(
                        partNo: 1, sentenceIndex: 1, durationMs: 3200,
                        streamUrl: "http://127.0.0.1:43211/seg/1-dup",
                        paraIndex: 0, hasParaIndex: true
                    ),
                    CoreFanqieAudioStreamSegment(
                        partNo: 2, sentenceIndex: 2, durationMs: 4100,
                        streamUrl: "http://127.0.0.1:43211/seg/2",
                        paraIndex: 2, hasParaIndex: true
                    ),
                ],
                isEnd: true,
                reqGapMs: 9000
            )
        }

        let streamPlayer = FakeStreamPlayback()
        let systemPlayer = FakeSystemSpeech()
        let player = FanqieAudioPlayer(
            backend: backend,
            streamPlayer: streamPlayer,
            systemPlayer: systemPlayer,
            defaults: makeDefaults(),
            pollSleep: { ms in sleepRecorder.record(ms) }
        )

        var highlighted: [Int] = []
        var chapterFinished = 0
        player.onParagraphChanged = { highlighted.append($0) }
        player.onChapterFinished = { chapterFinished += 1 }
        player.setPreferStreamTTS(true)

        player.start(bookId: "b1", itemId: "c1", paragraphs: ["段零", "段一", "段二"], fromParagraph: 0)
        await waitUntil { backend.streamRequests.count == 2 }

        XCTAssertEqual(sleepRecorder.recordedMs, [300], "reqGapMs below 300ms clamps to 300ms")
        XCTAssertEqual(backend.streamRequests[1].sessionId, "sess-stream-1", "poll reuses sessionId")
        XCTAssertEqual(backend.streamRequests[1].taskId, "task-abc", "poll reuses taskId")
        XCTAssertEqual(player.bannerText, "♪ 流式 · 多角色升级版 · 1.0x")
        XCTAssertEqual(streamPlayer.playedURLs.map(\.absoluteString), ["http://127.0.0.1:43211/seg/1"])
        XCTAssertEqual(highlighted, [0])

        streamPlayer.emitEnded()
        XCTAssertEqual(streamPlayer.playedURLs.map(\.absoluteString), [
            "http://127.0.0.1:43211/seg/1",
            "http://127.0.0.1:43211/seg/2",
        ])
        XCTAssertEqual(highlighted, [0, 2])

        streamPlayer.emitEnded()
        await waitUntil { backend.closedSessions.contains("sess-stream-1") }
        XCTAssertEqual(chapterFinished, 1)
        XCTAssertFalse(player.isActive)
    }

    private nonisolated static func streamBatch(_ parts: [Int], isEnd: Bool = false) -> CoreFanqieAudioStream {
        CoreFanqieAudioStream(
            sessionId: "sess", taskId: "task",
            segments: parts.map { part in
                CoreFanqieAudioStreamSegment(
                    partNo: part, sentenceIndex: part, durationMs: 3200,
                    streamUrl: "http://127.0.0.1:43211/seg/\(part)",
                    paraIndex: part - 1, hasParaIndex: true
                )
            },
            isEnd: isEnd, reqGapMs: 300
        )
    }

    func testStreamPollTimeoutDrainsBufferWithoutFinishingOrReplaying() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { req in
            if req.sessionId.isEmpty { return Self.streamBatch([1, 2]) }
            throw URLError(.timedOut)
        }
        let stream = FakeStreamPlayback()
        let system = FakeSystemSpeech()
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: system,
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        var completed = 0
        var notices: [String] = []
        player.onChapterFinished = { completed += 1 }
        player.onNotice = { notices.append($0) }
        player.setPreferStreamTTS(true)
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙", "丙"])
        await waitUntil { backend.streamRequests.count >= 4 }

        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(backend.closedSessions.isEmpty)
        stream.emitEnded()
        XCTAssertEqual(stream.playedURLs.map(\.lastPathComponent), ["1", "2"])
        stream.emitEnded()
        await waitUntil { backend.closedSessions.contains("sess") }
        XCTAssertEqual(backend.streamRequests.count, 4)
        XCTAssertEqual(completed, 0)
        XCTAssertFalse(player.isActive)
        XCTAssertEqual(player.spokenParagraph, 1)
        XCTAssertTrue(backend.playCalls.isEmpty)
        XCTAssertTrue(system.spokenFrom.isEmpty)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices.first?.contains("重试") == true)
    }

    func testStreamPollTimeoutBeforeRequestedParagraphFallsBackAtOriginalPosition() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { req in
            if req.sessionId.isEmpty { return Self.streamBatch([1]) }
            throw URLError(.timedOut)
        }
        backend.playHandler = { _, _, _ in
            CoreFanqieAudioPlay(sessionId: "whole", streamUrl: "http://127.0.0.1:43211/whole", durationMs: 20_000)
        }
        let stream = FakeStreamPlayback()
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        player.onChapterFinished = { XCTFail("尚未开始朗读目标段落，不应换章") }
        player.setPreferStreamTTS(true)
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"], fromParagraph: 1)
        await waitUntil { backend.closedSessions.contains("sess") && player.isPlaying }
        XCTAssertEqual(backend.playCalls.count, 1)
        XCTAssertEqual(stream.playedURLs.map(\.lastPathComponent), ["whole"])
        XCTAssertEqual(stream.playedStartMs, [10_000])
        player.stop()
    }

    func testStreamPollStopsAfterRepeatedBatchesWhileWaiting() async {
        let backend = FakeFanqieAudioBackend()
        let stream = FakeStreamPlayback()
        backend.streamHandler = { [weak backend] _ in
            if backend?.streamRequests.count == 2 { await stream.emitEnded() }
            return Self.streamBatch([1])
        }
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        player.onChapterFinished = { XCTFail("重复批次不能作为章节结束信号") }
        player.setPreferStreamTTS(true)
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"])
        await waitUntil { backend.closedSessions.contains("sess") }
        XCTAssertFalse(player.isActive)
        XCTAssertEqual(backend.streamRequests.count, 21)
        XCTAssertEqual(stream.playedURLs.count, 1)
        player.stop()
    }

    func testStreamPollRetryDeduplicatesAndFinishesOnlyAfterExplicitEnd() async {
        let backend = FakeFanqieAudioBackend()
        let stream = FakeStreamPlayback()
        backend.streamHandler = { [weak backend] req in
            if req.sessionId.isEmpty { return Self.streamBatch([1]) }
            if backend?.streamRequests.count == 2 {
                await stream.emitEnded()
                throw URLError(.timedOut)
            }
            return Self.streamBatch([1, 2], isEnd: true)
        }
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        var completed = 0
        player.onChapterFinished = { completed += 1 }
        player.setPreferStreamTTS(true)
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"])
        await waitUntil { stream.playedURLs.count == 2 }
        XCTAssertEqual(stream.playedURLs.map(\.lastPathComponent), ["1", "2"])
        XCTAssertEqual(completed, 0)
        stream.emitEnded()
        XCTAssertEqual(completed, 1)
        XCTAssertFalse(player.isActive)
    }

    func testStreamTTSOffAudioHandoffUsesWholeChapterAndKeepsSession() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { req in
            CoreFanqieAudioStream(
                sessionId: "sess-off",
                bookId: req.bookId,
                itemId: req.itemId,
                toneId: 80,
                toneTitle: "多角色升级版",
                offAudio: CoreFanqieAudioPlay(
                    sessionId: "sess-off",
                    bookId: req.bookId,
                    itemId: req.itemId,
                    toneId: 80,
                    toneTitle: "多角色升级版",
                    streamUrl: "http://127.0.0.1:43211/off/chapter",
                    durationMs: 60_000
                ),
                isEnd: true
            )
        }
        backend.playHandler = { _, _, _ in
            XCTFail("audioPlay must not be called when offAudio is returned")
            return CoreFanqieAudioPlay()
        }

        let streamPlayer = FakeStreamPlayback()
        let player = FanqieAudioPlayer(
            backend: backend,
            streamPlayer: streamPlayer,
            systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults()
        )
        player.setPreferStreamTTS(true)
        player.start(bookId: "b1", itemId: "c1", paragraphs: ["甲", "乙"], fromParagraph: 0)

        await waitUntil { player.activeMode == .officialChapter(toneTitle: "多角色升级版") }
        XCTAssertEqual(streamPlayer.playedURLs.map(\.absoluteString), ["http://127.0.0.1:43211/off/chapter"])
        XCTAssertEqual(backend.playCalls.count, 0)

        player.stop()
        await waitUntil { backend.closedSessions.contains("sess-off") }
    }

    func testPollCanReturnWholeChapterBeforeRequestedParagraph() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { request in
            if request.sessionId.isEmpty { return Self.streamBatch([1]) }
            return CoreFanqieAudioStream(
                sessionId: "sess",
                offAudio: CoreFanqieAudioPlay(
                    sessionId: "sess", streamUrl: "http://127.0.0.1:43211/whole", durationMs: 20_000
                ),
                isEnd: true
            )
        }
        let stream = FakeStreamPlayback()
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        player.setPreferStreamTTS(true)
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"], fromParagraph: 1)
        await waitUntil { !stream.playedURLs.isEmpty }
        XCTAssertEqual(stream.playedURLs.map(\.lastPathComponent), ["whole"])
        XCTAssertEqual(stream.playedStartMs.last, 10_000)
        XCTAssertTrue(backend.playCalls.isEmpty)
        player.stop()
        await waitUntil { backend.closedSessions.contains("sess") }
    }

    func testMissingChapterAudioStreamsFromRequestedParagraphWithoutRetryingChapter() async {
        let backend = FakeFanqieAudioBackend()
        backend.playHandler = { _, _, _ in
            throw CoreAPIError(status: 404, detail: ErrorDetail(code: "no_chapter_audio"))
        }
        backend.streamHandler = { _ in Self.streamBatch([1, 2], isEnd: true) }
        let stream = FakeStreamPlayback()
        let system = FakeSystemSpeech()
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: stream, systemPlayer: system, defaults: makeDefaults()
        )
        var notices: [String] = []
        player.onNotice = { notices.append($0) }
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"], fromParagraph: 1)
        await waitUntil { !stream.playedURLs.isEmpty }
        XCTAssertEqual(stream.playedURLs.map(\.lastPathComponent), ["2"])
        XCTAssertEqual(player.spokenParagraph, 1)
        XCTAssertFalse(player.preferStreamTTS)
        XCTAssertTrue(system.spokenFrom.isEmpty)
        XCTAssertTrue(notices.isEmpty)

        // 定位回首段后播放失败，也不能重新请求已确认缺失的整章音频。
        player.stepParagraph(-1)
        stream.emitFailed()
        XCTAssertEqual(system.spokenFrom, [0])
        XCTAssertEqual(backend.playCalls.count, 1)
        XCTAssertEqual(backend.streamRequests.count, 1)
        XCTAssertEqual(notices, ["官方朗读播放中断，已切换系统离线语音"])
        player.stop()
    }

    func testOnlyMissingChapterAudioTriesStreamOnceBeforeSystem() async {
        for (status, code, preferStream, expectedStreams) in [
            (404, "no_chapter_audio", false, 1),
            (404, "not_found", false, 0),
            (502, "no_chapter_audio", false, 0),
            (404, "no_chapter_audio", true, 1),
        ] {
            let backend = FakeFanqieAudioBackend()
            backend.playHandler = { _, _, _ in
                throw CoreAPIError(status: status, detail: ErrorDetail(code: code))
            }
            backend.streamHandler = { _ in throw URLError(.timedOut) }
            let system = FakeSystemSpeech()
            let player = FanqieAudioPlayer(
                backend: backend, streamPlayer: FakeStreamPlayback(), systemPlayer: system, defaults: makeDefaults()
            )
            var notices: [String] = []
            player.onNotice = { notices.append($0) }
            player.setPreferStreamTTS(preferStream)
            player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"], fromParagraph: 1)
            await waitUntil { player.activeMode == .system }
            XCTAssertEqual(backend.playCalls.count, 1)
            XCTAssertEqual(backend.streamRequests.count, expectedStreams)
            XCTAssertEqual(system.spokenFrom, [1])
            if !preferStream {
                XCTAssertEqual(notices, ["官方朗读暂不可用，已切换系统离线语音"])
            }
            player.stop()
        }
    }

    func testMissingChapterAudioPollFailureKeepsPauseAndRequestedParagraph() async {
        let backend = FakeFanqieAudioBackend()
        backend.playHandler = { _, _, _ in
            throw CoreAPIError(status: 404, detail: ErrorDetail(code: "no_chapter_audio"))
        }
        backend.streamHandler = { req in
            if req.sessionId.isEmpty { return Self.streamBatch([1]) }
            throw CoreAPIError(status: 401, detail: ErrorDetail(code: "need_login", action: .login))
        }
        let system = FakeSystemSpeech()
        let player = FanqieAudioPlayer(
            backend: backend, streamPlayer: FakeStreamPlayback(), systemPlayer: system,
            defaults: makeDefaults(), pollSleep: { _ in }
        )
        var notices: [String] = []
        player.onNotice = { notices.append($0) }
        player.start(bookId: "b", itemId: "c", paragraphs: ["甲", "乙"], fromParagraph: 1)
        player.pause()
        await waitUntil { player.activeMode == .system && backend.closedSessions.contains("sess") }
        XCTAssertEqual(backend.playCalls.count, 1)
        XCTAssertEqual(backend.streamRequests.map(\.sessionId), ["", "sess"])
        XCTAssertEqual(notices, ["官方朗读暂不可用，已切换系统离线语音"])
        XCTAssertTrue(player.isPaused)
        XCTAssertTrue(system.spokenFrom.isEmpty)
        player.resume()
        XCTAssertEqual(system.spokenFrom, [1])
        player.stop()
    }

    func testThreeTierFallbackStreamToPlayToSystemAndExclusivity() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { _ in
            throw CoreAPIError(
                status: 401,
                detail: ErrorDetail(code: "need_login", message: "当前番茄账号暂未开放逐句流式合成，请使用整章官方朗读", action: .login)
            )
        }
        backend.playHandler = { _, _, _ in
            throw CoreAPIError(
                status: 502,
                detail: ErrorDetail(code: "upstream", message: "upstream unavailable", action: .retry)
            )
        }

        let streamPlayer = FakeStreamPlayback()
        let systemPlayer = FakeSystemSpeech()
        let player = FanqieAudioPlayer(
            backend: backend,
            streamPlayer: streamPlayer,
            systemPlayer: systemPlayer,
            defaults: makeDefaults()
        )

        var notices: [String] = []
        player.onNotice = { notices.append($0) }
        player.setPreferStreamTTS(true)

        player.start(bookId: "b1", itemId: "c1", paragraphs: ["第一段", "第二段"], fromParagraph: 1)
        await waitUntil { player.activeMode == .system }

        XCTAssertEqual(backend.streamRequests.count, 1)
        XCTAssertEqual(backend.playCalls.count, 1)
        XCTAssertEqual(systemPlayer.spokenFrom, [1])
        XCTAssertFalse(player.isPaused, "internal NativeTTSPlayer posting playbackWillStart must not self-pause")
        XCTAssertEqual(player.bannerText, "♪ 系统语音 · 1.0x")
        XCTAssertEqual(notices.count, 2)
        XCTAssertTrue(notices[0].contains("整章"))
        XCTAssertEqual(notices[1], "官方朗读暂不可用，已切换系统离线语音")

        let externalPoster = NSObject()
        NotificationCenter.default.post(name: .duoPlaybackWillStart, object: externalPoster)
        await waitUntil { player.isPaused }
        XCTAssertTrue(systemPlayer.isPaused)
        XCTAssertEqual(player.bannerText, "‖ 已暂停 · 系统语音")
    }

    func testEmptyStreamClosesPartialSessionAndFallsBackToWholeChapter() async {
        let backend = FakeFanqieAudioBackend()
        backend.streamHandler = { req in
            CoreFanqieAudioStream(
                sessionId: "sess-empty-stream",
                bookId: req.bookId,
                itemId: req.itemId,
                toneId: 80,
                segments: [],
                isEnd: true
            )
        }
        backend.playHandler = { book, item, tone in
            CoreFanqieAudioPlay(
                sessionId: "sess-whole",
                bookId: book,
                itemId: item,
                toneId: tone,
                toneTitle: "多角色升级版",
                streamUrl: "http://127.0.0.1:43211/whole",
                durationMs: 30_000
            )
        }

        let streamPlayer = FakeStreamPlayback()
        let player = FanqieAudioPlayer(
            backend: backend,
            streamPlayer: streamPlayer,
            systemPlayer: FakeSystemSpeech(),
            defaults: makeDefaults()
        )

        var notices: [String] = []
        player.onNotice = { notices.append($0) }
        player.setPreferStreamTTS(true)
        player.start(bookId: "b1", itemId: "c1", paragraphs: ["正文"], fromParagraph: 0)

        await waitUntil { player.activeMode == .officialChapter(toneTitle: "多角色升级版") }
        await waitUntil { backend.closedSessions.contains("sess-empty-stream") }
        XCTAssertEqual(streamPlayer.playedURLs.map(\.absoluteString), ["http://127.0.0.1:43211/whole"])
        XCTAssertFalse(notices.isEmpty)

        player.stop()
        await waitUntil { backend.closedSessions.contains("sess-whole") }
    }

    func testPreferencesPersistAcrossInstances() {
        let defaults = makeDefaults()
        let first = FanqieAudioPlayer(backend: nil, streamPlayer: FakeStreamPlayback(), systemPlayer: FakeSystemSpeech(), defaults: defaults)
        XCTAssertEqual(first.provider, .official)
        XCTAssertEqual(first.toneId, 80)
        XCTAssertFalse(first.preferStreamTTS)
        XCTAssertEqual(first.speed, 1.0)

        first.selectTone(51)
        first.setPreferStreamTTS(true)
        first.setProvider(.system)
        first.setSpeed(1.5)

        let second = FanqieAudioPlayer(backend: nil, streamPlayer: FakeStreamPlayback(), systemPlayer: FakeSystemSpeech(), defaults: defaults)
        XCTAssertEqual(second.provider, .system)
        XCTAssertEqual(second.toneId, 51)
        XCTAssertTrue(second.preferStreamTTS)
        XCTAssertEqual(second.speed, 1.5)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "FanqieAudioPlayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "condition was not satisfied within \(timeout)s")
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Int]())

    var recordedMs: [Int] {
        lock.withLock { $0 }
    }

    func record(_ ms: Int) {
        lock.withLock { $0.append(ms) }
    }
}

private final class FakeFanqieAudioBackend: FanqieAudioBackend, @unchecked Sendable {
    private struct State {
        var tonesCalls: [String] = []
        var playCalls: [(book: String, item: String, tone: Int64)] = []
        var streamRequests: [CoreFanqieAudioStreamRequest] = []
        var closedSessions: [String] = []
        var tonesHandler: (@Sendable (String) async throws -> CoreFanqieAudioTones)?
        var playHandler: (@Sendable (String, String, Int64) async throws -> CoreFanqieAudioPlay)?
        var streamHandler: (@Sendable (CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var tonesCalls: [String] { state.withLock { $0.tonesCalls } }
    var playCalls: [(book: String, item: String, tone: Int64)] { state.withLock { $0.playCalls } }
    var streamRequests: [CoreFanqieAudioStreamRequest] { state.withLock { $0.streamRequests } }
    var closedSessions: [String] { state.withLock { $0.closedSessions } }

    var tonesHandler: (@Sendable (String) async throws -> CoreFanqieAudioTones)? {
        get { state.withLock { $0.tonesHandler } }
        set { state.withLock { $0.tonesHandler = newValue } }
    }

    var playHandler: (@Sendable (String, String, Int64) async throws -> CoreFanqieAudioPlay)? {
        get { state.withLock { $0.playHandler } }
        set { state.withLock { $0.playHandler = newValue } }
    }

    var streamHandler: (@Sendable (CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream)? {
        get { state.withLock { $0.streamHandler } }
        set { state.withLock { $0.streamHandler = newValue } }
    }

    func fanqieAudioTones(book: String) async throws -> CoreFanqieAudioTones {
        let handler = state.withLock { st -> (@Sendable (String) async throws -> CoreFanqieAudioTones)? in
            st.tonesCalls.append(book)
            return st.tonesHandler
        }
        guard let handler else { return CoreFanqieAudioTones(bookId: book) }
        return try await handler(book)
    }

    func fanqieAudioPlay(book: String, item: String, tone: Int64) async throws -> CoreFanqieAudioPlay {
        let handler = state.withLock { st -> (@Sendable (String, String, Int64) async throws -> CoreFanqieAudioPlay)? in
            st.playCalls.append((book, item, tone))
            return st.playHandler
        }
        guard let handler else { throw URLError(.badServerResponse) }
        return try await handler(book, item, tone)
    }

    func fanqieAudioStream(_ request: CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream {
        let handler = state.withLock { st -> (@Sendable (CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream)? in
            st.streamRequests.append(request)
            return st.streamHandler
        }
        guard let handler else { throw URLError(.badServerResponse) }
        return try await handler(request)
    }

    func closePlay(sessionId: String) async throws {
        state.withLock { $0.closedSessions.append(sessionId) }
    }
}

@MainActor
private final class FakeStreamPlayback: FanqieAudioStreamPlayback {
    var onTimeUpdate: ((Int64, Int64) -> Void)?
    var onEnded: (() -> Void)?
    var onFailed: ((Error?) -> Void)?

    private(set) var playedURLs: [URL] = []
    private(set) var playedRates: [Float] = []
    private(set) var playedStartMs: [Int64] = []
    private(set) var seeksMs: [Int64] = []
    private(set) var resumeRates: [Float] = []
    private(set) var lastSetRate: (rate: Float, isPlaying: Bool)?
    private(set) var pauseCount = 0
    private(set) var stopCount = 0

    func play(url: URL, rate: Float, startAtMs: Int64) {
        playedURLs.append(url)
        playedRates.append(rate)
        playedStartMs.append(startAtMs)
    }

    func pause() { pauseCount += 1 }
    func resume(rate: Float) { resumeRates.append(rate) }
    func seek(toMs: Int64) { seeksMs.append(toMs) }
    func setRate(_ rate: Float, isPlaying: Bool) { lastSetRate = (rate, isPlaying) }
    func stop() { stopCount += 1 }

    func emitTime(posMs: Int64, durMs: Int64) { onTimeUpdate?(posMs, durMs) }
    func emitEnded() { onEnded?() }
    func emitFailed(_ error: Error? = nil) { onFailed?(error) }
}

@MainActor
private final class FakeSystemSpeech: FanqieSystemSpeechPlaying {
    var onParagraphChanged: ((Int) -> Void)?
    var onChapterFinished: (() -> Void)?

    private(set) var isSpeaking = false
    private(set) var isPaused = false
    private(set) var currentParagraphIndex = 0
    private(set) var spokenFrom: [Int] = []
    private(set) var lastRate: Float = 0

    func speak(_ paragraphs: [String], from index: Int) {
        isSpeaking = true
        isPaused = false
        currentParagraphIndex = index
        spokenFrom.append(index)

        NotificationCenter.default.post(name: .duoPlaybackWillStart, object: self)
        onParagraphChanged?(index)
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        isPaused = true
    }

    func resume() {
        guard isSpeaking, isPaused else { return }
        isPaused = false
        NotificationCenter.default.post(name: .duoPlaybackWillStart, object: self)
    }

    func stop() {
        isSpeaking = false
        isPaused = false
    }

    func setRate(_ newRate: Float) {
        lastRate = newRate
    }
}
