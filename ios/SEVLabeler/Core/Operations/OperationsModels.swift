internal import Foundation
internal import SEVSchema

enum GatewayOperationsError: Error, Sendable, Equatable {
  case invalidResponse
  case httpStatus(Int)
  case missingETag
  case invalidZoneSpec
  case streamEnded
  case staleRegistrationSample

  /// `401` from the backend: the token is missing or wrong.
  var isUnauthorized: Bool { self == .httpStatus(401) }
}

struct SourcePoint: Codable, Sendable, Equatable {
  var x: Double
  var y: Double

  func clamped(to frameSize: SourceFrameSize) -> Self {
    Self(
      x: min(max(0, x), frameSize.width),
      y: min(max(0, y), frameSize.height)
    )
  }
}

struct SourceFrameSize: Codable, Sendable, Equatable {
  let width: Double
  let height: Double

  var aspectRatio: Double { width / height }
}

struct DetectionFrame: Codable, Sendable, Equatable {
  /// The v2 schema is additive. A missing or unfamiliar schema keeps the
  /// detector surface useful, but can never authorize a live overlay.
  let schema: String?
  let overlayIdentityStatus: OverlayIdentityStatus?
  let streamEpoch: String?
  let sourceRtpTimestamp90k: UInt32?
  let frameNum: Int64?
  let ptsNs: Int64?
  let timestampMs: Int64?
  let detections: [LiveDetection]
  let sceneValidity: SceneValidity?
  /// SHA-256 of the original SSE `data:` payload. This is transport metadata,
  /// not part of the detector DTO, so it is deliberately excluded from
  /// CodingKeys. The live gateway attaches it before the frame crosses the
  /// actor boundary, preserving unknown additive fields for collision checks.
  let sourcePayloadSHA256: Data?

  private enum CodingKeys: String, CodingKey {
    case schema
    case overlayIdentityStatus
    case streamEpoch
    case sourceRtpTimestamp90k
    case frameNum
    case ptsNs
    case timestampMs
    case detections
    case sceneValidity
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // The v2 identity fields are intentionally loss-tolerant. A malformed
    // optional identity must not discard the detector frame or cause a UI
    // reconnect; it merely makes that frame ineligible for an overlay.
    schema = try? container.decode(String.self, forKey: .schema)
    overlayIdentityStatus = try? container.decode(
      OverlayIdentityStatus.self, forKey: .overlayIdentityStatus)
    streamEpoch = try? container.decode(String.self, forKey: .streamEpoch)
    sourceRtpTimestamp90k = try? container.decode(UInt32.self, forKey: .sourceRtpTimestamp90k)
    frameNum = try? container.decode(Int64.self, forKey: .frameNum)
    ptsNs = try? container.decode(Int64.self, forKey: .ptsNs)
    timestampMs = try? container.decode(Int64.self, forKey: .timestampMs)
    detections = try container.decode([LiveDetection].self, forKey: .detections)
    sceneValidity = try? container.decode(SceneValidity.self, forKey: .sceneValidity)
    sourcePayloadSHA256 = nil
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(schema, forKey: .schema)
    try container.encodeIfPresent(overlayIdentityStatus, forKey: .overlayIdentityStatus)
    try container.encodeIfPresent(streamEpoch, forKey: .streamEpoch)
    try container.encodeIfPresent(sourceRtpTimestamp90k, forKey: .sourceRtpTimestamp90k)
    try container.encodeIfPresent(frameNum, forKey: .frameNum)
    try container.encodeIfPresent(ptsNs, forKey: .ptsNs)
    try container.encodeIfPresent(timestampMs, forKey: .timestampMs)
    try container.encode(detections, forKey: .detections)
    try container.encodeIfPresent(sceneValidity, forKey: .sceneValidity)
  }

