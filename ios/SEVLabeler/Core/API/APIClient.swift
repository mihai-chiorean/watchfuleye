internal import Foundation

protocol EventRepository: Sendable {
  func loadEvents() async throws -> [EventRecord]
}

protocol EventDetailLoading: EventRepository {
  func loadEventDetail(for summary: EventSummary) async throws -> EventRecord
}

protocol FeedbackSubmitting: Sendable {
  func submitFeedback(_ pending: PendingFeedback) async throws -> FeedbackSubmissionResponse
}

protocol InboxDispositionServing: Sendable {
  func loadDismissedEventKeys() async throws -> Set<String>
  func submitInboxDisposition(_ pending: PendingInboxDisposition) async throws
}

protocol GatewayAPIClient: EventDetailLoading, FeedbackSubmitting, InboxDispositionServing {
  func loadBootstrap() async throws -> MobileBootstrap
  func invalidate() async
  func submitClientDiagnostic(_ diagnostic: ClientDiagnostic) async throws
}

struct MobileBootstrap: Decodable, Sendable, Equatable {
  struct APIVersions: Decodable, Sendable, Equatable {
    let eventPage: String
    let eventDetail: String
    let feedbackRequest: String
    let feedbackResource: String
    let feedbackTaxonomy: String

    enum CodingKeys: String, CodingKey {
      case eventPage = "event_page"
      case eventDetail = "event_detail"
      case feedbackRequest = "feedback_request"
      case feedbackResource = "feedback_resource"
      case feedbackTaxonomy = "feedback_taxonomy"
    }
  }

  struct Capability: Decodable, Sendable, Equatable {
    let enabled: Bool
    let status: String

    var isReady: Bool { enabled && status == "ready" }
  }

  struct Capabilities: Decodable, Sendable, Equatable {
    let events: Capability
    let eventClip: Capability
    let feedback: Capability
    let inboxDispositions: Capability
    let nativeLive: Capability

    enum CodingKeys: String, CodingKey {
      case events
      case eventClip = "event_clip"
      case feedback
      case inboxDispositions = "inbox_dispositions"
      case nativeLive = "native_live"
    }
  }

  struct Limits: Decodable, Sendable, Equatable {
    let eventPageMaxItems: Int
    let eventContextMaxSeconds: Int
    let feedbackMaxBytes: Int64
    let clipMaxDurationSeconds: Int
    let clipMaxDownloadBytes: Int64

    enum CodingKeys: String, CodingKey {
      case eventPageMaxItems = "event_page_max_items"
      case eventContextMaxSeconds = "event_context_max_seconds"
      case feedbackMaxBytes = "feedback_max_bytes"
      case clipMaxDurationSeconds = "clip_max_duration_seconds"
      case clipMaxDownloadBytes = "clip_max_download_bytes"
    }
  }

  let schema: String
  let serverTime: String
  let apiVersions: APIVersions
  let capabilities: Capabilities
  let limits: Limits

  enum CodingKeys: String, CodingKey {
    case schema
    case serverTime = "server_time"
    case apiVersions = "api_versions"
    case capabilities
    case limits
  }

  var hasRecognizedEnvelope: Bool {
    schema == "swift-edge-vision.bootstrap/v1"
  }

  var supportsEvents: Bool {
    hasRecognizedEnvelope
      && capabilities.events.isReady
      && apiVersions.eventPage == "swift-edge-vision.event-page/v1"
      && apiVersions.eventDetail == "swift-edge-vision.event-detail/v1"
      && limits.eventPageMaxItems > 0
      && limits.eventContextMaxSeconds > 0
  }

  var eventCapabilityStatus: String {
    if !hasRecognizedEnvelope { return "an unsupported bootstrap version" }
    if !capabilities.events.isReady { return capabilities.events.status }
    if apiVersions.eventPage != "swift-edge-vision.event-page/v1"
      || apiVersions.eventDetail != "swift-edge-vision.event-detail/v1"
    {
      return "an incompatible API version"
    }
    if limits.eventPageMaxItems <= 0 || limits.eventContextMaxSeconds <= 0 {
      return "invalid server limits"
    }
    return "ready"
  }

  var supportsEventClip: Bool {
    supportsEvents
      && capabilities.eventClip.isReady
      && limits.clipMaxDurationSeconds > 0
      && limits.clipMaxDownloadBytes > 0
  }

