internal import Foundation

enum ShouldAlert: OpenStringEnum, CaseIterable {
  case yes
  case no
  case unsure
  case unknown(String)

  static var allCases: [Self] { [.yes, .no, .unsure] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "yes": .yes
    case "no": .no
    case "unsure": .unsure
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .yes: "yes"
    case .no: "no"
    case .unsure: "unsure"
    case .unknown(let value): value
    }
  }
}

enum SystemEventCorrectness: OpenStringEnum, CaseIterable {
  case correct
  case partlyCorrect
  case incorrect
  case notApplicable
  case unknown(String)

  static var allCases: [Self] { [.correct, .partlyCorrect, .incorrect, .notApplicable] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "correct": .correct
    case "partly_correct": .partlyCorrect
    case "incorrect": .incorrect
    case "not_applicable": .notApplicable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .correct: "correct"
    case .partlyCorrect: "partly_correct"
    case .incorrect: "incorrect"
    case .notApplicable: "not_applicable"
    case .unknown(let value): value
    }
  }
}

enum ObservedEventType: OpenStringEnum, CaseIterable {
  case walkedPast
  case nearMotorcycle
  case contactedMotorcycle
  case coverRemoved
  case coverReplaced
  case mounted
  case motorcycleDeparted
  case motorcycleReturned
  case vehiclePassed
  case lightWeatherCameraChange
  case other
  case cannotTell
  case unknown(String)

  static var allCases: [Self] {
    [
      .walkedPast,
      .nearMotorcycle,
      .contactedMotorcycle,
      .coverRemoved,
      .coverReplaced,
      .mounted,
      .motorcycleDeparted,
      .motorcycleReturned,
      .vehiclePassed,
      .lightWeatherCameraChange,
      .other,
      .cannotTell,
    ]
  }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "walked_past": .walkedPast
    case "near_motorcycle": .nearMotorcycle
    case "contacted_motorcycle": .contactedMotorcycle
    case "cover_removed": .coverRemoved
    case "cover_replaced": .coverReplaced
    case "mounted": .mounted
    case "motorcycle_departed": .motorcycleDeparted
    case "motorcycle_returned": .motorcycleReturned
    case "vehicle_passed": .vehiclePassed
    case "light_weather_camera_change": .lightWeatherCameraChange
    case "other": .other
    case "cannot_tell": .cannotTell
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .walkedPast: "walked_past"
    case .nearMotorcycle: "near_motorcycle"
    case .contactedMotorcycle: "contacted_motorcycle"
    case .coverRemoved: "cover_removed"
    case .coverReplaced: "cover_replaced"
    case .mounted: "mounted"
    case .motorcycleDeparted: "motorcycle_departed"
    case .motorcycleReturned: "motorcycle_returned"
    case .vehiclePassed: "vehicle_passed"
    case .lightWeatherCameraChange: "light_weather_camera_change"
    case .other: "other"
    case .cannotTell: "cannot_tell"
    case .unknown(let value): value
    }
  }
}

enum MotorcycleState: OpenStringEnum, CaseIterable {
  case covered
  case uncovered
  case absent
  case unknownState
  case unknown(String)

  static var allCases: [Self] { [.covered, .uncovered, .absent, .unknownState] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "covered": .covered
    case "uncovered": .uncovered
    case "absent": .absent
    case "unknown": .unknownState
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .covered: "covered"
    case .uncovered: "uncovered"
    case .absent: "absent"
    case .unknownState: "unknown"
    case .unknown(let value): value
    }
  }
}

enum LabelCertainty: OpenStringEnum, CaseIterable {
  case sure
  case unsure
  case unknown(String)

  static var allCases: [Self] { [.sure, .unsure] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "sure": .sure
    case "unsure": .unsure
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .sure: "sure"
    case .unsure: "unsure"
    case .unknown(let value): value
    }
  }
}

enum ClipAssessment: OpenStringEnum, CaseIterable {
  case good
  case wrong
  case partial
  case missing
  case notApplicable
  case unknown(String)

  static var allCases: [Self] { [.good, .wrong, .partial, .missing, .notApplicable] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "good": .good
    case "wrong": .wrong
    case "partial": .partial
    case "missing": .missing
    case "not_applicable": .notApplicable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .good: "good"
    case .wrong: "wrong"
    case .partial: "partial"
    case .missing: "missing"
    case .notApplicable: "not_applicable"
    case .unknown(let value): value
    }
  }
}

