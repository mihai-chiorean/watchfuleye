internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Protected clip transfer")
struct ClipRepositoryTests {
  @Test
  func `gateway relative URLs stay on the authenticated origin`() throws {
    let baseURL = try #require(URL(string: "https://gateway.example"))
    let resolved = try URLSessionClipDownloader.resolvePlaybackURL(
      "/api/v1/events/event-key/clip",
      relativeTo: baseURL
    )

    #expect(resolved.absoluteString == "https://gateway.example/api/v1/events/event-key/clip")
    #expect(throws: ClipTransferError.crossOriginPlaybackURL) {
      try URLSessionClipDownloader.resolvePlaybackURL(
        "https://device.example/clip.mp4",
        relativeTo: baseURL
      )
    }
  }

  @Test
  func `release clip transport rejects plaintext HTTP`() throws {
    let baseURL = try #require(URL(string: "http://gateway.example"))

    #expect(throws: ClipTransferError.insecureTransport) {
      try URLSessionClipDownloader.resolvePlaybackURL(
        "/api/v1/events/event-key/clip",
        relativeTo: baseURL
      )
    }
  }

  @Test
  func `cache hit avoids a network transfer`() async throws {
    let event = try await playableEvent()
    let cachedURL = URL(fileURLWithPath: "/protected/cache/clip.mp4")
    let downloader = RecordingClipDownloader()
    let cache = StubClipCache(cachedURL: cachedURL)
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: cache
    )

    let result = try await repository.localClip(for: event)

    #expect(result == cachedURL)
    #expect(await downloader.downloadCount == 0)
  }

  @Test
  func `view task cancellation reaches an in-flight download`() async throws {
    let event = try await playableEvent()
    let downloader = BlockingClipDownloader()
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: StubClipCache(cachedURL: nil)
    )
    let task = Task { try await repository.localClip(for: event) }

    await downloader.waitUntilStarted()
    task.cancel()

    await #expect(throws: CancellationError.self) {
      try await task.value
    }
    #expect(await downloader.observedCancellation)
  }

  @Test
  func `concurrent stores converge on one protected cache file`() async throws {
    let event = try await playableEvent()
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVLabelerTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }

    let downloader = RecordingClipDownloader(payload: Data("clip bytes".utf8))
    let cache = ProtectedClipCache(
      directory: testRoot,
      policy: ClipCachePolicy(maximumAge: .seconds(60), maximumBytes: 1_024)
    )
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: cache
    )

    async let first = repository.localClip(for: event)
    async let second = repository.localClip(for: event)
    let results = try await (first, second)

    #expect(results.0 == results.1)
    #expect(try Data(contentsOf: results.0) == Data("clip bytes".utf8))
    #expect(
      try FileManager.default.contentsOfDirectory(at: testRoot, includingPropertiesForKeys: nil)
        .count == 1
    )
    let values = try results.0.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
  }

  @Test
  func `oversized clips are discarded instead of returning an evicted path`() async throws {
    let event = try await playableEvent()
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVLabelerTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }

    let repository = LiveClipRepository(
      downloader: RecordingClipDownloader(payload: Data("too many bytes".utf8)),
      validator: AcceptingClipValidator(),
      cache: ProtectedClipCache(
        directory: testRoot,
        policy: ClipCachePolicy(maximumAge: .seconds(60), maximumBytes: 4)
      )
    )

    await #expect(throws: ClipTransferError.fileTooLarge) {
      try await repository.localClip(for: event)
    }
    #expect(
      try FileManager.default.contentsOfDirectory(at: testRoot, includingPropertiesForKeys: nil)
        .isEmpty
    )
  }

  @Test
  func `resume data survives recreation and clears after completion`() async throws {
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVResumeTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }
    let eventKey = "event-key"
    let data = Data("opaque resume data".utf8)

    try await ProtectedClipResumeStore(directory: testRoot).saveResumeData(data, for: eventKey)
    let recreatedStore = ProtectedClipResumeStore(directory: testRoot)

    #expect(try await recreatedStore.resumeData(for: eventKey) == data)
    await recreatedStore.clearResumeData(for: eventKey)
    #expect(try await recreatedStore.resumeData(for: eventKey) == nil)
  }

  @Test
  func `resume data is bounded by age count aggregate bytes and explicit clearing`() async throws {
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVResumePolicyTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }
    let store = ProtectedClipResumeStore(
      directory: testRoot,
      policy: ClipResumePolicy(
        maximumAge: .seconds(60),
        maximumBytes: 8,
        maximumEntryCount: 2,
        maximumEntryBytes: 8
      )
    )

    try await store.saveResumeData(Data(repeating: 1, count: 4), for: "first")
    try await store.saveResumeData(Data(repeating: 2, count: 4), for: "second")
    try await store.saveResumeData(Data(repeating: 3, count: 4), for: "third")

    let entries = try FileManager.default.contentsOfDirectory(
      at: testRoot,
      includingPropertiesForKeys: [.fileSizeKey]
    )
    #expect(entries.count == 2)
    let totalBytes = try entries.reduce(Int64.zero) { total, url in
      total + Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
    #expect(totalBytes <= 8)

    let oldest = try #require(entries.first)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -120)],
      ofItemAtPath: oldest.path(percentEncoded: false)
    )
    _ = try await store.resumeData(for: "third")
    let afterAgeEviction = try FileManager.default.contentsOfDirectory(
      at: testRoot,
      includingPropertiesForKeys: nil
    )
    #expect(afterAgeEviction.count == 1)

    try await store.clearAllResumeData()
    #expect(
      try FileManager.default.contentsOfDirectory(
        at: testRoot,
        includingPropertiesForKeys: nil
      ).isEmpty
    )
  }

  @Test
  func `clearing clip storage also removes resumable transfer data`() async throws {
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVResumeClearTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }
    let resumeStore = ProtectedClipResumeStore(directory: testRoot)
    try await resumeStore.saveResumeData(Data("resume".utf8), for: "event")
    let repository = LiveClipRepository(
      downloader: RecordingClipDownloader(),
      validator: AcceptingClipValidator(),
      cache: StubClipCache(cachedURL: nil),
      resumeStore: resumeStore
    )

    try await repository.clearCache()

    #expect(try await resumeStore.resumeData(for: "event") == nil)
  }

  @Test
  func `clip failures expose only valid recovery actions`() {
    #expect(ClipFailureReason.classify(URLError(.networkConnectionLost)) == .connectionInterrupted)
    #expect(ClipFailureReason.classify(ClipTransferError.httpStatus(503)) == .gatewayUnavailable)
    #expect(ClipFailureReason.classify(ClipTransferError.httpStatus(404)) == .noLongerAvailable)
    #expect(ClipFailureReason.classify(ClipTransferError.crossOriginPlaybackURL) == .unsafeLocation)
    #expect(ClipFailureReason.classify(ClipTransferError.fileTooLarge) == .tooLarge)
    #expect(
      ClipFailureReason.classify(ClipTransferError.resumeDataRejected) == .resumeRestartRequired
    )
    #expect(ClipFailureReason.resumeRestartRequired.isRetryable)
    #expect(!ClipFailureReason.noLongerAvailable.isRetryable)
    #expect(!ClipFailureReason.unsafeLocation.isRetryable)
  }

  @Test
  func `a tmp-named H.264 download passes validation`() async throws {
    let fixture = try ClipFixtureSupport.url(named: "clip-fixture")
    let temporaryURL = FileManager.default.temporaryDirectory
      .appending(path: "CFNetworkDownload_\(UUID().uuidString).tmp")
    try FileManager.default.copyItem(at: fixture, to: temporaryURL)
    defer { try? FileManager.default.removeItem(at: temporaryURL) }

    let validator = AVFoundationClipValidator()
    // The transfer's response MIME type must override the meaningless .tmp name:
    // the same bytes as CFNetworkDownload_*.tmp used to load as
    // isPlayable == false and were discarded.
    try await validator.validate(
      DownloadedClip(temporaryURL: temporaryURL, mimeType: "video/mp4", suggestedFilename: nil)
    )
    // With no response type, the suggested filename picks the container.
    try await validator.validate(
      DownloadedClip(temporaryURL: temporaryURL, mimeType: nil, suggestedFilename: "clip.mp4")
    )
  }

  @Test
  func `garbage under a tmp name is still rejected`() async throws {
    let temporaryURL = FileManager.default.temporaryDirectory
      .appending(path: "CFNetworkDownload_\(UUID().uuidString).tmp")
    try Data("not a video container".utf8).write(to: temporaryURL, options: .atomic)
    defer { try? FileManager.default.removeItem(at: temporaryURL) }

    await #expect(throws: (any Error).self) {
      try await AVFoundationClipValidator().validate(
        DownloadedClip(temporaryURL: temporaryURL, mimeType: "video/mp4", suggestedFilename: nil)
      )
    }
  }

  @Test
  func `evicting a clip makes the next request download it again`() async throws {
    let event = try await playableEvent()
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "SEVEvictTests-\(UUID().uuidString)",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot) }
    let downloader = RecordingClipDownloader(payload: Data("clip bytes".utf8))
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: ProtectedClipCache(
        directory: testRoot,
        policy: ClipCachePolicy(maximumAge: .seconds(60), maximumBytes: 1_024)
      )
    )

    let first = try await repository.localClip(for: event)
    _ = try await repository.localClip(for: event)
    #expect(await downloader.downloadCount == 1)

    try await repository.evictClip(for: event)
    #expect(!FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))

    _ = try await repository.localClip(for: event)
    #expect(await downloader.downloadCount == 2)
  }

  @Test
  func `validation and cache resolve the same container`() {
    func clip(_ mimeType: String?, _ filename: String?) -> DownloadedClip {
      DownloadedClip(
        temporaryURL: URL(fileURLWithPath: "/tmp/CFNetworkDownload_x.tmp"),
        mimeType: mimeType,
        suggestedFilename: filename
      )
    }

    #expect(ClipContainer(for: clip("video/mp4", "clip.mov")) == .mp4)
    #expect(ClipContainer(for: clip("video/quicktime", nil)).fileExtension == ".mov")
    #expect(ClipContainer(for: clip("video/x-m4v", nil)).mimeType == "video/x-m4v")
    #expect(ClipContainer(for: clip(nil, "clip.MOV")) == .quickTime)
    // Unsupported media types never reach AVFoundation as themselves: the file
    // is validated as the MP4 it would be stored as.
    #expect(ClipContainer(for: clip("video/webm", nil)) == .mp4)
    #expect(ClipContainer(for: clip("video/mp2t", "clip.ts")).mimeType == "video/mp4")
  }

  @Test
  func `retry right after cancel waits for the cancelled transfer instead of failing`()
    async throws
  {
    let event = try await playableEvent()
    let downloader = SlowCancellingClipDownloader()
    let gate = ClipRequestGate()
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: StubClipCache(cachedURL: nil),
      requestGate: gate
    )

    let cancelled = Task { try await repository.localClip(for: event) }
    await downloader.waitUntilFirstStarted()
    cancelled.cancel()

    let retried = Task { try await repository.localClip(for: event) }
    try await waitUntil { await gate.waiterCount(for: event.eventKey) > 0 }
    await downloader.finishCancelledTransfer()

    await #expect(throws: CancellationError.self) {
      try await cancelled.value
    }
    _ = try await retried.value
    #expect(await downloader.downloadCount == 2)
  }

  @Test
  func `a cancelled waiter leaves the gate without blocking later requests`() async throws {
    let gate = ClipRequestGate()
    try await gate.acquire("event")

    let waiter = Task { try await gate.acquire("event") }
    try await waitUntil { await gate.waiterCount(for: "event") > 0 }
    waiter.cancel()
    await #expect(throws: CancellationError.self) {
      try await waiter.value
    }
    #expect(await gate.waiterCount(for: "event") == 0)

    await gate.release("event")
    try await gate.acquire("event")
    await gate.release("event")
  }

  @Test
  func `cache paths with spaces store and reuse the clip`() async throws {
    // On device the cache lives under "Application Support"; percent-encoded
    // paths made every attribute write fail with NSFileNoSuchFileError (4).
    let event = try await playableEvent()
    let testRoot = FileManager.default.temporaryDirectory.appending(
      path: "Edge Vision Cache \(UUID().uuidString)/Protected Clips",
      directoryHint: .isDirectory
    )
    defer { try? FileManager.default.removeItem(at: testRoot.deletingLastPathComponent()) }
    let downloader = RecordingClipDownloader(payload: Data("clip bytes".utf8))
    let repository = LiveClipRepository(
      downloader: downloader,
      validator: AcceptingClipValidator(),
      cache: ProtectedClipCache(
        directory: testRoot,
        policy: ClipCachePolicy(maximumAge: .seconds(60), maximumBytes: 1_024)
      )
    )

    let stored = try await repository.localClip(for: event)
    let reused = try await repository.localClip(for: event)

    #expect(stored == reused)
    #expect(try Data(contentsOf: reused) == Data("clip bytes".utf8))
    #expect(await downloader.downloadCount == 1)
  }

  /// Polls a condition with a deadline so a gate regression fails instead of hanging.
  private func waitUntil(
    _ condition: () async -> Bool,
    timeout: Duration = .seconds(5)
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
      guard ContinuousClock.now < deadline else {
        Issue.record("condition not met within \(timeout)")
        throw CancellationError()
      }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func playableEvent() async throws -> EventSummary {
    let records = try await FixtureTestSupport.repository.loadEvents()
    return try #require(
      records.first { $0.fixtureName == "interaction-observed" }?.detail.event
    )
  }
}

