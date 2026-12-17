import XCTest
@testable import DuoFlow

final class BrowseAuditTests: XCTestCase {
    func testPluginLayoutAndWaterfallPagination() throws {
        let data = Data(#"{"id":"notes","isPlugin":true,"layout":"waterfall"}"#.utf8)
        let info = try JSONDecoder().decode(ModeInfo.self, from: data)
        XCTAssertEqual(info.layout, "waterfall")
        let cards = [0.01, 2, 1.5, 0.75, 0].enumerated().map { index, ratio in
            MediaCard(source: info.id, id: String(index), extra: ["posterAspect": .double(ratio)])
        }
        XCTAssertEqual(cards[0].pluginPosterRatio, 0.5)
        XCTAssertNil(cards[4].pluginPosterRatio)
        let entries = stableCardEntries(cards)
        let initial = waterfallColumns(Array(entries.prefix(3)), count: 2)
        XCTAssertEqual(initial.map { $0.map(\.index) }, [[0], [1, 2]])
        let next = waterfallColumns(entries, count: 2)
        for column in initial.indices {
            XCTAssertTrue(next[column].map(\.id).starts(with: initial[column].map(\.id)))
        }
        XCTAssertEqual(next.flatMap { $0.map(\.index) }.sorted(), Array(cards.indices))
    }

    func testPluginAudioUsesCapabilitiesBeforeGroup() {
        let mode = CoreMode("custom")
        XCTAssertTrue(mode.isAudioMode(modeInfos: [ModeInfo(id: mode, capabilities: ["audio"])]))
        let reader = ModeInfo(id: mode, group: "read_listen", capabilities: [" Reader "], isPlugin: true)
        let book = MediaCard(source: mode, id: "b", isVertical: true)
        XCTAssertFalse(mode.isAudioMode(modeInfos: [reader]))
        XCTAssertTrue(book.isBook(in: [reader]))
        XCTAssertFalse(mode.supportsVerticalShortStage(card: book, modeInfo: reader))
        XCTAssertTrue(mode.isAudioMode(modeInfos: [ModeInfo(id: mode, group: "read_listen")]))
    }

    private func position(_ paragraph: Int) -> ReadProgress {
        ReadProgress(bookId: "book", itemId: "chapter", paragraph: paragraph)
    }

    @MainActor
    func testRepeatedFlushesWriteSamePositionOnce() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        var writes: [ReadProgress] = []
        let writer = ReaderProgressWriter.open(key) { writes.append($0) }
        let final = position(8)

        // 切后台、主动关闭及消失回调先后收到相同的段落。
        writer.submit(final)
        writer.submit(final)
        await writer.task?.value
        writer.submit(final)
        await writer.task?.value

        XCTAssertEqual(writes, [final])
    }

    @MainActor
    func testReopeningDuringSaveKeepsOnlyLatestPendingPosition() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        let first = position(2), middle = position(4), final = position(9)
        var writes: [ReadProgress] = []
        let writer = ReaderProgressWriter.open(key) { progress in
            if progress == first {
                // 在旧请求返回之前重开并连续翻页，不依赖定时器或网络。
                let reopened = ReaderProgressWriter.open(key) { _ in XCTFail("不应并行保存同一本书") }
                reopened.submit(middle)
                reopened.submit(final)
                reopened.submit(final)
                await Task.yield()
            }
            writes.append(progress)
        }
        writer.submit(first)
        await writer.task?.value

        XCTAssertEqual(writes, [first, final])
        let stillOpen = ReaderProgressWriter.open(key) { _ in }
        XCTAssertTrue(stillOpen === writer)
    }

    @MainActor
    func testViewsOpenedBeforeFirstWriteSharePendingSave() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        var writes: [ReadProgress] = []
        let first = ReaderProgressWriter.open(key) { writes.append($0) }
        let second = ReaderProgressWriter.open(key) { writes.append($0) }
        first.submit(position(1))
        second.submit(position(7))
        await second.task?.value

        // 两次提交之间没有挂起，写入开始前旧的位置已被替换。
        XCTAssertEqual(writes, [position(7)])
    }

    @MainActor
    func testTwoViewsShareLastSuccessfulProgressBetweenWrites() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        var writes: [ReadProgress] = []
        let first = ReaderProgressWriter.open(key) { writes.append($0) }
        let second = ReaderProgressWriter.open(key) { writes.append($0) }

        first.submit(position(2))
        await first.task?.value
        second.submit(position(5))
        await second.task?.value
        first.submit(position(2))
        await first.task?.value

        XCTAssertEqual(writes, [position(2), position(5), position(2)])
    }

    @MainActor
    func testWriterRegistryDoesNotRetainClosedReader() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        weak var released: ReaderProgressWriter?
        do {
            let writer = ReaderProgressWriter.open(key) { _ in }
            released = writer
        }
        XCTAssertNil(released)
    }

    func testScrollAppendRejectsOldChapterAfterJump() {
        // 第五章触底请求第六章，跳回第四章后，列表末尾期望的是第五章。
        let request = ReaderScrollAppendRequest(generation: 7, targetId: "6")
        XCTAssertTrue(request.isCurrent(generation: 7, nextId: "6"))
        XCTAssertFalse(request.isCurrent(generation: 8, nextId: "5"))
        XCTAssertFalse(request.isCurrent(generation: 7, nextId: "5"))
        XCTAssertFalse(request.isCurrent(generation: 8, nextId: "6"))
        XCTAssertFalse(request.isCurrent(generation: 7, nextId: nil))
    }

    @MainActor
    func testTurningBackDuringSaveRestoresEarlierPosition() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        let earlier = position(3), later = position(12)
        var writes: [ReadProgress] = []
        let writer = ReaderProgressWriter.open(key) { progress in
            if progress == later {
                let current = ReaderProgressWriter.open(key) { _ in XCTFail("应复用保存任务") }
                current.submit(earlier)
            }
            writes.append(progress)
        }
        writer.submit(earlier)
        await writer.task?.value
        writer.submit(later)
        await writer.task?.value

        XCTAssertEqual(writes, [earlier, later, earlier])
    }

    @MainActor
    func testFailedSaveCanRetrySamePosition() async {
        let key = ReaderProgressWriter.Key(client: ObjectIdentifier(self), source: .fanqie, bookId: "book")
        var attempts = 0
        let writer = ReaderProgressWriter.open(key) { _ in
            attempts += 1
            if attempts == 1 { throw CancellationError() }
        }
        writer.submit(position(6))
        await writer.task?.value
        writer.submit(position(6))
        await writer.task?.value
        XCTAssertEqual(attempts, 2)
    }
}
