#if canImport(TestCoverageAttributionObserver)
    import Testing

    /// PROTOTYPE: called by the observer with the memory a `test` record's accessor just wrote, a
    /// test generator (Swift Testing's `Test.Generator`, a struct whose only field is this
    /// closure). It replaces the generator with one that adds ``CoverageAttributionTrait`` to the
    /// test function it returns, so every test gets the trait without the user writing it. Suites
    /// are left alone: each test function in them gets the trait itself.
    @_cdecl("test_coverage_attribution_wrap_generator")
    public func testCoverageAttributionWrapGenerator(_ generator: UnsafeMutableRawPointer) {
        typealias Generator = @Sendable () async -> Test
        let slot = generator.assumingMemoryBound(to: Generator.self)
        let original = slot.pointee
        slot.pointee = {
            var test = await original()
            if !test.isSuite, !test.traits.contains(where: { $0 is CoverageAttributionTrait }) {
                test.traits.append(CoverageAttributionTrait())
            }
            return test
        }
    }
#endif
