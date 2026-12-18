internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("App state coordination")
struct AppModelStateTests {
  @Test
  @MainActor
  func `older reload cannot overwrite a newer result`() async throws {
    let fixtures = try await FixtureTestSupport.repository.loadEvents()
    let older = try #require(fixtures.first { $0.fixtureName == "interaction-observed" })
    let newer = try #require(fixtures.first { $0.fixtureName == "camera-incident" })
    let repository = GatedEventRepository(first: [older], second: [newer])
    let model = AppModel(
      eventRepository: repository,
      feedbackStore: InMemoryPendingFeedbackStore()
    )

    let firstLoad = Task { @MainActor in await model.load() }
    await repository.waitUntilFirstLoadIsSuspended()
    let secondLoad = Task { @MainActor in await model.load() }
    await secondLoad.value
    await repository.releaseFirstLoad()
    await firstLoad.value

    #expect(model.events.map(\.fixtureName) == ["camera-incident"])
    #expect(!model.isLoading)
  }

  @Test
  @MainActor
  func `failed refresh keeps the last good event state`() async throws {
    let fixtures = try await FixtureTestSupport.repository.loadEvents()
    let record = try #require(fixtures.first)
    let repository = SuccessThenFailureEventRepository(events: [record])
    let model = AppModel(
      eventRepository: repository,
      feedbackStore: InMemoryPendingFeedbackStore()
    )

    await model.load()
    await model.load()

    #expect(model.events == [record])
    #expect(model.errorMessage != nil)
    #expect(!model.isLoading)
  }

  @Test
  @MainActor
  func `event detail is loaded only after its summary is opened`() async throws {
    let fixture = try #require(await FixtureTestSupport.repository.loadEvents().first)
    let summaryOnly = EventRecord(
      fixtureName: "gateway",
      detail: .unavailableDetail(for: fixture.detail.event),
      rawJSON: "Event detail loads only when this event is opened.",
      detailAvailability: .notRequested
    )
    let repository = DetailOnDemandRepository(summary: summaryOnly, detail: fixture)
    let model = AppModel(eventRepository: repository, feedbackStore: InMemoryPendingFeedbackStore())

    await model.load()
    #expect(model.events.first?.detailAvailability == .notRequested)
    #expect(await repository.detailLoadCount == 0)

    await model.loadEventDetail(for: summaryOnly.id)
    #expect(await repository.detailLoadCount == 1)
    #expect(model.events.first?.detailAvailability == .complete)
  }

