#if canImport(TestCoverageAttributionObserver)
    import TestCoverageAttributionObserver
#endif
import Testing

/// Attributes the code each Swift Testing test executes to that test, by marking where each test
/// starts and ends: Swift Testing has no observation center a library can join. It also skips the
/// tests the skip list names, by cancelling them before they run, unless they're marked
/// `.unskippable` (``SkippabilityTrait``).
///
/// The trait has to be added to every suite. Swift Testing runs tests in parallel within a process
/// by default, and tests that overlap get no evidence, so while the process records attribution
/// the trait runs the test cases it scopes one at a time, in the order they start. Without
/// recording it changes nothing about how tests run. Tests without the trait still run alongside
/// a scoped one, and the code they run is attributed to it as well.
public struct CoverageAttributionTrait: TestTrait, SuiteTrait, TestScoping {
    /// Whether a scope is already open around the running test case: a test in a suite nested in
    /// another that has the trait gets it once from each, and two scopes would mark it overlapped.
    @TaskLocal private static var isInScope = false

    public var isRecursive: Bool {
        true
    }

    public func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void,
    ) async throws {
        #if canImport(TestCoverageAttributionObserver)
            guard testCase != nil, !Self.isInScope else {
                try await function()
                return
            }
            let components = test.id.nameComponents
            let module = test.id.moduleName
            // Every suite the test is nested in, outermost first (`Outer/Inner`), the way the result
            // bundle and `-only-testing` name it; the innermost alone can't tell nested suites apart.
            let suite = components.dropLast().joined(separator: "/")
            // The name the result bundle reports the test under, which is the test's identity
            // everywhere else: its display name when it declares one, its function otherwise.
            let name = test.displayName ?? components.last ?? test.name
            let isListed = test_coverage_attribution_is_skipped(module, suite, name)
            if !SkippabilityTrait.isSkippable(test) {
                // It runs, listed or not, and the output says so, for the runner to stop listing it.
                test_coverage_attribution_report_unskippable(module, suite, name, isListed)
            } else if isListed {
                #if compiler(>=6.3)
                    // `Test.cancel` reports the test as skipped. Before Swift 6.3 a trait can only
                    // skip a test by not running it, which reports it as passed, so it runs instead.
                    try Test.cancel("Listed in TEST_COVERAGE_ATTRIBUTION_SKIP_FILE", sourceLocation: test.sourceLocation)
                #endif
            }
            // Queued after cancelling, so a listed test doesn't wait for its turn to be skipped.
            let holdsQueue = test_coverage_attribution_is_recording() ? await ScopeQueue.shared.enter() : false
            do {
                test_coverage_attribution_scope_begin(module, suite, name)
                defer { test_coverage_attribution_scope_end(module, suite, name) }
                try await Self.$isInScope.withValue(true) {
                    try await function()
                }
            } catch {
                if holdsQueue {
                    await ScopeQueue.shared.leave()
                }
                throw error
            }
            if holdsQueue {
                await ScopeQueue.shared.leave()
            }
        #else
            try await function()
        #endif
    }
}

extension Trait where Self == CoverageAttributionTrait {
    /// See ``CoverageAttributionTrait``.
    public static var coverageAttribution: Self {
        Self()
    }
}

/// Lets one scoped test case run at a time, first come, first served, without blocking a thread.
///
/// It can't tell a test that's slow from one waiting for another scoped test to do something,
/// which would never happen behind it. So once the test case first in line has waited
/// ``patience`` for the one running, it runs too, without the queue, and the next in line starts
/// waiting: such tests are slowed down and lose their evidence, as overlapping tests, instead of
/// hanging the run, and a test that runs longer than ``patience`` lets one more in each time.
private actor ScopeQueue {
    static let shared = ScopeQueue()

    static let patience = Duration.seconds(30)

    private var isHeld = false
    private var waiting: [(id: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextID: UInt64 = 0
    /// Lets the first in line past once it has waited ``patience``.
    private var timer: Task<Void, Never>?

    /// Waits for the caller's turn, and returns whether it holds the queue, which it then has to
    /// `leave()`, or ran out of patience.
    func enter() async -> Bool {
        guard isHeld else {
            isHeld = true
            return true
        }
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuation in
            waiting.append((id, continuation))
            if waiting.count == 1 {
                startTimer()
            }
        }
    }

    func leave() {
        guard !waiting.isEmpty else {
            isHeld = false
            timer?.cancel()
            return
        }
        waiting.removeFirst().continuation.resume(returning: true)
        startTimer()
    }

    private func startTimer() {
        timer?.cancel()
        guard let id = waiting.first?.id else { return }
        timer = Task {
            guard (try? await Task.sleep(for: Self.patience)) != nil else { return }
            runOutOfPatience(id)
        }
    }

    private func runOutOfPatience(_ id: UInt64) {
        guard waiting.first?.id == id else { return }
        waiting.removeFirst().continuation.resume(returning: false)
        startTimer()
    }
}
