internal import Foundation
internal import Observation

enum ScreenshotRoute: String, Sendable {
  case inbox
  case interaction
  case camera
  case review
  case live
  case zones

  static func commandLineValue(_ arguments: [String]) -> Self {
    guard let index = arguments.firstIndex(of: "--screenshot-route"),
      arguments.indices.contains(index + 1)
    else {
      return .inbox
    }
    return Self(rawValue: arguments[index + 1]) ?? .inbox
  }
}

struct AppFailureNotice: Error, Sendable, Equatable {
  enum Kind: Sendable, Equatable {
    case configuration
    case connection
    case authentication
    case server
    case incompatibleData
    case bundledData
    case localStorage
    case unknown
  }

  let kind: Kind
  let title: String
  let message: String
}

enum AppActionError: Error, Sendable, Equatable {
  case localReviewSaveFailed
}

struct FeedbackSaveOutcome: Sendable, Equatable {
  enum Phase: Sendable, Equatable {
    case saving
    case saved
    case failed
  }

  let operationID: String
  let phase: Phase
}

typealias GatewayAPIClientFactory =
  @Sendable (GatewayEndpoint) throws -> any GatewayAPIClient

@Observable
@MainActor
final class AppModel {
  private static let dismissedEventKeysKey = "dismissed-event-keys-v1"
  private static let pendingInboxDispositionsKey = "pending-inbox-dispositions-v1"
  private static let appVersion: String = {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    return String(version.prefix(32))
  }()
  private(set) var events: [EventRecord] = []
  private(set) var pendingFeedback: [PendingFeedback] = []
  private(set) var isLoading = false
  private(set) var eventLoadFailure: AppFailureNotice?
  private(set) var feedbackStoreFailure: AppFailureNotice?
  private(set) var lastSavedMessage: String?
  private(set) var isSyncingFeedback = false
  private(set) var isSyncingInboxDispositions = false
  private(set) var lastRefreshAt: Date?
  private(set) var feedbackSyncRequest = 0
  private(set) var inboxDispositionSyncRequest = 0
  private(set) var feedbackSaveOutcomes: [String: FeedbackSaveOutcome] = [:]

  let screenshotRoute: ScreenshotRoute
  private(set) var eventInboxSource: EventInboxSource

  private var eventRepository: any EventRepository
  private var inboxDispositionGateway: (any InboxDispositionServing)?
  private var eventGatewayEndpoint: GatewayEndpoint?
  private var gatewayAPIClient: (any GatewayAPIClient)?
  private let gatewayAPIClientFactory: GatewayAPIClientFactory
  private(set) var mobileBootstrap: MobileBootstrap?
  private(set) var gatewayAccess: GatewayAccessState = .unknown
  private let feedbackStore: any PendingFeedbackStoring
  private var clipRepository: (any ClipProviding)?
  private let clipRepositoryFactory: GatewayClipRepositoryFactory?
  private var feedbackSyncEngine: (any FeedbackSyncing)?
  private var bootstrapTask: Task<MobileBootstrap, any Error>?
  private var gatewayCleanupTask: Task<Void, Never>?
  private var gatewayConfigurationGeneration = 0
  private var activeFeedbackSyncGeneration: Int?
  private var activeInboxDispositionSyncGeneration: Int?
  private var loadGeneration = 0
  private var feedbackStateGeneration = 0
  private var feedbackSubmissionGeneration = 0
  private var feedbackSubmissionGenerationByEvent: [String: Int] = [:]
  private var hasLoadedPersistedFeedback = false
  private var dismissedEventKeys: Set<String>
  private var pendingInboxDispositions: [PendingInboxDisposition]
  private let dismissedEventDefaults: UserDefaults
  private(set) var clipConfigurationGeneration = 0

