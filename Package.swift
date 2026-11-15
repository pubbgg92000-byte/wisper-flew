// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenFlow",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OpenFlowCore", targets: ["OpenFlowCore"]),
        .executable(name: "OpenFlow", targets: ["OpenFlowMac"])
    ],
    targets: [
        .target(name: "OpenFlowCore"),
        .executableTarget(
            name: "OpenFlowMac",
            dependencies: ["OpenFlowCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(name: "OpenFlowCoreTests", dependencies: ["OpenFlowCore"])
    ]
)

