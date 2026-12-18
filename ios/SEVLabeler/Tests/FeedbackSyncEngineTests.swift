internal import CryptoKit
internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Durable feedback sync")
struct FeedbackSyncEngineTests {
  @Test
  func `only connection failures are eligible for automatic retry`() {
    #expect(URLError(.networkConnectionLost).isRetryableConnectionFailure)
    #expect(URLError(.notConnectedToInternet).isRetryableConnectionFailure)
    #expect(!URLError(.userAuthenticationRequired).isRetryableConnectionFailure)
    #expect(!URLError(.appTransportSecurityRequiresSecureConnection).isRetryableConnectionFailure)
  }

  @Test
  func `transient failure retries the same durable operation and then syncs`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = ScriptedFeedbackSubmitter(transientFailuresBeforeSuccess: 1)
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let report = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(report.synced == 1)
    #expect(saved.state == .synced)
    #expect(
      await submitter.submittedOperationIDs == [
        pending.request.operationID, pending.request.operationID,
      ])
  }

  @Test
  func `conflict is durable and is never reported as synced`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = ScriptedFeedbackSubmitter(alwaysConflicts: true)
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let report = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(report.conflicts == 1)
    #expect(report.synced == 0)
    #expect(saved.state == .conflict)
    #expect(saved.serverResource?.etag == "server-feedback-etag-v2")
  }

  @Test
  func `cancelling sync restores an interrupted write to pending`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = ScriptedFeedbackSubmitter(blocksUntilCancelled: true)
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )
    let task = Task { try await engine.syncPendingFeedback() }

    await submitter.waitUntilStarted()
    task.cancel()

    await #expect(throws: CancellationError.self) {
      try await task.value
    }
    let saved = try #require(await store.allFeedback().first)
    #expect(saved.state == .pending)
  }

  @Test
  func `cancelling retry backoff restores the write to pending`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = BackoffFailureSubmitter()
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: NetworkRetryPolicy(
        maximumAttempts: 3,
        initialDelayMilliseconds: 60_000,
        maximumDelayMilliseconds: 60_000
      )
    )
    let task = Task { try await engine.syncPendingFeedback() }

    await submitter.waitUntilSubmitted()
    task.cancel()

    await #expect(throws: CancellationError.self) {
      try await task.value
    }
    let saved = try #require(await store.allFeedback().first)
    #expect(saved.state == .pending)
  }

  @Test
  func `lost success response is acknowledged only by matching operation digest and etag`()
    async throws
  {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let engine = FeedbackSyncEngine(
      submitter: LostResponseAcknowledgementSubmitter(),
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let report = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(report.synced == 1)
    #expect(report.conflicts == 0)
    #expect(saved.state == .synced)
    #expect(saved.serverResource?.lastOperationID == pending.request.operationID)
  }

  @Test
  func `authentication failure pauses automatic retries without dropping the review`() async throws
  {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = AuthenticationFailureSubmitter()
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let firstReport = try await engine.syncPendingFeedback()
    let secondReport = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(firstReport.failed == 1)
    #expect(secondReport == FeedbackSyncReport())
    #expect(await submitter.submissionCount == 1)
    #expect(saved.state == .failed)
    #expect(saved.lastFailure == FeedbackSyncFailure(kind: .authentication, retryable: false))
  }

  @Test
  func `malformed success response is terminal and is not retried blindly`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = MalformedResponseSubmitter()
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let report = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(report.failed == 1)
    #expect(await submitter.submissionCount == 1)
    #expect(saved.lastFailure == FeedbackSyncFailure(kind: .protocolViolation, retryable: false))
  }

  @Test
  func `unverifiable precondition failure is not presented as a resolvable conflict`() async throws
  {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let engine = FeedbackSyncEngine(
      submitter: UnverifiablePreconditionSubmitter(),
      store: store,
      retryPolicy: immediateRetryPolicy
    )

    let report = try await engine.syncPendingFeedback()
    let saved = try #require(await store.allFeedback().first)

    #expect(report.failed == 1)
    #expect(report.conflicts == 0)
    #expect(saved.state == .failed)
    #expect(saved.serverResource == nil)
    #expect(saved.lastFailure == FeedbackSyncFailure(kind: .protocolViolation, retryable: false))
  }

  @Test
  func `older network acknowledgement cannot overwrite a newer local edit`() async throws {
    let store = InMemoryPendingFeedbackStore()
    let pending = try await makePendingFeedback()
    await store.save(pending)
    let submitter = GatedSuccessSubmitter()
    let engine = FeedbackSyncEngine(
      submitter: submitter,
      store: store,
      retryPolicy: immediateRetryPolicy
    )
    let syncTask = Task { try await engine.syncPendingFeedback() }
    await submitter.waitUntilStarted()

    let newerRequest = FeedbackRequest(
      schema: pending.request.schema,
      feedbackID: pending.request.feedbackID,
      operationID: "newer-operation-id",
      target: pending.request.target,
      taxonomyVersion: pending.request.taxonomyVersion,
      label: pending.request.label,
      clientCreatedAt: pending.request.clientCreatedAt
    )
    let newer = PendingFeedback(
      id: pending.id,
      eventKey: pending.eventKey,
      request: newerRequest,
      encodedRequest: try JSONEncoder().encode(newerRequest),
      createdAt: pending.createdAt,
      state: .pending
    )
    await store.save(newer)
    await submitter.release()

    let report = try await syncTask.value
    let saved = try #require(await store.allFeedback().first)

    #expect(report.superseded == 1)
    #expect(saved.request.operationID == "newer-operation-id")
    #expect(saved.state == .pending)
  }

  private var immediateRetryPolicy: NetworkRetryPolicy {
    NetworkRetryPolicy(
      maximumAttempts: 3,
      initialDelayMilliseconds: 0,
      maximumDelayMilliseconds: 0
    )
  }

  private func makePendingFeedback() async throws -> PendingFeedback {
    let records = try await FixtureTestSupport.repository.loadEvents()
    let event = try #require(
      records.first { $0.fixtureName == "interaction-observed" }?.detail.event
    )
    var draft = FeedbackDraft()
    draft.shouldAlert = .yes
    draft.observedEventTypes = [.nearMotorcycle]
    let createdAt = RFC3339Timestamp("2026-01-16T10:00:00Z")
    let request = try draft.makeRequest(
      for: event,
      feedbackID: "feedback-id",
      operationID: "operation-id",
      createdAt: createdAt
    )
    return PendingFeedback(
      id: request.feedbackID,
      eventKey: event.eventKey,
      request: request,
      encodedRequest: try JSONEncoder().encode(request),
      createdAt: createdAt,
      state: .pending
    )
  }
}

