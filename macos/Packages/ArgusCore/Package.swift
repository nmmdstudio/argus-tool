// swift-tools-version: 6.0
// ArgusCore — shared engine for the Argus macOS app: metric models, telemetry
// collectors, SQLite persistence, exporters, and the active-device heartbeat.
//
// Verify: `swift test` from this directory (Swift Testing; no app boot needed).

import PackageDescription

let package = Package(
    name: "ArgusCore",
    platforms: [
        // TODO(M0): confirm minimum deployment (SMAppService needs 13+, Swift Charts 13+).
        .macOS(.v14)
    ],
    products: [
        .library(name: "ArgusCore", targets: ["ArgusCore"]),
        .executable(name: "argus-probe", targets: ["argus-probe"]),
    ],
    dependencies: [
        // TODO(M1): Add GRDB.swift once shared/schema/v1.sql lands (ROADMAP M0):
        //   .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0")
        // then add the product to the ArgusCore target below and implement
        // MetricsStore on top of it (WAL mode, migrations from shared/schema/v1.sql).
    ],
    targets: [
        .target(
            name: "ArgusCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "argus-probe",
            dependencies: ["ArgusCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "ArgusCoreTests",
            dependencies: ["ArgusCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
