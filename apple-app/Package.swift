// swift-tools-version: 6.0
import Foundation
import PackageDescription

var testSwiftSettings: [SwiftSetting] = []
let cltTestingMacroPlugin = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if FileManager.default.fileExists(atPath: cltTestingMacroPlugin) {
    testSwiftSettings.append(
        .unsafeFlags(["-load-plugin-library", cltTestingMacroPlugin])
    )
}

let package = Package(
    name: "POTagsAppleApp",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .library(
            name: "POTagsCore",
            targets: ["POTagsCore"]
        ),
        .executable(
            name: "POTagsApp",
            targets: ["POTagsApp"]
        )
    ],
    targets: [
        .target(
            name: "POTagsCore",
            path: "Sources/POTagsCore"
        ),
        .executableTarget(
            name: "POTagsApp",
            dependencies: ["POTagsCore"],
            path: "Sources/POTagsApp"
        ),
        .testTarget(
            name: "POTagsCoreTests",
            dependencies: ["POTagsCore"],
            path: "Tests/POTagsCoreTests",
            swiftSettings: testSwiftSettings
        )
    ]
)