  func attachingSourcePayloadSHA256(_ digest: Data) -> Self {
    Self(
      schema: schema,
      overlayIdentityStatus: overlayIdentityStatus,
      streamEpoch: streamEpoch,
      sourceRtpTimestamp90k: sourceRtpTimestamp90k,
      frameNum: frameNum,
      ptsNs: ptsNs,
      timestampMs: timestampMs,
      detections: detections,
      sceneValidity: sceneValidity,
      sourcePayloadSHA256: digest
    )
  }

  private init(
    schema: String?,
    overlayIdentityStatus: OverlayIdentityStatus?,
    streamEpoch: String?,
    sourceRtpTimestamp90k: UInt32?,
    frameNum: Int64?,
    ptsNs: Int64?,
    timestampMs: Int64?,
    detections: [LiveDetection],
    sceneValidity: SceneValidity?,
    sourcePayloadSHA256: Data?
  ) {
    self.schema = schema
    self.overlayIdentityStatus = overlayIdentityStatus
    self.streamEpoch = streamEpoch
    self.sourceRtpTimestamp90k = sourceRtpTimestamp90k
    self.frameNum = frameNum
    self.ptsNs = ptsNs
    self.timestampMs = timestampMs
    self.detections = detections
    self.sceneValidity = sceneValidity
    self.sourcePayloadSHA256 = sourcePayloadSHA256
  }
}

/// An open string enum. New server values must be safely ignored by
/// an older app rather than turning an SSE payload into a decode failure.
enum OverlayIdentityStatus: Sendable, Equatable, Codable {
  case valid
  case unavailable
  case invalid
  case unknown(String)

  init(from decoder: any Decoder) throws {
    let rawValue = try decoder.singleValueContainer().decode(String.self)
    switch rawValue {
    case "valid": self = .valid
    case "unavailable": self = .unavailable
    case "invalid": self = .invalid
    default: self = .unknown(rawValue)
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .valid: try container.encode("valid")
    case .unavailable: try container.encode("unavailable")
    case .invalid: try container.encode("invalid")
    case .unknown(let rawValue): try container.encode(rawValue)
    }
  }
}

/// The only key which may ever join a presented WebRTC frame to detector
/// metadata. This type contains no timestamp arithmetic by design.
struct OverlayFrameIdentity: Sendable, Equatable, Hashable {
  let streamEpoch: UUID
  let sourceRtpTimestamp90k: UInt32

  /// `RTCVideoFrame.timeStamp` is Objective-C `int32_t`. Preserve its bit
  /// pattern; never use the unrelated `timeStampNs` clock or signed ordering.
  static func sourceRtpTimestamp90k(fromNativeFrameTimestamp timestamp: Int32) -> UInt32 {
    UInt32(bitPattern: timestamp)
  }
}

enum OverlayIdentityValidation: Sendable, Equatable {
  case v1OrUnknownSchema
  case unavailable
  case invalid
  case unknownStatus
  case malformed
  case qualified(OverlayFrameIdentity)

  var isQualified: Bool {
    if case .qualified = self { return true }
    return false
  }
}

extension DetectionFrame {
  /// Validates the omission/nullability rules before metadata reaches a future
  /// compositor ring. This is deliberately stricter than decoding: detector
  /// freshness may continue for a malformed optional field, while rendering
  /// fails closed for that one frame.
  var overlayIdentityValidation: OverlayIdentityValidation {
    guard schema == "swift-edge-vision.detection-frame/v2" else {
      return .v1OrUnknownSchema
    }
    guard let overlayIdentityStatus else { return .malformed }

    switch overlayIdentityStatus {
    case .valid:
      guard let streamEpoch, let epoch = UUID(uuidString: streamEpoch),
        Self.isUUIDv4(epoch),
        let sourceRtpTimestamp90k
      else {
        return .malformed
      }
      return .qualified(
        OverlayFrameIdentity(
          streamEpoch: epoch,
          sourceRtpTimestamp90k: sourceRtpTimestamp90k
        )
      )
    case .unavailable:
      return streamEpoch == nil && sourceRtpTimestamp90k == nil ? .unavailable : .malformed
    case .invalid:
      return streamEpoch == nil && sourceRtpTimestamp90k == nil ? .invalid : .malformed
    case .unknown:
      return .unknownStatus
    }
  }