  var supportsFeedback: Bool {
    hasRecognizedEnvelope
      && capabilities.feedback.isReady
      && apiVersions.feedbackRequest == "swift-edge-vision.feedback/v1"
      && apiVersions.feedbackResource == "swift-edge-vision.feedback-resource/v1"
      && apiVersions.feedbackTaxonomy == "1.0"
      && limits.feedbackMaxBytes > 0
  }

  var supportsInboxDispositions: Bool {
    hasRecognizedEnvelope && capabilities.inboxDispositions.isReady
  }

  var eventPageLimit: Int { min(100, max(1, limits.eventPageMaxItems)) }
  var eventContextSeconds: Int { min(120, max(1, limits.eventContextMaxSeconds)) }
  var feedbackMaximumBytes: Int64 { min(16 * 1_024, max(1, limits.feedbackMaxBytes)) }
  var clipMaximumDownloadBytes: Int64 {
    min(64 * 1_024 * 1_024, max(1, limits.clipMaxDownloadBytes))
  }
}

struct PendingInboxDisposition: Codable, Sendable, Equatable {
  let schema: String
  let operationID: String
  let eventKey: String
  let eventETag: String
  let state: String
  let clientCreatedAt: RFC3339Timestamp

  init(event: EventSummary) {
    schema = "swift-edge-vision.inbox-disposition/v1"
    operationID = UUID().uuidString.lowercased()
    eventKey = event.eventKey
    eventETag = event.etag
    state = "dismissed"
    clientCreatedAt = .now()
  }

  enum CodingKeys: String, CodingKey {
    case schema
    case operationID = "operation_id"
    case eventKey = "event_key"
    case eventETag = "event_etag"
    case state
    case clientCreatedAt = "client_created_at"
  }
}

/// One bounded client-reported failure note. The dashboard backend validates
/// it, logs it at WARN, and stores nothing; see its client diagnostics handler
/// for the accepted shape and limits.
struct ClientDiagnostic: Encodable, Sendable, Equatable {
  let schema: String
  let kind: String
  let eventKey: String
  let reason: String
  let detail: String
  let appVersion: String

  enum CodingKeys: String, CodingKey {
    case schema
    case kind
    case eventKey = "event_key"
    case reason
    case detail
    case appVersion = "app_version"
  }

  /// The same diagnostic with the token, any Bearer credential and any
  /// `access_token` value removed from every free-text field.
  func redacted(token: GatewayAccessToken?) -> ClientDiagnostic {
    ClientDiagnostic(
      schema: schema,
      kind: GatewaySecretRedactor.redact(kind, token: token),
      eventKey: GatewaySecretRedactor.redact(eventKey, token: token),
      reason: GatewaySecretRedactor.redact(reason, token: token),
      detail: GatewaySecretRedactor.redact(detail, token: token),
      appVersion: appVersion
    )
  }
}

private struct InboxDispositionResource: Decodable, Sendable {
  let schema: String
  let eventKey: String
  let state: String

  enum CodingKeys: String, CodingKey {
    case schema
    case eventKey = "event_key"
    case state
  }
}

private struct InboxDispositionList: Decodable, Sendable {
  let schema: String
  let items: [InboxDispositionResource]
}

struct FeedbackSubmissionResponse: Sendable, Equatable {
  let resource: FeedbackResource
  let responseETag: String
}

