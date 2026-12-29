// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Glint",
    platforms: [.macOS("27.0")],
    targets: [
        .target(
            name: "GlintCore",
            resources: [.copy("Resources/emoji.json"), .copy("Resources/places.txt")]
        ),
        .executableTarget(name: "Glint", dependencies: ["GlintCore"]),
        .testTarget(
            name: "GlintCoreTests",
            dependencies: ["GlintCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "GlintTests", dependencies: ["Glint"]),
    ],
    swiftLanguageModes: [.v6]
)
