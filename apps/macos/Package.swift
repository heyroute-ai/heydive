// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HeyDive",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "HeyDiveCore", targets: ["HeyDiveCore"]),
        .library(name: "HeyDiveOverlayKit", targets: ["HeyDiveOverlayKit"]),
        .library(name: "HeyDiveInputEngine", targets: ["HeyDiveInputEngine"]),
        .library(name: "HeyDiveMediaTransport", targets: ["HeyDiveMediaTransport"]),
        .library(name: "HeyDiveCapsuleUI", targets: ["HeyDiveCapsuleUI"]),
        .executable(name: "HeyDive", targets: ["HeyDiveApp"])
    ],
    targets: [
        .target(
            name: "HeyDiveCore",
            path: "Sources/HeyDiveCore"
        ),
        .target(
            name: "HeyDiveOverlayKit",
            dependencies: ["HeyDiveCore"],
            path: "Sources/HeyDiveOverlayKit"
        ),
        .target(
            name: "HeyDiveInputEngine",
            dependencies: ["HeyDiveCore", "HeyDiveOverlayKit"],
            path: "Sources/HeyDiveInputEngine"
        ),
        .target(
            name: "HeyDiveMediaTransport",
            dependencies: ["HeyDiveCore"],
            path: "Sources/HeyDiveMediaTransport"
        ),
        .target(
            name: "HeyDiveCapsuleUI",
            dependencies: [
                "HeyDiveCore",
                "HeyDiveOverlayKit",
                "HeyDiveInputEngine",
                "HeyDiveMediaTransport"
            ],
            path: "Sources/HeyDiveCapsuleUI"
        ),
        .executableTarget(
            name: "HeyDiveApp",
            dependencies: [
                "HeyDiveCore",
                "HeyDiveCapsuleUI"
            ],
            path: "Sources/HeyDiveApp"
        ),
        .executableTarget(
            name: "HeyDiveSelfTest",
            dependencies: ["HeyDiveCore", "HeyDiveMediaTransport"],
            path: "Tests/HeyDiveSelfTest"
        ),
        .executableTarget(
            name: "HeyDiveLatencyBench",
            dependencies: ["HeyDiveMediaTransport"],
            path: "Tests/HeyDiveLatencyBench"
        )
    ]
)