  private static func isUUIDv4(_ value: UUID) -> Bool {
    let normalized = value.uuidString.lowercased()
    let characters = Array(normalized)
    // Canonical UUID form has 36 ASCII characters. Version lives at index 14;
    // RFC 4122 variant occupies index 19.
    return characters.count == 36
      && characters[14] == "4"
      && ["8", "9", "a", "b"].contains(characters[19])
  }
}

/// The release gate cannot be inferred from a connected detector stream or
/// from metadata alone. The only shipped configuration is dark. A future
/// server-controlled enablement must make all three independently evidenced
/// assertions true before it can call a compositor renderer.
struct NativeOverlayQualification: Sendable, Equatable {
  let hasGatewayWHEPPath: Bool
  let hasAtomicCompositor: Bool
  let hasSignedIPhoneEvidence: Bool

  static let disabled = Self(
    hasGatewayWHEPPath: false,
    hasAtomicCompositor: false,
    hasSignedIPhoneEvidence: false
  )

  var permitsRendering: Bool {
    hasGatewayWHEPPath && hasAtomicCompositor && hasSignedIPhoneEvidence
  }
}

/// Exact-match storage for the future native compositor. It is intentionally
/// a value type: the eventual single compositor owner serializes mutation and
/// atomically decides one drawable at a time. There is no "latest frame"
/// lookup, tolerance window, or wall-clock fallback.
struct QualifiedOverlayMetadataRing: Sendable {
  enum Insertion: Sendable, Equatable {
    case inserted
    case duplicate
    case rejected(OverlayIdentityValidation)
    case conflict
  }

  private struct Entry: Sendable {
    let detections: [LiveDetection]
    let insertedAt: Date
  }

  private let capacity: Int
  private let retention: TimeInterval
  private var entries: [OverlayFrameIdentity: Entry] = [:]

  init(capacity: Int = 120, retention: TimeInterval = 6) {
    precondition(capacity > 0)
    precondition(retention >= 0)
    self.capacity = capacity
    self.retention = retention
  }

  mutating func insert(_ frame: DetectionFrame, now: Date = .now) -> Insertion {
    purge(expiredBefore: now.addingTimeInterval(-retention))
    guard case .qualified(let identity) = frame.overlayIdentityValidation else {
      return .rejected(frame.overlayIdentityValidation)
    }
    if let entry = entries[identity] {
      return entry.detections == frame.detections ? .duplicate : .conflict
    }
    if entries.count >= capacity,
      let oldest = entries.min(by: { $0.value.insertedAt < $1.value.insertedAt })?.key
    {
      entries.removeValue(forKey: oldest)
    }
    entries[identity] = Entry(detections: frame.detections, insertedAt: now)
    return .inserted
  }

  func exactDetections(for identity: OverlayFrameIdentity) -> [LiveDetection]? {
    entries[identity]?.detections
  }

  mutating func removeAll() {
    entries.removeAll(keepingCapacity: true)
  }

  private mutating func purge(expiredBefore cutoff: Date) {
    entries = entries.filter { $0.value.insertedAt >= cutoff }
  }
}

struct LiveDetection: Codable, Sendable, Equatable, Identifiable {
  let classId: Int
  let confidence: Double
  let x: Double
  let y: Double
  let w: Double
  let h: Double
  let trackId: Int?

  var id: String {
    "\(trackId.map(String.init) ?? "untracked")-\(classId)-\(x)-\(y)"
  }

  var label: String {
    switch classId {
    case 0: "Covered motorcycle"
    case 1: "Motorcycle"
    case 2: "Garbage bin"
    case 3: "Person"
    case 4: "Bicycle"
    case 5: "Car"
    case 6: "Fire hydrant"
    case 7: "Truck"
    case 8: "Bus"
    case 9: "Dog"
    case 10: "Cat"
    default: "Class \(classId)"
    }
  }

