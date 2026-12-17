internal import AVFoundation
internal import CryptoKit
internal import Foundation

struct DownloadedClip: Sendable, Equatable {
  let temporaryURL: URL
  let mimeType: String?
  let suggestedFilename: String?
}

protocol ClipDownloading: Sendable {
  func download(eventKey: String, playbackPath: String) async throws -> DownloadedClip
}

protocol ClipResumeDataStoring: Sendable {
  func resumeData(for eventKey: String) async throws -> Data?
  func saveResumeData(_ data: Data, for eventKey: String) async throws
  func clearResumeData(for eventKey: String) async
  func clearAllResumeData() async throws
}

protocol ClipValidating: Sendable {
  func validate(_ clip: DownloadedClip) async throws
}

protocol ClipCaching: Sendable {
  func cachedClip(for eventKey: String) async throws -> URL?
  func store(_ clip: DownloadedClip, for eventKey: String) async throws -> URL
  func discard(_ clip: DownloadedClip) async
  func removeClip(for eventKey: String) async throws
  func clear() async throws
}

protocol ClipProviding: Sendable {
  func localClip(for event: EventSummary) async throws -> URL
  /// Drops one event's cached file and resume data so the next request
  /// downloads it again, e.g. after the player rejected the cached file.
  func evictClip(for event: EventSummary) async throws
  func clearCache() async throws
}

/// Builds the only supported clip transport: an actor-owned download through
/// the configured private dashboard backend. It deliberately accepts no direct
/// camera address. The backend token, if any, travels only as an
/// Authorization header to that origin. URLSession resume data embeds the
/// original request and its headers, so with a token the resume data stays
/// in memory instead of the protected on-disk store.
struct GatewayClipRepositoryFactory: Sendable {
  let storageDirectory: URL

  func make(
    for endpoint: GatewayEndpoint?,
    maximumBytes: Int64 = ClipTransferPolicy.defaultMVP.maximumBytes
  ) -> (any ClipProviding)? {
    guard let endpoint else { return nil }
    let resumeStore: any ClipResumeDataStoring =
      endpoint.accessToken == nil
      ? ProtectedClipResumeStore(
        directory: storageDirectory.appending(path: "Resume", directoryHint: .isDirectory)
      )
      : InMemoryClipResumeStore()
    guard
      let downloader = try? URLSessionClipDownloader(
        baseURL: endpoint.baseURL,
        accessToken: endpoint.accessToken,
        allowsInsecureHTTP: endpoint.baseURL.scheme?.lowercased() == "http",
        resumeStore: resumeStore,
        policy: ClipTransferPolicy(
          maximumConcurrentDownloads: ClipTransferPolicy.defaultMVP.maximumConcurrentDownloads,
          maximumBytes: maximumBytes
        )
      )
    else {
      return nil
    }
    return LiveClipRepository(
      downloader: downloader,
      cache: ProtectedClipCache(
        directory: storageDirectory.appending(path: "Cache", directoryHint: .isDirectory)
      ),
      resumeStore: resumeStore
    )
  }
}

/// Coordinates one foreground clip request without creating an unstructured task.
/// Cancellation therefore travels from SwiftUI's view-scoped task through URLSession.
struct LiveClipRepository: ClipProviding, Sendable {
  private let downloader: any ClipDownloading
  private let validator: any ClipValidating
  private let cache: any ClipCaching
  private let resumeStore: (any ClipResumeDataStoring)?
  private let requestGate: ClipRequestGate

  init(
    downloader: any ClipDownloading,
    validator: any ClipValidating = AVFoundationClipValidator(),
    cache: any ClipCaching,
    resumeStore: (any ClipResumeDataStoring)? = nil,
    requestGate: ClipRequestGate = ClipRequestGate()
  ) {
    self.downloader = downloader
    self.validator = validator
    self.cache = cache
    self.resumeStore = resumeStore
    self.requestGate = requestGate
  }

  func localClip(for event: EventSummary) async throws -> URL {
    guard event.clip.status == .ready || event.clip.status == .partial,
      event.clip.playbackURL != nil
    else {
      throw ClipTransferError.unavailable
    }

    // One request per event at a time: a Retry issued right after Cancel waits
    // for the cancelled transfer to unwind instead of tripping the downloader's
    // per-event guard, and a waiter behind a completed download hits the cache.
    try await requestGate.acquire(event.eventKey)
    do {
      let url = try await gatedLocalClip(for: event)
      await requestGate.release(event.eventKey)
      return url
    } catch {
      await requestGate.release(event.eventKey)
      throw error
    }
  }