enum DescriptionAssessment: OpenStringEnum, CaseIterable {
  case accurate
  case partlyAccurate
  case wrong
  case notApplicable
  case unknown(String)

  static var allCases: [Self] { [.accurate, .partlyAccurate, .wrong, .notApplicable] }

  static func value(for rawValue: String) -> Self {
    switch rawValue {
    case "accurate": .accurate
    case "partly_accurate": .partlyAccurate
    case "wrong": .wrong
    case "not_applicable": .notApplicable
    default: .unknown(rawValue)
    }
  }

  var rawValue: String {
    switch self {
    case .accurate: "accurate"
    case .partlyAccurate: "partly_accurate"
    case .wrong: "wrong"
    case .notApplicable: "not_applicable"
    case .unknown(let value): value
    }
  }
}

enum FeedbackTargetKind: OpenStringEnum {
  case event
  case unknown(String)

  static func value(for rawValue: String) -> Self {
    rawValue == "event" ? .event : .unknown(rawValue)
  }

  var rawValue: String {
    switch self {
    case .event: "event"
    case .unknown(let value): value
    }
  }
}

struct FeedbackTarget: Codable, Sendable, Equatable {
  let kind: FeedbackTargetKind
  let eventID: String
  let eventETag: String

  enum CodingKeys: String, CodingKey {
    case kind
    case eventID = "event_id"
    case eventETag = "event_etag"
  }
}

struct FeedbackLabel: Codable, Sendable, Equatable {
  let shouldAlert: ShouldAlert
  let systemEventCorrectness: SystemEventCorrectness
  let observedEventTypes: [ObservedEventType]
  let motorcycleStateBefore: MotorcycleState
  let motorcycleStateAfter: MotorcycleState
  let certainty: LabelCertainty
  let clipAssessment: ClipAssessment
  let descriptionAssessment: DescriptionAssessment
  let descriptionCorrection: String?
  let corpusCandidate: Bool
  let notes: String

  enum CodingKeys: String, CodingKey {
    case shouldAlert = "should_alert"
    case systemEventCorrectness = "system_event_correctness"
    case observedEventTypes = "observed_event_types"
    case motorcycleStateBefore = "motorcycle_state_before"
    case motorcycleStateAfter = "motorcycle_state_after"
    case certainty
    case clipAssessment = "clip_assessment"
    case descriptionAssessment = "description_assessment"
    case descriptionCorrection = "description_correction"
    case corpusCandidate = "corpus_candidate"
    case notes
  }

  init(
    shouldAlert: ShouldAlert,
    systemEventCorrectness: SystemEventCorrectness,
    observedEventTypes: [ObservedEventType],
    motorcycleStateBefore: MotorcycleState,
    motorcycleStateAfter: MotorcycleState,
    certainty: LabelCertainty,
    clipAssessment: ClipAssessment,
    descriptionAssessment: DescriptionAssessment,
    descriptionCorrection: String?,
    corpusCandidate: Bool,
    notes: String
  ) {
    self.shouldAlert = shouldAlert
    self.systemEventCorrectness = systemEventCorrectness
    self.observedEventTypes = observedEventTypes
    self.motorcycleStateBefore = motorcycleStateBefore
    self.motorcycleStateAfter = motorcycleStateAfter
    self.certainty = certainty
    self.clipAssessment = clipAssessment
    self.descriptionAssessment = descriptionAssessment
    self.descriptionCorrection = descriptionCorrection
    self.corpusCandidate = corpusCandidate
    self.notes = notes
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    shouldAlert = try container.decode(ShouldAlert.self, forKey: .shouldAlert)
    systemEventCorrectness = try container.decode(
      SystemEventCorrectness.self,
      forKey: .systemEventCorrectness
    )
    observedEventTypes = try container.decode(
      [ObservedEventType].self,
      forKey: .observedEventTypes
    )
    motorcycleStateBefore = try container.decode(
      MotorcycleState.self,
      forKey: .motorcycleStateBefore
    )
    motorcycleStateAfter = try container.decode(
      MotorcycleState.self,
      forKey: .motorcycleStateAfter
    )
    certainty = try container.decode(LabelCertainty.self, forKey: .certainty)
    clipAssessment = try container.decode(ClipAssessment.self, forKey: .clipAssessment)
    descriptionAssessment = try container.decode(
      DescriptionAssessment.self,
      forKey: .descriptionAssessment
    )
    guard container.contains(.descriptionCorrection) else {
      throw DecodingError.keyNotFound(
        CodingKeys.descriptionCorrection,
        .init(
          codingPath: decoder.codingPath,
          debugDescription: "description_correction is required and nullable"
        )
      )
    }
    descriptionCorrection = try container.decodeIfPresent(
      String.self,
      forKey: .descriptionCorrection
    )
    corpusCandidate = try container.decode(Bool.self, forKey: .corpusCandidate)
    notes = try container.decode(String.self, forKey: .notes)
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(shouldAlert, forKey: .shouldAlert)
    try container.encode(systemEventCorrectness, forKey: .systemEventCorrectness)
    try container.encode(observedEventTypes, forKey: .observedEventTypes)
    try container.encode(motorcycleStateBefore, forKey: .motorcycleStateBefore)
    try container.encode(motorcycleStateAfter, forKey: .motorcycleStateAfter)
    try container.encode(certainty, forKey: .certainty)
    try container.encode(clipAssessment, forKey: .clipAssessment)
    try container.encode(descriptionAssessment, forKey: .descriptionAssessment)
    if let descriptionCorrection {
      try container.encode(descriptionCorrection, forKey: .descriptionCorrection)
    } else {
      try container.encodeNil(forKey: .descriptionCorrection)
    }
    try container.encode(corpusCandidate, forKey: .corpusCandidate)
    try container.encode(notes, forKey: .notes)
  }
}

