internal import Foundation
internal import Testing
internal import SEVSchema

@testable import SEVLabeler

@Suite("Native operations contract")
struct OperationsModelsTests {
  @Test("detection stream decodes scene validity and additive fields")
  func decodesDetectionFrame() throws {
    let data = Data(
      """
      {
        "frameNum": 7,
        "ptsNs": 123456,
        "timestampMs": 456789,
        "detections": [{"classId": 1, "confidence": 0.92, "x": 10, "y": 20, "w": 30, "h": 40, "trackId": 9}],
        "scene_validity": {"level": "invalid", "reason": "manual_recalibration_required", "confident_landmarks": 4, "total_landmarks": 5},
        "future_field": {"safe": true}
      }
      """.utf8
    )
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase

    let frame = try decoder.decode(DetectionFrame.self, from: data)

    #expect(frame.detections.count == 1)
    #expect(frame.detections[0].label == "Motorcycle")
    #expect(frame.sceneValidity?.reason == "manual_recalibration_required")
    #expect(frame.sceneValidity?.confidentLandmarks == 4)
  }

  @Test("live legend contains only unique classes in the current matched frame")
  func buildsCurrentFrameLegend() throws {
    let frame = try decodeDetection(
      """
      {
        "detections": [
          {"classId": 3, "confidence": 0.88, "x": 1, "y": 2, "w": 3, "h": 4},
          {"classId": 1, "confidence": 0.92, "x": 10, "y": 20, "w": 30, "h": 40},
          {"classId": 3, "confidence": 0.81, "x": 5, "y": 6, "w": 7, "h": 8}
        ]
      }
      """
    )

    let legend = LiveDetectionLegendItem.current(in: frame.detections)

    #expect(legend.map(\.label) == ["Motorcycle", "Person"])
    #expect(legend.map(\.tint) == [.teal, .amber])
  }

  @Test("live legend stays bounded and collapses unknown classes")
  func boundsCurrentFrameLegend() throws {
    let unknownFrame = try decodeDetection(
      """
      {
        "detections": [
          {"classId": 1, "confidence": 0.9, "x": 1, "y": 1, "w": 1, "h": 1},
          {"classId": 500, "confidence": 0.8, "x": 2, "y": 2, "w": 2, "h": 2},
          {"classId": 900, "confidence": 0.7, "x": 3, "y": 3, "w": 3, "h": 3}
        ]
      }
      """
    )
    #expect(
      LiveDetectionLegendItem.current(in: unknownFrame.detections).map(\.label)
        == ["Motorcycle", "Other"]
    )

