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
        .target(name: "OpenFlowObjC"),
        .executableTarget(
            name: "OpenFlowMac",
            dependencies: ["OpenFlowCore", "OpenFlowObjC"],
            // AppKit/AVFoundation callbacks are bridged manually onto the main actor.
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Security"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(name: "OpenFlowCoreTests", dependencies: ["OpenFlowCore", "OpenFlowObjC"])
    ]
)

