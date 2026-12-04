// swift-tools-version:5.9
// Built with Command Line Tools only (no Xcode project); see scripts/build.sh.
import PackageDescription

let package = Package(
    name: "MacAudioBridge",
    platforms: [.macOS("14.2")],
    targets: [
        .target(name: "CAudioRing"),
        .target(name: "AudioBridgeCore", dependencies: ["CAudioRing"]),
        .executableTarget(name: "MacAudioBridge", dependencies: ["AudioBridgeCore"]),
        .executableTarget(name: "abtool", dependencies: ["AudioBridgeCore"]),
        .testTarget(name: "AudioBridgeCoreTests", dependencies: ["AudioBridgeCore", "CAudioRing"]),
    ]
)
