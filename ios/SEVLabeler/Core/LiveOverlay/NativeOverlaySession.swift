internal import CryptoKit
internal import Foundation

enum NativeOverlayBuildGate {
  static var permitsRendering: Bool {
    #if DEBUG
      true
    #else
      false
    #endif
  }
}

enum NativeLiveSessionState: Sendable, Equatable {
  case idle
  case connecting
  case noFrameIdentity
  case waitingSameEpoch
  case synchronized
  case waitingMetadata
  case reconnecting
  case background
}

enum NativeOverlayClearReason: Sendable, Equatable {
  case transportNotRelay
  case missingEpoch
  case missingMetadata
  case emptyDetections
  case foreignEpoch
  case metadataUnavailable
  case conflict
}

enum NativeOverlayDecision: Sendable, Equatable {
  case boxes([LiveDetection])
  case clear(NativeOverlayClearReason)
}

enum BoundMetadataInsertion: Sendable, Equatable {
  case inserted
  case duplicate
  case foreignEpoch
  case rejected(OverlayIdentityValidation)
  case conflict
}

/// One-session exact-match authority. It owns no UI and no foreign WebRTC
/// object, so its lifecycle and wraparound behavior are deterministic in unit
/// tests and can be mirrored at the compositor's serialized draw boundary.
struct NativeOverlaySession: Sendable {
  private struct Entry: Sendable {
    let detections: [LiveDetection]
    let payloadDigest: Data
    let insertedAt: ContinuousClock.Instant
  }

  private let metadataCapacity: Int
  private let metadataRetention: Duration
  private let freshnessLimit: Duration
  private let startupFreshnessLimit: Duration
  private(set) var state: NativeLiveSessionState = .idle
  private(set) var generation: UInt64 = 0
  private(set) var boundEpoch: UUID?
  private var entries: [OverlayFrameIdentity: Entry] = [:]
  private var lastVideoAt: ContinuousClock.Instant?
  private var lastCurrentEpochMetadataAt: ContinuousClock.Instant?
  private var mediaExpectedAt: ContinuousClock.Instant?

  init(
    metadataCapacity: Int = 120,
    metadataRetention: Duration = .seconds(6),
    freshnessLimit: Duration = .milliseconds(500),
    startupFreshnessLimit: Duration = .seconds(3)
  ) {
    precondition(metadataCapacity > 0)
    precondition(metadataRetention >= .zero)
    precondition(freshnessLimit > .zero)
    precondition(startupFreshnessLimit >= freshnessLimit)
    self.metadataCapacity = metadataCapacity
    self.metadataRetention = metadataRetention
    self.freshnessLimit = freshnessLimit
    self.startupFreshnessLimit = startupFreshnessLimit
  }

  mutating func beginConnection() {
    fullTeardown(nextState: .connecting)
  }

  mutating func bind(
    answerEpoch: UUID?,
    at now: ContinuousClock.Instant = .now
  ) {
    clearOverlayAuthority()
    boundEpoch = answerEpoch
    mediaExpectedAt = now
    state = answerEpoch == nil ? .noFrameIdentity : .waitingSameEpoch
  }

  mutating func receiveVideo(at now: ContinuousClock.Instant) {
    lastVideoAt = now
  }

  mutating func insert(
    _ frame: DetectionFrame,
    at now: ContinuousClock.Instant
  ) -> BoundMetadataInsertion {
    purge(at: now)
    guard case .qualified(let identity) = frame.overlayIdentityValidation else {
      clearOverlayAuthority()
      state = .waitingMetadata
      return .rejected(frame.overlayIdentityValidation)
    }
    guard identity.streamEpoch == boundEpoch else {
      return .foreignEpoch
    }
    lastCurrentEpochMetadataAt = now
    guard let payloadDigest = Self.payloadDigest(frame) else {
      clearOverlayAuthority()
      state = .reconnecting
      return .conflict
    }
    if let existing = entries[identity] {
      guard existing.payloadDigest == payloadDigest else {
        clearOverlayAuthority()
        state = .reconnecting
        return .conflict
      }
      return .duplicate
    }
    if entries.count >= metadataCapacity,
      let oldest = entries.min(by: { $0.value.insertedAt < $1.value.insertedAt })?.key
    {
      entries.removeValue(forKey: oldest)
    }
    entries[identity] = Entry(
      detections: frame.detections,
      payloadDigest: payloadDigest,
      insertedAt: now
    )
    return .inserted
  }

