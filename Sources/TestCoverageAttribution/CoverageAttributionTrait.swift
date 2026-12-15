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
/// the suites with the trait run one at a time, and each runs its tests one at a time, as
/// `.serialized` does. A test only starts once it can run, so its duration and time limit are what
/// they'd be in a serial run; the time a suite waits for the others counts toward the suite's own
/// duration. Without recording it changes nothing about how tests run. Tests outside suites with
/// the trait still run alongside a scoped one, and the code they run is attributed to it as well.
public struct CoverageAttributionTrait: TestTrait, SuiteTrait, TestScoping {
    /// Whether a scope is already open around the running test case: a test in a suite nested in
    /// another that has the trait gets it once from each, and two scopes would mark it overlapped.
    @TaskLocal private static var isInScope = false

    /// Whether the running suite is nested in one that holds the queue.
    @TaskLocal private static var holdsQueue = false

    public var isRecursive: Bool {
        true
    }

    /// Every suite and test case. Swift Testing scopes a recursive trait only around test cases by
    /// default, but a suite is where tests can wait their turn before Swift Testing starts timing
    /// them.
    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase != nil ? self : nil
    }

    public func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void,
    ) async throws {
        #if canImport(TestCoverageAttributionObserver)
            if test.isSuite {
                guard test_coverage_attribution_is_recording(), !Self.holdsQueue else {
                    try await function()
                    return
                }
                try await scopeQueue.run {
                    try await Self.$holdsQueue.withValue(true) {
                        // Runs the suite's tests and nested suites one at a time, each starting
                        // once the one before has ended, before Swift Testing times it.
                        try await ParallelizationTrait.serialized.provideScope(for: test, testCase: nil, performing: function)
                    }
                }
                return
            }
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
            test_coverage_attribution_scope_begin(module, suite, name)
            defer { test_coverage_attribution_scope_end(module, suite, name) }
            try await Self.$isInScope.withValue(true) {
                try await function()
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

/// The queue the suites with the trait run through while recording.
private let scopeQueue = ScopeQueue<Void>()

/// Runs one suite at a time, in the order they arrive, without blocking a thread. It works like
/// the queue Swift Testing runs test cases through when `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`
/// limits parallelization, with a width of 1: it has no timeout of its own, and waiting ignores
/// cancellation, so a suite cancelled while it waits stops without running once its turn comes. A
/// test that waits for a test in another suite with the trait waits until its time limit ends it,
/// as it would in a serial run.
///
/// The generic parameter is unused: as with Swift Testing's `Serializer`, it keeps two copies of
/// the library in one process from defining the same Objective-C class.
private actor ScopeQueue<T> {
    private var isRunning = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run(_ body: @Sendable () async throws -> Void) async throws {
        if isRunning {
            await withCheckedContinuation { waiting.append($0) }
        }
        isRunning = true
        defer {
            // Hands the queue over while still running, so one arriving meanwhile waits its turn.
            if waiting.isEmpty {
                isRunning = false
            } else {
                waiting.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        try await body()
    }
}