  init(
    eventRepository: any EventRepository,
    feedbackStore: any PendingFeedbackStoring,
    clipRepository: (any ClipProviding)? = nil,
    clipRepositoryFactory: GatewayClipRepositoryFactory? = nil,
    feedbackSyncEngine: (any FeedbackSyncing)? = nil,
    inboxDispositionGateway: (any InboxDispositionServing)? = nil,
    gatewayAPIClientFactory: @escaping GatewayAPIClientFactory = {
      try EventInboxRepositoryFactory.makeGatewayAPIClient(for: $0)
    },
    screenshotRoute: ScreenshotRoute = .inbox,
    eventInboxSource: EventInboxSource = .productionUnavailable,
    dismissedEventKeys: Set<String> = [],
    pendingInboxDispositions: [PendingInboxDisposition] = [],
    dismissedEventDefaults: UserDefaults = .standard
  ) {
    self.eventRepository = eventRepository
    self.feedbackStore = feedbackStore
    self.clipRepository = clipRepository
    self.clipRepositoryFactory = clipRepositoryFactory
    self.feedbackSyncEngine = feedbackSyncEngine
    self.inboxDispositionGateway = inboxDispositionGateway
    self.gatewayAPIClientFactory = gatewayAPIClientFactory
    self.screenshotRoute = screenshotRoute
    self.eventInboxSource = eventInboxSource
    self.dismissedEventDefaults = dismissedEventDefaults
    self.dismissedEventKeys = dismissedEventKeys
    self.pendingInboxDispositions = pendingInboxDispositions
  }

  var supportsClipPlayback: Bool { clipRepository != nil }
  var supportsFeedbackSync: Bool { feedbackSyncEngine != nil }
  var supportsInboxDispositionSync: Bool { inboxDispositionGateway != nil }
  var isDemoMode: Bool { eventInboxSource == .demoFixtures }
  var isAwaitingInitialEventLoad: Bool {
    !isDemoMode && lastRefreshAt == nil && eventLoadFailure == nil
  }
  var errorMessage: String? { eventLoadFailure?.message }
  var unavailableDetailCount: Int {
    events.count { $0.detailAvailability == .unavailable }
  }
  var locallyQueuedFeedback: [PendingFeedback] {
    pendingFeedback.filter { $0.state != .synced }
  }
  var pendingInboxDispositionCount: Int { pendingInboxDispositions.count }

  func configureProductionGateway(_ endpoint: GatewayEndpoint?) async {
    guard !isDemoMode else { return }
    if endpoint != eventGatewayEndpoint || gatewayAPIClient == nil {
      let endpointChanged = endpoint != eventGatewayEndpoint
      let replacesConfiguredEndpoint =
        eventGatewayEndpoint != nil || gatewayAPIClient != nil || clipRepository != nil
      gatewayConfigurationGeneration += 1
      let transitionGeneration = gatewayConfigurationGeneration
      activeFeedbackSyncGeneration = nil
      activeInboxDispositionSyncGeneration = nil
      isSyncingFeedback = false
      isSyncingInboxDispositions = false

      bootstrapTask?.cancel()
      bootstrapTask = nil
      let previousClient = gatewayAPIClient
      let previousClipRepository = clipRepository
      gatewayAPIClient = nil
      mobileBootstrap = nil
      gatewayAccess = .unknown
      eventGatewayEndpoint = endpoint
      eventRepository = EventInboxUnavailableRepository(
        error: endpoint == nil
          ? .productionIntegrationNotConfigured
          : .gatewayBootstrapUnavailable
      )
      inboxDispositionGateway = nil
      feedbackSyncEngine = nil
      clipRepository = nil
      eventInboxSource = endpoint == nil ? .productionUnavailable : .gateway
      loadGeneration += 1
      if endpointChanged {
        events = []
        eventLoadFailure = nil
        lastRefreshAt = nil
      }
      if replacesConfiguredEndpoint {
        clipConfigurationGeneration += 1
      }

      let priorCleanup = gatewayCleanupTask
      let cleanupTask = Task {
        await priorCleanup?.value
        await previousClient?.invalidate()
        if endpointChanged {
          try? await previousClipRepository?.clearCache()
        }
      }
      gatewayCleanupTask = cleanupTask
      await cleanupTask.value
      guard transitionGeneration == gatewayConfigurationGeneration,
        eventGatewayEndpoint == endpoint, !Task.isCancelled
      else { return }
      gatewayCleanupTask = nil
      guard let endpoint else { return }
      do {
        let client = try gatewayAPIClientFactory(endpoint)
        guard transitionGeneration == gatewayConfigurationGeneration,
          eventGatewayEndpoint == endpoint
        else {
          await client.invalidate()
          return
        }
        gatewayAPIClient = client
      } catch {
        guard transitionGeneration == gatewayConfigurationGeneration,
          eventGatewayEndpoint == endpoint
        else { return }
        eventRepository = EventInboxUnavailableRepository(error: .gatewayConfigurationInvalid)
        return
      }
    }

    guard let endpoint, let client = gatewayAPIClient else { return }
    let generation = gatewayConfigurationGeneration
    if bootstrapTask == nil {
      bootstrapTask = Task {
        try await client.loadBootstrap()
      }
    }
    guard let bootstrapTask else { return }

    do {
      let bootstrap = try await bootstrapTask.value
      guard generation == gatewayConfigurationGeneration, !Task.isCancelled else { return }
      self.bootstrapTask = nil
      gatewayAccess = .granted
      apply(bootstrap: bootstrap, client: client, endpoint: endpoint)
    } catch is CancellationError {
      guard generation == gatewayConfigurationGeneration else { return }
      self.bootstrapTask = nil
      await client.invalidate()
      guard generation == gatewayConfigurationGeneration,
        eventGatewayEndpoint == endpoint
      else { return }
      gatewayAPIClient = nil
      markGatewayCapabilitiesUnavailable()
    } catch {
      guard generation == gatewayConfigurationGeneration else { return }
      self.bootstrapTask = nil
      await client.invalidate()
      guard generation == gatewayConfigurationGeneration,
        eventGatewayEndpoint == endpoint
      else { return }
      gatewayAPIClient = nil
      let tokenRejected = Self.isTokenRejection(error)
      gatewayAccess = tokenRejected ? .tokenRejected : .unreachable
      markGatewayCapabilitiesUnavailable(
        error: tokenRejected ? .gatewayTokenRejected : .gatewayBootstrapUnavailable
      )
    }
  }