  mutating func decision(
    forNativeTimestamp timestamp: Int32,
    at now: ContinuousClock.Instant
  ) -> NativeOverlayDecision {
    purge(at: now)
    guard let boundEpoch else { return .clear(.missingEpoch) }
    let identity = OverlayFrameIdentity(
      streamEpoch: boundEpoch,
      sourceRtpTimestamp90k: .init(bitPattern: timestamp)
    )
    guard let entry = entries[identity] else {
      return .clear(.missingMetadata)
    }
    state = .synchronized
    return entry.detections.isEmpty ? .clear(.emptyDetections) : .boxes(entry.detections)
  }

  mutating func evaluateFreshness(at now: ContinuousClock.Instant) {
    guard state != .idle, state != .background, state != .reconnecting else { return }
    if let mediaExpectedAt {
      if let lastVideoAt {
        if lastVideoAt.duration(to: now) >= freshnessLimit {
          fullTeardown(nextState: .reconnecting)
          return
        }
      } else if mediaExpectedAt.duration(to: now) >= startupFreshnessLimit {
        fullTeardown(nextState: .reconnecting)
        return
      }
    }
    if boundEpoch != nil, lastVideoAt != nil {
      let metadataReference = lastCurrentEpochMetadataAt ?? mediaExpectedAt
      if let metadataReference, metadataReference.duration(to: now) >= freshnessLimit {
        clearOverlayAuthority()
        state = .waitingMetadata
      }
    }
  }

  mutating func enterBackground() {
    fullTeardown(nextState: .background)
  }

  mutating func stop() {
    fullTeardown(nextState: .idle)
  }

  private mutating func fullTeardown(nextState: NativeLiveSessionState) {
    generation &+= 1
    boundEpoch = nil
    mediaExpectedAt = nil
    lastVideoAt = nil
    clearOverlayAuthority()
    state = nextState
  }

  private mutating func clearOverlayAuthority() {
    entries.removeAll(keepingCapacity: true)
    lastCurrentEpochMetadataAt = nil
  }

  private mutating func purge(at now: ContinuousClock.Instant) {
    entries = entries.filter { $0.value.insertedAt.duration(to: now) <= metadataRetention }
  }

  private static func payloadDigest(_ frame: DetectionFrame) -> Data? {
    if let sourcePayloadSHA256 = frame.sourcePayloadSHA256 {
      return sourcePayloadSHA256
    }
    // Directly decoded fixtures and focused value tests do not cross the SSE
    // boundary. Keep them deterministic while production frames always use
    // the digest of the original payload bytes attached by the gateway actor.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let encoded = try? encoder.encode(frame) else { return nil }
    return Data(SHA256.hash(data: encoded))
  }
}

struct NativeVideoPlayoutQueue<Element: Sendable>: Sendable {
  struct Item: Sendable {
    let value: Element
    let receivedAt: ContinuousClock.Instant
    let deadline: ContinuousClock.Instant
  }

  private(set) var items: [Item] = []
  private(set) var overflowDropCount = 0
  let target: Duration
  let capacity: Int

  init(target: Duration = .milliseconds(250), measuredSourceFPS: Double = 20) {
    precondition(target >= .milliseconds(250) && target <= .milliseconds(350))
    precondition(measuredSourceFPS > 0)
    self.target = target
    capacity = min(12, Int(ceil(0.35 * measuredSourceFPS)) + 2)
  }

  mutating func enqueue(_ value: Element, at now: ContinuousClock.Instant) {
    if items.count >= capacity {
      items.removeFirst()
      overflowDropCount += 1
    }
    items.append(Item(value: value, receivedAt: now, deadline: now.advanced(by: target)))
  }

  mutating func dequeueDue(at now: ContinuousClock.Instant) -> Item? {
    guard let first = items.first, first.deadline <= now else { return nil }
    return items.removeFirst()
  }

  mutating func removeAll() {
    items.removeAll(keepingCapacity: true)
  }
}