  private func gatedLocalClip(for event: EventSummary) async throws -> URL {
    guard let playbackPath = event.clip.playbackURL else {
      throw ClipTransferError.unavailable
    }

    if let cached = try await cache.cachedClip(for: event.eventKey) {
      return cached
    }

    try Task.checkCancellation()
    let downloaded = try await downloader.download(
      eventKey: event.eventKey,
      playbackPath: playbackPath
    )

    do {
      try Task.checkCancellation()
      try await validator.validate(downloaded)
      try Task.checkCancellation()
      return try await cache.store(downloaded, for: event.eventKey)
    } catch {
      await cache.discard(downloaded)
      throw error
    }
  }

  func evictClip(for event: EventSummary) async throws {
    // Gated so an eviction cannot delete a file an in-flight request for the
    // same event is about to hand to the player.
    try await requestGate.acquire(event.eventKey)
    do {
      try await cache.removeClip(for: event.eventKey)
      await resumeStore?.clearResumeData(for: event.eventKey)
      await requestGate.release(event.eventKey)
    } catch {
      await requestGate.release(event.eventKey)
      throw error
    }
  }

  func clearCache() async throws {
    try await cache.clear()
    try await resumeStore?.clearAllResumeData()
  }
}

/// Serializes clip requests per event key. Waiters resume in arrival order and
/// leave the queue with CancellationError when their task is cancelled.
actor ClipRequestGate {
  private struct Waiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
  }

  private var heldKeys: Set<String> = []
  private var waiters: [String: [Waiter]] = [:]

  func acquire(_ eventKey: String) async throws {
    guard heldKeys.contains(eventKey) else {
      heldKeys.insert(eventKey)
      return
    }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        enqueue(Waiter(id: id, continuation: continuation), for: eventKey)
      }
    } onCancel: {
      Task { await self.cancelWaiter(id, for: eventKey) }
    }
  }

  /// Hands the key to the next waiter, which then owns it, or frees it.
  func release(_ eventKey: String) {
    if var queue = waiters[eventKey], !queue.isEmpty {
      let next = queue.removeFirst()
      waiters[eventKey] = queue.isEmpty ? nil : queue
      next.continuation.resume()
    } else {
      heldKeys.remove(eventKey)
    }
  }

  func waiterCount(for eventKey: String) -> Int {
    waiters[eventKey]?.count ?? 0
  }

  private func enqueue(_ waiter: Waiter, for eventKey: String) {
    // A cancel that landed before the waiter queued has no entry to remove.
    if Task.isCancelled {
      waiter.continuation.resume(throwing: CancellationError())
    } else {
      waiters[eventKey, default: []].append(waiter)
    }
  }

  private func cancelWaiter(_ id: UUID, for eventKey: String) {
    guard var queue = waiters[eventKey],
      let index = queue.firstIndex(where: { $0.id == id })
    else { return }
    let waiter = queue.remove(at: index)
    waiters[eventKey] = queue.isEmpty ? nil : queue
    waiter.continuation.resume(throwing: CancellationError())
  }
}

struct ClipTransferPolicy: Sendable, Equatable {
  let maximumConcurrentDownloads: Int
  let maximumBytes: Int64

  static let defaultMVP = Self(
    maximumConcurrentDownloads: 2,
    maximumBytes: 512 * 1_024 * 1_024
  )
}

