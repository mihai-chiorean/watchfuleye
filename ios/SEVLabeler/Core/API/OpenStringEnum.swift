internal import Foundation

protocol OpenStringEnum: Codable, Hashable, Sendable {
  static func value(for rawValue: String) -> Self
  var rawValue: String { get }
}

extension OpenStringEnum {
  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    self = Self.value(for: try container.decode(String.self))
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
}

enum OccurrenceQuality: OpenStringEnum {
  case exact
  case legacyFallback
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "exact": .exact
    case "legacy_fallback": .legacyFallback
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .exact: "exact"
    case .legacyFallback: "legacy_fallback"
    case .unknown(let value): value
    }
  }
}

enum EventCategory: OpenStringEnum {
  case interaction
  case presence
  case departureReturn
  case cameraFeed
  case cameraScene
  case other
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "interaction": .interaction
    case "presence": .presence
    case "departure_return": .departureReturn
    case "camera_feed": .cameraFeed
    case "camera_scene": .cameraScene
    case "other": .other
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .interaction: "interaction"
    case .presence: "presence"
    case .departureReturn: "departure_return"
    case .cameraFeed: "camera_feed"
    case .cameraScene: "camera_scene"
    case .other: "other"
    case .unknown(let value): value
    }
  }
}

enum EventKind: OpenStringEnum {
  case present
  case absent
  case gone
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "present": .present
    case "absent": .absent
    case "gone": .gone
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .present: "present"
    case .absent: "absent"
    case .gone: "gone"
    case .unknown(let value): value
    }
  }
}

enum DescriptionStatus: OpenStringEnum {
  case pending
  case ready
  case unavailable
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "pending": .pending
    case "ready": .ready
    case "unavailable": .unavailable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .pending: "pending"
    case .ready: "ready"
    case .unavailable: "unavailable"
    case .unknown(let value): value
    }
  }
}

enum TamperLabel: OpenStringEnum {
  case likely
  case possible
  case unlikely
  case notApplicable
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "likely": .likely
    case "possible": .possible
    case "unlikely": .unlikely
    case "not_applicable": .notApplicable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .likely: "likely"
    case .possible: "possible"
    case .unlikely: "unlikely"
    case .notApplicable: "not_applicable"
    case .unknown(let value): value
    }
  }
}

enum DescriptionVerifier: OpenStringEnum {
  case supported
  case invalidated
  case unresolved
  case notRun
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "supported": .supported
    case "invalidated": .invalidated
    case "unresolved": .unresolved
    case "not_run": .notRun
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .supported: "supported"
    case .invalidated: "invalidated"
    case .unresolved: "unresolved"
    case .notRun: "not_run"
    case .unknown(let value): value
    }
  }
}

enum ClipStatus: OpenStringEnum {
  case pending
  case ready
  case missing
  case partial
  case gap
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "pending": .pending
    case "ready": .ready
    case "missing": .missing
    case "partial": .partial
    case "gap": .gap
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .pending: "pending"
    case .ready: "ready"
    case .missing: "missing"
    case .partial: "partial"
    case .gap: "gap"
    case .unknown(let value): value
    }
  }
}

enum HumanReviewStatus: OpenStringEnum {
  case needsReview
  case reviewed
  case conflict
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "needs_review": .needsReview
    case "reviewed": .reviewed
    case "conflict": .conflict
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .needsReview: "needs_review"
    case .reviewed: "reviewed"
    case .conflict: "conflict"
    case .unknown(let value): value
    }
  }
}

enum FSMEvidenceQuality: OpenStringEnum {
  case captured
  case reconstructed
  case unavailable
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "captured": .captured
    case "reconstructed": .reconstructed
    case "unavailable": .unavailable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .captured: "captured"
    case .reconstructed: "reconstructed"
    case .unavailable: "unavailable"
    case .unknown(let value): value
    }
  }
}

enum MachineState: OpenStringEnum {
  case present
  case absent
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "present": .present
    case "absent": .absent
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .present: "present"
    case .absent: "absent"
    case .unknown(let value): value
    }
  }
}

enum SmootherKind: OpenStringEnum {
  case ema
  case timeAwareEMA
  case asymmetricEMA
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "ema": .ema
    case "time_aware_ema": .timeAwareEMA
    case "asymmetric_ema": .asymmetricEMA
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .ema: "ema"
    case .timeAwareEMA: "time_aware_ema"
    case .asymmetricEMA: "asymmetric_ema"
    case .unknown(let value): value
    }
  }
}

enum InteractionDecisionBasis: OpenStringEnum {
  case proximity
  case temporalRelation
  case bikeMotion
  case bikeDeparture
  case localBikeOrCoverChange
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "proximity": .proximity
    case "temporal_relation": .temporalRelation
    case "bike_motion": .bikeMotion
    case "bike_departure": .bikeDeparture
    case "local_bike_or_cover_change": .localBikeOrCoverChange
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .proximity: "proximity"
    case .temporalRelation: "temporal_relation"
    case .bikeMotion: "bike_motion"
    case .bikeDeparture: "bike_departure"
    case .localBikeOrCoverChange: "local_bike_or_cover_change"
    case .unknown(let value): value
    }
  }
}

struct RFC3339Timestamp: Codable, Hashable, Sendable, Comparable {
  let rawValue: String

  init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let value = try container.decode(String.self)
    guard Self.parse(value) != nil else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Expected an RFC3339 timestamp"
      )
    }
    rawValue = value
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    guard let left = lhs.date, let right = rhs.date else {
      return lhs.rawValue < rhs.rawValue
    }
    return left < right
  }

  static func now() -> Self {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return Self(formatter.string(from: Date()))
  }

  var date: Date? {
    Self.parse(rawValue)
  }

  private static func parse(_ value: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: value) {
      return date
    }
    let wholeSeconds = ISO8601DateFormatter()
    wholeSeconds.formatOptions = [.withInternetDateTime]
    return wholeSeconds.date(from: value)
  }
}
