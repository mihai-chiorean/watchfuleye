internal import Foundation

struct EventPage: Codable, Sendable, Equatable {
  let schema: String
  /// Present only on the older frozen-snapshot page format.
  /// The authoritative occurrence page deliberately has no snapshot.
  let snapshotToken: String?
  let watermark: String?
  let nextCursor: String?
  let emptyReason: String?
  let items: [EventSummary]

  enum CodingKeys: String, CodingKey {
    case schema
    case snapshotToken = "snapshot_token"
    case watermark
    case nextCursor = "next_cursor"
    case emptyReason = "empty_reason"
    case items
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schema = try container.decode(String.self, forKey: .schema)
    snapshotToken = try container.decodeIfPresent(String.self, forKey: .snapshotToken)
    watermark = try container.decodeIfPresent(String.self, forKey: .watermark)
    nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
    emptyReason = try container.decodeIfPresent(String.self, forKey: .emptyReason)

    var itemContainer = try container.nestedUnkeyedContainer(forKey: .items)
    var validItems: [EventSummary] = []
    while !itemContainer.isAtEnd {
      let itemDecoder = try itemContainer.superDecoder()
      if let item = try? EventSummary(from: itemDecoder) {
        validItems.append(item)
      }
    }
    items = validItems
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(schema, forKey: .schema)
    try container.encodeIfPresent(snapshotToken, forKey: .snapshotToken)
    try container.encodeIfPresent(watermark, forKey: .watermark)
    try container.encodeIfPresent(nextCursor, forKey: .nextCursor)
    try container.encodeIfPresent(emptyReason, forKey: .emptyReason)
    try container.encode(items, forKey: .items)
  }
}

struct EventSummary: Codable, Sendable, Equatable, Identifiable {
  let schema: String
  let eventKey: String
  let eventID: String
  let etag: String
  let revision: Int
  let occurredAt: RFC3339Timestamp
  let updatedAt: RFC3339Timestamp
  let occurrenceQuality: OccurrenceQuality
  let category: EventCategory
  let kind: EventKind
  let alert: String?
  let stream: EventStreamIdentity
  let description: EventDescription
  let clip: EventClip
  let feedback: EventFeedbackSummary

  var id: String { eventKey }

  enum CodingKeys: String, CodingKey {
    case schema
    case eventKey = "event_key"
    case eventID = "event_id"
    case etag
    case revision
    case occurredAt = "occurred_at"
    case updatedAt = "updated_at"
    case occurrenceQuality = "occurrence_quality"
    case category
    case kind
    case alert
    case stream
    case description
    case clip
    case feedback
  }
}

struct EventStreamIdentity: Codable, Sendable, Equatable {
  let cameraID: String
  let zoneID: String
  let objectClass: String
  let sequence: Int
  let configRevision: String

  enum CodingKeys: String, CodingKey {
    case cameraID = "camera_id"
    case zoneID = "zone_id"
    case objectClass = "object_class"
    case sequence
    case configRevision = "config_rev"
  }
}

struct EventDescription: Codable, Sendable, Equatable {
  let status: DescriptionStatus
  let text: String?
  let assessment: TamperAssessment?
  let verifier: DescriptionVerifier

  enum CodingKeys: String, CodingKey {
    case status
    case text
    case assessment
    case verifier
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    status = try container.decode(DescriptionStatus.self, forKey: .status)
    text = try container.decodeIfPresent(String.self, forKey: .text)
    assessment = try? container.decodeIfPresent(TamperAssessment.self, forKey: .assessment)
    verifier = try container.decode(DescriptionVerifier.self, forKey: .verifier)
  }
}

struct TamperAssessment: Codable, Sendable, Equatable {
  let tamperLabel: TamperLabel
  let tamperProbability: Double?
  let evidence: [String]

  enum CodingKeys: String, CodingKey {
    case tamperLabel = "tamper_label"
    case tamperProbability = "tamper_probability"
    case evidence
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    tamperLabel = try container.decode(TamperLabel.self, forKey: .tamperLabel)
    tamperProbability = try container.decodeIfPresent(Double.self, forKey: .tamperProbability)
    evidence = try container.decode([String].self, forKey: .evidence)

    switch tamperLabel {
    case .notApplicable:
      guard tamperProbability == nil else {
        throw EventContractError.invalidTamperProbability
      }
    case .likely, .possible, .unlikely:
      guard tamperProbability != nil else {
        throw EventContractError.invalidTamperProbability
      }
    case .unknown:
      break
    }
  }
}