actor URLSessionClipDownloader: ClipDownloading {
  private let baseURL: URL
  private let authorization: GatewayAuthorization
  private let allowsInsecureHTTP: Bool
  private let session: URLSession
  private let resumeStore: (any ClipResumeDataStoring)?
  private let policy: ClipTransferPolicy
  private var activeEventKeys: Set<String> = []

  init(
    baseURL: URL,
    accessToken: GatewayAccessToken? = nil,
    allowsInsecureHTTP: Bool = false,
    configuration: URLSessionConfiguration = .ephemeral,
    resumeStore: (any ClipResumeDataStoring)? = nil,
    policy: ClipTransferPolicy = .defaultMVP
  ) throws {
    guard baseURL.host != nil else {
      throw ClipTransferError.invalidGatewayURL
    }
    guard baseURL.scheme == "https" || (allowsInsecureHTTP && baseURL.scheme == "http") else {
      throw ClipTransferError.insecureTransport
    }

    self.baseURL = baseURL
    let authorization = GatewayAuthorization(origin: baseURL, accessToken: accessToken)
    self.authorization = authorization
    self.allowsInsecureHTTP = allowsInsecureHTTP
    self.resumeStore = resumeStore
    self.policy = policy
    configuration.httpMaximumConnectionsPerHost = policy.maximumConcurrentDownloads
    configuration.timeoutIntervalForRequest = min(configuration.timeoutIntervalForRequest, 60)
    configuration.timeoutIntervalForResource = min(configuration.timeoutIntervalForResource, 300)
    session = authorization.makeSession(configuration: configuration)
  }

  deinit {
    session.invalidateAndCancel()
  }

  func download(eventKey: String, playbackPath: String) async throws -> DownloadedClip {
    guard !activeEventKeys.contains(eventKey),
      activeEventKeys.count < policy.maximumConcurrentDownloads
    else {
      throw ClipTransferError.transferLimitReached
    }
    activeEventKeys.insert(eventKey)
    defer { activeEventKeys.remove(eventKey) }

    let url = try Self.resolvePlaybackURL(
      playbackPath,
      relativeTo: baseURL,
      allowsInsecureHTTP: allowsInsecureHTTP
    )
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("video/*", forHTTPHeaderField: "Accept")
    authorization.authorize(&request)

    let transferResult: (URL, URLResponse)
    do {
      if let resumeData = try await resumeStore?.resumeData(for: eventKey) {
        do {
          transferResult = try await session.download(resumeFrom: resumeData)
        } catch {
          if Task.isCancelled || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
          }
          if let urlError = error as? URLError, urlError.isRetryableConnectionFailure {
            throw error
          }
          await resumeStore?.clearResumeData(for: eventKey)
          throw ClipTransferError.resumeDataRejected
        }
      } else {
        transferResult = try await session.download(for: request)
      }
    } catch {
      if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
        try? await resumeStore?.saveResumeData(resumeData, for: eventKey)
      }
      if Task.isCancelled || (error as? URLError)?.code == .cancelled {
        throw CancellationError()
      }
      throw error
    }
    let (temporaryURL, response) = transferResult
    await resumeStore?.clearResumeData(for: eventKey)
    do {
      try Task.checkCancellation()
      guard let httpResponse = response as? HTTPURLResponse else {
        throw ClipTransferError.invalidResponse
      }
      guard (200...299).contains(httpResponse.statusCode) else {
        throw ClipTransferError.httpStatus(httpResponse.statusCode)
      }
      guard
        httpResponse.expectedContentLength <= policy.maximumBytes
          || httpResponse.expectedContentLength == NSURLSessionTransferSizeUnknown
      else {
        throw ClipTransferError.fileTooLarge
      }

      let fileSize = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard fileSize > 0 else {
        throw ClipTransferError.emptyFile
      }
      guard Int64(fileSize) <= policy.maximumBytes else {
        throw ClipTransferError.fileTooLarge
      }

      return DownloadedClip(
        temporaryURL: temporaryURL,
        mimeType: httpResponse.mimeType,
        suggestedFilename: httpResponse.suggestedFilename
      )
    } catch {
      try? FileManager.default.removeItem(at: temporaryURL)
      throw error
    }
  }

  nonisolated static func resolvePlaybackURL(
    _ playbackPath: String,
    relativeTo baseURL: URL,
    allowsInsecureHTTP: Bool = false
  ) throws -> URL {
    guard baseURL.host != nil,
      let resolved = URL(string: playbackPath, relativeTo: baseURL)?.absoluteURL,
      resolved.user == nil,
      resolved.password == nil
    else {
      throw ClipTransferError.invalidPlaybackURL
    }

    let sameOrigin =
      resolved.scheme?.lowercased() == baseURL.scheme?.lowercased()
      && resolved.host?.lowercased() == baseURL.host?.lowercased()
      && resolved.port == baseURL.port
    guard sameOrigin else {
      throw ClipTransferError.crossOriginPlaybackURL
    }
    guard resolved.scheme == "https" || (allowsInsecureHTTP && resolved.scheme == "http") else {
      throw ClipTransferError.insecureTransport
    }
    return resolved
  }
}