  @Test
  @MainActor
  func `discarded events stay hidden across inbox refreshes`() async throws {
    let defaults = try #require(
      UserDefaults(suiteName: "AppModelDiscardTests-\(UUID().uuidString)"))
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      dismissedEventKeys: [],
      dismissedEventDefaults: defaults
    )
    await model.load()
    let event = try #require(model.events.first)

    model.dismiss(event)
    #expect(!model.events.contains { $0.id == event.id })

    await model.load()
    #expect(!model.events.contains { $0.id == event.id })

    model.dismissAllVisibleEvents()
    #expect(model.events.isEmpty)
  }

  @Test
  @MainActor
  func `discard outbox survives an outage and reconciles from server state`() async throws {
    let defaults = try #require(
      UserDefaults(suiteName: "AppModelDispositionTests-\(UUID().uuidString)")
    )
    let gateway = TestInboxDispositionGateway(unavailable: true)
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      inboxDispositionGateway: gateway,
      eventInboxSource: .gateway,
      dismissedEventKeys: [],
      dismissedEventDefaults: defaults
    )
    await model.load()
    let event = try #require(model.events.first)

    model.dismiss(event)
    #expect(model.pendingInboxDispositionCount == 1)
    await model.syncInboxDispositions()
    #expect(model.pendingInboxDispositionCount == 1)

    await gateway.setUnavailable(false)
    await model.syncInboxDispositions()
    #expect(model.pendingInboxDispositionCount == 0)
    #expect(await gateway.submittedEventKeys == [event.id])

    let freshModel = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      inboxDispositionGateway: gateway,
      eventInboxSource: .gateway,
      dismissedEventKeys: [],
      dismissedEventDefaults: defaults
    )
    await freshModel.syncInboxDispositions()
    await freshModel.load()
    #expect(!freshModel.events.contains { $0.id == event.id })
  }

  @Test
  @MainActor
  func `local queue read failure does not masquerade as an event source failure`() async {
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: UnreadableFeedbackStore()
    )

    await model.load()

    #expect(model.events.count == 5)
    #expect(model.eventLoadFailure == nil)
    #expect(model.feedbackStoreFailure?.kind == .localStorage)
    #expect(model.errorMessage == nil)
  }

  @Test
  @MainActor
  func `stale queue reload cannot erase a review saved while loading`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let record = try #require(records.first { $0.fixtureName == "interaction-observed" })
    let store = GatedSnapshotFeedbackStore()
    let model = AppModel(eventRepository: FixtureTestSupport.repository, feedbackStore: store)
    let loadTask = Task { @MainActor in await model.load() }
    await store.waitUntilSnapshotIsSuspended()
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]

    try await model.submit(draft, for: record)
    await store.releaseSnapshot()
    await loadTask.value

    #expect(model.localFeedback(for: record.id)?.state == .pending)
    #expect(model.pendingFeedback.count == 1)
  }

  @Test
  @MainActor
  func `clip access follows bootstrap capability for the configured private gateway`() async throws
  {
    let storageDirectory = FileManager.default.temporaryDirectory.appending(
      path: "ClipGatewayTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let factory = GatewayClipRepositoryFactory(storageDirectory: storageDirectory)
    let client = TestGatewayAPIClient(
      bootstrap: .testFixture(events: true, eventClip: true)
    )
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      clipRepositoryFactory: factory,
      gatewayAPIClientFactory: { _ in client }
    )
    let endpoint = try GatewayEndpoint("http://100.64.0.10:8080")

    #expect(!model.supportsClipPlayback)
    await model.configureProductionGateway(endpoint)
    #expect(model.supportsClipPlayback)
    #expect(model.clipConfigurationGeneration == 1)

    await model.configureProductionGateway(endpoint)
    #expect(model.clipConfigurationGeneration == 1)

    await model.configureProductionGateway(nil)
    #expect(!model.supportsClipPlayback)
    #expect(model.clipConfigurationGeneration == 2)
  }

  @Test
  @MainActor
  func endpointReplacementClearsPreviouslyLoadedEventsBeforeBootstrapCompletes() async throws {
    let priorClipRepository = RecordingClipRepository()
    let client = TestGatewayAPIClient(
      bootstrap: .testFixture(events: true),
      suspendsBootstrap: true
    )
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      clipRepository: priorClipRepository,
      gatewayAPIClientFactory: { _ in client }
    )
    await model.load()
    #expect(!model.events.isEmpty)
    #expect(model.lastRefreshAt != nil)

    let configuration = Task { @MainActor in
      await model.configureProductionGateway(
        try? GatewayEndpoint("https://gateway.example:8443")
      )
    }
    await client.waitUntilBootstrapStarts()

    #expect(model.events.isEmpty)
    #expect(model.lastRefreshAt == nil)
    #expect(model.isAwaitingInitialEventLoad)
    #expect(await priorClipRepository.wasCleared)
    #expect(model.clipConfigurationGeneration == 1)

    await model.configureProductionGateway(nil)
    await configuration.value
  }

  @Test
  @MainActor
  func persistedFeedbackLoadsWithoutWaitingForGatewayBootstrap() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let record = try #require(records.first)
    let store = InMemoryPendingFeedbackStore()
    let writer = AppModel(eventRepository: FixtureTestSupport.repository, feedbackStore: store)
    var draft = FeedbackDraft()
    draft.shouldAlert = .no
    draft.observedEventTypes = [.walkedPast]
    try await writer.submit(draft, for: record)

    let reader = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: store
    )
    #expect(reader.locallyQueuedFeedback.isEmpty)

    await reader.loadPersistedFeedbackIfNeeded()

    #expect(reader.locallyQueuedFeedback.count == 1)
    #expect(reader.isAwaitingInitialEventLoad)
  }

  @Test
  @MainActor
  func bootstrapIndependentlyGatesProductionCapabilities() async throws {
    let client = TestGatewayAPIClient(
      bootstrap: .testFixture(
        events: true,
        eventClip: false,
        feedback: true,
        inboxDispositions: false
      )
    )
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: InMemoryPendingFeedbackStore(),
      gatewayAPIClientFactory: { _ in client }
    )

    await model.configureProductionGateway(
      try GatewayEndpoint("https://gateway.example:8443")
    )

    #expect(model.eventInboxSource == .gateway)
    #expect(model.mobileBootstrap?.supportsEvents == true)
    #expect(model.supportsFeedbackSync)
    #expect(!model.supportsInboxDispositionSync)
    #expect(!model.supportsClipPlayback)
  }

  @Test
  @MainActor
  func endpointChangeInvalidatesTheOlderBootstrapGeneration() async throws {
    let firstEndpoint = try GatewayEndpoint("https://first-gateway.example")
    let secondEndpoint = try GatewayEndpoint("https://second-gateway.example")
    let firstClient = TestGatewayAPIClient(
      bootstrap: .testFixture(events: false),
      suspendsBootstrap: true
    )
    let secondBootstrap = MobileBootstrap.testFixture(
      events: true,
      feedback: true,
      inboxDispositions: true
    )
    let secondClient = TestGatewayAPIClient(bootstrap: secondBootstrap)
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: InMemoryPendingFeedbackStore(),
      gatewayAPIClientFactory: { endpoint in
        endpoint == firstEndpoint ? firstClient : secondClient
      }
    )

    let firstConfiguration = Task { @MainActor in
      await model.configureProductionGateway(firstEndpoint)
    }
    await firstClient.waitUntilBootstrapStarts()
    await model.configureProductionGateway(secondEndpoint)
    await firstConfiguration.value

    #expect(await firstClient.wasInvalidated)
    #expect(model.mobileBootstrap == secondBootstrap)
    #expect(model.supportsFeedbackSync)
    #expect(model.supportsInboxDispositionSync)
  }

  @Test
  @MainActor
  func staleEndpointTransitionCannotInstallItsClientAfterInvalidationSuspends() async throws {
    let firstEndpoint = try GatewayEndpoint("https://first-gateway.example")
    let secondEndpoint = try GatewayEndpoint("https://second-gateway.example")
    let thirdEndpoint = try GatewayEndpoint("https://third-gateway.example")
    let firstClient = TestGatewayAPIClient(
      bootstrap: .testFixture(events: true),
      suspendsInvalidation: true
    )
    let secondClient = TestGatewayAPIClient(
      bootstrap: .testFixture(events: false, feedback: true)
    )
    let thirdBootstrap = MobileBootstrap.testFixture(
      events: true,
      inboxDispositions: true
    )
    let thirdClient = TestGatewayAPIClient(bootstrap: thirdBootstrap)
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: InMemoryPendingFeedbackStore(),
      gatewayAPIClientFactory: { endpoint in
        if endpoint == firstEndpoint { return firstClient }
        if endpoint == secondEndpoint { return secondClient }
        return thirdClient
      }
    )
    await model.configureProductionGateway(firstEndpoint)

    let secondConfiguration = Task { @MainActor in
      await model.configureProductionGateway(secondEndpoint)
    }
    await firstClient.waitUntilInvalidationStarts()
    let thirdConfiguration = Task { @MainActor in
      await model.configureProductionGateway(thirdEndpoint)
    }
    await Task.yield()
    await firstClient.releaseInvalidation()
    await secondConfiguration.value
    await thirdConfiguration.value

    #expect(model.mobileBootstrap == thirdBootstrap)
    #expect(model.supportsInboxDispositionSync)
    #expect(!model.supportsFeedbackSync)
  }

  @Test
  @MainActor
  func unavailableFeedbackCapabilityKeepsTheLocalReviewPending() async throws {
    let record = try #require(await FixtureTestSupport.repository.loadEvents().first)
    let client = TestGatewayAPIClient(
      bootstrap: .testFixture(events: false, feedback: false)
    )
    let store = InMemoryPendingFeedbackStore()
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: store,
      gatewayAPIClientFactory: { _ in client }
    )
    await model.configureProductionGateway(
      try GatewayEndpoint("https://gateway.example:8443")
    )
    var draft = FeedbackDraft()
    draft.shouldAlert = .no
    draft.observedEventTypes = [.walkedPast]

    try await model.submit(draft, for: record)

    #expect(!model.supportsFeedbackSync)
    #expect(model.lastSavedMessage == "Saved locally — pending gateway sync")
    #expect(await store.allFeedback().first?.state == .pending)

    await client.setBootstrap(.testFixture(events: false, feedback: true))
    await model.configureProductionGateway(
      try GatewayEndpoint("https://gateway.example:8443")
    )

    #expect(model.supportsFeedbackSync)
    #expect(await store.allFeedback().first?.state == .pending)
  }

  @Test
  @MainActor
  func `overlapping saves report status independently for each event`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let first = try #require(records.first { $0.fixtureName == "interaction-observed" })
    let second = try #require(records.first { $0.fixtureName == "camera-incident" })
    let store = FirstSaveGatedFeedbackStore()
    let model = AppModel(eventRepository: FixtureTestSupport.repository, feedbackStore: store)
    var firstDraft = FeedbackDraft()
    firstDraft.shouldAlert = .yes
    firstDraft.observedEventTypes = [.nearMotorcycle]
    var secondDraft = FeedbackDraft()
    secondDraft.shouldAlert = .no
    secondDraft.observedEventTypes = [.walkedPast]

    let firstSave = Task { @MainActor in try await model.submit(firstDraft, for: first) }
    await store.waitUntilFirstSaveIsSuspended()
    try await model.submit(secondDraft, for: second)
    await store.releaseFirstSave()
    try await firstSave.value

    #expect(model.localFeedback(for: first.id) != nil)
    #expect(model.localFeedback(for: second.id) != nil)
    #expect(model.feedbackSaveOutcome(for: first.id)?.phase == .saved)
    #expect(model.feedbackSaveOutcome(for: second.id)?.phase == .saved)
  }

  @Test
  @MainActor
  func `demo feedback queue can be cleared without touching production`() async throws {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let record = try #require(records.first { $0.fixtureName == "interaction-observed" })
    let store = InMemoryPendingFeedbackStore()
    let model = AppModel(
      eventRepository: FixtureTestSupport.repository,
      feedbackStore: store,
      eventInboxSource: .demoFixtures
    )
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]

    try await model.submit(draft, for: record)
    try await model.clearDemoFeedback()

    #expect(model.pendingFeedback.isEmpty)
    #expect(model.feedbackSaveOutcomes.isEmpty)
    #expect(await store.allFeedback().isEmpty)
  }
}