private actor ScriptedFeedbackSubmitter: FeedbackSubmitting {
  private var transientFailuresBeforeSuccess: Int
  private let alwaysConflicts: Bool
  private let blocksUntilCancelled: Bool
  private var started = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private(set) var submittedOperationIDs: [String] = []

  init(
    transientFailuresBeforeSuccess: Int = 0,
    alwaysConflicts: Bool = false,
    blocksUntilCancelled: Bool = false
  ) {
    self.transientFailuresBeforeSuccess = transientFailuresBeforeSuccess
    self.alwaysConflicts = alwaysConflicts
    self.blocksUntilCancelled = blocksUntilCancelled
  }

  func submitFeedback(_ pending: PendingFeedback) async throws -> FeedbackSubmissionResponse {
    submittedOperationIDs.append(pending.request.operationID)
    started = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }

    if blocksUntilCancelled {
      try await Task.sleep(for: .seconds(60))
    }
    if alwaysConflicts {
      throw makeConflictError(for: pending)
    }
    if transientFailuresBeforeSuccess > 0 {
      transientFailuresBeforeSuccess -= 1
      throw APIClientError.httpStatus(
        APIHTTPFailure(statusCode: 503, envelope: nil, responseETag: nil)
      )
    }
    return makeFeedbackResponse(for: pending)
  }

  func waitUntilStarted() async {
    if started { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

}

private actor LostResponseAcknowledgementSubmitter: FeedbackSubmitting {
  func submitFeedback(_ pending: PendingFeedback) throws -> FeedbackSubmissionResponse {
    let response = makeFeedbackResponse(for: pending)
    let resource = response.resource
    let detail = APIErrorDetail(
      code: .preconditionFailed,
      message: "already applied",
      retryable: false,
      requestID: "request-id",
      currentETag: resource.etag,
      lastOperationID: resource.lastOperationID,
      lastOperationPayloadSHA256: resource.lastOperationPayloadSHA256,
      currentResource: .feedback(resource)
    )
    throw APIClientError.httpStatus(
      APIHTTPFailure(
        statusCode: 412,
        envelope: APIErrorEnvelope(schema: "swift-edge-vision.error/v1", error: detail),
        responseETag: resource.etag
      )
    )
  }
}

private actor BackoffFailureSubmitter: FeedbackSubmitting {
  private var submitted = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func submitFeedback(_: PendingFeedback) throws -> FeedbackSubmissionResponse {
    submitted = true
    let continuations = waiters
    waiters.removeAll()
    for continuation in continuations {
      continuation.resume()
    }
    throw URLError(.networkConnectionLost)
  }

  func waitUntilSubmitted() async {
    if submitted { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

private actor AuthenticationFailureSubmitter: FeedbackSubmitting {
  private(set) var submissionCount = 0

  func submitFeedback(_: PendingFeedback) throws -> FeedbackSubmissionResponse {
    submissionCount += 1
    let detail = APIErrorDetail(
      code: .unauthorized,
      message: "authentication required",
      retryable: false,
      requestID: "request-id",
      currentETag: nil,
      lastOperationID: nil,
      lastOperationPayloadSHA256: nil,
      currentResource: nil
    )
    throw APIClientError.httpStatus(
      APIHTTPFailure(
        statusCode: 401,
        envelope: APIErrorEnvelope(schema: "swift-edge-vision.error/v1", error: detail),
        responseETag: nil
      )
    )
  }
}

private actor MalformedResponseSubmitter: FeedbackSubmitting {
  private(set) var submissionCount = 0

  func submitFeedback(_: PendingFeedback) throws -> FeedbackSubmissionResponse {
    submissionCount += 1
    throw DecodingError.dataCorrupted(
      .init(codingPath: [], debugDescription: "malformed response")
    )
  }
}

private actor UnverifiablePreconditionSubmitter: FeedbackSubmitting {
  func submitFeedback(_: PendingFeedback) throws -> FeedbackSubmissionResponse {
    throw APIClientError.httpStatus(
      APIHTTPFailure(statusCode: 412, envelope: nil, responseETag: nil)
    )
  }
}

private actor GatedSuccessSubmitter: FeedbackSubmitting {
  private var started = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseContinuation: CheckedContinuation<Void, Never>?

  func submitFeedback(_ pending: PendingFeedback) async -> FeedbackSubmissionResponse {
    started = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    await withCheckedContinuation { continuation in
      releaseContinuation = continuation
    }
    return makeFeedbackResponse(for: pending)
  }

  func waitUntilStarted() async {
    if started { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }

  func release() {
    releaseContinuation?.resume()
    releaseContinuation = nil
  }
}

private func makeFeedbackResponse(for pending: PendingFeedback) -> FeedbackSubmissionResponse {
  let etag = "feedback-etag-v1"
  let digest = SHA256.hash(data: pending.encodedRequest)
    .map { String(format: "%02x", $0) }
    .joined()
  let resource = FeedbackResource(
    schema: "swift-edge-vision.feedback-resource/v1",
    feedbackID: pending.id,
    revision: 1,
    etag: etag,
    lastOperationID: pending.request.operationID,
    lastOperationPayloadSHA256: digest,
    target: pending.request.target,
    taxonomyVersion: pending.request.taxonomyVersion,
    label: pending.request.label,
    clientCreatedAt: pending.request.clientCreatedAt,
    serverCreatedAt: pending.request.clientCreatedAt,
    serverUpdatedAt: pending.request.clientCreatedAt,
    labeler: FeedbackLabeler(kind: "owner", id: "test")
  )
  return FeedbackSubmissionResponse(resource: resource, responseETag: etag)
}

private func makeConflictError(for pending: PendingFeedback) -> APIClientError {
  let acknowledged = makeFeedbackResponse(for: pending)
  let serverResource = FeedbackResource(
    schema: acknowledged.resource.schema,
    feedbackID: acknowledged.resource.feedbackID,
    revision: 2,
    etag: "server-feedback-etag-v2",
    lastOperationID: "different-operation-id",
    lastOperationPayloadSHA256: String(repeating: "0", count: 64),
    target: acknowledged.resource.target,
    taxonomyVersion: acknowledged.resource.taxonomyVersion,
    label: acknowledged.resource.label,
    clientCreatedAt: acknowledged.resource.clientCreatedAt,
    serverCreatedAt: acknowledged.resource.serverCreatedAt,
    serverUpdatedAt: acknowledged.resource.serverUpdatedAt,
    labeler: acknowledged.resource.labeler
  )
  let detail = APIErrorDetail(
    code: .preconditionFailed,
    message: "feedback revision is stale",
    retryable: false,
    requestID: "request-id",
    currentETag: serverResource.etag,
    lastOperationID: serverResource.lastOperationID,
    lastOperationPayloadSHA256: serverResource.lastOperationPayloadSHA256,
    currentResource: .feedback(serverResource)
  )
  return APIClientError.httpStatus(
    APIHTTPFailure(
      statusCode: 412,
      envelope: APIErrorEnvelope(schema: "swift-edge-vision.error/v1", error: detail),
      responseETag: serverResource.etag
    )
  )
}
