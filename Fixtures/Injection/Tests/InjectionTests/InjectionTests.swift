import Injection
import TestCoverageAttribution
import Testing
import XCTest

@Test func freeFunction() {
    #expect(Work.free() == 1)
}

@Test(arguments: [1, 2, 3]) func parameterized(n: Int) {
    #expect(Work.parameterized(n) == n * 10)
}

@Suite struct Outer {
    @Test func outerTest() {
        #expect(Work.outer() == 2)
    }

    @Test("Display name") func named() {
        #expect(Work.outer() == 2)
    }

    @Suite struct Inner {
        @Test func innerTest() {
            #expect(Work.inner() == 3)
        }
    }
}

@Suite struct Skipping {
    // Listed in the skip file: cancelled before it runs.
    @Test func listed() {
        Issue.record("A listed test ran: \(Work.listed())")
    }

    // Listed too, but marked unskippable: it runs.
    @Test(.unskippable) func unskippableListed() {
        #expect(Work.unskippable() == 5)
    }
}

final class ClassicTests: XCTestCase {
    func testClassic() {
        XCTAssertEqual(Work.xctest(), 6)
    }
}