struct AVFoundationClipValidator: ClipValidating, Sendable {
  @concurrent
  func validate(_ clip: DownloadedClip) async throws {
    // URLSession download files carry a meaningless .tmp name, and AVFoundation
    // picks the container from the extension. Override the MIME type with the
    // container the cache will store the file as, so the temporary name cannot
    // force isPlayable false, and validation matches playback.
    let asset = AVURLAsset(
      url: clip.temporaryURL,
      options: [AVURLAssetOverrideMIMETypeKey: ClipContainer(for: clip).mimeType]
    )
    let isPlayable = try await asset.load(.isPlayable)
    let duration = try await asset.load(.duration)
    guard isPlayable, duration.isNumeric, duration.seconds > 0 else {
      throw ClipTransferError.invalidMedia
    }
  }
}

/// The containers the protected cache stores. The validator and the cache both
/// resolve a download through this one mapping, so a clip is validated as the
/// same type it is later stored and played as: a supported response type wins,
/// else the suggested filename, else the MP4 default the gateway serves.
enum ClipContainer: Sendable, Equatable {
  case mp4
  case quickTime
  case m4v

  init(for clip: DownloadedClip) {
    switch clip.mimeType?.lowercased() {
    case "video/mp4": self = .mp4
    case "video/quicktime": self = .quickTime
    case "video/x-m4v": self = .m4v
    default:
      let sourceExtension = clip.suggestedFilename.map {
        URL(fileURLWithPath: $0).pathExtension.lowercased()
      }
      self =
        switch sourceExtension {
        case "mov": .quickTime
        case "m4v": .m4v
        default: .mp4
        }
    }
  }

  var mimeType: String {
    switch self {
    case .mp4: "video/mp4"
    case .quickTime: "video/quicktime"
    case .m4v: "video/x-m4v"
    }
  }

  var fileExtension: String {
    switch self {
    case .mp4: ".mp4"
    case .quickTime: ".mov"
    case .m4v: ".m4v"
    }
  }
}

struct ClipCachePolicy: Sendable, Equatable {
  let maximumAge: Duration
  let maximumBytes: Int64

  static let defaultMVP = Self(
    maximumAge: .seconds(7 * 24 * 60 * 60),
    maximumBytes: 2 * 1_024 * 1_024 * 1_024
  )
}