  /// Whether the Live tab may start WebRTC; see `NativeLiveAvailability`.
  var nativeLiveAvailability: NativeLiveAvailability {
    .resolve(bootstrap: mobileBootstrap, access: gatewayAccess, isDemoMode: isDemoMode)
  }

  nonisolated static func isTokenRejection(_ error: any Error) -> Bool {
    if let apiError = error as? APIClientError, case .httpStatus(let failure) = apiError {
      return failure.statusCode == 401
    }
    return false
  }

  private func markGatewayCapabilitiesUnavailable(
    error: EventInboxUnavailableError = .gatewayBootstrapUnavailable
  ) {
    mobileBootstrap = nil
    eventRepository = EventInboxUnavailableRepository(error: error)
    inboxDispositionGateway = nil
    feedbackSyncEngine = nil
    if clipRepository != nil {
      clipRepository = nil
      clipConfigurationGeneration += 1
    }
    loadGeneration += 1
  }

  private func apply(
    bootstrap: MobileBootstrap,
    client: any GatewayAPIClient,
    endpoint: GatewayEndpoint
  ) {
    let priorBootstrap = mobileBootstrap
    mobileBootstrap = bootstrap
    if bootstrap.supportsEvents {
      eventRepository = client
    } else {
      eventRepository = EventInboxUnavailableRepository(
        error: .gatewayCapabilityUnavailable(
          name: "event review",
          status: bootstrap.eventCapabilityStatus
        )
      )
    }
    inboxDispositionGateway = bootstrap.supportsInboxDispositions ? client : nil
    if bootstrap.supportsFeedback {
      if priorBootstrap?.supportsFeedback != true {
        feedbackSyncEngine = FeedbackSyncEngine(submitter: client, store: feedbackStore)
      }
    } else {
      feedbackSyncEngine = nil
    }
    let priorClipMaximumBytes =
      priorBootstrap?.supportsEventClip == true
      ? priorBootstrap?.clipMaximumDownloadBytes
      : nil
    let nextClipMaximumBytes =
      bootstrap.supportsEventClip ? bootstrap.clipMaximumDownloadBytes : nil
    let clipContractChanged = priorClipMaximumBytes != nextClipMaximumBytes
    if clipContractChanged {
      clipRepository = nil
      if bootstrap.supportsEventClip, let clipRepositoryFactory {
        clipRepository = clipRepositoryFactory.make(
          for: endpoint,
          maximumBytes: bootstrap.clipMaximumDownloadBytes
        )
      }
      clipConfigurationGeneration += 1
    }
    loadGeneration += 1
    feedbackSyncRequest += 1
    inboxDispositionSyncRequest += 1
  }