private actor RecordingClipRepository: ClipProviding {
  private(set) var wasCleared = false

  func localClip(for _: EventSummary) async throws -> URL {
    throw ClipTransferError.unavailable
  }

  func evictClip(for _: EventSummary) async {}

  func clearCache() async {
    wasCleared = true
  }
}

private actor FirstSaveGatedFeedbackStore: PendingFeedbackStoring {
  private var values: [PendingFeedback] = []
  private var saveCount = 0
  private var firstSaveStarted = false
  private var firstSaveContinuation: CheckedContinuation<Void, Never>?
  private var startWaiters: [CheckedContinuation<Void, Never>] = []

  func save(_ feedback: PendingFeedback) async {
    saveCount += 1
    if saveCount == 1 {
      firstSaveStarted = true
      let waiters = startWaiters
      startWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
      await withCheckedContinuation { continuation in
        firstSaveContinuation = continuation
      }
    }
    if let index = values.firstIndex(where: { $0.id == feedback.id }) {
      values[index] = feedback
    } else {
      values.append(feedback)
    }
  }

  func saveIfCurrent(
    _ feedback: PendingFeedback,
    matchingOperationID: String
  ) -> Bool {
    guard let index = values.firstIndex(where: { $0.id == feedback.id }),
      values[index].request.operationID == matchingOperationID
    else { return false }
    values[index] = feedback
    return true
  }

  func allFeedback() -> [PendingFeedback] { values }
  func removeAllFeedback() { values.removeAll(keepingCapacity: false) }

  func waitUntilFirstSaveIsSuspended() async {
    if firstSaveStarted { return }
    await withCheckedContinuation { continuation in startWaiters.append(continuation) }
  }

  func releaseFirstSave() {
    firstSaveContinuation?.resume()
    firstSaveContinuation = nil
  }
}

