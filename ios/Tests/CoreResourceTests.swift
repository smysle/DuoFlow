import UIKit
import XCTest
@testable import DuoFlow

final class CoreResourceTests: XCTestCase {
    func testCoverPixelLimitClampsBeforeIntegerConversion() {
        XCTAssertEqual(CoverImageLoader.pixelLimit(nil), CoverImageLoader.maxThumbnailPixelSize)
        XCTAssertEqual(CoverImageLoader.pixelLimit(.nan), CoverImageLoader.maxThumbnailPixelSize)
        XCTAssertEqual(CoverImageLoader.pixelLimit(0.1), 1)
        XCTAssertEqual(CoverImageLoader.pixelLimit(.greatestFiniteMagnitude), CoverImageLoader.maxLightboxPixelSize)
    }

    @MainActor
    func testThumbnailPreservesAspectRatioAndRejectsInvalidData() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 80), format: format)
        let data = renderer.pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 80))
        }
        let result = try XCTUnwrap(CoverImageLoader.downsampleImage(from: data, maxPixelSize: 40))
        XCTAssertEqual(result.size, CGSize(width: 40, height: 20))
        XCTAssertNil(CoverImageLoader.downsampleImage(from: Data([0]), maxPixelSize: 40))
    }

    func testReaderHandoffUsesZeroBasedChapterIndex() {
        let card = MediaCard(source: .weread, id: "book")
        let detail = Detail(card: card, routes: [Route(id: "chapters", name: "目录", episodes: [
            Episode(index: 0, id: "101"), Episode(index: 2, id: "103"), Episode(index: 3, id: "")
        ])])
        func chapter(_ index: Int) -> String? {
            CompanionHandoffPayload(card: card, episode: index).readerItemId(in: detail)
        }
        XCTAssertEqual(chapter(0), "101")
        XCTAssertEqual(chapter(2), "103")
        XCTAssertNil(chapter(1))
        XCTAssertNil(chapter(3))
        XCTAssertNil(chapter(-1))
    }
}