actor ProtectedClipCache: ClipCaching {
  private let directory: URL
  private let policy: ClipCachePolicy
  private let fileManager: FileManager

  init(
    directory: URL,
    policy: ClipCachePolicy = .defaultMVP,
    fileManager: FileManager = .default
  ) {
    self.directory = directory
    self.policy = policy
    self.fileManager = fileManager
  }

  func cachedClip(for eventKey: String) throws -> URL? {
    try prepareDirectory()
    let prefix = filenamePrefix(for: eventKey)
    guard let url = try cacheEntries().first(where: { $0.lastPathComponent.hasPrefix(prefix) })
    else {
      return nil
    }

    let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
    let modified = values.contentModificationDate ?? .distantPast
    let isExpired =
      Date().timeIntervalSince(modified) > Double(policy.maximumAge.components.seconds)
    guard let size = values.fileSize, size > 0, !isExpired else {
      try? fileManager.removeItem(at: url)
      return nil
    }
    try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path(percentEncoded: false))
    return url
  }

  func store(_ clip: DownloadedClip, for eventKey: String) throws -> URL {
    defer { try? fileManager.removeItem(at: clip.temporaryURL) }
    try prepareDirectory()

    let fileSize = try clip.temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard fileSize > 0 else {
      throw ClipTransferError.emptyFile
    }
    guard Int64(fileSize) <= policy.maximumBytes else {
      throw ClipTransferError.fileTooLarge
    }

    if let existing = try cachedClip(for: eventKey) {
      return existing
    }

    let destination = directory.appending(
      path: filenamePrefix(for: eventKey) + ClipContainer(for: clip).fileExtension,
      directoryHint: .notDirectory
    )
    try fileManager.moveItem(at: clip.temporaryURL, to: destination)
    try fileManager.setAttributes(
      [.protectionKey: FileProtectionType.complete],
      ofItemAtPath: destination.path(percentEncoded: false)
    )
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    var protectedURL = destination
    try protectedURL.setResourceValues(resourceValues)
    try evictIfNeeded(now: Date())
    return destination
  }

  func discard(_ clip: DownloadedClip) {
    try? fileManager.removeItem(at: clip.temporaryURL)
  }

  func removeClip(for eventKey: String) throws {
    guard fileManager.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
    let prefix = filenamePrefix(for: eventKey)
    for entry in try cacheEntries() where entry.lastPathComponent.hasPrefix(prefix) {
      try fileManager.removeItem(at: entry)
    }
  }

  func clear() throws {
    guard fileManager.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
    for entry in try cacheEntries() {
      try fileManager.removeItem(at: entry)
    }
  }

  private func prepareDirectory() throws {
    try fileManager.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete]
    )
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var protectedDirectory = directory
    try protectedDirectory.setResourceValues(values)
  }

  private func cacheEntries() throws -> [URL] {
    try fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ).filter {
      try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    }
  }

  private func evictIfNeeded(now: Date) throws {
    let maximumAgeSeconds = policy.maximumAge.components.seconds
    var entries: [(url: URL, modified: Date, size: Int64)] = []

    for url in try cacheEntries() {
      let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
      let modified = values.contentModificationDate ?? .distantPast
      if now.timeIntervalSince(modified) > Double(maximumAgeSeconds) {
        try fileManager.removeItem(at: url)
      } else {
        entries.append((url, modified, Int64(values.fileSize ?? 0)))
      }
    }

    var totalBytes = entries.reduce(Int64.zero) { $0 + $1.size }
    for entry in entries.sorted(by: { $0.modified < $1.modified })
    where totalBytes > policy.maximumBytes {
      try fileManager.removeItem(at: entry.url)
      totalBytes -= entry.size
    }
  }

  private func filenamePrefix(for eventKey: String) -> String {
    clipCacheIdentifier(for: eventKey)
  }
}

/// Resume data kept only for the life of the app process. Used when a token is
/// configured, because resume data carries the request's Authorization header.
actor InMemoryClipResumeStore: ClipResumeDataStoring {
  private var values: [String: Data] = [:]

  func resumeData(for eventKey: String) -> Data? { values[eventKey] }
  func saveResumeData(_ data: Data, for eventKey: String) { values[eventKey] = data }
  func clearResumeData(for eventKey: String) { values[eventKey] = nil }
  func clearAllResumeData() { values = [:] }
}

actor ProtectedClipResumeStore: ClipResumeDataStoring {
  private let directory: URL
  private let fileManager: FileManager
  private let policy: ClipResumePolicy

  init(
    directory: URL,
    policy: ClipResumePolicy = .defaultMVP,
    fileManager: FileManager = .default
  ) {
    self.directory = directory
    self.policy = policy
    self.fileManager = fileManager
  }

  func resumeData(for eventKey: String) throws -> Data? {
    try prepareDirectory()
    try evictIfNeeded(now: Date())
    let url = fileURL(for: eventKey)
    guard fileManager.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
    let data = try Data(contentsOf: url)
    guard !data.isEmpty, data.count <= policy.maximumEntryBytes else {
      try? fileManager.removeItem(at: url)
      return nil
    }
    try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path(percentEncoded: false))
    return data
  }

  func saveResumeData(_ data: Data, for eventKey: String) throws {
    guard !data.isEmpty, data.count <= policy.maximumEntryBytes else { return }
    try prepareDirectory()
    try data.write(to: fileURL(for: eventKey), options: [.atomic, .completeFileProtection])
    try evictIfNeeded(now: Date())
  }

  func clearResumeData(for eventKey: String) {
    try? fileManager.removeItem(at: fileURL(for: eventKey))
  }

  func clearAllResumeData() throws {
    guard fileManager.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
    for entry in try resumeEntries() {
      try fileManager.removeItem(at: entry)
    }
  }

  private func prepareDirectory() throws {
    try fileManager.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.complete]
    )
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var protectedDirectory = directory
    try protectedDirectory.setResourceValues(values)
  }

  private func fileURL(for eventKey: String) -> URL {
    directory.appending(path: clipCacheIdentifier(for: eventKey) + ".resume")
  }

  private func resumeEntries() throws -> [URL] {
    try fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ).filter {
      try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    }
  }

  private func evictIfNeeded(now: Date) throws {
    var entries: [(url: URL, modified: Date, size: Int64)] = []
    let maximumAgeSeconds = policy.maximumAge.components.seconds
    for url in try resumeEntries() {
      let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
      let modified = values.contentModificationDate ?? .distantPast
      let size = Int64(values.fileSize ?? 0)
      if now.timeIntervalSince(modified) > Double(maximumAgeSeconds)
        || size <= 0 || size > Int64(policy.maximumEntryBytes)
      {
        try fileManager.removeItem(at: url)
      } else {
        entries.append((url, modified, size))
      }
    }

    var totalBytes = entries.reduce(Int64.zero) { $0 + $1.size }
    var entryCount = entries.count
    for entry in entries.sorted(by: { $0.modified < $1.modified })
    where totalBytes > policy.maximumBytes || entryCount > policy.maximumEntryCount {
      try fileManager.removeItem(at: entry.url)
      totalBytes -= entry.size
      entryCount -= 1
    }
  }
}

