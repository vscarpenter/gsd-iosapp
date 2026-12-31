// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GSDKit",
    platforms: [.iOS(.v26), .macOS(.v26), .watchOS(.v26)],
    products: [
        .library(name: "GSDModel", targets: ["GSDModel"]),
        .library(name: "GSDStore", targets: ["GSDStore"]),
        .library(name: "GSDWire", targets: ["GSDWire"]),
        .library(name: "GSDSync", targets: ["GSDSync"]),
        .library(name: "GSDSnapshot", targets: ["GSDSnapshot"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [
        // whats-new.json is a byte-identical copy of the web repo's lib/whats-new/whats-new.json
        // (every client's release notes); it ships in the build so What's New works offline.
        .target(name: "GSDModel", resources: [.copy("Resources/whats-new.json")]),
        .target(
            name: "GSDStore",
            dependencies: [
                "GSDModel",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // GRDB-free PocketBase wire layer (client, records, mapper, JWT, shared token) — what the
        // Share Extension links to push a task without the store. GSDSync builds on it.
        .target(name: "GSDWire", dependencies: ["GSDModel"]),
        .target(name: "GSDSync", dependencies: ["GSDModel", "GSDStore", "GSDWire"]),
        .target(name: "GSDSnapshot", dependencies: ["GSDModel"]),
        .testTarget(
            name: "GSDModelTests",
            dependencies: ["GSDModel"],
            // The capture-parser corpus is a byte-identical copy of the web repo's
            // tests/fixtures/cross-platform/capture-parser-corpus.json — both suites run
            // every case so the two parser implementations cannot drift apart unnoticed.
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "GSDStoreTests",
            dependencies: ["GSDStore"],
            // The cross-platform backup fixture is a byte-identical copy of the web repo's
            // tests/fixtures/cross-platform/. Both suites read the same file so neither can
            // drift into passing against a shape the other never writes.
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "GSDSyncTests",
            dependencies: ["GSDSync"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "GSDSnapshotTests",
            dependencies: ["GSDSnapshot"],
            // escalation-corpus.json is a byte-identical copy of the web repo's
            // tests/fixtures/cross-platform/ file; the watch mapping test runs it.
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "GSDWireTests",
            dependencies: ["GSDWire"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
