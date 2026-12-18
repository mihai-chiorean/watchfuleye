internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Feedback taxonomy and persistence")
struct FeedbackContractTests {
  @Test
  func `untouched optional assessments encode neutral not applicable values`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]

    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-16T10:00:00Z")
    )

    #expect(request.label.systemEventCorrectness == .notApplicable)
    #expect(request.label.clipAssessment == .notApplicable)
    #expect(request.label.descriptionAssessment == .notApplicable)
    #expect(request.label.certainty == .unsure)
  }

  @Test
  func `pending request hydrates a review draft without optimistic assessments`() async throws {
    let event = try await fixtureEvent()
    var original = FeedbackDraft()
    original.shouldAlert = .no
    original.observedEventTypes = [.walkedPast]
    original.motorcycleStateBefore = .covered
    original.motorcycleStateAfter = .covered
    original.notes = "Owner review"
    let request = try original.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-16T10:00:00Z")
    )

    let restored = FeedbackDraft(label: request.label)

    #expect(restored.shouldAlert == .no)
    #expect(restored.observedEventTypes == [.walkedPast])
    #expect(restored.motorcycleStateBefore == .covered)
    #expect(restored.notes == "Owner review")
    #expect(restored.systemEventCorrectness == nil)
    #expect(restored.clipAssessment == nil)
    #expect(restored.descriptionAssessment == nil)
    #expect(restored.certainty == nil)
  }

  @Test
  func `factual certainty is independent from alert preference`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .unsure
    draft.observedEventTypes = [.walkedPast]
    draft.certainty = .sure

    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-16T10:00:00Z")
    )

    #expect(request.label.shouldAlert == .unsure)
    #expect(request.label.certainty == .sure)
    #expect(request.label.observedEventTypes == [.walkedPast])
  }

  @Test
  func `unsure without an identifiable event encodes sole cannot tell`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .unsure

    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-15T18:08:00Z")
    )

    #expect(request.label.observedEventTypes == [.cannotTell])
    #expect(request.label.certainty == .unsure)
  }

  @Test
  func `cannot tell cannot be combined with another taxonomy value`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .unsure
    draft.observedEventTypes = [.cannotTell, .walkedPast]

    #expect(throws: FeedbackValidationError.cannotTellMustBeSoleValue) {
      try draft.makeRequest(
        for: event,
        feedbackID: "feedback-id",
        operationID: "operation-id",
        createdAt: RFC3339Timestamp("2026-01-15T18:08:00Z")
      )
    }
  }

  @Test
  func `other requires nonempty notes`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.other]
    draft.notes = "   "

    #expect(throws: FeedbackValidationError.otherRequiresNotes) {
      try draft.makeRequest(
        for: event,
        feedbackID: "feedback-id",
        operationID: "operation-id",
        createdAt: RFC3339Timestamp("2026-01-15T18:08:00Z")
      )
    }
  }

  @Test
  func `required nullable description correction is encoded as null`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]
    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-15T18:08:00Z")
    )

    let data = try JSONEncoder().encode(request)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let label = try #require(root["label"] as? [String: Any])
    #expect(label.keys.contains("description_correction"))
    #expect(label["description_correction"] is NSNull)
  }

  @Test
  func `missing required nullable correction key is rejected`() async throws {
    let event = try await fixtureEvent()
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]
    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: RFC3339Timestamp("2026-01-15T18:08:00Z")
    )
    var root = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
    )
    var label = try #require(root["label"] as? [String: Any])
    label.removeValue(forKey: "description_correction")
    root["label"] = label

    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(
        FeedbackRequest.self,
        from: JSONSerialization.data(withJSONObject: root)
      )
    }
  }

  @Test
  @MainActor
  func `fixture mode creates pending feedback without claiming sync`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: store
    )
    await model.load()
    let record = try #require(model.events.first { $0.fixtureName == "interaction-observed" })
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.motorcycleDeparted]

    try await model.submit(draft, for: record)

    let saved = try #require(await store.allFeedback().first)
    #expect(saved.state == .pending)
    #expect(saved.eventKey == record.id)
    #expect(model.hasPendingFeedback(for: record.id))
    #expect(model.lastSavedMessage == "Saved locally — pending gateway sync")
  }

  @Test
  @MainActor
  func `editing unsynced fixture feedback retains one logical feedback ID`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: store
    )
    await model.load()
    let record = try #require(model.events.first { $0.fixtureName == "interaction-observed" })
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.motorcycleDeparted]
    try await model.submit(draft, for: record)
    let first = try #require(await store.allFeedback().first)

    draft.shouldAlert = .no
    draft.observedEventTypes = [.walkedPast]
    try await model.submit(draft, for: record)
    let saved = await store.allFeedback()
    let revised = try #require(saved.first)

    #expect(saved.count == 1)
    #expect(revised.id == first.id)
    #expect(revised.request.operationID != first.request.operationID)
    #expect(revised.createdAt == first.createdAt)
    #expect(revised.request.label.shouldAlert == .no)
  }

  @Test
  @MainActor
  func `editing a conflict creates an explicit revision from the server etag`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let record = try #require(records.first { $0.fixtureName == "interaction-observed" })
    var originalDraft = FeedbackDraft()
    originalDraft.shouldAlert = .yes
    originalDraft.observedEventTypes = [.nearMotorcycle]
    let createdAt = RFC3339Timestamp("2026-01-16T10:00:00Z")
    let originalRequest = try originalDraft.makeRequest(
      for: record.detail.event,
      feedbackID: "feedback-id",
      operationID: "local-operation-id",
      createdAt: createdAt
    )
    let serverResource = FeedbackResource(
      schema: "swift-edge-vision.feedback-resource/v1",
      feedbackID: originalRequest.feedbackID,
      revision: 2,
      etag: "server-etag-v2",
      lastOperationID: "server-operation-id",
      lastOperationPayloadSHA256: String(repeating: "0", count: 64),
      target: originalRequest.target,
      taxonomyVersion: originalRequest.taxonomyVersion,
      label: originalRequest.label,
      clientCreatedAt: createdAt,
      serverCreatedAt: createdAt,
      serverUpdatedAt: createdAt,
      labeler: FeedbackLabeler(kind: "owner", id: "test")
    )
    let store = InMemoryPendingFeedbackStore()
    await store.save(
      PendingFeedback(
        id: originalRequest.feedbackID,
        eventKey: record.id,
        request: originalRequest,
        encodedRequest: try JSONEncoder().encode(originalRequest),
        createdAt: createdAt,
        state: .conflict,
        serverResource: serverResource
      )
    )
    let model = AppModel(eventRepository: FixtureTestSupport.repository, feedbackStore: store)
    await model.load()
    var resolvedDraft = originalDraft
    resolvedDraft.shouldAlert = .no

    try await model.submit(resolvedDraft, for: record)
    let saved = try #require(await store.allFeedback().first)

    #expect(saved.id == originalRequest.feedbackID)
    #expect(saved.state == .pending)
    #expect(saved.baseResourceETag == serverResource.etag)
    #expect(saved.serverResource == serverResource)
    #expect(saved.request.operationID != originalRequest.operationID)
  }

  @Test
  @MainActor
  func `pending feedback survives a new file store instance`() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: "sev-feedback-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appending(path: "pending.json")
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: FilePendingFeedbackStore(fileURL: fileURL)
    )
    await model.load()
    let record = try #require(model.events.first { $0.fixtureName == "interaction-observed" })
    var draft = FeedbackDraft()
    draft.shouldAlert = .no
    draft.observedEventTypes = [.walkedPast]

    try await model.submit(draft, for: record)
    let reopened = FilePendingFeedbackStore(fileURL: fileURL)
    let saved = try #require(await reopened.allFeedback().first)
    let decodedRequest = try JSONDecoder().decode(FeedbackRequest.self, from: saved.encodedRequest)

    #expect(saved.state == .pending)
    #expect(decodedRequest == saved.request)
    #expect(saved.request.label.shouldAlert == .no)
  }

  private func fixtureEvent() async throws -> EventSummary {
    let records = try await FixtureTestSupport.repository.loadEvents()
    return try #require(records.first { $0.fixtureName == "interaction-observed" }?.detail.event)
  }
}
