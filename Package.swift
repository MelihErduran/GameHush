// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GameHush",
    platforms: [.macOS(.v26)],
    targets: [
        // Contracts shared by every other target. No behavior beyond small helpers.
        .target(name: "GameHushCore"),
        .target(name: "GameHushDetection", dependencies: ["GameHushCore"]),
        .target(name: "GameHushActions", dependencies: ["GameHushCore"]),
        .target(name: "GameHushEngine", dependencies: ["GameHushCore"]),

        .executableTarget(
            name: "GameHush",
            dependencies: ["GameHushCore", "GameHushDetection", "GameHushActions", "GameHushEngine"]
        ),
        // Restores the shortcut if the app dies. Ships next to the app binary.
        .executableTarget(
            name: "gamehush-guard",
            dependencies: ["GameHushCore", "GameHushActions", "GameHushEngine"],
            path: "Sources/GameHushGuard"
        ),

        .testTarget(name: "GameHushCoreTests", dependencies: ["GameHushCore"]),
        .testTarget(name: "GameHushDetectionTests", dependencies: ["GameHushDetection"]),
        .testTarget(name: "GameHushActionsTests", dependencies: ["GameHushActions"]),
        .testTarget(name: "GameHushEngineTests", dependencies: ["GameHushEngine"]),
        // Written against the contracts only, by someone who has not read the engine.
        .testTarget(name: "GameHushContractTests", dependencies: ["GameHushCore", "GameHushEngine"]),
        .testTarget(name: "GameHushAppTests", dependencies: ["GameHush"]),
    ]
)
