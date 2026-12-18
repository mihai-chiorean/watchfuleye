internal import Foundation

enum EventStreamKind: OpenStringEnum {
  case hello
  case upsert
  case observationUpsert
  case resyncRequired
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "hello": .hello
    case "upsert": .upsert
    case "observation_upsert": .observationUpsert
    case "resync_required": .resyncRequired
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .hello: "hello"
    case .upsert: "upsert"
    case .observationUpsert: "observation_upsert"
    case .resyncRequired: "resync_required"
    case .unknown(let value): value
    }
  }
}

enum ResyncReason: OpenStringEnum {
  case epochChanged
  case cursorExpired
  case ringOverrun
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "epoch_changed": .epochChanged
    case "cursor_expired": .cursorExpired
    case "ring_overrun": .ringOverrun
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .epochChanged: "epoch_changed"
    case .cursorExpired: "cursor_expired"
    case .ringOverrun: "ring_overrun"
    case .unknown(let value): value
    }
  }
}

enum EventStreamRecord: Codable, Sendable, Equatable {
  case event(EventSummary)
  case observation(ObservationResource)

  init(from decoder: any Decoder) throws {
    let schemaContainer = try decoder.container(keyedBy: SchemaCodingKey.self)
    let schema = try schemaContainer.decode(String.self, forKey: .schema)
    switch schema {
    case "swift-edge-vision.event-summary/v1":
      self = .event(try EventSummary(from: decoder))
    case "swift-edge-vision.observation-resource/v1":
      self = .observation(try ObservationResource(from: decoder))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .schema,
        in: schemaContainer,
        debugDescription: "Unknown stream record schema: \(schema)"
      )
    }
  }

  func encode(to encoder: any Encoder) throws {
    switch self {
    case .event(let record): try record.encode(to: encoder)
    case .observation(let record): try record.encode(to: encoder)
    }
  }
}

struct EventStreamMessage: Codable, Sendable, Equatable {
  let schema: String
  let watermark: String
  let kind: EventStreamKind
  let eventKey: String?
  let observationID: String?
  let etag: String?
  let record: EventStreamRecord?
  let reason: ResyncReason?

  enum CodingKeys: String, CodingKey {
    case schema
    case watermark
    case kind
    case eventKey = "event_key"
    case observationID = "observation_id"
    case etag
    case record
    case reason
  }
}

enum APIErrorCode: OpenStringEnum {
  case validationFailed
  case unauthorized
  case forbidden
  case notFound
  case preconditionRequired
  case preconditionFailed
  case cursorExpired
  case taxonomyVersionMismatch
  case upstreamUnavailable
  case internalError
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "validation_failed": .validationFailed
    case "unauthorized": .unauthorized
    case "forbidden": .forbidden
    case "not_found": .notFound
    case "precondition_required": .preconditionRequired
    case "precondition_failed": .preconditionFailed
    case "cursor_expired": .cursorExpired
    case "taxonomy_version_mismatch": .taxonomyVersionMismatch
    case "upstream_unavailable": .upstreamUnavailable
    case "internal": .internalError
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .validationFailed: "validation_failed"
    case .unauthorized: "unauthorized"
    case .forbidden: "forbidden"
    case .notFound: "not_found"
    case .preconditionRequired: "precondition_required"
    case .preconditionFailed: "precondition_failed"
    case .cursorExpired: "cursor_expired"
    case .taxonomyVersionMismatch: "taxonomy_version_mismatch"
    case .upstreamUnavailable: "upstream_unavailable"
    case .internalError: "internal"
    case .unknown(let value): value
    }
  }
}

enum ConflictResource: Codable, Sendable, Equatable {
  case feedback(FeedbackResource)
  case observation(ObservationResource)

  init(from decoder: any Decoder) throws {
    let schemaContainer = try decoder.container(keyedBy: SchemaCodingKey.self)
    let schema = try schemaContainer.decode(String.self, forKey: .schema)
    switch schema {
    case "swift-edge-vision.feedback-resource/v1":
      self = .feedback(try FeedbackResource(from: decoder))
    case "swift-edge-vision.observation-resource/v1":
      self = .observation(try ObservationResource(from: decoder))
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .schema,
        in: schemaContainer,
        debugDescription: "Unknown conflict resource schema: \(schema)"
      )
    }
  }

  func encode(to encoder: any Encoder) throws {
    switch self {
    case .feedback(let resource): try resource.encode(to: encoder)
    case .observation(let resource): try resource.encode(to: encoder)
    }
  }
}

struct APIErrorEnvelope: Codable, Sendable, Equatable {
  let schema: String
  let error: APIErrorDetail
}

struct APIErrorDetail: Codable, Sendable, Equatable {
  let code: APIErrorCode
  let message: String
  let retryable: Bool
  let requestID: String
  let currentETag: String?
  let lastOperationID: String?
  let lastOperationPayloadSHA256: String?
  let currentResource: ConflictResource?

  enum CodingKeys: String, CodingKey {
    case code
    case message
    case retryable
    case requestID = "request_id"
    case currentETag = "current_etag"
    case lastOperationID = "last_operation_id"
    case lastOperationPayloadSHA256 = "last_operation_payload_sha256"
    case currentResource = "current_resource"
  }
}

private enum SchemaCodingKey: String, CodingKey {
  case schema
}
