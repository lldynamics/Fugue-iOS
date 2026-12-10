import XCTest
@testable import iOSBox

final class BookshelfChapterPositionTests: XCTestCase {
    func testOpeningAnOnlyOrFinalChapterReportsItsLocation() {
        XCTAssertEqual(BookshelfChapterPosition(savedIndex: 0, count: 1)?.number, 1)
        XCTAssertEqual(BookshelfChapterPosition(savedIndex: 1, count: 2)?.number, 2)
    }

    func testAbsentEmptyAndStaleLocationsAreNotInvented() {
        XCTAssertNil(BookshelfChapterPosition(savedIndex: nil, count: 1))
        XCTAssertNil(BookshelfChapterPosition(savedIndex: 0, count: 0))
        XCTAssertNil(BookshelfChapterPosition(savedIndex: -1, count: 2))
        XCTAssertNil(BookshelfChapterPosition(savedIndex: 2, count: 2))
    }
}