  var overlayTint: LiveDetectionTint {
    switch classId {
    case 0, 1: .teal
    case 3: .amber
    default: .blue
    }
  }
}

enum LiveDetectionTint: Sendable, Equatable {
  case teal
  case amber
  case blue
}

struct LiveDetectionLegendItem: Sendable, Equatable, Identifiable {
  static let otherClassId = Int.max
  static let maximumVisibleItems = 4

  let classId: Int
  let label: String
  let tint: LiveDetectionTint

  var id: Int { classId }

  static let renderableCatalog: [Self] =
    (0...10).map(Self.item(for:))
    + [Self(classId: otherClassId, label: "Other", tint: .blue)]

  static func current(in detections: [LiveDetection]) -> [Self] {
    let classIds = Set(detections.map(\.classId))
    var items = classIds.filter { (0...10).contains($0) }.sorted().map(Self.item(for:))
    if classIds.contains(where: { !(0...10).contains($0) }) {
      items.append(Self(classId: otherClassId, label: "Other", tint: .blue))
    }
    return items.count <= maximumVisibleItems ? items : []
  }

  private static func item(for classId: Int) -> Self {
    let detection = LiveDetection(
      classId: classId,
      confidence: 0,
      x: 0,
      y: 0,
      w: 0,
      h: 0,
      trackId: nil
    )
    return Self(classId: classId, label: detection.label, tint: detection.overlayTint)
  }
}

struct SceneValidity: Codable, Sendable, Equatable {
  let level: String?
  let reason: String?
  let confidentLandmarks: Int?
  let totalLandmarks: Int?
  let residualPx: Double?
  let translationXPx: Double?
  let translationYPx: Double?
  let rotationDegrees: Double?
  let scale: Double?
  let recoveryStreak: Int?
}

/// A read-only snapshot of the detector's bounded, runtime-only registration
/// recovery. It is intentionally separate from `ZoneSpecDocument`: seeing an
/// automatic correction must never make it a persistent zone edit.
struct ZoneRegistrationReport: Codable, Sendable, Equatable {
  let automaticRecoveryEnabled: Bool?
  let sceneValidity: ZoneRegistrationSceneValidity?
  let landmarks: [ZoneRegistrationLandmark]
}

struct ZoneRegistrationSceneValidity: Codable, Sendable, Equatable {
  let level: String?
  let reason: String?
  let confidentLandmarks: Int?
  let totalLandmarks: Int?
  let residualPx: Double?
  let translationXPx: Double?
  let translationYPx: Double?
  let rotationDegrees: Double?
  let scale: Double?
  let recoveryStreak: Int?
  let displacementStreak: Int?
  let sampledAtMonotonicSeconds: Double?
  let zoneSpec: ZoneRegistrationZoneSpec?
}

struct ZoneRegistrationZoneSpec: Codable, Sendable, Equatable {
  let schema: String?
  let revision: Int?
  let contentSha256: String?
  let cameraId: String?
}

struct ZoneRegistrationLandmark: Codable, Sendable, Equatable, Identifiable {
  let name: String
  let confident: Bool?
  let inlier: Bool?
  let referenceXPx: Double?
  let referenceYPx: Double?
  let matchedXPx: Double?
  let matchedYPx: Double?
  let offsetXPx: Double?
  let offsetYPx: Double?
  let score: Double?
  let nccMinimum: Double?

  var id: String { name }

  var referencePoint: SourcePoint? {
    guard let referenceXPx, let referenceYPx else { return nil }
    return SourcePoint(x: referenceXPx, y: referenceYPx)
  }

  var matchedPoint: SourcePoint? {
    guard let matchedXPx, let matchedYPx else { return nil }
    return SourcePoint(x: matchedXPx, y: matchedYPx)
  }
}

struct ZoneRegistrationSampleRequest: Codable, Sendable, Equatable {
  let requested: Bool?
  let previousSampledAtMonotonicSeconds: Double?
}

