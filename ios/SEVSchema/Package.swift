// swift-tools-version: 6.2
import PackageDescription

// SEVSchema — the Codable types for the ZoneSpec wire schema
// (`swift-edge-vision.zone-spec/v1`), used by the iPhone app (ios/SEVLabeler).
// The types mirror the ones in detector/Sources/DetectorCore/SceneZones.swift,
// so the app decodes the same JSON the detector loads.
//
// Foundation only: no dependencies, no Crypto, no GStreamer. The SHA-256
// canonical hashing of a spec stays in DetectorCore (SceneZones), which
// depends on swift-crypto; this package deliberately does not.
let package = Package(
    name: "SEVSchema",
    platforms: [.iOS(.v17), .macOS(.v15)],
    products: [
        .library(name: "SEVSchema", targets: ["SEVSchema"]),
    ],
    targets: [
        .target(
            name: "SEVSchema",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "SEVSchemaTests",
            dependencies: ["SEVSchema"],
            resources: [
                .copy("Fixtures/example-zone-spec.json"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