private struct AcceptingClipValidator: ClipValidating, Sendable {
  func validate(_: DownloadedClip) async throws {}
}

/// Resolves the committed clip fixture from the test bundle when the project
/// copies it there, else from the checked-out Tests/Fixtures directory.
private enum ClipFixtureSupport {
  static func url(named name: String) throws -> URL {
    if let bundled = Bundle(for: BundleToken.self).url(forResource: name, withExtension: "mp4") {
      return bundled
    }
    let sourceTreeFixture = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .appending(path: "Fixtures/\(name).mp4")
    guard FileManager.default.fileExists(atPath: sourceTreeFixture.path(percentEncoded: false)) else {
      throw ClipRepositoryFixtureError.missingFixture(name)
    }
    return sourceTreeFixture
  }
}

private enum ClipRepositoryFixtureError: Error {
  case missingFixture(String)
}

private final class BundleToken {}

private actor RecordingClipDownloader: ClipDownloading {
  private(set) var downloadCount = 0
  private let payload: Data

  init(payload: Data = Data()) {
    self.payload = payload
  }

  func download(eventKey _: String, playbackPath _: String) throws -> DownloadedClip {
    downloadCount += 1
    let url = FileManager.default.temporaryDirectory.appending(
      path: "SEVClip-\(UUID().uuidString).mp4"
    )
    try payload.write(to: url, options: .atomic)
    return DownloadedClip(
      temporaryURL: url,
      mimeType: "video/mp4",
      suggestedFilename: "clip.mp4"
    )
  }
}