struct FeedbackRequest: Codable, Sendable, Equatable {
  let schema: String
  let feedbackID: String
  let operationID: String
  let target: FeedbackTarget
  let taxonomyVersion: String
  let label: FeedbackLabel
  let clientCreatedAt: RFC3339Timestamp

  enum CodingKeys: String, CodingKey {
    case schema
    case feedbackID = "feedback_id"
    case operationID = "operation_id"
    case target
    case taxonomyVersion = "taxonomy_version"
    case label
    case clientCreatedAt = "client_created_at"
  }

  func validated() throws -> Self {
    guard schema == "swift-edge-vision.feedback/v1" else {
      throw FeedbackValidationError.invalidSchema
    }
    guard target.kind == .event, !target.eventID.isEmpty, !target.eventETag.isEmpty else {
      throw FeedbackValidationError.invalidTarget
    }
    guard taxonomyVersion == "1.0" else {
      throw FeedbackValidationError.invalidTaxonomyVersion
    }

    let eventTypes = label.observedEventTypes
    guard !eventTypes.isEmpty else {
      throw FeedbackValidationError.missingObservedEvent
    }
    guard Set(eventTypes).count == eventTypes.count else {
      throw FeedbackValidationError.duplicateObservedEvent
    }
    guard !eventTypes.contains(.cannotTell) || eventTypes == [.cannotTell] else {
      throw FeedbackValidationError.cannotTellMustBeSoleValue
    }
    if eventTypes.contains(.other),
      label.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      throw FeedbackValidationError.otherRequiresNotes
    }
    if let correction = label.descriptionCorrection {
      guard !correction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw FeedbackValidationError.emptyDescriptionCorrection
      }
      guard label.descriptionAssessment == .partlyAccurate || label.descriptionAssessment == .wrong
      else {
        throw FeedbackValidationError.descriptionCorrectionNotAllowed
      }
    }
    return self
  }
}

enum FeedbackValidationError: Error, Sendable, Equatable {
  case missingShouldAlert
  case missingObservedEvent
  case duplicateObservedEvent
  case cannotTellMustBeSoleValue
  case otherRequiresNotes
  case emptyDescriptionCorrection
  case descriptionCorrectionNotAllowed
  case invalidTarget
  case invalidSchema
  case invalidTaxonomyVersion
}

struct FeedbackResource: Codable, Sendable, Equatable {
  let schema: String
  let feedbackID: String
  let revision: Int
  let etag: String
  let lastOperationID: String
  let lastOperationPayloadSHA256: String
  let target: FeedbackTarget
  let taxonomyVersion: String
  let label: FeedbackLabel
  let clientCreatedAt: RFC3339Timestamp
  let serverCreatedAt: RFC3339Timestamp
  let serverUpdatedAt: RFC3339Timestamp
  let labeler: FeedbackLabeler

