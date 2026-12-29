// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "SpeakerSync",
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "SyncDSP", cSettings: [.unsafeFlags(["-O2"])],
                linkerSettings: [.linkedFramework("CoreAudio")]),
        .executableTarget(name: "SpeakerSync", dependencies: ["SyncDSP"]),
        .testTarget(name: "SyncDSPTests", dependencies: ["SyncDSP"]),
        .testTarget(name: "SpeakerSyncTests", dependencies: ["SpeakerSync", "SyncDSP"]),
    ]
)
