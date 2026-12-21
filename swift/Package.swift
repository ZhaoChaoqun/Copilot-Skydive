// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CopilotSkydive",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "CopilotSkydive", targets: ["CopilotSkydive"])
    ],
    targets: [
        .executableTarget(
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
        .testTarget(
            name: "CopilotSkydiveTests",
            dependencies: ["CopilotSkydive"],
            path: "Tests/CopilotSkydiveTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