  func loadEventDetail(for eventKey: String) async {
    guard let index = events.firstIndex(where: { $0.id == eventKey }) else { return }
    let existing = events[index]
    guard existing.detailAvailability == .notRequested,
      let repository = eventRepository as? any EventDetailLoading
    else { return }
    let generation = loadGeneration

    do {
      let detail = try await repository.loadEventDetail(for: existing.detail.event)
      guard !Task.isCancelled, generation == loadGeneration,
        let currentIndex = events.firstIndex(where: { $0.id == eventKey }),
        events[currentIndex].detail.event.etag == existing.detail.event.etag
      else { return }
      events[currentIndex] = detail
    } catch is CancellationError {
      return
    } catch {
      guard generation == loadGeneration,
        let currentIndex = events.firstIndex(where: { $0.id == eventKey }),
        events[currentIndex].detail.event.etag == existing.detail.event.etag
      else { return }
      events[currentIndex] = EventRecord(
        fixtureName: "gateway",
        detail: existing.detail,
        rawJSON: "Additional diagnostics are unavailable because event detail could not be loaded.",
        detailAvailability: .unavailable
      )
    }
  }

  func event(for eventKey: String) -> EventRecord? {
    events.first { $0.id == eventKey }
  }

  func dismiss(_ event: EventRecord) {
    dismissedEventKeys.insert(event.id)
    queueInboxDisposition(for: event.detail.event)
    events.removeAll { $0.id == event.id }
    persistInboxState()
  }

  func dismissAllVisibleEvents() {
    for event in events {
      queueInboxDisposition(for: event.detail.event)
    }
    dismissedEventKeys.formUnion(events.map(\.id))
    events = []
    persistInboxState()
  }

  static func persistedDismissedEventKeys(defaults: UserDefaults = .standard) -> Set<String> {
    Set(defaults.stringArray(forKey: dismissedEventKeysKey) ?? [])
  }

  static func persistedPendingInboxDispositions(
    defaults: UserDefaults = .standard
  ) -> [PendingInboxDisposition] {
    guard let data = defaults.data(forKey: pendingInboxDispositionsKey) else { return [] }
    return (try? JSONDecoder().decode([PendingInboxDisposition].self, from: data)) ?? []
  }

  func syncInboxDispositions() async {
    guard let gateway = inboxDispositionGateway, !isDemoMode else { return }
    let generation = gatewayConfigurationGeneration
    guard activeInboxDispositionSyncGeneration != generation else { return }
    activeInboxDispositionSyncGeneration = generation
    isSyncingInboxDispositions = true
    defer {
      if activeInboxDispositionSyncGeneration == generation {
        activeInboxDispositionSyncGeneration = nil
        isSyncingInboxDispositions = false
      }
    }
    while let pending = pendingInboxDispositions.first {
      do {
        try await gateway.submitInboxDisposition(pending)
        try Task.checkCancellation()
        guard generation == gatewayConfigurationGeneration else { return }
        pendingInboxDispositions.removeAll { $0.operationID == pending.operationID }
        persistInboxState()
      } catch is CancellationError {
        return
      } catch {
        break
      }
    }
    do {
      let serverKeys = try await gateway.loadDismissedEventKeys()
      try Task.checkCancellation()
      guard generation == gatewayConfigurationGeneration else { return }
      dismissedEventKeys.formUnion(serverKeys)
      events.removeAll { dismissedEventKeys.contains($0.id) }
      persistInboxState()
    } catch {
      // Local dismissal remains authoritative for this device. A later app
      // activation or pull-to-refresh retries both the outbox and reconciliation.
    }
  }

  func load() async {
    loadGeneration += 1
    let generation = loadGeneration
    let feedbackGeneration = feedbackStateGeneration
    isLoading = true
    defer {
      if generation == loadGeneration {
        isLoading = false
      }
    }
    async let eventOutcome = Self.loadEvents(from: eventRepository)
    async let feedbackOutcome = Self.loadFeedback(from: feedbackStore)
    let outcomes = await (eventOutcome, feedbackOutcome)
    guard !Task.isCancelled, generation == loadGeneration else { return }

    switch outcomes.0 {
    case .success(let loadedEvents):
      events = loadedEvents.filter { !dismissedEventKeys.contains($0.id) }
      lastRefreshAt = Date()
      eventLoadFailure = nil
    case .failure(let notice):
      eventLoadFailure = notice
    case .cancelled:
      break
    }

    switch outcomes.1 {
    case .success(let loadedFeedback):
      if feedbackGeneration == feedbackStateGeneration {
        pendingFeedback = loadedFeedback
      }
      hasLoadedPersistedFeedback = true
      feedbackStoreFailure = nil
    case .failure(let notice):
      feedbackStoreFailure = notice
    case .cancelled:
      break
    }
  }

