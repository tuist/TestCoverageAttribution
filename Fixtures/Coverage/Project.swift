import ProjectDescription

/// This package's sources and the `Example` fixture as frameworks, with `Example`'s tests, so
/// `mise run test-coverage` can report their coverage to Tuist. In a Swift package Xcode links
/// them into the test bundles, where their code counts as test code.
let project = Project(
    name: "Coverage",
    targets: [
        .framework(
            name: "TestCoverageAttributionObserver",
            sources: "../../Sources/TestCoverageAttributionObserver/**",
            headers: .headers(public: "../../Sources/TestCoverageAttributionObserver/include/**"),
        ),
        .framework(
            name: "TestCoverageAttribution",
            sources: "../../Sources/TestCoverageAttribution/**",
            dependencies: [.target(name: "TestCoverageAttributionObserver")],
            // It imports Swift Testing, which Xcode only finds for test targets otherwise.
            settings: .settings(base: ["ENABLE_TESTING_SEARCH_PATHS": "YES"]),
        ),
        .framework(name: "Example", sources: "../Example/Sources/Example/**"),
        .tests(name: "ExampleTests"),
        .tests(name: "ExampleXCTestOnlyTests"),
    ],
)

extension Target {
    static func framework(
        name: String,
        sources: SourceFilesList,
        headers: Headers? = nil,
        dependencies: [TargetDependency] = [],
        settings: Settings? = nil,
    ) -> Target {
        .target(
            name: name,
            destinations: .macOS,
            product: .framework,
            bundleId: "dev.tuist.\(name)",
            deploymentTargets: .macOS("13.0"),
            sources: sources,
            headers: headers,
            dependencies: dependencies,
            settings: settings,
        )
    }

    static func tests(name: String) -> Target {
        .target(
            name: name,
            destinations: .macOS,
            product: .unitTests,
            bundleId: "dev.tuist.\(name)",
            deploymentTargets: .macOS("13.0"),
            sources: ["../Example/Tests/\(name)/**"],
            dependencies: [.target(name: "Example"), .target(name: "TestCoverageAttribution")],
        )
    }
}