struct EventClip: Codable, Sendable, Equatable {
  let status: ClipStatus
  let playbackURL: String?
  let durationSeconds: Double?
  let partial: Bool

  enum CodingKeys: String, CodingKey {
    case status
    case playbackURL = "playback_url"
    case durationSeconds = "duration_seconds"
    case partial
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    status = try container.decode(ClipStatus.self, forKey: .status)
    playbackURL = try container.decodeIfPresent(String.self, forKey: .playbackURL)
    durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds)
    partial = try container.decode(Bool.self, forKey: .partial)

    switch status {
    case .partial:
      guard partial else {
        throw EventContractError.inconsistentPartialClip
      }
    case .pending, .ready, .missing, .gap:
      guard !partial else {
        throw EventContractError.inconsistentPartialClip
      }
    case .unknown:
      break
    }
    if status == .ready || status == .partial {
      guard playbackURL != nil, durationSeconds != nil else {
        throw EventContractError.incompletePlayableClip
      }
    }
  }
}

enum EventContractError: Error, Sendable, Equatable {
  case inconsistentPartialClip
  case incompletePlayableClip
  case invalidTamperProbability
}

struct EventFeedbackSummary: Codable, Sendable, Equatable {
  let status: HumanReviewStatus
  let latestFeedbackID: String?

  enum CodingKeys: String, CodingKey {
    case status
    case latestFeedbackID = "latest_feedback_id"
  }
}

struct EventDetail: Codable, Sendable, Equatable {
  let schema: String
  let event: EventSummary
  let fsmEvidence: FSMEvidence
  let interactionEvidence: InteractionEvidence?
  let timeline: [TimelineEvent]
  let feedback: FeedbackResource?
  let rawMetadataURL: String

  enum CodingKeys: String, CodingKey {
    case schema
    case event
    case fsmEvidence = "fsm_evidence"
    case interactionEvidence = "interaction_evidence"
    case timeline
    case feedback
    case rawMetadataURL = "raw_metadata_url"
  }

  static func unavailableDetail(for event: EventSummary) -> Self {
    Self(
      schema: "swift-edge-vision.event-detail/v1",
      event: event,
      fsmEvidence: .detailUnavailableFallback,
      interactionEvidence: nil,
      timeline: [],
      feedback: nil,
      rawMetadataURL: ""
    )
  }

  init(
    schema: String,
    event: EventSummary,
    fsmEvidence: FSMEvidence,
    interactionEvidence: InteractionEvidence?,
    timeline: [TimelineEvent],
    feedback: FeedbackResource?,
    rawMetadataURL: String
  ) {
    self.schema = schema
    self.event = event
    self.fsmEvidence = fsmEvidence
    self.interactionEvidence = interactionEvidence
    self.timeline = timeline
    self.feedback = feedback
    self.rawMetadataURL = rawMetadataURL
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schema = try container.decode(String.self, forKey: .schema)
    event = try container.decode(EventSummary.self, forKey: .event)
    timeline = try container.decode([TimelineEvent].self, forKey: .timeline)
    feedback = try? container.decodeIfPresent(FeedbackResource.self, forKey: .feedback)
    rawMetadataURL = try container.decode(String.self, forKey: .rawMetadataURL)

    do {
      fsmEvidence = try container.decode(FSMEvidence.self, forKey: .fsmEvidence)
    } catch {
      fsmEvidence = .malformedFallback
    }
    interactionEvidence = try? container.decodeIfPresent(
      InteractionEvidence.self,
      forKey: .interactionEvidence
    )
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(schema, forKey: .schema)
    try container.encode(event, forKey: .event)
    try container.encode(fsmEvidence, forKey: .fsmEvidence)
    try container.encodeIfPresent(interactionEvidence, forKey: .interactionEvidence)
    try container.encode(timeline, forKey: .timeline)
    try container.encodeIfPresent(feedback, forKey: .feedback)
    try container.encode(rawMetadataURL, forKey: .rawMetadataURL)
  }
}

struct FSMEvidence: Codable, Sendable, Equatable {
  let quality: FSMEvidenceQuality
  let capturedAt: RFC3339Timestamp?
  let reconstructionWindow: ReconstructionWindow?
  let reason: String?
  let bike: MachineSnapshot?
  let person: MachineSnapshot?
  let shadow: ShadowMachineSnapshot?
  let zoneSpecSHA256: String?