struct ClipResumePolicy: Sendable, Equatable {
  let maximumAge: Duration
  let maximumBytes: Int64
  let maximumEntryCount: Int
  let maximumEntryBytes: Int

  static let defaultMVP = Self(
    maximumAge: .seconds(24 * 60 * 60),
    maximumBytes: 64 * 1_024 * 1_024,
    maximumEntryCount: 8,
    maximumEntryBytes: 16 * 1_024 * 1_024
  )
}

private func clipCacheIdentifier(for eventKey: String) -> String {
  let digest = SHA256.hash(data: Data(eventKey.utf8))
  return digest.map { String(format: "%02x", $0) }.joined()
}

enum ClipTransferError: Error, Sendable, Equatable {
  case unavailable
  case invalidGatewayURL
  case invalidPlaybackURL
  case crossOriginPlaybackURL
  case insecureTransport
  case invalidResponse
  case httpStatus(Int)
  case emptyFile
  case fileTooLarge
  case invalidMedia
  case resumeDataRejected
  case transferLimitReached
}

enum ClipFailureReason: Sendable, Equatable {
  case unavailable
  case connectionInterrupted
  case resumeRestartRequired
  case accessDenied
  /// `401`: the backend token is missing or wrong. Retrying cannot help;
  /// saving a new token rebuilds the clip transport.
  case tokenRejected
  case noLongerAvailable
  case gatewayUnavailable
  case unsafeLocation
  case invalidContent
  case tooLarge
  case protectedStorage
  case unknown

  var isRetryable: Bool {
    switch self {
    case .connectionInterrupted, .resumeRestartRequired, .accessDenied, .gatewayUnavailable,
      .invalidContent, .protectedStorage, .unknown:
      true
    case .unavailable, .tokenRejected, .noLongerAvailable, .unsafeLocation, .tooLarge:
      false
    }
  }

  var canClearCache: Bool { self == .protectedStorage }

  nonisolated static func classify(_ error: any Error) -> Self {
    if let transferError = error as? ClipTransferError {
      return switch transferError {
      case .unavailable: .unavailable
      case .invalidGatewayURL, .invalidPlaybackURL, .crossOriginPlaybackURL, .insecureTransport:
        .unsafeLocation
      case .httpStatus(401): .tokenRejected
      case .httpStatus(403): .accessDenied
      case .httpStatus(let status) where status == 404 || status == 410: .noLongerAvailable
      case .httpStatus(let status)
      where status == 408 || status == 429
        || (500...599).contains(status):
        .gatewayUnavailable
      case .emptyFile, .invalidMedia, .invalidResponse, .httpStatus: .invalidContent
      case .fileTooLarge: .tooLarge
      case .resumeDataRejected: .resumeRestartRequired
      case .transferLimitReached: .connectionInterrupted
      }
    }
    if let urlError = error as? URLError, urlError.isRetryableConnectionFailure {
      return .connectionInterrupted
    }
    if (error as NSError).domain == NSCocoaErrorDomain {
      return .protectedStorage
    }
    return .unknown
  }
}
