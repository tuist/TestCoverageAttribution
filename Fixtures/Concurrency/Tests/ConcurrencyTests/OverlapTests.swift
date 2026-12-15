import Concurrency
import Foundation
import TestCoverageAttributionObserver
import Testing

/// Not serialized: the gates make its two tests run at the same time, with `second()` starting
/// first and ending last. They open their scopes through the functions the trait calls, since the
/// trait runs the tests it scopes one at a time while recording.
struct OverlapTests {
    private static let secondStarted = Gate()
    private static let firstFinished = Gate()

    @Test func first() async {
        await Self.secondStarted.wait()
        test_coverage_attribution_scope_begin("ConcurrencyTests", "OverlapTests", "first()")
        #expect(Steps.first() == 1)
        test_coverage_attribution_scope_end("ConcurrencyTests", "OverlapTests", "first()")
        Self.firstFinished.open()
    }

    @Test func second() async {
        test_coverage_attribution_scope_begin("ConcurrencyTests", "OverlapTests", "second()")
        #expect(Steps.second() == 2)
        Self.secondStarted.open()
        await Self.firstFinished.wait()
        #expect(Steps.third() == 3)
        test_coverage_attribution_scope_end("ConcurrencyTests", "OverlapTests", "second()")
    }
}

/// Opens once. `wait()` returns when it has, or after 10 seconds, so tests that don't run in
/// parallel finish anyway.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false

    func open() {
        lock.withLock { isOpen = true }
    }

    func wait() async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !lock.withLock({ isOpen }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
