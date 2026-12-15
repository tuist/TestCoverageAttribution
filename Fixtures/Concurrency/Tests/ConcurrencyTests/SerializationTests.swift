import Concurrency
import Foundation
import TestCoverageAttribution
import Testing

/// Not serialized: a parameterized test, a plain one, an unskippable one, one in a nested suite
/// that has the trait again and two in another suite with the trait each check whether another of
/// them runs at the same time. While the process records none may, since the trait runs suites and
/// their tests one at a time; without recording they wait for two to run at once, as Swift Testing
/// runs them in parallel.
@Suite(.coverageAttribution)
struct SerializationTests {
    static let running = RunningTests()

    @Test(arguments: 1 ... 4) func parameterized(argument: Int) async throws {
        #expect(Steps.first() <= argument)
        try await Self.running.check()
    }

    @Test func plain() async throws {
        #expect(Steps.second() == 2)
        try await Self.running.check()
    }

    @Test(.unskippable) func unskippable() async throws {
        #expect(Steps.third() == 3)
        try await Self.running.check()
    }

    @Suite(.coverageAttribution)
    struct Nested {
        @Test func nested() async throws {
            #expect(Steps.first() == 1)
            try await SerializationTests.running.check()
        }
    }
}

@Suite(.coverageAttribution)
struct OtherSerializationTests {
    @Test func otherFirst() async throws {
        #expect(Steps.second() == 2)
        try await SerializationTests.running.check()
    }

    @Test func otherSecond() async throws {
        #expect(Steps.third() == 3)
        try await SerializationTests.running.check()
    }
}

/// Counts the tests that are in `check()` at once.
final class RunningTests: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var mostAtOnce = 0

    func check() async throws {
        let isRecording = ProcessInfo.processInfo.environment["TEST_COVERAGE_ATTRIBUTION_DIR"] != nil
        let atOnce = lock.withLock {
            count += 1
            mostAtOnce = max(mostAtOnce, count)
            return count
        }
        defer { lock.withLock { count -= 1 } }
        if isRecording {
            #expect(atOnce == 1)
            // Long enough for the others to start, if they could, and for a test that waited for
            // the others after it started to report a longer duration than it ran.
            try await Task.sleep(for: .milliseconds(200))
            #expect(lock.withLock { count } == 1)
        } else {
            let deadline = ContinuousClock.now + .seconds(10)
            while lock.withLock({ mostAtOnce }) < 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(lock.withLock { mostAtOnce } >= 2)
        }
    }
}