private actor GatedEventRepository: EventRepository {
  private let first: [EventRecord]
  private let second: [EventRecord]
  private var loadCount = 0
  private var firstLoadContinuation: CheckedContinuation<Void, Never>?
  private var firstLoadStarted = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []

  init(first: [EventRecord], second: [EventRecord]) {
    self.first = first
    self.second = second
  }

  func loadEvents() async -> [EventRecord] {
    loadCount += 1
    guard loadCount == 1 else { return second }
    firstLoadStarted = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    await withCheckedContinuation { continuation in
      firstLoadContinuation = continuation
    }
    return first
  }

  func waitUntilFirstLoadIsSuspended() async {
    if firstLoadStarted { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func releaseFirstLoad() {
    firstLoadContinuation?.resume()
    firstLoadContinuation = nil
  }
}

private actor SuccessThenFailureEventRepository: EventRepository {
  private let events: [EventRecord]
  private var loadCount = 0

  init(events: [EventRecord]) {
    self.events = events
  }

  func loadEvents() throws -> [EventRecord] {
    loadCount += 1
    guard loadCount == 1 else { throw AppModelStateTestError.unavailable }
    return events
  }
}

private actor DetailOnDemandRepository: EventDetailLoading {
  private let summary: EventRecord
  private let detail: EventRecord
  private(set) var detailLoadCount = 0

  init(summary: EventRecord, detail: EventRecord) {
    self.summary = summary
    self.detail = detail
  }

  func loadEvents() -> [EventRecord] { [summary] }

  func loadEventDetail(for _: EventSummary) -> EventRecord {
    detailLoadCount += 1
    return detail
  }
}

private enum AppModelStateTestError: Error {
  case unavailable
}

private actor UnreadableFeedbackStore: PendingFeedbackStoring {
  func save(_: PendingFeedback) throws {
    throw AppModelStateTestError.unavailable
  }

  func saveIfCurrent(
    _: PendingFeedback,
    matchingOperationID _: String
  ) throws -> Bool {
    throw AppModelStateTestError.unavailable
  }

  func allFeedback() throws -> [PendingFeedback] {
    throw AppModelStateTestError.unavailable
  }

  func removeAllFeedback() throws {
    throw AppModelStateTestError.unavailable
  }
}

private actor TestInboxDispositionGateway: InboxDispositionServing {
  private var unavailable: Bool
  private var serverKeys: Set<String> = []
  private(set) var submittedEventKeys: [String] = []

  init(unavailable: Bool) {
    self.unavailable = unavailable
  }

  func setUnavailable(_ unavailable: Bool) {
    self.unavailable = unavailable
  }

  func loadDismissedEventKeys() throws -> Set<String> {
    if unavailable { throw AppModelStateTestError.unavailable }
    return serverKeys
  }

  func submitInboxDisposition(_ pending: PendingInboxDisposition) throws {
    if unavailable { throw AppModelStateTestError.unavailable }
    submittedEventKeys.append(pending.eventKey)
    serverKeys.insert(pending.eventKey)
  }
}

private actor GatedSnapshotFeedbackStore: PendingFeedbackStoring {
  private var values: [PendingFeedback] = []
  private var didGateSnapshot = false
  private var snapshotContinuation: CheckedContinuation<Void, Never>?
  private var snapshotStarted = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []

  func save(_ feedback: PendingFeedback) {
    if let index = values.firstIndex(where: { $0.id == feedback.id }) {
      values[index] = feedback
    } else {
      values.append(feedback)
    }
  }

  func saveIfCurrent(
    _ feedback: PendingFeedback,
    matchingOperationID: String
  ) -> Bool {
    guard let index = values.firstIndex(where: { $0.id == feedback.id }),
      values[index].request.operationID == matchingOperationID
    else { return false }
    values[index] = feedback
    return true
  }

  func allFeedback() async -> [PendingFeedback] {
    guard !didGateSnapshot else { return values }
    didGateSnapshot = true
    let staleSnapshot = values
    snapshotStarted = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    await withCheckedContinuation { continuation in
      snapshotContinuation = continuation
    }
    return staleSnapshot
  }

  func removeAllFeedback() {
    values.removeAll(keepingCapacity: false)
  }

  func waitUntilSnapshotIsSuspended() async {
    if snapshotStarted { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func releaseSnapshot() {
    snapshotContinuation?.resume()
    snapshotContinuation = nil
  }
}
