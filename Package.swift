// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ClaudeStatusAvatar",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "ClaudeStatusAvatar", targets: ["ClaudeStatusAvatar"]),
        .executable(name: "csa-hook", targets: ["csa-hook"]),
    ],
    targets: [
        // Pure logic shared by the hook and the app: the record on disk, how a
        // hook event changes it, how sessions roll up into per-project avatars.
        .target(name: "StatusCore"),
        // The binary Claude Code runs on every hook event. Foundation only, so it
        // starts fast; it never prints to stdout and always exits 0.
        .executableTarget(name: "csa-hook", dependencies: ["StatusCore"]),
        // The floating Liquid Glass window.
        .executableTarget(name: "ClaudeStatusAvatar", dependencies: ["StatusCore"],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "StatusCoreTests", dependencies: ["StatusCore"]),
    ],
    swiftLanguageModes: [.v5]
)
