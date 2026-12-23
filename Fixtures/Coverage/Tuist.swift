import ProjectDescription

let tuist = Tuist(
    fullHandle: "tuist/testcoverageattribution",
    testInsights: .testInsights(
        // Most of this package only runs while each test's coverage is recorded, so every run
        // records it: otherwise the runs that don't would look like a drop.
        coverage: .coverage(upload: true, scope: .test, paths: ["**", "../../Sources/**", "../Example/**"]),
        selectiveTesting: .selectiveTesting(strategy: .coverage()),
    ),
    project: .tuist(generationOptions: .options(coverage: .coverage(enabled: true))),
)
