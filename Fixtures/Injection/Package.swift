// swift-tools-version: 6.1

import PackageDescription

// No test here has the `.coverageAttribution` trait: the observer adds it to every test.
let package = Package(
    name: "Injection",
    platforms: [.macOS(.v13), .iOS(.v16)],
    dependencies: [
        .package(path: "../.."),
    ],
    targets: [
        .target(name: "Injection"),
        .testTarget(
            name: "InjectionTests",
            dependencies: [
                "Injection",
                .product(name: "TestCoverageAttribution", package: "TestCoverageAttribution"),
            ],
        ),
    ],
)
