import Concurrency
import Foundation
import TestCoverageAttribution
import Testing

/// Not serialized: each test waits for the other, which the trait's queue makes wait in turn, so
/// they only finish once it lets the one waiting run alongside: they then run at the same time,
/// with `second()` starting first and ending last.
@Suite(.coverageAttribution)
struct OverlapTests {
    private static let secondStarted = Gate()
    private static let firstFinished = Gate()

    @Test func first() async {
        await Self.secondStarted.wait()
        #expect(Steps.first() == 1)
        Self.firstFinished.open()
    }

    @Test func second() async throws {
        #expect(Steps.second() == 2)
        Self.secondStarted.open()
        await Self.firstFinished.wait()
        // Lets first()'s scope end before this one does.
        try await Task.sleep(for: .milliseconds(200))
        #expect(Steps.third() == 3)
    }
}

/// Opens once. `wait()` returns `true` when it has, or `false` after `timeout`, so tests that don't
/// run in parallel finish anyway. The default outlasts the trait queue's patience.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false

    func open() {
        lock.withLock { isOpen = true }
    }

    @discardableResult
    func wait(timeout: Duration = .seconds(60)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !lock.withLock({ isOpen }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return lock.withLock { isOpen }
    }
}