    let crowdedFrame = try decodeDetection(
      """
      {
        "detections": [
          {"classId": 0, "confidence": 0.9, "x": 1, "y": 1, "w": 1, "h": 1},
          {"classId": 1, "confidence": 0.9, "x": 2, "y": 2, "w": 1, "h": 1},
          {"classId": 2, "confidence": 0.9, "x": 3, "y": 3, "w": 1, "h": 1},
          {"classId": 3, "confidence": 0.9, "x": 4, "y": 4, "w": 1, "h": 1},
          {"classId": 4, "confidence": 0.9, "x": 5, "y": 5, "w": 1, "h": 1}
        ]
      }
      """
    )
    #expect(LiveDetectionLegendItem.current(in: crowdedFrame.detections).isEmpty)
    #expect(LiveDetectionLegendItem.renderableCatalog.count == 12)
  }

  @Test("v2 identity only qualifies a complete valid tuple")
  func validatesV2OverlayIdentity() throws {
    let frame = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "3b12f1df-5232-4804-897e-917bf397618a",
        "sourceRtpTimestamp90k": 4294967295,
        "detections": []
      }
      """
    )

    guard case .qualified(let identity) = frame.overlayIdentityValidation else {
      Issue.record("Expected a complete v2 identity to qualify")
      return
    }
    #expect(identity.streamEpoch.uuidString.lowercased() == "3b12f1df-5232-4804-897e-917bf397618a")
    #expect(identity.sourceRtpTimestamp90k == .max)
  }

  @Test("identity status omission and nullability rules fail closed without dropping detections")
  func rejectsMalformedOptionalIdentityWithoutDroppingFrame() throws {
    let unavailableWithTuple = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "unavailable",
        "streamEpoch": "3b12f1df-5232-4804-897e-917bf397618a",
        "sourceRtpTimestamp90k": 1,
        "detections": [{"classId": 1, "confidence": 0.92, "x": 10, "y": 20, "w": 30, "h": 40}]
      }
      """
    )
    let malformedTimestamp = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "3b12f1df-5232-4804-897e-917bf397618a",
        "sourceRtpTimestamp90k": "not-a-number",
        "detections": [{"classId": 3, "confidence": 0.88, "x": 1, "y": 2, "w": 3, "h": 4}]
      }
      """
    )
    let nonV4Epoch = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "3b12f1df-5232-1804-897e-917bf397618a",
        "sourceRtpTimestamp90k": 1,
        "detections": []
      }
      """
    )

    #expect(unavailableWithTuple.overlayIdentityValidation == .malformed)
    #expect(malformedTimestamp.overlayIdentityValidation == .malformed)
    #expect(malformedTimestamp.detections.first?.label == "Person")
    #expect(nonV4Epoch.overlayIdentityValidation == .malformed)
  }

  @Test("unknown additive identity statuses remain decode-safe and ineligible")
  func keepsUnknownIdentityStatusOpen() throws {
    let frame = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "future_status",
        "detections": []
      }
      """
    )

    #expect(frame.overlayIdentityStatus == .unknown("future_status"))
    #expect(frame.overlayIdentityValidation == .unknownStatus)
  }

  @Test("native timestamp normalization preserves high-bit and wrap values")
  func normalizesNativeRTPBitPattern() {
    #expect(
      OverlayFrameIdentity.sourceRtpTimestamp90k(fromNativeFrameTimestamp: 0x7fff_ffff)
        == 2_147_483_647)
    #expect(
      OverlayFrameIdentity.sourceRtpTimestamp90k(fromNativeFrameTimestamp: Int32.min)
        == 2_147_483_648)
    #expect(OverlayFrameIdentity.sourceRtpTimestamp90k(fromNativeFrameTimestamp: -1) == .max)
    #expect(OverlayFrameIdentity.sourceRtpTimestamp90k(fromNativeFrameTimestamp: 0) == 0)
  }

  @Test("metadata ring only returns exact same-epoch tuples and rejects conflicts")
  func exactMatchRingDoesNotGuessAcrossEpochs() throws {
    let first = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "3b12f1df-5232-4804-897e-917bf397618a",
        "sourceRtpTimestamp90k": 2147483648,
        "detections": [{"classId": 1, "confidence": 0.92, "x": 10, "y": 20, "w": 30, "h": 40}]
      }
      """
    )
    let conflict = try decodeDetection(
      """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "3b12f1df-5232-4804-897e-917bf397618a",
        "sourceRtpTimestamp90k": 2147483648,
        "detections": []
      }
      """
    )
    let otherEpoch = OverlayFrameIdentity(
      streamEpoch: try #require(UUID(uuidString: "4e1f11df-5232-4804-897e-917bf397618a")),
      sourceRtpTimestamp90k: 2_147_483_648
    )
    var ring = QualifiedOverlayMetadataRing()

    #expect(ring.insert(first) == .inserted)
    guard case .qualified(let firstIdentity) = first.overlayIdentityValidation else {
      Issue.record("Expected a valid first tuple")
      return
    }
    #expect(ring.exactDetections(for: firstIdentity)?.count == 1)
    #expect(ring.exactDetections(for: otherEpoch) == nil)
    #expect(ring.insert(first) == .duplicate)
    #expect(ring.insert(conflict) == .conflict)
  }

  @Test("the shipped live surface cannot enable overlays from metadata alone")
  func nativeOverlayReleaseGateDefaultsDark() {
    #expect(!NativeOverlayQualification.disabled.permitsRendering)
    #expect(
      NativeOverlayQualification(
        hasGatewayWHEPPath: true,
        hasAtomicCompositor: true,
        hasSignedIPhoneEvidence: false
      ).permitsRendering == false
    )
  }

  @Test("zone edits preserve additive authoritative fields")
  func preservesAdditiveZoneFields() throws {
    var document = try ZoneSpecDocument(data: sampleZoneSpec)
    try document.moveVertex(zoneName: "driveway_zone", index: 0, to: SourcePoint(x: 22, y: 33))

    let encoded = try document.encodedData()
    let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    let additive = object?["additive"] as? [String: Any]
    let zones = object?["zones"] as? [String: Any]
    let zone = zones?["driveway_zone"] as? [String: Any]
    let polygon = zone?["polygon"] as? [[Double]]

    #expect(additive?["future"] as? String == "preserve me")
    #expect(polygon?.first == [22, 33])
  }

  @Test("shared ZoneSpec and ZoneSpecDocument read the same document identically")
  func sharedSchemaAgreesWithZoneSpecDocument() throws {
    // A sample the shared ZoneSpec can fully decode too (the raw
    // sampleZoneSpec fixture omits required calibration keys on purpose).
    let sample = fullyDecodableZoneSpec
    let document = try ZoneSpecDocument(data: sample)
    let shared = try JSONDecoder().decode(ZoneSpec.self, from: sample)

    #expect(document.revision == shared.revision)
    #expect(document.cameraID == shared.cameraId)
    #expect(document.frameSize == SourceFrameSize(width: 200, height: 100))
    #expect(
      document.frameSize
        == SourceFrameSize(width: Double(shared.frameSize[0]), height: Double(shared.frameSize[1]))
    )

    let sharedZones = shared.zones.keys.sorted().map { name in
      ZonePolygon(name: name, points: shared.zones[name]!.polygon.map { SourcePoint(x: $0[0], y: $0[1]) })
    }
    #expect(document.zones == sharedZones)

    let sharedLandmarks = shared.calibrationLandmarks.enumerated().map { index, landmark in
      ZoneLandmark(index: index, name: landmark.name, point: SourcePoint(x: Double(landmark.px[0]), y: Double(landmark.px[1])))
    }
    #expect(document.landmarks == sharedLandmarks)
  }

  @Test("zone edits through the shared schema update the readers to the encoded root")
  func mutationsUpdateReadersToEncodedRoot() throws {
    // The authoritative fixture fully decodes as a ZoneSpec, so this test
    // exercises the shared-schema reader path (the minimal sampleZoneSpec
    // fixture keeps the JSONValue fallback path alive below).
    var document = try ZoneSpecDocument(data: fixtureZoneSpec)

    try document.moveVertex(zoneName: "driveway_zone", index: 0, to: SourcePoint(x: 11, y: 22))
    #expect(document.zones.first(where: { $0.name == "driveway_zone" })?.points.first == SourcePoint(x: 11, y: 22))
    try document.moveLandmark(index: 0, to: SourcePoint(x: 42, y: 43))
    #expect(document.landmarks.first(where: { $0.index == 0 })?.point == SourcePoint(x: 42, y: 43))
    try document.applyCameraRepin(
      movedLandmarks: [
        0: SourcePoint(x: 900, y: 200),
        1: SourcePoint(x: 1000, y: 220),
      ]
    )

    // The readers must return the edited geometry, not the pre-edit bytes.
    // The repin maps every zone vertex through the landmark transform, so
    // the edited vertex leaves (11, 22).
    let zones = document.zones
    #expect(zones.first(where: { $0.name == "driveway_zone" })?.points.first != SourcePoint(x: 11, y: 22))
    #expect(document.landmarks.first(where: { $0.index == 0 })?.point == SourcePoint(x: 900, y: 200))
    #expect(document.landmarks.first(where: { $0.index == 1 })?.point == SourcePoint(x: 1000, y: 220))

    // …and must agree with what a PUT will send (a fresh document from the
    // same encoded bytes) after every mutation.
    let fresh = try ZoneSpecDocument(data: document.encodedData())
    #expect(zones == fresh.zones)
    #expect(document.landmarks == fresh.landmarks)
    #expect(document == fresh)
  }

  @Test("ZoneSpecDocument built from data and from Codable decoding of the same bytes compare equal")
  func documentsFromDataAndCodableCompareEqual() throws {
    let sample = fixtureZoneSpec
    let fromData = try ZoneSpecDocument(data: sample)
    let fromCodable = try JSONDecoder().decode(ZoneSpecDocument.self, from: sample)

    #expect(fromData == fromCodable)
    #expect(fromData.revision == fromCodable.revision)
    #expect(fromData.zones == fromCodable.zones)
    #expect(fromData.landmarks == fromCodable.landmarks)
  }

  @Test("camera repin transforms zones and landmark positions together")
  func appliesRepinAtomically() throws {
    var document = try ZoneSpecDocument(data: sampleZoneSpec)
    try document.applyCameraRepin(
      movedLandmarks: [
        0: SourcePoint(x: 15, y: 15),
        1: SourcePoint(x: 115, y: 15),
      ]
    )

    #expect(document.zones.first?.points.first == SourcePoint(x: 20, y: 20))
    #expect(document.landmarks[0].point == SourcePoint(x: 15, y: 15))
    #expect(document.landmarks[1].point == SourcePoint(x: 115, y: 15))
  }

  @Test("operational URLs remain gateway-relative")
  func usesGatewayRelativeOperationalURLs() throws {
    let endpoint = try GatewayEndpoint("https://gateway.example")

    #expect(
      endpoint.liveHLSURL.absoluteString
        == "https://gateway.example/webrtc/api/stream.m3u8?src=relayed")
    #expect(
      endpoint.detectionStreamURL.absoluteString
        == "https://gateway.example/detector/api/detections/stream")
    #expect(endpoint.zoneSpecURL.absoluteString == "https://gateway.example/zones/spec.json")
    #expect(
      endpoint.zoneRegistrationURL.absoluteString
        == "https://gateway.example/detector/api/zones/registration")
    #expect(
      endpoint.zoneRegistrationSampleURL.absoluteString
        == "https://gateway.example/detector/api/zones/registration/sample")
    #expect(
      endpoint.zoneBaselineURL(fresh: true).absoluteString
        == "https://gateway.example/zones/baseline.jpg?fresh=1")
  }

  @Test("registration reports tolerate additive fields and preserve runtime-only transform")
  func decodesRegistrationReportAndInvertsTransform() throws {
    let data = Data(
      """
      {
        "automatic_recovery_enabled": true,
        "scene_validity": {
          "level": "valid",
          "reason": "automatic_registration_applied",
          "translation_x_px": 10,
          "translation_y_px": -5,
          "rotation_degrees": 0,
          "scale": 1,
          "residual_px": 2.5,
          "zone_spec": {
            "schema": "swift-edge-vision.zone-spec/v1",
            "revision": 8,
            "content_sha256": "abc",
            "camera_id": "test-camera"
          },
          "future_field": "safe"
        },
        "landmarks": [{
          "name": "left",
          "confident": true,
          "inlier": true,
          "reference_x_px": 5,
          "reference_y_px": 5,
          "matched_x_px": 15,
          "matched_y_px": 0,
          "score": 0.8,
          "future_field": 1
        }],
        "future_top_level": true
      }
      """.utf8
    )
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let report = try decoder.decode(ZoneRegistrationReport.self, from: data)
    let scene = try #require(report.sceneValidity)
    let transform = try #require(ZoneRegistrationTransform(sceneValidity: scene))

    #expect(report.landmarks.first?.matchedPoint == SourcePoint(x: 15, y: 0))
    #expect(transform.apply(SourcePoint(x: 5, y: 5)) == SourcePoint(x: 15, y: 0))
    #expect(transform.inverted(SourcePoint(x: 15, y: 0)) == SourcePoint(x: 5, y: 5))
  }

  @Test("zone drafts retain revision token and camera shift moves")
  func retainsZoneDraft() async throws {
    let suite = "ZoneDraftTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let endpoint = try GatewayEndpoint("http://100.64.0.10:8002")
    let document = try ZoneSpecDocument(data: sampleZoneSpec)
    let draft = ZoneDraft(
      eTag: "\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"",
      document: document,
      repinMoves: [0: SourcePoint(x: 15, y: 15)],
      repinMode: true,
      wasDirtyBeforeRepin: false
    )
    let store = UserDefaultsZoneDraftStore(suiteName: suite)

    try await store.saveDraft(draft, for: endpoint)

    #expect(try await store.loadDraft(for: endpoint) == draft)
  }

  @Test("legacy zone drafts recover repin mode from saved moves")
  func legacyZoneDraftCompatibility() throws {
    let document = try ZoneSpecDocument(data: sampleZoneSpec)
    let encoder = JSONEncoder()
    let current = ZoneDraft(
      eTag: "legacy",
      document: document,
      repinMoves: [0: SourcePoint(x: 15, y: 15)]
    )

    let decoded = try JSONDecoder().decode(ZoneDraft.self, from: encoder.encode(current))

    #expect(decoded.repinMode == nil)
    #expect(decoded.repinMoves.count == 1)
  }

  /// A complete synthetic spec (a copy of `detector/scene-zones/example.json`,
  /// also shipped as a SEVSchema package test resource): a document fully
  /// decodable as a shared `ZoneSpec`, so the mutation tests below exercise the
  /// shared-schema reader path.
  private var fixtureZoneSpec: Data {
    try! Data(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Fixtures/example-zone-spec.json", directoryHint: .notDirectory)
    )
  }

  /// A sample the shared ZoneSpec can fully decode too (the raw
  /// `sampleZoneSpec` fixture omits required calibration keys on purpose).
  private var fullyDecodableZoneSpec: Data {
    Data(
      """
      {
        "schema": "swift-edge-vision.zone-spec/v1",
        "version": 1,
        "revision": 8,
        "camera_id": "test-camera",
        "frame_size": [200, 100],
        "calibration": {
          "reference_captured_at": "2026-05-08T00:00:00Z",
          "reference_image_sha256": "abc",
          "tap_size": [200, 100],
          "min_confident_landmarks": 1,
          "small_translation_max_px": 6,
          "large_translation_px": 25,
          "sustain_samples": 3,
          "max_rotation_degrees": 0.35,
          "max_scale_delta": 0.005
        },
        "calibration_landmarks": [
          {
            "name": "left",
            "px": [5, 5],
            "template_size": [3, 3],
            "template_anchor": [1, 1],
            "template_gray_b64": "AAECAwQFBgcI",
            "template_sha256": "f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549",
            "ncc_min": 0.55,
            "search_radius_px": 10
          },
          {
            "name": "right",
            "px": [105, 5],
            "template_size": [3, 3],
            "template_anchor": [1, 1],
            "template_gray_b64": "AAECAwQFBgcI",
            "template_sha256": "f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549",
            "ncc_min": 0.55,
            "search_radius_px": 10
          }
        ],
        "zones": {
          "driveway_zone": {
            "polygon": [[10, 10], [60, 10], [60, 60]],
            "future_zone_field": true
          }
        },
        "additive": {"future": "preserve me"}
      }
      """.utf8
    )
  }

  /// The app's minimal zone-spec fixture: calibration metadata deliberately
  /// incomplete, so the shared `ZoneSpec` cannot decode it and ZoneSpecDocument
  /// exercises its JSONValue fallback readers. The mutation-regression tests
  /// load the complete `example-zone-spec.json` fixture instead (see
  /// `mutationsUpdateReadersToEncodedRoot`) to exercise the shared-schema path.
  private var sampleZoneSpec: Data {
    Data(
      """
      {
        "schema": "swift-edge-vision.zone-spec/v1",
        "version": 1,
        "revision": 8,
        "camera_id": "test-camera",
        "frame_size": [200, 100],
        "calibration": {"reference_image_sha256": "abc"},
        "zones": {
          "driveway_zone": {
            "polygon": [[10, 10], [60, 10], [60, 60]],
            "future_zone_field": true
          }
        },
        "calibration_landmarks": [
          {"name": "left", "px": [5, 5]},
          {"name": "right", "px": [105, 5]}
        ],
        "additive": {"future": "preserve me"}
      }
      """.utf8
    )
  }

  private func decodeDetection(_ json: String) throws -> DetectionFrame {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(DetectionFrame.self, from: Data(json.utf8))
  }
}
