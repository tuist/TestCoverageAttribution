import Example
import XCTest

final class ClampingTests: XCTestCase {
    func testAtMost() {
        XCTAssertEqual(Clamping.atMost(3, limit: 2), 2)
        XCTAssertEqual(Clamping.atMost(1, limit: 2), 1)
    }
}
