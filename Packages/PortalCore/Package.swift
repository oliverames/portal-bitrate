// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "PortalCore",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "PortalCore", targets: ["PortalCore"]),
        .library(name: "PortalEngine", targets: ["PortalEngine"]),
    ],
    targets: [
        .systemLibrary(name: "Cpcap", path: "Sources/Cpcap"),
        .target(name: "PortalCore"),
        .target(name: "PortalEngine", dependencies: ["PortalCore", "Cpcap"]),
        .testTarget(
            name: "PortalCoreTests",
            dependencies: ["PortalCore"],
            resources: [.copy("Golden")]
        ),
        .testTarget(name: "PortalEngineTests", dependencies: ["PortalEngine"]),
    ],
    swiftLanguageModes: [.v6]
)
