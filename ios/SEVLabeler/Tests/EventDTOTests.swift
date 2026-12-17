internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Event DTO contract")
struct EventDTOTests {
  @Test
  func `decodes all five normative fixtures`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()

    #expect(records.count == 5)
    #expect(Set(records.map(\.fixtureName)) == Set(FixtureEventRepository.fixtureNames))
  }

  @Test
  func `application bundle contains and loads all five fixtures`() async throws {
    let records = try await FixtureEventRepository(bundle: .main).loadEvents()

    #expect(records.count == 5)
  }

  @Test
  func `preserves captured reconstructed and unavailable FSM provenance`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()

    let interaction = try #require(records.first { $0.fixtureName == "interaction-observed" })
    let reconstructed = try #require(records.first { $0.fixtureName == "person-at-bike" })
    let unavailable = try #require(records.first { $0.fixtureName == "camera-incident" })

    #expect(interaction.detail.fsmEvidence.quality == .captured)
    #expect(interaction.detail.fsmEvidence.capturedAt != nil)
    #expect(interaction.detail.fsmEvidence.shadow?.smoother.kind == .asymmetricEMA)
    #expect(reconstructed.detail.fsmEvidence.quality == .reconstructed)
    #expect(reconstructed.detail.fsmEvidence.reconstructionWindow != nil)
    #expect(unavailable.detail.fsmEvidence.quality == .unavailable)
    #expect(unavailable.detail.fsmEvidence.bike == nil)
  }

  @Test
  func `malformed optional evidence never drops the base event`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let malformed = try #require(records.first { $0.fixtureName == "malformed-optional-evidence" })

    #expect(malformed.detail.event.eventID == "//camera1/person#malformed-1")
    #expect(malformed.detail.fsmEvidence == .malformedFallback)
    #expect(malformed.detail.interactionEvidence == nil)
  }

  @Test
  func `malformed tamper assessment does not drop the base event`() throws {
    var object = try FixtureTestSupport.object(named: "interaction-observed")
    var event = try #require(object["event"] as? [String: Any])
    var description = try #require(event["description"] as? [String: Any])
    var assessment = try #require(description["assessment"] as? [String: Any])
    assessment["tamper_probability"] = NSNull()
    description["assessment"] = assessment
    event["description"] = description
    object["event"] = event

    let detail = try JSONDecoder().decode(
      EventDetail.self,
      from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(detail.event.eventID == "//camera1/motorcycle#interaction-1")
    #expect(detail.event.description.assessment == nil)
  }

  @Test
  func `ignores additive fields and preserves unknown enum values`() throws {
    var object = try FixtureTestSupport.object(named: "camera-incident")
    object["future_top_level"] = ["nested": true]
    var event = try #require(object["event"] as? [String: Any])
    event["category"] = "future_category"
    event["future_event_field"] = 42
    object["event"] = event

    let detail = try JSONDecoder().decode(
      EventDetail.self,
      from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(detail.event.category == .unknown("future_category"))
    #expect(detail.event.eventID == "//camera1/camera-feed#camera-down-1")
  }

  @Test
  func `rejects missing required event identity and time`() throws {
    var object = try FixtureTestSupport.object(named: "interaction-observed")
    var event = try #require(object["event"] as? [String: Any])
    event.removeValue(forKey: "event_id")
    event["occurred_at"] = NSNull()
    object["event"] = event

    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(
        EventDetail.self,
        from: JSONSerialization.data(withJSONObject: object)
      )
    }
  }

  @Test
  func `lossy page decoding rejects one malformed record without dropping valid records`() throws {
    let fixture = try FixtureTestSupport.object(named: "interaction-observed")
    let valid = try #require(fixture["event"] as? [String: Any])
    var invalid = valid
    invalid.removeValue(forKey: "event_key")
    let page: [String: Any] = [
      "schema": "swift-edge-vision.events-page/v1",
      "snapshot_token": "snapshot",
      "watermark": "epoch:1",
      "next_cursor": NSNull(),
      "items": [invalid, valid],
    ]

    let decoded = try JSONDecoder().decode(
      EventPage.self,
      from: JSONSerialization.data(withJSONObject: page)
    )

    #expect(decoded.items.count == 1)
    #expect(decoded.items.first?.eventID == "//camera1/motorcycle#interaction-1")
  }

  @Test
  func `authoritative occurrence page does not require legacy snapshot fields`() throws {
    let data = Data(
      """
      {
        "schema": "swift-edge-vision.events-page/v1",
        "next_cursor": null,
        "empty_reason": "no_events",
        "items": []
      }
      """.utf8
    )

    let page = try JSONDecoder().decode(EventPage.self, from: data)

    #expect(page.snapshotToken == nil)
    #expect(page.watermark == nil)
    #expect(page.emptyReason == "no_events")
    #expect(page.items.isEmpty)
  }

  @Test
  func `malformed optional server feedback never drops rich event detail`() throws {
    var object = try FixtureTestSupport.object(named: "interaction-observed")
    object["feedback"] = [
      "schema": "swift-edge-vision.feedback-resource/v1",
      "feedback_id": 42,
    ]

    let detail = try JSONDecoder().decode(
      EventDetail.self,
      from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(detail.event.eventID == "//camera1/motorcycle#interaction-1")
    #expect(detail.fsmEvidence.quality == .captured)
    #expect(detail.feedback == nil)
  }

  @Test
  func `accepted gateway routes stay bounded and operation keyed`() throws {
    let baseURL = try #require(URL(string: "https://gateway.example"))
    let bootstrapURL = GatewayAPIRoute.bootstrap(baseURL: baseURL)
    let pageURL = try GatewayAPIRoute.newestEvents(baseURL: baseURL)
    let detailURL = try GatewayAPIRoute.eventDetail(baseURL: baseURL, eventKey: "event-key")
    let feedbackURL = GatewayAPIRoute.feedbackOperation(
      baseURL: baseURL,
      operationID: "operation-id"
    )
    let dispositionsURL = GatewayAPIRoute.inboxDispositions(baseURL: baseURL)
    let dispositionURL = GatewayAPIRoute.inboxDispositionOperation(
      baseURL: baseURL,
      operationID: "operation-id"
    )

    #expect(bootstrapURL.path == "/api/v1/bootstrap")
    #expect(pageURL.path == "/api/v1/events")
    #expect(
      Set(URLComponents(url: pageURL, resolvingAgainstBaseURL: false)?.queryItems ?? []) == [
        URLQueryItem(name: "limit", value: "100"),
        URLQueryItem(name: "alert_only", value: "true"),
      ])
    #expect(detailURL.path == "/api/v1/events/event-key")
    #expect(
      Set(URLComponents(url: detailURL, resolvingAgainstBaseURL: false)?.queryItems ?? []) == [
        URLQueryItem(name: "context_before_s", value: "120"),
        URLQueryItem(name: "context_after_s", value: "120"),
      ])
    #expect(feedbackURL.path == "/api/v1/feedback/operation-id")
    #expect(dispositionsURL.path == "/api/v1/inbox/dispositions")
    #expect(dispositionURL.path == "/api/v1/inbox/dispositions/operation-id")
  }

  @Test
  func `rejects contradictory clip partial state`() throws {
    var object = try FixtureTestSupport.object(named: "bike-gone")
    var event = try #require(object["event"] as? [String: Any])
    var clip = try #require(event["clip"] as? [String: Any])
    clip["partial"] = false
    event["clip"] = clip
    object["event"] = event

    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(
        EventDetail.self,
        from: JSONSerialization.data(withJSONObject: object)
      )
    }
  }

  @Test
  func `unknown additive clip status remains forward compatible`() throws {
    var object = try FixtureTestSupport.object(named: "bike-gone")
    var event = try #require(object["event"] as? [String: Any])
    var clip = try #require(event["clip"] as? [String: Any])
    clip["status"] = "future_partial_variant"
    event["clip"] = clip
    object["event"] = event

    let detail = try JSONDecoder().decode(
      EventDetail.self,
      from: JSONSerialization.data(withJSONObject: object)
    )

    #expect(detail.event.clip.status == .unknown("future_partial_variant"))
    #expect(detail.event.clip.partial)
  }

  @Test
  func `API boundary DTOs are sendable`() {
    requireSendable(MobileBootstrap.self)
    requireSendable(EventPage.self)
    requireSendable(EventDetail.self)
    requireSendable(FeedbackRequest.self)
    requireSendable(FeedbackResource.self)
    requireSendable(ObservationRequest.self)
    requireSendable(ObservationResource.self)
    requireSendable(EventStreamMessage.self)
    requireSendable(APIErrorEnvelope.self)
  }

  private func requireSendable<Value: Sendable>(_: Value.Type) {}

  @Test
  func bootstrapDecodesTheDeployedCapabilityContract() throws {
    let data = Data(
      """
      {
        "schema": "swift-edge-vision.bootstrap/v1",
        "server_time": "2026-09-04T16:05:06.000Z",
        "api_versions": {
          "event_page": "swift-edge-vision.event-page/v1",
          "event_detail": "swift-edge-vision.event-detail/v1",
          "feedback_request": "swift-edge-vision.feedback/v1",
          "feedback_resource": "swift-edge-vision.feedback-resource/v1",
          "feedback_taxonomy": "1.0"
        },
        "capabilities": {
          "events": {"enabled": true, "status": "ready"},
          "event_clip": {"enabled": false, "status": "disabled"},
          "feedback": {"enabled": true, "status": "ready"},
          "inbox_dispositions": {"enabled": false, "status": "unavailable"},
          "native_live": {"enabled": true, "status": "ready"}
        },
        "limits": {
          "event_page_max_items": 100,
          "event_context_max_seconds": 120,
          "feedback_max_bytes": 16384,
          "clip_max_duration_seconds": 180,
          "clip_max_download_bytes": 67108864
        }
      }
      """.utf8
    )

    let bootstrap = try JSONDecoder().decode(MobileBootstrap.self, from: data)

    #expect(bootstrap.supportsEvents)
    #expect(!bootstrap.supportsEventClip)
    #expect(bootstrap.supportsFeedback)
    #expect(!bootstrap.supportsInboxDispositions)
    #expect(bootstrap.eventPageLimit == 100)
    #expect(bootstrap.eventContextSeconds == 120)
    #expect(bootstrap.feedbackMaximumBytes == 16_384)
    #expect(bootstrap.clipMaximumDownloadBytes == 67_108_864)
  }

  @Test
  func bootstrapNeverEnablesAContradictoryOrUnknownCapabilityState() {
    var bootstrap = MobileBootstrap.testFixture(events: true, feedback: true)
    bootstrap = MobileBootstrap(
      schema: bootstrap.schema,
      serverTime: bootstrap.serverTime,
      apiVersions: bootstrap.apiVersions,
      capabilities: MobileBootstrap.Capabilities(
        events: .init(enabled: true, status: "warming"),
        eventClip: bootstrap.capabilities.eventClip,
        feedback: .init(enabled: false, status: "ready"),
        inboxDispositions: bootstrap.capabilities.inboxDispositions,
        nativeLive: bootstrap.capabilities.nativeLive
      ),
      limits: bootstrap.limits
    )

    #expect(!bootstrap.supportsEvents)
    #expect(!bootstrap.supportsEventClip)
    #expect(!bootstrap.supportsFeedback)
  }

  @Test
  func apiClientRejectsFeatureUseBeforeBootstrapQualification() async throws {
    let baseURL = try #require(URL(string: "https://gateway.example"))
    let client = try APIClient(baseURL: baseURL)

    await #expect(throws: APIClientError.capabilityUnavailable("events")) {
      try await client.loadEvents()
    }
    await #expect(throws: APIClientError.capabilityUnavailable("inbox_dispositions")) {
      try await client.loadDismissedEventKeys()
    }
  }
}