private actor BlockingClipDownloader: ClipDownloading {
  private(set) var observedCancellation = false
  private var started = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []

  func download(eventKey _: String, playbackPath _: String) async throws -> DownloadedClip {
    started = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }

    do {
      try await Task.sleep(for: .seconds(60))
      throw ClipTransferError.emptyFile
    } catch is CancellationError {
      observedCancellation = true
      throw CancellationError()
    }
  }

  func waitUntilStarted() async {
    if started { return }
    await withCheckedContinuation { continuation in
      startWaiters.append(continuation)
    }
  }
}

/// Mimics URLSessionClipDownloader's per-event guard, and keeps the first
/// transfer registered after cancellation until the test lets it unwind, like
/// URLSession delivering a cancel asynchronously.
private actor SlowCancellingClipDownloader: ClipDownloading {
  private(set) var downloadCount = 0
  private var activeEventKeys: Set<String> = []
  private var firstStarted = false
  private var firstStartWaiters: [CheckedContinuation<Void, Never>] = []
  private var unwindContinuation: CheckedContinuation<Void, Never>?
  private var unwindReleased = false

  func download(eventKey: String, playbackPath _: String) async throws -> DownloadedClip {
    guard !activeEventKeys.contains(eventKey) else {
      throw ClipTransferError.transferLimitReached
    }
    activeEventKeys.insert(eventKey)
    defer { activeEventKeys.remove(eventKey) }
    downloadCount += 1

    if downloadCount == 1 {
      firstStarted = true
      for waiter in firstStartWaiters { waiter.resume() }
      firstStartWaiters.removeAll()
      // Returns as soon as the test cancels the request.
      try? await Task.sleep(for: .seconds(10))
      if !unwindReleased {
        await withCheckedContinuation { unwindContinuation = $0 }
      }
      throw CancellationError()
    }

    let url = FileManager.default.temporaryDirectory.appending(
      path: "SEVClip-\(UUID().uuidString).mp4"
    )
    try Data("clip bytes".utf8).write(to: url, options: .atomic)
    return DownloadedClip(temporaryURL: url, mimeType: "video/mp4", suggestedFilename: nil)
  }

  func waitUntilFirstStarted() async {
    if firstStarted { return }
    await withCheckedContinuation { firstStartWaiters.append($0) }
  }

  func finishCancelledTransfer() {
    unwindReleased = true
    unwindContinuation?.resume()
    unwindContinuation = nil
  }
}

private actor StubClipCache: ClipCaching {
  private let cachedURL: URL?

  init(cachedURL: URL?) {
    self.cachedURL = cachedURL
  }

  func cachedClip(for _: String) -> URL? {
    cachedURL
  }

  func store(_ clip: DownloadedClip, for _: String) -> URL {
    clip.temporaryURL
  }

  func discard(_: DownloadedClip) {}

  func removeClip(for _: String) {}

  func clear() {}
}
