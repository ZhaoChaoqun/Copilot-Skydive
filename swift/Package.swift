// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CopilotSkydive",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "CopilotSkydive", targets: ["CopilotSkydiveApp"]),
        .executable(name: "CopilotSkydiveEval", targets: ["CopilotSkydiveEval"])
    ],
    targets: [
        .target(
            name: "CopilotSkydive",
            path: "Sources/CopilotSkydive",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Accelerate"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "CopilotSkydiveApp",
            dependencies: ["CopilotSkydive"],
            path: "Sources/CopilotSkydiveApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "CopilotSkydiveEval",
            dependencies: ["CopilotSkydive"],
            path: "Sources/CopilotSkydiveEval",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "CopilotSkydiveTests",
            dependencies: ["CopilotSkydive", "CopilotSkydiveEval"],
            path: "Tests/CopilotSkydiveTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
