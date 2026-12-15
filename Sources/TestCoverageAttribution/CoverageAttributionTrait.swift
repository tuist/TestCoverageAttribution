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
            @Sendable func scoped() async throws {
                test_coverage_attribution_scope_begin(module, suite, name)
                defer { test_coverage_attribution_scope_end(module, suite, name) }
                try await Self.$isInScope.withValue(true) {
                    try await function()
                }
            }
            // Queued after cancelling, so a listed test doesn't wait for its turn to be skipped.
            if test_coverage_attribution_is_recording() {
                try await scopeQueue.run { try await scoped() }
            } else {
                try await scoped()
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

/// The queue the trait runs scoped test cases through while recording.
private let scopeQueue = ScopeQueue<Void>()

/// Runs one scoped test case at a time, in the order they arrive, without blocking a thread. It
/// works like the queue Swift Testing runs test cases through when parallelization is off or
/// `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH` limits it, with a width of 1:
///
/// - It has no timeout of its own. A test case that waits for another scoped test case to do
///   something waits forever behind it, as it would with parallelization off, until a time limit
///   (`.timeLimit`, or `--maximum-test-time-limit`/`--default-test-time-limit`) cancels one of them.
/// - Waiting ignores cancellation. A test case cancelled while it waits, such as by its time limit,
///   stops once its turn comes, without running, as Swift Testing stops a test case it cancelled
///   before it started.
/// - Unlike Swift Testing's queue, it runs inside the test case: the time a test case waits counts
///   toward its time limit and the duration Swift Testing reports for it.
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
