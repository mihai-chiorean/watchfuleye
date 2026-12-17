// ZoneSpecTests.swift — package-level tests for the shared ZoneSpec schema.
//
// The fixture is a copy of the synthetic detector/scene-zones/example.json, so
// the package is proven to decode the same document the detector ships as its
// example.

import Testing
@testable import SEVSchema

import Foundation

// MARK: - Fixtures

/// Full contract JSON (no template bytes needed — decode-only fields elided
/// where Codable allows). Mirrors the minimal valid document DetectorCore's
/// tests build, minus the parts ZoneSpec does not validate.
private let minimalContractJSON = """
{
  "schema": "swift-edge-vision.zone-spec/v1",
  "revision": 1,
  "version": 1,
  "camera_id": "example-camera",
  "frame_size": [1920, 1080],
  "calibration": {
    "reference_captured_at": "2026-01-01T00:00:00Z",
    "reference_image_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tap_size": [320, 180],
    "min_confident_landmarks": 3,
    "small_translation_max_px": 6,
    "large_translation_px": 25,
    "sustain_samples": 3,
    "max_rotation_degrees": 0.35,
    "max_scale_delta": 0.005
  },
  "calibration_landmarks": [],
  "zones": {}
}
"""

// MARK: - Fixture decode

@Test("Decodes the example zone-spec fixture")
func decodesAuthoritativeFixture() throws {
    let url = try #require(
        Bundle.module.url(forResource: "example-zone-spec", withExtension: "json"),
        "example-zone-spec.json must ship as a test resource"
    )
    let spec = try JSONDecoder().decode(ZoneSpec.self, from: Data(contentsOf: url))

    #expect(spec.schema == ZoneSpec.supportedSchema)
    #expect(spec.revision == 1)
    #expect(spec.version == 1)
    #expect(spec.cameraId == "example-camera")
    #expect(spec.frameSize == [1920, 1080])
    #expect(spec.author == "example")
    #expect(spec.calibrationLandmarks.count == 4)
    #expect(spec.calibrationLandmarks.map(\.name) == [
        "landmark_a",
        "landmark_b",
        "landmark_c",
        "landmark_d",
    ])
    #expect(Set(spec.zones.keys) == [
        "motorcycle_zone", "motorcycle_buffer_zone", "driveway_zone", "curb_bin_zone",
    ])
}

// MARK: - Round-trip

@Test("Round-trip encode then decode preserves the spec exactly")
func roundTripsThroughCodable() throws {
    let url = try #require(
        Bundle.module.url(forResource: "example-zone-spec", withExtension: "json")
    )
    let original = try JSONDecoder().decode(ZoneSpec.self, from: Data(contentsOf: url))

    let encoded = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(ZoneSpec.self, from: encoded)

    #expect(decoded == original)
}

// MARK: - Schema rejection

@Test("An unknown schema string still decodes (rejection stays in SceneZones)")
func unknownSchemaStringIsPreserved() throws {
    var json = try JSONSerialization.jsonObject(with: Data(minimalContractJSON.utf8))
    var object = try #require(json as? [String: Any])
    object["schema"] = "swift-edge-vision.zone-spec/v9"
    json = object
    let data = try JSONSerialization.data(withJSONObject: json)

    // Codable itself is schema-agnostic: an unfamiliar schema string decodes
    // into the struct, because DetectorCore's SceneZones (not Codable) is the
    // component that rejects it via LoadError.unsupportedSchema. The shared
    // package must not change that behavior — decoding here matches decoding
    // in DetectorCore today.
    let spec = try JSONDecoder().decode(ZoneSpec.self, from: data)
    #expect(spec.schema == "swift-edge-vision.zone-spec/v9")
}

@Test("A malformed document is rejected at the Codable layer")
func malformedDocumentIsRejected() {
    let missingSchema = """
    {
      "revision": 1,
      "version": 1,
      "camera_id": "example-camera",
      "frame_size": [1920, 1080],
      "calibration": {},
      "calibration_landmarks": [],
      "zones": {}
    }
    """
    #expect(throws: (any Error).self) {
        _ = try JSONDecoder().decode(ZoneSpec.self, from: Data(missingSchema.utf8))
    }
}
