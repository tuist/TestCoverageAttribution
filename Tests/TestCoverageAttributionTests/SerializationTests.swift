import Testing

/// The trait runs the tests it scopes one at a time only while recording:
/// `Fixtures/Concurrency`'s `SerializationTests.swift` and `OverlapTests.swift`.
extension AttributionTests {
    /// While recording, no two of the suites' test cases run at once, parameterized, unskippable,
    /// nested and other suites' ones included, so none is marked overlapped; the fixture's tests fail
    /// otherwise. Each starts only once it can run, so Swift Testing reports each as taking about
    /// the 200 ms it sleeps, not the time the others ran before it. A listed unskippable test runs.
    @Test func runsScopedTestsOneAtATimeWhileRecording() throws {
        var output = ""
        let records = try runFixture(
            .swiftPM,
            attributing: true,
            fixture: "Concurrency",
            filter: "SerializationTests",
            skipList: """
            ConcurrencyTests/SerializationTests/plain()
            ConcurrencyTests/SerializationTests/unskippable()
            """,
            standardOutput: { output = $0 },
        )
        let tests = records.filter { $0.kind == .swiftTesting }

        #if compiler(>=6.3)
            #expect(tests.count == 8)
            #expect(!tests.contains { $0.name == "plain()" })
        #else
            #expect(tests.count == 9)
        #endif
        // `✔ Test otherFirst() passed after 0.215 seconds.`: the cases before the last one ran for
        // well over a second.
        for name in ["unskippable()", "nested()", "otherFirst()", "otherSecond()"] {
            let line = output.split(separator: "\n").first { $0.contains("Test \(name) passed after") }
            let seconds = line?.split(separator: " ").dropLast().last.flatMap { Double($0) }
            #expect(try #require(seconds, "\(name) didn't pass:\n\(output)") < 1)
        }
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