/// A similarity transform applied only while drawing an observed frame. The
/// inverse is used before edits so ZoneSpec coordinates stay in their stable
/// reference frame.
struct ZoneRegistrationTransform: Sendable, Equatable {
  let translationX: Double
  let translationY: Double
  let rotationDegrees: Double
  let scale: Double

  init?(sceneValidity: ZoneRegistrationSceneValidity) {
    guard
      let translationX = sceneValidity.translationXPx,
      let translationY = sceneValidity.translationYPx,
      let rotationDegrees = sceneValidity.rotationDegrees,
      let scale = sceneValidity.scale,
      translationX.isFinite, translationY.isFinite, rotationDegrees.isFinite,
      scale.isFinite, scale > 0.000_001
    else {
      return nil
    }
    self.translationX = translationX
    self.translationY = translationY
    self.rotationDegrees = rotationDegrees
    self.scale = scale
  }

  func apply(_ point: SourcePoint) -> SourcePoint {
    let radians = rotationDegrees * .pi / 180
    let cosine = cos(radians) * scale
    let sine = sin(radians) * scale
    return SourcePoint(
      x: cosine * point.x - sine * point.y + translationX,
      y: sine * point.x + cosine * point.y + translationY
    )
  }

  func inverted(_ point: SourcePoint) -> SourcePoint {
    let radians = rotationDegrees * .pi / 180
    let cosine = cos(radians) * scale
    let sine = sin(radians) * scale
    let shiftedX = point.x - translationX
    let shiftedY = point.y - translationY
    let denominator = cosine * cosine + sine * sine
    return SourcePoint(
      x: (cosine * shiftedX + sine * shiftedY) / denominator,
      y: (-sine * shiftedX + cosine * shiftedY) / denominator
    )
  }
}

struct ZoneRuntimeStatus: Codable, Sendable, Equatable {
  let persistentFile: Bool?
  let expected: ZoneRuntimeAcknowledgement?
  let consumers: [ZoneRuntimeConsumer]
}

struct ZoneRuntimeAcknowledgement: Codable, Sendable, Equatable {
  let schema: String?
  let revision: Int?
  let contentSha256: String?
  let cameraId: String?
}

struct ZoneRuntimeConsumer: Codable, Sendable, Equatable, Identifiable {
  let name: String
  let loaded: Bool?
  let sceneLevel: String?
  let sceneReason: String?

  var id: String { name }
}

struct ZoneSpecResponse: Sendable, Equatable {
  let document: ZoneSpecDocument
  let eTag: String
}

struct ZoneSaveResponse: Sendable, Equatable {
  let eTag: String
  let deviceUpdate: String?
}

struct ZonePolygon: Sendable, Equatable, Identifiable {
  let name: String
  let points: [SourcePoint]

  var id: String { name }
}

struct ZoneLandmark: Sendable, Equatable, Identifiable {
  let index: Int
  let name: String
  let point: SourcePoint

  var id: Int { index }
}

struct ZoneDraft: Codable, Sendable, Equatable {
  let eTag: String
  let document: ZoneSpecDocument
  let repinMoves: [Int: SourcePoint]
  let repinMode: Bool?
  let wasDirtyBeforeRepin: Bool?

  init(
    eTag: String,
    document: ZoneSpecDocument,
    repinMoves: [Int: SourcePoint],
    repinMode: Bool? = nil,
    wasDirtyBeforeRepin: Bool? = nil
  ) {
    self.eTag = eTag
    self.document = document
    self.repinMoves = repinMoves
    self.repinMode = repinMode
    self.wasDirtyBeforeRepin = wasDirtyBeforeRepin
  }
}

/// A lossless JSON representation lets the native editor change geometry
/// without silently stripping additive fields from the authoritative ZoneSpec.
indirect enum JSONValue: Codable, Sendable, Equatable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSONValue].self))
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .bool(let value):
      try container.encode(value)
    case .number(let value):
      try container.encode(value)
    case .string(let value):
      try container.encode(value)
    case .array(let values):
      try container.encode(values)
    case .object(let values):
      try container.encode(values)
    }
  }
}