actor APIClient: GatewayAPIClient {
  private let baseURL: URL
  private let authorization: GatewayAuthorization
  private let session: URLSession
  private let decoder = JSONDecoder()
  private let readRetryPolicy: NetworkRetryPolicy
  private let readRequestTimeout: TimeInterval
  private let writeRequestTimeout: TimeInterval
  private var bootstrap: MobileBootstrap?
  private var isInvalidated = false

  init(
    baseURL: URL,
    accessToken: GatewayAccessToken? = nil,
    allowsInsecureHTTP: Bool = false,
    configuration: URLSessionConfiguration = .ephemeral,
    readRetryPolicy: NetworkRetryPolicy = .foregroundRead,
    readRequestTimeout: TimeInterval = 15,
    writeRequestTimeout: TimeInterval = 30
  ) throws {
    guard baseURL.host != nil, baseURL.user == nil, baseURL.password == nil else {
      throw APIClientError.invalidGatewayURL
    }
    guard baseURL.scheme == "https" || (allowsInsecureHTTP && baseURL.scheme == "http") else {
      throw APIClientError.insecureTransport
    }
    self.baseURL = baseURL
    let authorization = GatewayAuthorization(origin: baseURL, accessToken: accessToken)
    self.authorization = authorization
    self.readRetryPolicy = readRetryPolicy
    self.readRequestTimeout = readRequestTimeout
    self.writeRequestTimeout = writeRequestTimeout
    session = authorization.makeSession(configuration: configuration)
  }

  deinit {
    session.invalidateAndCancel()
  }

  func loadBootstrap() async throws -> MobileBootstrap {
    let value: MobileBootstrap = try await get(GatewayAPIRoute.bootstrap(baseURL: baseURL))
    guard value.hasRecognizedEnvelope else { throw APIClientError.invalidResponse }
    bootstrap = value
    return value
  }

  func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    bootstrap = nil
    session.invalidateAndCancel()
  }

  func loadEvents() async throws -> [EventRecord] {
    guard bootstrap?.supportsEvents == true else {
      throw APIClientError.capabilityUnavailable("events")
    }
    let summaries = try await loadNewestEventSummaries()
    return summaries.map {
      EventRecord(
        fixtureName: "gateway",
        detail: EventDetail.unavailableDetail(for: $0),
        rawJSON: "Event detail loads only when this event is opened.",
        detailAvailability: .notRequested
      )
    }
  }

  func loadEventDetail(for summary: EventSummary) async throws -> EventRecord {
    guard bootstrap?.supportsEvents == true else {
      throw APIClientError.capabilityUnavailable("events")
    }
    return try await loadDetail(for: summary)
  }

  func submitFeedback(_ pending: PendingFeedback) async throws -> FeedbackSubmissionResponse {
    guard let bootstrap, bootstrap.supportsFeedback else {
      throw APIClientError.capabilityUnavailable("feedback")
    }
    guard Int64(pending.encodedRequest.count) <= bootstrap.feedbackMaximumBytes else {
      throw APIClientError.requestTooLarge
    }
    let url = GatewayAPIRoute.feedbackOperation(
      baseURL: baseURL,
      operationID: pending.request.operationID
    )
    var request = URLRequest(url: url)
    request.httpMethod = "PUT"
    request.timeoutInterval = writeRequestTimeout
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    authorize(&request)
    request.httpBody = pending.encodedRequest

    let (data, response) = try await perform(request)
    let httpResponse = try validate(response, data: data)
    let resource = try decoder.decode(FeedbackResource.self, from: data)
    guard
      resource.schema == bootstrap.apiVersions.feedbackResource,
      let responseETag = Self.normalizedStrongETag(
        httpResponse.value(forHTTPHeaderField: "ETag")
      ),
      responseETag == resource.etag
    else {
      throw APIClientError.responseETagMismatch
    }
    return FeedbackSubmissionResponse(resource: resource, responseETag: responseETag)
  }

  func loadDismissedEventKeys() async throws -> Set<String> {
    guard bootstrap?.supportsInboxDispositions == true else {
      throw APIClientError.capabilityUnavailable("inbox_dispositions")
    }
    let list: InboxDispositionList = try await get(
      GatewayAPIRoute.inboxDispositions(baseURL: baseURL)
    )
    guard list.schema == "swift-edge-vision.inbox-disposition-list/v1",
      list.items.allSatisfy({
        $0.schema == "swift-edge-vision.inbox-disposition-resource/v1" && $0.state == "dismissed"
      })
    else {
      throw APIClientError.invalidResponse
    }
    return Set(list.items.map(\.eventKey))
  }

  func submitInboxDisposition(_ pending: PendingInboxDisposition) async throws {
    guard bootstrap?.supportsInboxDispositions == true else {
      throw APIClientError.capabilityUnavailable("inbox_dispositions")
    }
    let url = GatewayAPIRoute.inboxDispositionOperation(
      baseURL: baseURL,
      operationID: pending.operationID
    )
    var request = URLRequest(url: url)
    request.httpMethod = "PUT"
    request.timeoutInterval = writeRequestTimeout
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    authorize(&request)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    request.httpBody = try encoder.encode(pending)
    let (data, response) = try await perform(request)
    try validate(response, data: data)
    let resource = try decoder.decode(InboxDispositionResource.self, from: data)
    guard resource.schema == "swift-edge-vision.inbox-disposition-resource/v1",
      resource.eventKey == pending.eventKey,
      resource.state == "dismissed"
    else {
      throw APIClientError.invalidResponse
    }
  }

  /// Posts one client failure diagnostic. The caller decides the
  /// fire-and-forget policy; this single attempt never retries.
  func submitClientDiagnostic(_ diagnostic: ClientDiagnostic) async throws {
    let url = GatewayAPIRoute.clientDiagnostics(baseURL: baseURL)
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = writeRequestTimeout
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    authorize(&request)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    request.httpBody = try encoder.encode(diagnostic.redacted(token: authorization.accessToken))
    let (_, response) = try await perform(request)
    try validate(response, data: Data())
  }

  private func get<Value: Decodable & Sendable>(_ url: URL) async throws -> Value {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = readRequestTimeout
    authorize(&request)
    var attempt = 1
    while true {
      do {
        let (data, response) = try await perform(request)
        try Task.checkCancellation()
        try validate(response, data: data)
        return try decoder.decode(Value.self, from: data)
      } catch {
        guard attempt < readRetryPolicy.maximumAttempts, Self.isTransient(error) else {
          throw error
        }
        try await Task.sleep(for: readRetryPolicy.delay(afterAttempt: attempt))
        attempt += 1
      }
    }
  }

  private func loadNewestEventSummaries() async throws -> [EventSummary] {
    guard let bootstrap else { throw APIClientError.capabilityUnavailable("events") }
    let pageURL = try GatewayAPIRoute.newestEvents(
      baseURL: baseURL,
      limit: bootstrap.eventPageLimit
    )
    let page: EventPage = try await get(pageURL)
    try Task.checkCancellation()
    guard page.schema == bootstrap.apiVersions.eventPage else {
      throw APIClientError.invalidResponse
    }
    return page.items
  }

  private func loadDetail(for summary: EventSummary) async throws -> EventRecord {
    guard let bootstrap else { throw APIClientError.capabilityUnavailable("events") }
    let detailURL = try GatewayAPIRoute.eventDetail(
      baseURL: baseURL,
      eventKey: summary.eventKey,
      contextSeconds: bootstrap.eventContextSeconds
    )
    let detail: EventDetail = try await get(detailURL)
    guard detail.schema == bootstrap.apiVersions.eventDetail else {
      throw APIClientError.invalidResponse
    }
    return EventRecord(
      fixtureName: "gateway",
      detail: detail,
      rawJSON: "Raw metadata is available only through the protected diagnostics endpoint."
    )
  }

  @discardableResult
  private func validate(_ response: URLResponse, data: Data) throws -> HTTPURLResponse {
    guard let httpResponse = response as? HTTPURLResponse else {
      throw APIClientError.invalidResponse
    }
    guard (200...299).contains(httpResponse.statusCode) else {
      let decodedEnvelope = try? decoder.decode(APIErrorEnvelope.self, from: data)
      let envelope = decodedEnvelope?.schema == "swift-edge-vision.error/v1" ? decodedEnvelope : nil
      throw APIClientError.httpStatus(
        APIHTTPFailure(
          statusCode: httpResponse.statusCode,
          envelope: envelope,
          responseETag: Self.normalizedStrongETag(
            httpResponse.value(forHTTPHeaderField: "ETag")
          )
        )
      )
    }
    return httpResponse
  }

  private func authorize(_ request: inout URLRequest) {
    authorization.authorize(&request)
  }

  private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
    guard !isInvalidated else { throw CancellationError() }
    do {
      let result = try await session.data(for: request)
      try Task.checkCancellation()
      return result
    } catch {
      if Task.isCancelled || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      throw error
    }
  }

  nonisolated private static func isTransient(_ error: any Error) -> Bool {
    if error is CancellationError { return false }
    if let urlError = error as? URLError {
      return urlError.isRetryableConnectionFailure
    }
    if let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError
    {
      return failure.isRetryable
    }
    return false
  }

  nonisolated private static func normalizedStrongETag(_ header: String?) -> String? {
    guard let header else { return nil }
    let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.hasPrefix("W/") else { return nil }
    if value.first == "\"", value.last == "\"", value.count >= 2 {
      return String(value.dropFirst().dropLast())
    }
    return value.isEmpty ? nil : value
  }

}

