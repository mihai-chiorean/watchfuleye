internal import Foundation

enum PendingFeedbackState: String, Codable, Sendable, Equatable {
  case pending
  case syncing
  case synced
  case conflict
  case failed
}

enum FeedbackSyncFailureKind: String, Codable, Sendable, Equatable {
  case connection
  case gatewayUnavailable
  case authentication
  case forbidden
  case validation
  case taxonomyVersion
  case protocolViolation
  case unknown
}

struct FeedbackSyncFailure: Codable, Sendable, Equatable {
  let kind: FeedbackSyncFailureKind
  let retryable: Bool
}

struct PendingFeedback: Codable, Sendable, Identifiable, Equatable {
  let id: String
  let eventKey: String
  let request: FeedbackRequest
  let encodedRequest: Data
  let createdAt: RFC3339Timestamp
  var state: PendingFeedbackState
  var baseResourceETag: String?
  var lastFailure: FeedbackSyncFailure?
  var serverResource: FeedbackResource?

  init(
    id: String,
    eventKey: String,
    request: FeedbackRequest,
    encodedRequest: Data,
    createdAt: RFC3339Timestamp,
    state: PendingFeedbackState,
    baseResourceETag: String? = nil,
    lastFailure: FeedbackSyncFailure? = nil,
    serverResource: FeedbackResource? = nil
  ) {
    self.id = id
    self.eventKey = eventKey
    self.request = request
    self.encodedRequest = encodedRequest
    self.createdAt = createdAt
    self.state = state
    self.baseResourceETag = baseResourceETag
    self.lastFailure = lastFailure
    self.serverResource = serverResource
  }
}

protocol PendingFeedbackStoring: Sendable {
  func save(_ feedback: PendingFeedback) async throws
  func saveIfCurrent(
    _ feedback: PendingFeedback,
    matchingOperationID: String
  ) async throws -> Bool
  func allFeedback() async throws -> [PendingFeedback]
  func removeAllFeedback() async throws
}

actor FilePendingFeedbackStore: PendingFeedbackStoring {
  private let fileURL: URL
  private let decoder = JSONDecoder()
  private let encoder: JSONEncoder

  init(fileURL: URL) {
    self.fileURL = fileURL
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    self.encoder = encoder
  }

  static func applicationSupport() throws -> FilePendingFeedbackStore {
    let manager = FileManager.default
    let root = try manager.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
    let directory = root.appending(path: "SEVLabeler", directoryHint: .isDirectory)
    return FilePendingFeedbackStore(fileURL: directory.appending(path: "pending-feedback.json"))
  }

  func save(_ feedback: PendingFeedback) throws {
    var values = try load()
    if let index = values.firstIndex(where: { $0.id == feedback.id }) {
      values[index] = feedback
    } else {
      values.append(feedback)
    }
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try encoder.encode(values).write(to: fileURL, options: [.atomic, .completeFileProtection])
  }

  func allFeedback() throws -> [PendingFeedback] {
    try load()
  }

  func removeAllFeedback() throws {
    guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else { return }
    try FileManager.default.removeItem(at: fileURL)
  }

  func saveIfCurrent(
    _ feedback: PendingFeedback,
    matchingOperationID: String
  ) throws -> Bool {
    var values = try load()
    guard let index = values.firstIndex(where: { $0.id == feedback.id }),
      values[index].request.operationID == matchingOperationID
    else {
      return false
    }
    values[index] = feedback
    try persist(values)
    return true
  }

  private func load() throws -> [PendingFeedback] {
    guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else {
      return []
    }
    return try decoder.decode([PendingFeedback].self, from: Data(contentsOf: fileURL))
  }

  private func persist(_ values: [PendingFeedback]) throws {
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try encoder.encode(values).write(to: fileURL, options: [.atomic, .completeFileProtection])
  }
}

actor InMemoryPendingFeedbackStore: PendingFeedbackStoring {
  private var values: [PendingFeedback] = []

  func save(_ feedback: PendingFeedback) {
    if let index = values.firstIndex(where: { $0.id == feedback.id }) {
      values[index] = feedback
    } else {
      values.append(feedback)
    }
  }

  func allFeedback() -> [PendingFeedback] {
    values
  }

  func removeAllFeedback() {
    values.removeAll(keepingCapacity: false)
  }

  func saveIfCurrent(
    _ feedback: PendingFeedback,
    matchingOperationID: String
  ) -> Bool {
    guard let index = values.firstIndex(where: { $0.id == feedback.id }),
      values[index].request.operationID == matchingOperationID
    else {
      return false
    }
    values[index] = feedback
    return true
  }
}