extension MobileBootstrap {
  static func testFixture(
    events: Bool = true,
    eventClip: Bool = false,
    feedback: Bool = false,
    inboxDispositions: Bool = false,
    nativeLive: Bool = false
  ) -> Self {
    Self(
      schema: "swift-edge-vision.bootstrap/v1",
      serverTime: "2026-09-05T12:00:00.000Z",
      apiVersions: APIVersions(
        eventPage: "swift-edge-vision.event-page/v1",
        eventDetail: "swift-edge-vision.event-detail/v1",
        feedbackRequest: "swift-edge-vision.feedback/v1",
        feedbackResource: "swift-edge-vision.feedback-resource/v1",
        feedbackTaxonomy: "1.0"
      ),
      capabilities: Capabilities(
        events: Capability(enabled: events, status: events ? "ready" : "disabled"),
        eventClip: Capability(enabled: eventClip, status: eventClip ? "ready" : "disabled"),
        feedback: Capability(enabled: feedback, status: feedback ? "ready" : "disabled"),
        inboxDispositions: Capability(
          enabled: inboxDispositions,
          status: inboxDispositions ? "ready" : "disabled"
        ),
        nativeLive: Capability(enabled: nativeLive, status: nativeLive ? "ready" : "disabled")
      ),
      limits: Limits(
        eventPageMaxItems: 100,
        eventContextMaxSeconds: 120,
        feedbackMaxBytes: 16_384,
        clipMaxDurationSeconds: 180,
        clipMaxDownloadBytes: 64 * 1_024 * 1_024
      )
    )
  }
}

