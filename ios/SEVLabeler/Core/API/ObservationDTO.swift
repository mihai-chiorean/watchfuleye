internal import Foundation

struct ObservationClipWindow: Codable, Sendable, Equatable {
  let beforeSeconds: Int
  let afterSeconds: Int
  let pin: Bool

  enum CodingKeys: String, CodingKey {
    case beforeSeconds = "before_seconds"
    case afterSeconds = "after_seconds"
    case pin
  }

  func validated() throws -> Self {
    guard (0...120).contains(beforeSeconds), (0...120).contains(afterSeconds) else {
      throw ObservationValidationError.clipWindowOutOfRange
    }
    guard beforeSeconds + afterSeconds <= 180 else {
      throw ObservationValidationError.clipWindowTooLong
    }
    return self
  }
}

struct ObservationRequest: Codable, Sendable, Equatable {
  let schema: String
  let observationID: String
  let operationID: String
  let taxonomyVersion: String
  let occurredAt: RFC3339Timestamp
  let observedEventTypes: [ObservedEventType]
  let motorcycleStateBefore: MotorcycleState
  let motorcycleStateAfter: MotorcycleState
  let certainty: LabelCertainty
  let clipWindow: ObservationClipWindow
  let notes: String
  let clientCreatedAt: RFC3339Timestamp

  enum CodingKeys: String, CodingKey {
    case schema
    case observationID = "observation_id"
    case operationID = "operation_id"
    case taxonomyVersion = "taxonomy_version"
    case occurredAt = "occurred_at"
    case observedEventTypes = "observed_event_types"
    case motorcycleStateBefore = "motorcycle_state_before"
    case motorcycleStateAfter = "motorcycle_state_after"
    case certainty
    case clipWindow = "clip_window"
    case notes
    case clientCreatedAt = "client_created_at"
  }

  func validated() throws -> Self {
    guard schema == "swift-edge-vision.observation/v1" else {
      throw ObservationValidationError.invalidSchema
    }
    guard taxonomyVersion == "1.0" else {
      throw ObservationValidationError.invalidTaxonomyVersion
    }
    guard !observedEventTypes.isEmpty else {
      throw ObservationValidationError.missingObservedEvent
    }
    guard Set(observedEventTypes).count == observedEventTypes.count else {
      throw ObservationValidationError.duplicateObservedEvent
    }
    guard !observedEventTypes.contains(.cannotTell) || observedEventTypes == [.cannotTell] else {
      throw ObservationValidationError.cannotTellMustBeSoleValue
    }
    if observedEventTypes.contains(.other),
      notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      throw ObservationValidationError.otherRequiresNotes
    }
    _ = try clipWindow.validated()
    return self
  }
}

enum ObservationValidationError: Error, Sendable, Equatable {
  case invalidSchema
  case invalidTaxonomyVersion
  case missingObservedEvent
  case duplicateObservedEvent
  case cannotTellMustBeSoleValue
  case otherRequiresNotes
  case clipWindowOutOfRange
  case clipWindowTooLong
}

enum ObservationClipJobStatus: OpenStringEnum {
  case notRequested
  case pending
  case pinning
  case ready
  case missing
  case partial
  case gap
  case failed
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "not_requested": .notRequested
    case "pending": .pending
    case "pinning": .pinning
    case "ready": .ready
    case "missing": .missing
    case "partial": .partial
    case "gap": .gap
    case "failed": .failed
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .notRequested: "not_requested"
    case .pending: "pending"
    case .pinning: "pinning"
    case .ready: "ready"
    case .missing: "missing"
    case .partial: "partial"
    case .gap: "gap"
    case .failed: "failed"
    case .unknown(let value): value
    }
  }
}

struct ObservationClipJob: Codable, Sendable, Equatable {
  let status: ObservationClipJobStatus
  let requestedStart: RFC3339Timestamp
  let requestedEnd: RFC3339Timestamp
  let playbackURL: String?
  let retryable: Bool
  let failureReason: String?

  enum CodingKeys: String, CodingKey {
    case status
    case requestedStart = "requested_start"
    case requestedEnd = "requested_end"
    case playbackURL = "playback_url"
    case retryable
    case failureReason = "failure_reason"
  }
}

struct ObservationResource: Codable, Sendable, Equatable {
  let schema: String
  let observationID: String
  let revision: Int
  let etag: String
  let lastOperationID: String
  let lastOperationPayloadSHA256: String
  let taxonomyVersion: String
  let occurredAt: RFC3339Timestamp
  let observedEventTypes: [ObservedEventType]
  let motorcycleStateBefore: MotorcycleState
  let motorcycleStateAfter: MotorcycleState
  let certainty: LabelCertainty
  let notes: String
  let clientCreatedAt: RFC3339Timestamp
  let serverCreatedAt: RFC3339Timestamp
  let serverUpdatedAt: RFC3339Timestamp
  let clipJob: ObservationClipJob

  enum CodingKeys: String, CodingKey {
    case schema
    case observationID = "observation_id"
    case revision
    case etag
    case lastOperationID = "last_operation_id"
    case lastOperationPayloadSHA256 = "last_operation_payload_sha256"
    case taxonomyVersion = "taxonomy_version"
    case occurredAt = "occurred_at"
    case observedEventTypes = "observed_event_types"
    case motorcycleStateBefore = "motorcycle_state_before"
    case motorcycleStateAfter = "motorcycle_state_after"
    case certainty
    case notes
    case clientCreatedAt = "client_created_at"
    case serverCreatedAt = "server_created_at"
    case serverUpdatedAt = "server_updated_at"
    case clipJob = "clip_job"
  }
}

struct ObservationPage: Codable, Sendable, Equatable {
  let schema: String
  let snapshotToken: String?
  let watermark: String?
  let nextCursor: String?
  let items: [ObservationResource]

  enum CodingKeys: String, CodingKey {
    case schema
    case snapshotToken = "snapshot_token"
    case watermark
    case nextCursor = "next_cursor"
    case items
  }
}