enum GatewayAPIRoute {
  static func bootstrap(baseURL: URL) -> URL {
    baseURL.appending(path: "api/v1/bootstrap")
  }

  static func newestEvents(
    baseURL: URL,
    limit: Int = 100,
    alertOnly: Bool = true
  ) throws -> URL {
    var components = URLComponents(
      url: baseURL.appending(path: "api/v1/events"),
      resolvingAgainstBaseURL: false
    )
    components?.queryItems = [
      URLQueryItem(name: "limit", value: String(limit)),
      URLQueryItem(name: "alert_only", value: String(alertOnly)),
    ]
    guard let url = components?.url else { throw APIClientError.invalidRequest }
    return url
  }

  static func eventDetail(
    baseURL: URL,
    eventKey: String,
    contextSeconds: Int = 120
  ) throws -> URL {
    var components = URLComponents(
      url: baseURL.appending(path: "api/v1/events/\(eventKey)"),
      resolvingAgainstBaseURL: false
    )
    components?.queryItems = [
      URLQueryItem(name: "context_before_s", value: String(contextSeconds)),
      URLQueryItem(name: "context_after_s", value: String(contextSeconds)),
    ]
    guard let url = components?.url else { throw APIClientError.invalidRequest }
    return url
  }

  static func feedbackOperation(baseURL: URL, operationID: String) -> URL {
    baseURL.appending(path: "api/v1/feedback/\(operationID)")
  }

