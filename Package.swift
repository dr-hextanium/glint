// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Quickbar",
    platforms: [.macOS("27.0")],
    targets: [
        .target(
            name: "QuickbarCore",
            resources: [.copy("Resources/emoji.json"), .copy("Resources/places.txt")]
        ),
        .executableTarget(name: "Quickbar", dependencies: ["QuickbarCore"]),
        .testTarget(
            name: "QuickbarCoreTests",
            dependencies: ["QuickbarCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "QuickbarTests", dependencies: ["Quickbar"]),
    ],
    swiftLanguageModes: [.v6]
)
