import Testing

/// The trait runs the tests it scopes one at a time only while recording:
/// `Fixtures/Concurrency`'s `SerializationTests.swift` and `OverlapTests.swift`.
extension AttributionTests {
    /// While recording, no two of the suite's test cases run at once, parameterized, unskippable and
    /// nested ones included, so none is marked overlapped; the fixture's tests fail otherwise. A
    /// listed test is cancelled without waiting for its turn, and a listed unskippable one waits and
    /// runs.
    @Test func runsScopedTestsOneAtATimeWhileRecording() throws {
        let records = try runFixture(
            .swiftPM,
            attributing: true,
            fixture: "Concurrency",
            filter: "SerializationTests",
            skipList: """
            ConcurrencyTests/SerializationTests/plain()
            ConcurrencyTests/SerializationTests/unskippable()
            """,
        )
        let tests = records.filter { $0.kind == .swiftTesting }

        #if compiler(>=6.3)
            #expect(tests.count == 6)
            #expect(!tests.contains { $0.name == "plain()" })
        #else
            #expect(tests.count == 7)
        #endif
        #expect(tests.count { $0.name == "parameterized(argument:)" } == 4)
        #expect(tests.contains { $0.suite == "SerializationTests/Nested" && $0.name == "nested()" })
        #expect(tests.contains { $0.name == "unskippable()" })
        #expect(!tests.contains { $0.overlapped })
        #expect(!tests.contains { $0.counters.isEmpty })
    }

    /// Without recording, the same tests run at the same time, as Swift Testing runs them: the
    /// fixture's tests fail unless two of them do.
    @Test func runsScopedTestsInParallelWithoutRecording() throws {
        #expect(try runFixture(.swiftPM, attributing: false, fixture: "Concurrency", filter: "SerializationTests").isEmpty)
    }
}