  static func inboxDispositions(baseURL: URL) -> URL {
    baseURL.appending(path: "api/v1/inbox/dispositions")
  }

  static func inboxDispositionOperation(baseURL: URL, operationID: String) -> URL {
    baseURL.appending(path: "api/v1/inbox/dispositions/\(operationID)")
  }

  static func clientDiagnostics(baseURL: URL) -> URL {
    baseURL.appending(path: "api/v1/client-diagnostics")
  }
}

extension URLError {
  var isRetryableConnectionFailure: Bool {
    switch code {
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
      .dnsLookupFailed, .resourceUnavailable, .notConnectedToInternet,
      .internationalRoamingOff, .callIsActive, .dataNotAllowed,
      .backgroundSessionWasDisconnected:
      true
    default:
      false
    }
  }
}

enum APIClientError: Error, Sendable, Equatable {
  case invalidGatewayURL
  case insecureTransport
  case invalidRequest
  case invalidResponse
  case capabilityUnavailable(String)
  case requestTooLarge
  case httpStatus(APIHTTPFailure)
  case responseETagMismatch
}

struct APIHTTPFailure: Error, Sendable, Equatable {
  let statusCode: Int
  let envelope: APIErrorEnvelope?
  let responseETag: String?

  var isRetryable: Bool {
    guard statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode) else {
      return false
    }
    return envelope?.error.retryable ?? true
  }
}

struct NetworkRetryPolicy: Sendable, Equatable {
  let maximumAttempts: Int
  let initialDelayMilliseconds: Int64
  let maximumDelayMilliseconds: Int64

  static let foregroundRead = Self(
    maximumAttempts: 3,
    initialDelayMilliseconds: 350,
    maximumDelayMilliseconds: 2_000
  )

  func delay(afterAttempt attempt: Int) -> Duration {
    let exponent = max(0, attempt - 1)
    let multiplier = Int64(1 << min(exponent, 20))
    let base = min(maximumDelayMilliseconds, initialDelayMilliseconds * multiplier)
    let jittered = Int64(Double(base) * Double.random(in: 0.8...1.2))
    return .milliseconds(max(0, jittered))
  }
}

actor FixtureEventRepository: EventRepository {
  static let fixtureNames = [
    "interaction-observed",
    "person-at-bike",
    "bike-gone",
    "camera-incident",
    "malformed-optional-evidence",
  ]

  private let resourceDirectory: URL
  private let decoder = JSONDecoder()

  init(resourceDirectory: URL) {
    self.resourceDirectory = resourceDirectory
  }

  init(bundle: Bundle) throws {
    guard let resourceURL = bundle.resourceURL else {
      throw FixtureRepositoryError.missingResourceDirectory
    }
    resourceDirectory = resourceURL
  }

  func loadEvents() throws -> [EventRecord] {
    try Self.fixtureNames.map(loadFixture(named:)).sorted {
      $0.detail.event.occurredAt > $1.detail.event.occurredAt
    }
  }

  private func loadFixture(named name: String) throws -> EventRecord {
    let directURL = resourceDirectory.appending(path: "\(name).json")
    let nestedURL =
      resourceDirectory
      .appending(path: "Fixtures", directoryHint: .isDirectory)
      .appending(path: "\(name).json")
    let fileURL = FileManager.default.fileExists(atPath: directURL.path(percentEncoded: false)) ? directURL : nestedURL

    guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
      throw FixtureRepositoryError.missingFixture(name)
    }
    let data = try Data(contentsOf: fileURL)
    let detail = try decoder.decode(EventDetail.self, from: data)
    guard let rawJSON = String(data: data, encoding: .utf8) else {
      throw FixtureRepositoryError.invalidUTF8(name)
    }
    return EventRecord(fixtureName: name, detail: detail, rawJSON: rawJSON)
  }
}

enum FixtureRepositoryError: Error, Sendable, Equatable {
  case missingResourceDirectory
  case missingFixture(String)
  case invalidUTF8(String)
}