  func loadPersistedFeedbackIfNeeded() async {
    guard !hasLoadedPersistedFeedback else { return }
    let generation = feedbackStateGeneration
    switch await Self.loadFeedback(from: feedbackStore) {
    case .success(let loadedFeedback):
      guard !Task.isCancelled else { return }
      if generation == feedbackStateGeneration {
        pendingFeedback = loadedFeedback
      }
      hasLoadedPersistedFeedback = true
      feedbackStoreFailure = nil
    case .failure(let notice):
      feedbackStoreFailure = notice
    case .cancelled:
      break
    }
  }

  func localClip(for event: EventSummary) async throws -> URL {
    guard let clipRepository else {
      throw ClipTransferError.unavailable
    }
    return try await clipRepository.localClip(for: event)
  }

  /// Fire-and-forget client diagnostic: one POST through the
  /// configured gateway client, never awaited by the UI, never retried.
  func reportClipFailure(kind: String, eventKey: String, reason: String, detail: String) {
    guard !isDemoMode, let gatewayAPIClient else { return }
    let token = eventGatewayEndpoint?.accessToken
    let diagnostic = ClientDiagnostic(
      schema: "swift-edge-vision.client-diagnostic/v1",
      kind: kind,
      eventKey: String(eventKey.prefix(256)),
      reason: String(reason.prefix(64)),
      detail: String(detail.prefix(512)),
      appVersion: Self.appVersion
    )
    Task {
      try? await gatewayAPIClient.submitClientDiagnostic(diagnostic.redacted(token: token))
    }
  }

  func evictClip(for event: EventSummary) async throws {
    guard let clipRepository else { return }
    try await clipRepository.evictClip(for: event)
  }

  func clearClipCache() async throws {
    guard let clipRepository else { return }
    try await clipRepository.clearCache()
  }

  func clearDemoFeedback() async throws {
    guard isDemoMode else { return }
    try await feedbackStore.removeAllFeedback()
    feedbackStateGeneration += 1
    pendingFeedback = []
    feedbackSaveOutcomes = [:]
    feedbackStoreFailure = nil
    lastSavedMessage = "Demo reviews cleared from this phone"
  }