struct ZoneSpecDocument: Codable, Sendable, Equatable {
  private var root: JSONValue {
    // Re-derive the shared-schema mirror after every edit so the readers
    // below always match the bytes a PUT will send. Observers don't run in
    // init, so init sets `sharedSpec` explicitly.
    didSet { sharedSpec = Self.decodeShared(root) }
  }
  /// `root` decoded through the shared SEVSchema package; nil when it
  /// doesn't decode as a ZoneSpec, in which case the readers below fall back
  /// to `root`. Always derived from `root`, never independent state.
  private var sharedSpec: ZoneSpec?

  /// Equality is the raw document; `sharedSpec` is derived from it.
  static func == (lhs: ZoneSpecDocument, rhs: ZoneSpecDocument) -> Bool {
    lhs.root == rhs.root
  }

  private static func decodeShared(_ root: JSONValue) -> ZoneSpec? {
    guard let data = try? JSONEncoder().encode(root) else { return nil }
    return try? JSONDecoder().decode(ZoneSpec.self, from: data)
  }

  init(data: Data) throws {
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    try self.init(root: decoded)
  }

  init(from decoder: any Decoder) throws {
    try self.init(root: JSONValue(from: decoder))
  }

  func encode(to encoder: any Encoder) throws {
    try root.encode(to: encoder)
  }

  var revision: Int { sharedSpec?.revision ?? integer(rootObject["revision"]) ?? 0 }
  var cameraID: String { sharedSpec?.cameraId ?? string(rootObject["camera_id"]) ?? "Unknown camera" }
  var frameSize: SourceFrameSize {
    if let frameSize = sharedSpec?.frameSize, frameSize.count == 2,
      frameSize[0] > 0, frameSize[1] > 0
    {
      return SourceFrameSize(width: Double(frameSize[0]), height: Double(frameSize[1]))
    }
    guard
      let values = array(rootObject["frame_size"]), values.count == 2,
      let width = number(values[0]), let height = number(values[1]), width > 0, height > 0
    else {
      return SourceFrameSize(width: 1920, height: 1080)
    }
    return SourceFrameSize(width: width, height: height)
  }

  var zones: [ZonePolygon] {
    if let zones = sharedSpec?.zones {
      return zones.keys.sorted().compactMap { name in
        guard let points = pointsFromPolygon(zones[name]?.polygon), points.count >= 3
        else { return nil }
        return ZonePolygon(name: name, points: points)
      }
    }
    guard let value = object(rootObject["zones"]) else { return [] }
    return value.keys.sorted().compactMap { name in
      guard let zone = object(value[name]), let points = points(zone["polygon"]), points.count >= 3
      else { return nil }
      return ZonePolygon(name: name, points: points)
    }
  }

  var landmarks: [ZoneLandmark] {
    if let landmarks = sharedSpec?.calibrationLandmarks {
      return landmarks.enumerated().compactMap { index, landmark in
        guard let point = pointFromPixels(landmark.px) else { return nil }
        return ZoneLandmark(index: index, name: landmark.name, point: point)
      }
    }
    guard let values = array(rootObject["calibration_landmarks"]) else { return [] }
    return values.enumerated().compactMap { index, value in
      guard let landmark = object(value), let name = string(landmark["name"]),
        let point = point(landmark["px"])
      else { return nil }
      return ZoneLandmark(index: index, name: name, point: point)
    }
  }

  mutating func moveVertex(zoneName: String, index: Int, to point: SourcePoint) throws {
    var rootObject = rootObject
    var zones = try requiredObject(rootObject["zones"])
    var zone = try requiredObject(zones[zoneName])
    var polygon = try requiredArray(zone["polygon"])
    guard polygon.indices.contains(index) else { throw GatewayOperationsError.invalidZoneSpec }
    polygon[index] = jsonPoint(point.clamped(to: frameSize))
    zone["polygon"] = .array(polygon)
    zones[zoneName] = .object(zone)
    rootObject["zones"] = .object(zones)
    root = .object(rootObject)
  }

