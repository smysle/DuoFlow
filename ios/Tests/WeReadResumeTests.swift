import Foundation
import XCTest
@testable import DuoFlow

final class WeReadResumeTests: XCTestCase {
    private let book = MediaCard(source: .weread, id: "book")

    private func auth(_ id: String, name: String = "同名读者") -> AuthStatus {
        AuthStatus(modes: [CoreMode.weread.id: AuthModeStatus(signedIn: true, account: name, accountId: id)])
    }

    private func chapter() throws -> ReadChapter {
        let json = #"{"bookId":"book","itemId":"910","index":9,"paragraphs":["开篇","第二段","第三段正文"]}"#
        return try JSONDecoder().decode(ReadChapter.self, from: Data(json.utf8))
    }

    func testReopenTenthChapterAndFirstUpload() throws {
        let suite = "WeReadResumeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = try XCTUnwrap(WeReadResumeStore(book: book, auth: auth("甲"), defaults: defaults))
        let loaded = try chapter()
        let saved = try XCTUnwrap(WeReadBookmark.capture(
            bookId: book.id, chapter: loaded, paragraph: 2, charOffset: 3, confirmed: true
        ))
        store.save(saved)

        let reopened = try XCTUnwrap(WeReadResumeStore(book: book, auth: auth("甲", name: "新昵称"), defaults: defaults))
        let bookmark = try XCTUnwrap(reopened.bookmark(for: ""))
        XCTAssertEqual(bookmark.progress.itemId, "910")
        let position = try XCTUnwrap(bookmark.position(in: loaded))
        XCTAssertEqual(position.paragraph, 2)
        XCTAssertEqual(position.offset, 3)
        let first = WeReadBookmark.capture(
            bookId: book.id, chapter: loaded, paragraph: position.paragraph,
            charOffset: position.offset, confirmed: true
        )
        XCTAssertEqual(first?.progress, ReadProgress(bookId: "book", itemId: "910", paragraph: 2))
        XCTAssertNil(reopened.bookmark(for: "910"))
        XCTAssertNil(reopened.bookmark(for: "1"))

        let other = MediaCard(source: .weread, id: "other")
        XCTAssertNil(WeReadResumeStore(book: other, auth: auth("甲"), defaults: defaults)?.bookmark())
        XCTAssertNil(WeReadResumeStore(book: book, auth: auth("乙"), defaults: defaults)?.bookmark())
        XCTAssertNil(WeReadResumeStore(book: book, auth: auth(""), defaults: defaults))
        XCTAssertNil(WeReadResumeStore(book: MediaCard(source: .fanqie, id: "book"), auth: auth("甲")))
    }

    func testBookmarkRequiresStableAccountID() throws {
        let valid = Data(#"{"modes":{"weread":{"signedIn":true,"account":"同名读者","accountId":"42"}}}"#.utf8)
        let legacy = Data(#"{"modes":{"weread":{"signedIn":true,"account":"同名读者"}}}"#.utf8)
        let status = try JSONDecoder().decode(AuthStatus.self, from: valid)
        let old = try JSONDecoder().decode(AuthStatus.self, from: legacy)
        XCTAssertNotNil(WeReadResumeStore(book: book, auth: status))
        XCTAssertNil(WeReadResumeStore(book: book, auth: old))
    }

    func testDetailMatchesChapterIDAfterReordering() {
        let episodes = [Episode(index: 0, id: "910"), Episode(index: 1, id: "911")]
        var detail = Detail(card: book, routes: [Route(id: "toc", name: "目录", episodes: episodes)],
                            resumeEpisodeIndex: 1)
        let progress = ReadProgress(bookId: book.id, itemId: "910", paragraph: 2)
        WeReadBookmark(progress: progress, charOffset: 3).apply(to: &detail)
        XCTAssertEqual(detail.resumeRouteId, "toc")
        XCTAssertEqual(detail.resumeEpisodeIndex, 0)
    }

    func testResumeComparesCloudTimeAndKeepsLocalCharacterOffset() throws {
        let old = #"{"progress":{"bookId":"book","itemId":"910","paragraph":2},"charOffset":3}"#
        var local = try JSONDecoder().decode(WeReadBookmark.self, from: Data(old.utf8))
        XCTAssertNil(local.savedAt)
        var remote = try chapter()
        XCTAssertTrue(local.shouldRestore(over: remote))

        let json = #"{"bookId":"book","itemId":"911","paragraph":5,"progressAt":1797492077000}"#
        remote = try JSONDecoder().decode(ReadChapter.self, from: Data(json.utf8))
        XCTAssertFalse(local.shouldRestore(over: remote))
        local.savedAt = 1797492076000
        XCTAssertFalse(local.shouldRestore(over: remote))
        local.savedAt = 1797492078000
        XCTAssertTrue(local.shouldRestore(over: remote))

        remote.itemId = "910"
        remote.progressAt = 1797492079000
        XCTAssertFalse(local.shouldRestore(over: remote))
        remote.paragraph = 2
        XCTAssertTrue(local.shouldRestore(over: remote))
        remote.bookId = "other"
        XCTAssertFalse(local.shouldRestore(over: remote))
    }

    func testRejectsUnconfirmedFallbackWrongChapterAndLockedContent() throws {
        var loaded = try chapter()
        let progress = ReadProgress(bookId: book.id, itemId: "910", paragraph: 99)
        let bookmark = WeReadBookmark(progress: progress, charOffset: 20)
        XCTAssertEqual(bookmark.position(in: loaded)?.paragraph, 2)
        XCTAssertEqual(bookmark.position(in: loaded)?.offset, 0)
        loaded.itemId = "1"
        XCTAssertNil(bookmark.position(in: loaded))
        XCTAssertNil(WeReadBookmark.capture(
            bookId: book.id, chapter: loaded, paragraph: 0, charOffset: 0, confirmed: false
        ))
        loaded.itemId = "910"
        loaded.locked = true
        XCTAssertNil(bookmark.position(in: loaded))
        XCTAssertNil(WeReadBookmark.capture(
            bookId: book.id, chapter: loaded, paragraph: 0, charOffset: 0, confirmed: true
        ))
    }
}