enum TestGatewayAPIError: Error {
  case unsupported
}

actor TestGatewayAPIClient: GatewayAPIClient {
  private var bootstrapValue: MobileBootstrap
  private let suspendsBootstrap: Bool
  private let suspendsInvalidation: Bool
  private var bootstrapContinuation: CheckedContinuation<MobileBootstrap, any Error>?
  private var bootstrapStarted = false
  private var bootstrapStartWaiters: [CheckedContinuation<Void, Never>] = []
  private var invalidationContinuation: CheckedContinuation<Void, Never>?
  private var invalidationStarted = false
  private var invalidationStartWaiters: [CheckedContinuation<Void, Never>] = []
  private(set) var wasInvalidated = false

  init(
    bootstrap: MobileBootstrap,
    suspendsBootstrap: Bool = false,
    suspendsInvalidation: Bool = false
  ) {
    bootstrapValue = bootstrap
    self.suspendsBootstrap = suspendsBootstrap
    self.suspendsInvalidation = suspendsInvalidation
  }

  func loadBootstrap() async throws -> MobileBootstrap {
    bootstrapStarted = true
    let waiters = bootstrapStartWaiters
    bootstrapStartWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    if wasInvalidated { throw CancellationError() }
    guard suspendsBootstrap else { return bootstrapValue }
    return try await withCheckedThrowingContinuation { continuation in
      bootstrapContinuation = continuation
    }
  }

  func invalidate() async {
    wasInvalidated = true
    invalidationStarted = true
    let waiters = invalidationStartWaiters
    invalidationStartWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    if suspendsInvalidation {
      await withCheckedContinuation { continuation in
        invalidationContinuation = continuation
      }
    }
    bootstrapContinuation?.resume(throwing: CancellationError())
    bootstrapContinuation = nil
  }

  func waitUntilBootstrapStarts() async {
    if bootstrapStarted { return }
    await withCheckedContinuation { continuation in
      bootstrapStartWaiters.append(continuation)
    }
  }

  func setBootstrap(_ bootstrap: MobileBootstrap) {
    bootstrapValue = bootstrap
  }

  func waitUntilInvalidationStarts() async {
    if invalidationStarted { return }
    await withCheckedContinuation { continuation in
      invalidationStartWaiters.append(continuation)
    }
  }

  func releaseInvalidation() {
    invalidationContinuation?.resume()
    invalidationContinuation = nil
  }

  func loadEvents() -> [EventRecord] { [] }

  func loadEventDetail(for _: EventSummary) throws -> EventRecord {
    throw TestGatewayAPIError.unsupported
  }

  func submitFeedback(_: PendingFeedback) throws -> FeedbackSubmissionResponse {
    throw TestGatewayAPIError.unsupported
  }

  func loadDismissedEventKeys() -> Set<String> { [] }

  func submitInboxDisposition(_: PendingInboxDisposition) {}

  func submitClientDiagnostic(_: ClientDiagnostic) {}
}

enum FixtureTestSupport {
  static var fixtureDirectory: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appending(path: "Fixtures", directoryHint: .isDirectory)
  }

  static var repository: FixtureEventRepository {
    FixtureEventRepository(resourceDirectory: fixtureDirectory)
  }

  static func data(named name: String) throws -> Data {
    try Data(contentsOf: fixtureDirectory.appending(path: "\(name).json"))
  }

  static func object(named name: String) throws -> [String: Any] {
    let value = try JSONSerialization.jsonObject(with: data(named: name))
    return try #require(value as? [String: Any])
  }
}
