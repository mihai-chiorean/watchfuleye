internal import CryptoKit
internal import Foundation

protocol FeedbackSyncing: Sendable {
  func syncPendingFeedback() async throws -> FeedbackSyncReport
}

struct FeedbackSyncReport: Sendable, Equatable {
  var synced = 0
  var conflicts = 0
  var failed = 0
  var superseded = 0
  var wasAlreadyRunning = false
}

/// Serializes durable feedback writes. It never reports a review as synced until
/// the gateway returns the matching resource ID.
actor FeedbackSyncEngine: FeedbackSyncing {
  private let submitter: any FeedbackSubmitting
  private let store: any PendingFeedbackStoring
  private let retryPolicy: NetworkRetryPolicy
  private var isRunning = false

  init(
    submitter: any FeedbackSubmitting,
    store: any PendingFeedbackStoring,
    retryPolicy: NetworkRetryPolicy = .feedbackWrite
  ) {
    self.submitter = submitter
    self.store = store
    self.retryPolicy = retryPolicy
  }

  func syncPendingFeedback() async throws -> FeedbackSyncReport {
    guard !isRunning else {
      return FeedbackSyncReport(wasAlreadyRunning: true)
    }
    isRunning = true
    defer { isRunning = false }

    let feedback = try await store.allFeedback().filter(Self.shouldAttempt)
    var report = FeedbackSyncReport()
    for pending in feedback {
      try Task.checkCancellation()
      switch try await sync(pending) {
      case .synced: report.synced += 1
      case .conflict: report.conflicts += 1
      case .failed: report.failed += 1
      case .superseded: report.superseded += 1
      case .pending, .syncing: break
      }
    }
    return report
  }

  private func sync(_ pending: PendingFeedback) async throws -> SyncOutcome {
    var value = pending
    value.state = .syncing
    value.lastFailure = nil
    let operationID = value.request.operationID
    guard
      try await store.saveIfCurrent(
        value,
        matchingOperationID: operationID
      )
    else {
      return .superseded
    }

    var attempt = 1
    while true {
      do {
        let response = try await submitter.submitFeedback(value)
        try Task.checkCancellation()
        guard Self.isMatchingAcknowledgement(response.resource, for: value) else {
          throw FeedbackSyncError.mismatchedResponse
        }
        value.state = .synced
        value.baseResourceETag = response.responseETag
        value.lastFailure = nil
        value.serverResource = response.resource
        return try await store.saveIfCurrent(value, matchingOperationID: operationID)
          ? .synced : .superseded
      } catch is CancellationError {
        value.state = .pending
        _ = try? await store.saveIfCurrent(value, matchingOperationID: operationID)
        throw CancellationError()
      } catch {
        if let acknowledged = Self.acknowledgedResource(from: error, for: value) {
          value.state = .synced
          value.baseResourceETag = acknowledged.etag
          value.lastFailure = nil
          value.serverResource = acknowledged
          return try await store.saveIfCurrent(value, matchingOperationID: operationID)
            ? .synced : .superseded
        }
        if Self.isConflict(error) {
          value.state = .conflict
          value.lastFailure = nil
          value.serverResource = Self.conflictingResource(from: error)
          return try await store.saveIfCurrent(value, matchingOperationID: operationID)
            ? .conflict : .superseded
        }
        if attempt < retryPolicy.maximumAttempts, Self.isTransient(error) {
          do {
            try await Task.sleep(for: retryPolicy.delay(afterAttempt: attempt))
          } catch is CancellationError {
            value.state = .pending
            _ = try? await store.saveIfCurrent(value, matchingOperationID: operationID)
            throw CancellationError()
          }
          attempt += 1
          continue
        }

        value.state = .failed
        value.lastFailure = Self.failureDescription(for: error)
        return try await store.saveIfCurrent(value, matchingOperationID: operationID)
          ? .failed : .superseded
      }
    }
  }

  nonisolated private static func shouldAttempt(_ feedback: PendingFeedback) -> Bool {
    switch feedback.state {
    case .pending, .syncing:
      true
    case .failed:
      feedback.lastFailure?.retryable ?? true
    case .synced, .conflict:
      false
    }
  }

  nonisolated private static func isConflict(_ error: any Error) -> Bool {
    guard let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError,
      failure.statusCode == 409 || failure.statusCode == 412,
      failure.envelope?.error.code == .preconditionFailed
    else { return false }
    return conflictingResource(from: error) != nil
  }

  nonisolated private static func isTransient(_ error: any Error) -> Bool {
    if error is CancellationError { return false }
    if let urlError = error as? URLError {
      return urlError.isRetryableConnectionFailure
    }
    guard let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError
    else { return false }
    return failure.isRetryable
  }

  nonisolated private static func isMatchingAcknowledgement(
    _ resource: FeedbackResource,
    for pending: PendingFeedback
  ) -> Bool {
    resource.feedbackID == pending.id
      && resource.lastOperationID == pending.request.operationID
      && resource.lastOperationPayloadSHA256.lowercased() == payloadDigest(for: pending)
      && resource.target == pending.request.target
      && resource.taxonomyVersion == pending.request.taxonomyVersion
      && resource.label == pending.request.label
  }

  nonisolated private static func acknowledgedResource(
    from error: any Error,
    for pending: PendingFeedback
  ) -> FeedbackResource? {
    guard let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError,
      failure.statusCode == 412,
      let envelope = failure.envelope,
      envelope.error.code == .preconditionFailed,
      let currentETag = envelope.error.currentETag,
      let responseETag = failure.responseETag,
      currentETag == responseETag,
      envelope.error.lastOperationID == pending.request.operationID,
      envelope.error.lastOperationPayloadSHA256?.lowercased() == payloadDigest(for: pending),
      case .feedback(let resource)? = envelope.error.currentResource,
      resource.etag == currentETag,
      isMatchingAcknowledgement(resource, for: pending)
    else {
      return nil
    }
    return resource
  }

  nonisolated private static func conflictingResource(
    from error: any Error
  ) -> FeedbackResource? {
    guard let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError,
      let envelope = failure.envelope,
      let currentETag = envelope.error.currentETag,
      currentETag == failure.responseETag,
      case .feedback(let resource)? = envelope.error.currentResource,
      resource.etag == currentETag
    else {
      return nil
    }
    return resource
  }

  nonisolated private static func payloadDigest(for pending: PendingFeedback) -> String {
    SHA256.hash(data: pending.encodedRequest)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  nonisolated private static func failureDescription(
    for error: any Error
  ) -> FeedbackSyncFailure {
    if let urlError = error as? URLError {
      return FeedbackSyncFailure(
        kind: .connection,
        retryable: urlError.isRetryableConnectionFailure
      )
    }
    if let apiError = error as? APIClientError,
      case .httpStatus(let failure) = apiError
    {
      let code = failure.envelope?.error.code
      let kind: FeedbackSyncFailureKind =
        switch (failure.statusCode, code) {
        case (401, _), (_, .unauthorized): .authentication
        case (403, _), (_, .forbidden): .forbidden
        case (_, .taxonomyVersionMismatch): .taxonomyVersion
        case (_, .preconditionFailed): .protocolViolation
        case (409, _), (412, _): .protocolViolation
        case (400...499, _), (_, .validationFailed), (_, .preconditionRequired): .validation
        case (_, .upstreamUnavailable), (500...599, _), (408, _), (429, _):
          .gatewayUnavailable
        default: .unknown
        }
      return FeedbackSyncFailure(kind: kind, retryable: failure.isRetryable)
    }
    if error is DecodingError || error is FeedbackSyncError {
      return FeedbackSyncFailure(kind: .protocolViolation, retryable: false)
    }
    if error is APIClientError {
      return FeedbackSyncFailure(kind: .protocolViolation, retryable: false)
    }
    return FeedbackSyncFailure(kind: .unknown, retryable: false)
  }
}

private enum SyncOutcome: Sendable, Equatable {
  case pending
  case syncing
  case synced
  case conflict
  case failed
  case superseded
}

enum FeedbackSyncError: Error, Sendable, Equatable {
  case mismatchedResponse
}

extension NetworkRetryPolicy {
  static let feedbackWrite = Self(
    maximumAttempts: 4,
    initialDelayMilliseconds: 750,
    maximumDelayMilliseconds: 6_000
  )
}
