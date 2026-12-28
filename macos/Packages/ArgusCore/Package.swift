// swift-tools-version: 6.0
// ArgusCore — Apple-platform package split into:
//   - ArgusShared (macOS + iOS): Codable models, sync-v1 frames, TLS pinning, SyncClient, Bonjour
//   - ArgusCore   (macOS only):  collectors, PortMonitor, SQLite store, exporters, HostSyncServer
//
// Verify: `swift test` from this directory (Swift Testing; no app boot needed).

import PackageDescription

let package = Package(
    name: "ArgusCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "ArgusShared", targets: ["ArgusShared"]),
        .library(name: "ArgusCore", targets: ["ArgusCore"]),
        .executable(name: "argus-probe", targets: ["argus-probe"]),
    ],
    dependencies: [
        // TODO(Phase 2): Add GRDB.swift once persistent SQLite rollups land (ROADMAP Phase 2).
    ],
    targets: [
        .target(
            name: "ArgusShared",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "ArgusCore",
            dependencies: ["ArgusShared"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "argus-probe",
            dependencies: ["ArgusCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "ArgusCoreTests",
            dependencies: ["ArgusCore", "ArgusShared"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
