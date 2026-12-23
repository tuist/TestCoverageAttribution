import ProjectDescription

// The fixture packages run this package's own code, so `mise run test-coverage` runs them through
// Tuist to report their coverage and skip the tests a change can't affect.
let tuist = Tuist(
    fullHandle: "tuist/testcoverageattribution",
    testInsights: .testInsights(
        // `Fixtures/UITests` and `Fixtures/StaticArchive` don't report coverage. The root's files
        // keep `Package.swift` and `.xcode-version` tracked.
        coverage: .coverage(
            upload: true,
            paths: ["*", "Sources/**", "Fixtures/Example/**", "Fixtures/Concurrency/**"],
        ),
        selectiveTesting: .selectiveTesting(strategy: .coverage()),
    ),
    project: .xcode(),
)
