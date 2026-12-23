import Example
import XCTest

final class ComparisonTests: XCTestCase {
    func testLarger() {
        XCTAssertEqual(Comparison.larger(3, 2), 3)
        XCTAssertEqual(Comparison.larger(2, 3), 3)
    }
}