  enum CodingKeys: String, CodingKey {
    case schema
    case feedbackID = "feedback_id"
    case revision
    case etag
    case lastOperationID = "last_operation_id"
    case lastOperationPayloadSHA256 = "last_operation_payload_sha256"
    case target
    case taxonomyVersion = "taxonomy_version"
    case label
    case clientCreatedAt = "client_created_at"
    case serverCreatedAt = "server_created_at"
    case serverUpdatedAt = "server_updated_at"
    case labeler
  }
}

struct FeedbackPage: Codable, Sendable, Equatable {
  let schema: String
  let nextCursor: String?
  let items: [FeedbackResource]

  enum CodingKeys: String, CodingKey {
    case schema
    case nextCursor = "next_cursor"
    case items
  }
}

struct FeedbackLabeler: Codable, Sendable, Equatable {
  let kind: String
  let id: String
}

struct FeedbackDraft: Sendable, Equatable {
  var shouldAlert: ShouldAlert?
  var systemEventCorrectness: SystemEventCorrectness?
  var observedEventTypes: Set<ObservedEventType> = []
  var certainty: LabelCertainty?
  var motorcycleStateBefore: MotorcycleState = .unknownState
  var motorcycleStateAfter: MotorcycleState = .unknownState
  var clipAssessment: ClipAssessment?
  var descriptionAssessment: DescriptionAssessment?
  var descriptionCorrection = ""
  var notes = ""
  var corpusCandidate = false

  init() {}

  init(label: FeedbackLabel) {
    shouldAlert = label.shouldAlert
    systemEventCorrectness =
      label.systemEventCorrectness == .notApplicable ? nil : label.systemEventCorrectness
    observedEventTypes = Set(label.observedEventTypes)
    certainty = label.certainty == .sure ? .sure : nil
    motorcycleStateBefore = label.motorcycleStateBefore
    motorcycleStateAfter = label.motorcycleStateAfter
    clipAssessment = label.clipAssessment == .notApplicable ? nil : label.clipAssessment
    descriptionAssessment =
      label.descriptionAssessment == .notApplicable ? nil : label.descriptionAssessment
    descriptionCorrection = label.descriptionCorrection ?? ""
    notes = label.notes
    corpusCandidate = label.corpusCandidate
  }

  func makeRequest(
    for event: EventSummary,
    feedbackID: String,
    operationID: String,
    createdAt: RFC3339Timestamp
  ) throws -> FeedbackRequest {
    guard let shouldAlert else {
      throw FeedbackValidationError.missingShouldAlert
    }

    var eventTypes = observedEventTypes
    if shouldAlert == .unsure, eventTypes.isEmpty {
      eventTypes = [.cannotTell]
    }
    if eventTypes.contains(.cannotTell), eventTypes.count > 1 {
      throw FeedbackValidationError.cannotTellMustBeSoleValue
    }

    let trimmedCorrection = descriptionCorrection.trimmingCharacters(in: .whitespacesAndNewlines)
    let correction = trimmedCorrection.isEmpty ? nil : trimmedCorrection
    let orderedEventTypes = eventTypes.sorted { $0.rawValue < $1.rawValue }
    let label = FeedbackLabel(
      shouldAlert: shouldAlert,
      systemEventCorrectness: systemEventCorrectness ?? .notApplicable,
      observedEventTypes: orderedEventTypes,
      motorcycleStateBefore: motorcycleStateBefore,
      motorcycleStateAfter: motorcycleStateAfter,
      certainty: eventTypes.contains(.cannotTell) ? .unsure : (certainty ?? .unsure),
      clipAssessment: clipAssessment ?? .notApplicable,
      descriptionAssessment: descriptionAssessment ?? .notApplicable,
      descriptionCorrection: correction,
      corpusCandidate: corpusCandidate,
      notes: notes
    )
    return try FeedbackRequest(
      schema: "swift-edge-vision.feedback/v1",
      feedbackID: feedbackID,
      operationID: operationID,
      target: FeedbackTarget(
        kind: .event,
        eventID: event.eventID,
        eventETag: event.etag
      ),
      taxonomyVersion: "1.0",
      label: label,
      clientCreatedAt: createdAt
    ).validated()
  }
}