  mutating func translateZone(named name: String, by delta: SourcePoint) throws {
    guard let polygon = zones.first(where: { $0.name == name })?.points else {
      throw GatewayOperationsError.invalidZoneSpec
    }
    for index in polygon.indices {
      try moveVertex(
        zoneName: name, index: index,
        to: SourcePoint(
          x: polygon[index].x + delta.x,
          y: polygon[index].y + delta.y
        ))
    }
  }

  mutating func moveLandmark(index: Int, to point: SourcePoint) throws {
    var rootObject = rootObject
    var landmarks = try requiredArray(rootObject["calibration_landmarks"])
    guard landmarks.indices.contains(index) else { throw GatewayOperationsError.invalidZoneSpec }
    var landmark = try requiredObject(landmarks[index])
    landmark["px"] = jsonPoint(point.clamped(to: frameSize))
    landmarks[index] = .object(landmark)
    rootObject["calibration_landmarks"] = .array(landmarks)
    root = .object(rootObject)
  }

  mutating func applyCameraRepin(movedLandmarks: [Int: SourcePoint]) throws {
    let originalLandmarks = landmarks
    let pairs = originalLandmarks.compactMap { landmark -> (SourcePoint, SourcePoint)? in
      guard let moved = movedLandmarks[landmark.index] else { return nil }
      return (landmark.point, moved.clamped(to: frameSize))
    }
    guard pairs.count >= 2, let transform = SimilarityTransform.fit(pairs, frameSize: frameSize)
    else {
      throw GatewayOperationsError.invalidZoneSpec
    }

    let originalZones = zones
    for zone in originalZones {
      for index in zone.points.indices {
        try moveVertex(zoneName: zone.name, index: index, to: transform.apply(zone.points[index]))
      }
    }
    for landmark in originalLandmarks {
      try moveLandmark(
        index: landmark.index,
        to: movedLandmarks[landmark.index] ?? transform.apply(landmark.point)
      )
    }
  }

