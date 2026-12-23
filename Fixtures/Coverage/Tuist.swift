import ProjectDescription

let tuist = Tuist(
    fullHandle: "tuist/testcoverageattribution",
    testInsights: .testInsights(
        coverage: .coverage(upload: true, paths: ["**", "../../Sources/**", "../Example/**"]),
        selectiveTesting: .selectiveTesting(strategy: .coverage()),
    ),
    project: .tuist(generationOptions: .options(coverage: .coverage(enabled: true))),
)