  static let malformedFallback = Self(
    quality: .unavailable,
    capturedAt: nil,
    reconstructionWindow: nil,
    reason: "Optional FSM evidence was malformed",
    bike: nil,
    person: nil,
    shadow: nil,
    zoneSpecSHA256: nil
  )

  static let detailUnavailableFallback = Self(
    quality: .unavailable,
    capturedAt: nil,
    reconstructionWindow: nil,
    reason: "Event detail could not be loaded",
    bike: nil,
    person: nil,
    shadow: nil,
    zoneSpecSHA256: nil
  )

  enum CodingKeys: String, CodingKey {
    case quality
    case capturedAt = "captured_at"
    case reconstructionWindow = "reconstruction_window"
    case reason
    case bike
    case person
    case shadow
    case zoneSpecSHA256 = "zone_spec_sha256"
  }

  init(
    quality: FSMEvidenceQuality,
    capturedAt: RFC3339Timestamp?,
    reconstructionWindow: ReconstructionWindow?,
    reason: String?,
    bike: MachineSnapshot?,
    person: MachineSnapshot?,
    shadow: ShadowMachineSnapshot?,
    zoneSpecSHA256: String?
  ) {
    self.quality = quality
    self.capturedAt = capturedAt
    self.reconstructionWindow = reconstructionWindow
    self.reason = reason
    self.bike = bike
    self.person = person
    self.shadow = shadow
    self.zoneSpecSHA256 = zoneSpecSHA256
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    quality = try container.decode(FSMEvidenceQuality.self, forKey: .quality)
    capturedAt = try container.decodeIfPresent(RFC3339Timestamp.self, forKey: .capturedAt)
    reconstructionWindow = try container.decodeIfPresent(
      ReconstructionWindow.self,
      forKey: .reconstructionWindow
    )
    reason = try container.decodeIfPresent(String.self, forKey: .reason)
    bike = try container.decodeIfPresent(MachineSnapshot.self, forKey: .bike)
    person = try container.decodeIfPresent(MachineSnapshot.self, forKey: .person)
    shadow = try container.decodeIfPresent(ShadowMachineSnapshot.self, forKey: .shadow)
    zoneSpecSHA256 = try container.decodeIfPresent(String.self, forKey: .zoneSpecSHA256)

    switch quality {
    case .captured:
      guard capturedAt != nil, bike != nil || person != nil else {
        throw FSMEvidenceError.incompleteCapturedEvidence
      }
    case .reconstructed:
      guard reconstructionWindow != nil else {
        throw FSMEvidenceError.missingReconstructionWindow
      }
    case .unavailable:
      guard reason != nil, bike == nil, person == nil, shadow == nil else {
        throw FSMEvidenceError.invalidUnavailableEvidence
      }
    case .unknown:
      break
    }
  }
}

enum FSMEvidenceError: Error, Sendable, Equatable {
  case incompleteCapturedEvidence
  case missingReconstructionWindow
  case invalidUnavailableEvidence
}

struct ReconstructionWindow: Codable, Sendable, Equatable {
  let from: RFC3339Timestamp
  let to: RFC3339Timestamp
}

struct MachineSnapshot: Codable, Sendable, Equatable {
  let state: MachineState
  let ema: Double
  let raw: Double
  let sequence: Int
  let smoother: Smoother
}

struct ShadowMachineSnapshot: Codable, Sendable, Equatable {
  let state: MachineState
  let ema: Double
  let baselineReady: Bool
  let episodeEligible: Bool
  let smoother: Smoother

  enum CodingKeys: String, CodingKey {
    case state
    case ema
    case baselineReady = "baseline_ready"
    case episodeEligible = "episode_eligible"
    case smoother
  }
}

struct Smoother: Codable, Sendable, Equatable {
  let kind: SmootherKind
  let alpha: Double?
  let tauSeconds: Double?
  let attackAlpha: Double?
  let releaseAlpha: Double?

  enum CodingKeys: String, CodingKey {
    case kind
    case alpha
    case tauSeconds = "tau_seconds"
    case attackAlpha = "attack_alpha"
    case releaseAlpha = "release_alpha"
  }
}