  func encodedData() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }

  private init(root: JSONValue) throws {
    guard case .object(let rootObject) = root,
      case .string("swift-edge-vision.zone-spec/v1") = rootObject["schema"],
      case .number(let revision) = rootObject["revision"],
      revision.isFinite,
      revision.rounded() == revision,
      case .string(let cameraID) = rootObject["camera_id"],
      !cameraID.isEmpty,
      case .array(let frameValues) = rootObject["frame_size"],
      frameValues.count == 2,
      case .object = rootObject["zones"],
      case .array(let landmarkValues) = rootObject["calibration_landmarks"]
    else {
      throw GatewayOperationsError.invalidZoneSpec
    }
    self.root = root
    // Deriving never fails the document: anything the shared `ZoneSpec`
    // cannot decode keeps the JSONValue-based readers and their fallbacks.
    self.sharedSpec = Self.decodeShared(root)
    guard frameSize.width > 0, frameSize.height > 0,
      zones.allSatisfy({ $0.points.count >= 3 }),
      landmarks.count == landmarkValues.count
    else {
      throw GatewayOperationsError.invalidZoneSpec
    }
  }

  private var rootObject: [String: JSONValue] {
    guard case .object(let value) = root else { return [:] }
    return value
  }

  private func string(_ value: JSONValue?) -> String? {
    guard case .string(let value) = value else { return nil }
    return value
  }

  private func number(_ value: JSONValue?) -> Double? {
    guard case .number(let value) = value, value.isFinite else { return nil }
    return value
  }

  private func integer(_ value: JSONValue?) -> Int? {
    guard let value = number(value), value.rounded() == value else { return nil }
    return Int(exactly: value)
  }

  private func object(_ value: JSONValue?) -> [String: JSONValue]? {
    guard case .object(let value) = value else { return nil }
    return value
  }

  private func array(_ value: JSONValue?) -> [JSONValue]? {
    guard case .array(let value) = value else { return nil }
    return value
  }

  private func points(_ value: JSONValue?) -> [SourcePoint]? {
    guard let values = array(value) else { return nil }
    var result: [SourcePoint] = []
    for value in values {
      guard let coordinates = array(value), coordinates.count == 2,
        let x = number(coordinates[0]), let y = number(coordinates[1])
      else { return nil }
      result.append(SourcePoint(x: x, y: y))
    }
    return result
  }

  /// Shared-schema path for `zones`: `[[x, y], ...]` from a `ZoneSpec.PolygonSpec`.
  private func pointsFromPolygon(_ polygon: [[Double]]?) -> [SourcePoint]? {
    guard let polygon else { return nil }
    var result: [SourcePoint] = []
    for pair in polygon {
      guard pair.count == 2, pair[0].isFinite, pair[1].isFinite else { return nil }
      result.append(SourcePoint(x: pair[0], y: pair[1]))
    }
    return result
  }

  /// Shared-schema path for `landmarks`: `[x, y]` pixels from a `ZoneSpec.Landmark`.
  private func pointFromPixels(_ pixels: [Int]?) -> SourcePoint? {
    guard let pixels, pixels.count == 2 else { return nil }
    return SourcePoint(x: Double(pixels[0]), y: Double(pixels[1]))
  }

  private func point(_ value: JSONValue?) -> SourcePoint? {
    guard let values = array(value), values.count == 2,
      let x = number(values[0]), let y = number(values[1])
    else { return nil }
    return SourcePoint(x: x, y: y)
  }

  private func requiredObject(_ value: JSONValue?) throws -> [String: JSONValue] {
    guard let value = object(value) else { throw GatewayOperationsError.invalidZoneSpec }
    return value
  }

  private func requiredArray(_ value: JSONValue?) throws -> [JSONValue] {
    guard let value = array(value) else { throw GatewayOperationsError.invalidZoneSpec }
    return value
  }

  private func jsonPoint(_ point: SourcePoint) -> JSONValue {
    .array([.number(point.x), .number(point.y)])
  }
}

private struct SimilarityTransform: Sendable {
  let a: Double
  let b: Double
  let tx: Double
  let ty: Double
  let frameSize: SourceFrameSize

  static func fit(
    _ pairs: [(SourcePoint, SourcePoint)],
    frameSize: SourceFrameSize
  ) -> Self? {
    guard !pairs.isEmpty else { return nil }
    let count = Double(pairs.count)
    let originalMean = SourcePoint(
      x: pairs.reduce(0) { $0 + $1.0.x } / count,
      y: pairs.reduce(0) { $0 + $1.0.y } / count
    )
    let movedMean = SourcePoint(
      x: pairs.reduce(0) { $0 + $1.1.x } / count,
      y: pairs.reduce(0) { $0 + $1.1.y } / count
    )
    var cross = 0.0
    var rotation = 0.0
    var spread = 0.0
    for (original, moved) in pairs {
      let x = original.x - originalMean.x
      let y = original.y - originalMean.y
      let newX = moved.x - movedMean.x
      let newY = moved.y - movedMean.y
      cross += x * newX + y * newY
      rotation += x * newY - y * newX
      spread += x * x + y * y
    }
    let a = spread < 0.000_001 ? 1 : cross / spread
    let b = spread < 0.000_001 ? 0 : rotation / spread
    let tx = movedMean.x - a * originalMean.x + b * originalMean.y
    let ty = movedMean.y - b * originalMean.x - a * originalMean.y
    return Self(a: a, b: b, tx: tx, ty: ty, frameSize: frameSize)
  }

  func apply(_ point: SourcePoint) -> SourcePoint {
    SourcePoint(
      x: a * point.x - b * point.y + tx,
      y: b * point.x + a * point.y + ty
    )
    .clamped(to: frameSize)
  }
}
