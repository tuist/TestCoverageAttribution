import Example
import XCTest

final class HalvingTests: XCTestCase {
    func testHalf() {
        XCTAssertEqual(Halving.half(5, roundingUp: true), 3)
        XCTAssertEqual(Halving.half(5, roundingUp: false), 2)
    }
}