struct InteractionEvidence: Codable, Sendable, Equatable {
  let schema: String
  let candidate: String
  let candidateObserved: Bool
  let decision: String
  let decisionBasis: [InteractionDecisionBasis]
  let episode: InteractionEpisode
  let proximity: InteractionProximity
  let temporal: InteractionTemporal
  let localBikeOrCoverChange: LocalBikeOrCoverChange
  let motionOrDeparture: MotionOrDeparture
  let supportingOnly: SupportingEvidence
  let verifier: InteractionVerifier

  enum CodingKeys: String, CodingKey {
    case schema
    case candidate
    case candidateObserved = "candidate_observed"
    case decision
    case decisionBasis = "decision_basis"
    case episode
    case proximity
    case temporal
    case localBikeOrCoverChange = "local_bike_or_cover_change"
    case motionOrDeparture = "motion_or_departure"
    case supportingOnly = "supporting_only"
    case verifier
  }
}

struct InteractionEpisode: Codable, Sendable, Equatable {
  let startedAt: RFC3339Timestamp
  let decidedAt: RFC3339Timestamp
  let durationSeconds: Double

  enum CodingKeys: String, CodingKey {
    case startedAt = "started_at"
    case decidedAt = "decided_at"
    case durationSeconds = "duration_seconds"
  }
}

struct InteractionProximity: Codable, Sendable, Equatable {
  let observed: Bool
  let minimumNormalizedGap: Double
  let sampleCount: Int

  enum CodingKeys: String, CodingKey {
    case observed
    case minimumNormalizedGap = "minimum_normalized_gap"
    case sampleCount = "sample_count"
  }
}

struct InteractionTemporal: Codable, Sendable, Equatable {
  let minimumSatisfied: Bool
  let nearSeconds: Double
  let personTrackLost: Bool

  enum CodingKeys: String, CodingKey {
    case minimumSatisfied = "minimum_satisfied"
    case nearSeconds = "near_seconds"
    case personTrackLost = "person_track_lost"
  }
}

struct LocalBikeOrCoverChange: Codable, Sendable, Equatable {
  let observed: Bool
  let classBefore: String
  let classAfter: String
  let minimumIOU: Double
  let maximumAreaChange: Double

  enum CodingKeys: String, CodingKey {
    case observed
    case classBefore = "class_before"
    case classAfter = "class_after"
    case minimumIOU = "minimum_iou"
    case maximumAreaChange = "maximum_area_change"
  }
}

struct MotionOrDeparture: Codable, Sendable, Equatable {
  let motionObserved: Bool
  let departed: Bool
  let maximumNormalizedMove: Double

  enum CodingKeys: String, CodingKey {
    case motionObserved = "motion_observed"
    case departed
    case maximumNormalizedMove = "maximum_normalized_move"
  }
}

struct SupportingEvidence: Codable, Sendable, Equatable {
  let minimumPostureHeightWidth: Double
  let bentObserved: Bool

  enum CodingKeys: String, CodingKey {
    case minimumPostureHeightWidth = "minimum_posture_h_w"
    case bentObserved = "bent_observed"
  }
}

struct InteractionVerifier: Codable, Sendable, Equatable {
  let schema: String
  let status: DescriptionVerifier
  let evidence: String
  let likelihood: Double
  let effect: String
  let originalDecisionUnchanged: Bool

  enum CodingKeys: String, CodingKey {
    case schema
    case status
    case evidence
    case likelihood
    case effect
    case originalDecisionUnchanged = "original_decision_unchanged"
  }
}

struct TimelineEvent: Codable, Sendable, Equatable, Identifiable {
  let eventKey: String
  let eventID: String
  let occurredAt: RFC3339Timestamp
  let category: EventCategory
  let label: String

  var id: String { eventKey }

  enum CodingKeys: String, CodingKey {
    case eventKey = "event_key"
    case eventID = "event_id"
    case occurredAt = "occurred_at"
    case category
    case label
  }
}

struct EventRecord: Sendable, Identifiable, Equatable {
  enum DetailAvailability: Sendable, Equatable {
    case complete
    case notRequested
    case unavailable
  }

  let fixtureName: String
  let detail: EventDetail
  let rawJSON: String
  let detailAvailability: DetailAvailability

  init(
    fixtureName: String,
    detail: EventDetail,
    rawJSON: String,
    detailAvailability: DetailAvailability = .complete
  ) {
    self.fixtureName = fixtureName
    self.detail = detail
    self.rawJSON = rawJSON
    self.detailAvailability = detailAvailability
  }

  var id: String { detail.event.eventKey }
}