  func submit(_ draft: FeedbackDraft, for record: EventRecord) async throws {
    let eventKey = record.detail.event.eventKey
    let existing = pendingFeedback.last { $0.eventKey == eventKey }
    let serverResource = existing?.serverResource ?? record.detail.feedback
    let feedbackID = existing?.id ?? serverResource?.feedbackID ?? UUID().uuidString.lowercased()
    let operationID = UUID().uuidString.lowercased()
    let createdAt = existing?.createdAt ?? RFC3339Timestamp.now()
    let request = try draft.makeRequest(
      for: record.detail.event,
      feedbackID: feedbackID,
      operationID: operationID,
      createdAt: createdAt
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let pending = PendingFeedback(
      id: feedbackID,
      eventKey: record.detail.event.eventKey,
      request: request,
      encodedRequest: try encoder.encode(request),
      createdAt: createdAt,
      state: .pending,
      baseResourceETag: Self.baseResourceETag(
        existing: existing,
        serverResource: serverResource
      ),
      serverResource: serverResource
    )
    feedbackStateGeneration += 1
    feedbackSubmissionGeneration += 1
    let submissionGeneration = (feedbackSubmissionGenerationByEvent[eventKey] ?? 0) + 1
    feedbackSubmissionGenerationByEvent[eventKey] = submissionGeneration
    feedbackSaveOutcomes[eventKey] = FeedbackSaveOutcome(
      operationID: operationID,
      phase: .saving
    )
    do {
      try await feedbackStore.save(pending)
    } catch {
      guard submissionGeneration == feedbackSubmissionGenerationByEvent[eventKey] else { return }
      feedbackSaveOutcomes[eventKey] = FeedbackSaveOutcome(
        operationID: operationID,
        phase: .failed
      )
      feedbackStoreFailure = Self.localStorageFailure()
      throw AppActionError.localReviewSaveFailed
    }
    guard submissionGeneration == feedbackSubmissionGenerationByEvent[eventKey] else { return }
    if let index = pendingFeedback.firstIndex(where: { $0.id == pending.id }) {
      pendingFeedback[index] = pending
    } else {
      pendingFeedback.append(pending)
    }
    feedbackStoreFailure = nil
    feedbackSaveOutcomes[eventKey] = FeedbackSaveOutcome(
      operationID: operationID,
      phase: .saved
    )
    lastSavedMessage =
      supportsFeedbackSync
      ? "Saved locally — waiting for gateway acknowledgement"
      : "Saved locally — pending gateway sync"
    feedbackSyncRequest += 1
  }

  func syncPendingFeedback() async {
    guard let feedbackSyncEngine else { return }
    let gatewayGeneration = gatewayConfigurationGeneration
    guard activeFeedbackSyncGeneration != gatewayGeneration else { return }
    activeFeedbackSyncGeneration = gatewayGeneration
    isSyncingFeedback = true
    defer {
      if activeFeedbackSyncGeneration == gatewayGeneration {
        activeFeedbackSyncGeneration = nil
        isSyncingFeedback = false
      }
    }
    while true {
      let submissionGeneration = feedbackSubmissionGeneration
      do {
        _ = try await feedbackSyncEngine.syncPendingFeedback()
        try Task.checkCancellation()
        guard gatewayGeneration == gatewayConfigurationGeneration else { return }
        let refreshedFeedback = try await feedbackStore.allFeedback()
        guard gatewayGeneration == gatewayConfigurationGeneration else { return }
        feedbackStateGeneration += 1
        pendingFeedback = refreshedFeedback
        feedbackStoreFailure = nil
      } catch is CancellationError {
        return
      } catch {
        feedbackStoreFailure = Self.localStorageFailure()
        return
      }
      if submissionGeneration == feedbackSubmissionGeneration { return }
    }
  }

  func hasPendingFeedback(for eventKey: String) -> Bool {
    pendingFeedback.contains { $0.eventKey == eventKey && $0.state != .synced }
  }

  func localFeedback(for eventKey: String) -> PendingFeedback? {
    pendingFeedback.last { $0.eventKey == eventKey }
  }

  func feedbackSaveOutcome(for eventKey: String) -> FeedbackSaveOutcome? {
    feedbackSaveOutcomes[eventKey]
  }

  func feedbackDraft(for record: EventRecord) -> FeedbackDraft {
    if let local = localFeedback(for: record.id) {
      return FeedbackDraft(label: local.request.label)
    }
    if let server = record.detail.feedback {
      return FeedbackDraft(label: server.label)
    }
    return FeedbackDraft()
  }

  func record(for route: ScreenshotRoute) -> EventRecord? {
    guard isDemoMode else { return nil }
    return switch route {
    case .interaction, .review:
      events.first { $0.fixtureName == "interaction-observed" }
    case .camera:
      events.first { $0.fixtureName == "camera-incident" }
    case .inbox, .live, .zones:
      nil
    }
  }

  nonisolated private static func loadEvents(
    from repository: any EventRepository
  ) async -> LoadOutcome<[EventRecord]> {
    do {
      return .success(try await repository.loadEvents())
    } catch is CancellationError {
      return .cancelled
    } catch {
      return .failure(eventFailure(for: error))
    }
  }

  private func queueInboxDisposition(for event: EventSummary) {
    guard !isDemoMode,
      !pendingInboxDispositions.contains(where: { $0.eventKey == event.eventKey })
    else { return }
    pendingInboxDispositions.append(PendingInboxDisposition(event: event))
    inboxDispositionSyncRequest += 1
  }

  private func persistInboxState() {
    dismissedEventDefaults.set(
      Array(dismissedEventKeys).sorted(), forKey: Self.dismissedEventKeysKey)
    if let data = try? JSONEncoder().encode(pendingInboxDispositions) {
      dismissedEventDefaults.set(data, forKey: Self.pendingInboxDispositionsKey)
    }
  }

  nonisolated private static func loadFeedback(
    from store: any PendingFeedbackStoring
  ) async -> LoadOutcome<[PendingFeedback]> {
    do {
      return .success(try await store.allFeedback())
    } catch is CancellationError {
      return .cancelled
    } catch {
      return .failure(localStorageFailure())
    }
  }

  nonisolated private static func baseResourceETag(
    existing: PendingFeedback?,
    serverResource: FeedbackResource?
  ) -> String? {
    guard let existing else { return serverResource?.etag }
    switch existing.state {
    case .conflict, .synced:
      return serverResource?.etag
    case .pending, .syncing, .failed:
      return existing.baseResourceETag
    }
  }

  nonisolated private static func eventFailure(for error: any Error) -> AppFailureNotice {
    if let inboxError = error as? EventInboxUnavailableError {
      switch inboxError {
      case .productionIntegrationNotConfigured:
        return AppFailureNotice(
          kind: .configuration,
          title: "Live review isn’t connected yet",
          message:
            "This build will not show sample incidents as real alerts. Production review requires the private Edge Vision gateway."
        )
      case .gatewayConfigurationInvalid:
        return AppFailureNotice(
          kind: .configuration,
          title: "Private gateway setup needs attention",
          message: "Check the private gateway address, then try the live review again."
        )
      case .gatewayBootstrapUnavailable:
        return AppFailureNotice(
          kind: .connection,
          title: "Private gateway isn’t ready",
          message:
            "The app could not verify the gateway’s production features. Saved reviews remain on this phone and will retry after the gateway reconnects."
        )
      case .gatewayTokenRejected:
        return Self.tokenRejectedNotice
      case .gatewayCapabilityUnavailable(let name, let status):
        return AppFailureNotice(
          kind: .server,
          title: "\(name.capitalized) isn’t available",
          message:
            "The private gateway reports \(name) as \(status). Saved reviews remain on this phone."
        )
      }
    }
    if error is FixtureRepositoryError {
      return AppFailureNotice(
        kind: .bundledData,
        title: "Fixtures unavailable",
        message: "The bundled event data could not be loaded. Reinstall this build or try again."
      )
    }
    if error is DecodingError {
      return AppFailureNotice(
        kind: .incompatibleData,
        title: "Event data needs an app update",
        message:
          "The gateway returned data this version cannot safely display. Existing events remain unchanged."
      )
    }
    if let urlError = error as? URLError, urlError.isRetryableConnectionFailure {
      return AppFailureNotice(
        kind: .connection,
        title: "Private gateway unreachable",
        message:
          "Check the private network connection and try again. Previously loaded events remain available."
      )
    }
    if let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError
    {
      if failure.statusCode == 401 {
        return Self.tokenRejectedNotice
      }
      if failure.statusCode == 403 {
        return AppFailureNotice(
          kind: .authentication,
          title: "Gateway access required",
          message:
            "The app could not authenticate to the private gateway. Restore authorized access, then try again."
        )
      }
      if failure.statusCode == 408 || failure.statusCode == 429
        || (500...599).contains(failure.statusCode)
      {
        return AppFailureNotice(
          kind: .server,
          title: "Private gateway temporarily unavailable",
          message: "Try again shortly. Previously loaded events remain available."
        )
      }
      return AppFailureNotice(
        kind: .incompatibleData,
        title: "Events could not be refreshed",
        message: "The gateway rejected the event request. Existing events remain unchanged."
      )
    }
    return AppFailureNotice(
      kind: .unknown,
      title: "Events could not be refreshed",
      message: "Try again. Previously loaded events remain available."
    )
  }

  nonisolated static let tokenRejectedNotice = AppFailureNotice(
    kind: .authentication,
    title: "Token missing or wrong",
    message:
      "The backend answered 401. Open Live or Zones, tap the gear button and enter the backend's DASHBOARD_TOKEN. Saved reviews remain on this phone."
  )

  nonisolated private static func localStorageFailure() -> AppFailureNotice {
    AppFailureNotice(
      kind: .localStorage,
      title: "Saved reviews are unavailable",
      message:
        "Events remain readable, but Edge Vision could not safely access its protected review queue. Try again while the phone is unlocked."
    )
  }
}

private enum LoadOutcome<Value: Sendable>: Sendable {
  case success(Value)
  case failure(AppFailureNotice)
  case cancelled
}
