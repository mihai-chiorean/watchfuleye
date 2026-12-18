internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Native overlay session safety")
struct NativeOverlaySessionTests {
  private let epoch = UUID(uuidString: "de305d54-75b4-431b-adb2-eb6b9e546014")!

  @Test
  func `high bit and wrap timestamps join by exact unsigned bit pattern`() throws {
    var session = NativeOverlaySession()
    let start = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    let vectors: [(Int32, UInt32)] = [
      (.max, 2_147_483_647),
      (.min, 2_147_483_648),
      (-1, 4_294_967_295),
      (0, 0),
    ]
    for (index, vector) in vectors.enumerated() {
      let now = start.advanced(by: .milliseconds(index))
      #expect(session.insert(try frame(timestamp: vector.1), at: now) == .inserted)
      guard case .boxes(let detections) = session.decision(forNativeTimestamp: vector.0, at: now)
      else {
        Issue.record("expected exact match for \(vector.1)")
        continue
      }
      #expect(detections.count == 1)
    }
  }

  @Test
  func `same timestamp from a different epoch never matches`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)
    let foreign = UUID(uuidString: "2f1c6ca4-d4fa-4d3c-bb69-bce8bba99719")!

    #expect(session.insert(try frame(epoch: foreign, timestamp: 42), at: now) == .foreignEpoch)
    #expect(session.decision(forNativeTimestamp: 42, at: now) == .clear(.missingMetadata))
  }

  @Test
  func `foreign metadata is ignored while unavailable metadata clears prior authority`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock.now
    session.beginConnection()
    session.bind(answerEpoch: epoch)
    #expect(session.insert(try frame(timestamp: 42), at: now) == .inserted)

    let foreign = UUID(uuidString: "2f1c6ca4-d4fa-4d3c-bb69-bce8bba99719")!
    #expect(session.insert(try frame(epoch: foreign, timestamp: 43), at: now) == .foreignEpoch)
    #expect(session.decision(forNativeTimestamp: 42, at: now) != .clear(.missingMetadata))

    #expect(session.insert(try unavailableFrame(), at: now) == .rejected(.unavailable))
    #expect(session.state == .waitingMetadata)
    #expect(session.decision(forNativeTimestamp: 42, at: now) == .clear(.missingMetadata))
  }

  @Test
  func `watchdogs detect video or metadata that never arrives`() {
    let start = ContinuousClock.now

    var noVideo = NativeOverlaySession()
    noVideo.beginConnection()
    noVideo.bind(answerEpoch: epoch, at: start)
    noVideo.evaluateFreshness(at: start.advanced(by: .milliseconds(500)))
    #expect(noVideo.state == .waitingSameEpoch)
    noVideo.evaluateFreshness(at: start.advanced(by: .seconds(3)))
    #expect(noVideo.state == .reconnecting)

    var noMetadata = NativeOverlaySession()
    noMetadata.beginConnection()
    noMetadata.bind(answerEpoch: epoch, at: start)
    noMetadata.receiveVideo(at: start.advanced(by: .milliseconds(250)))
    noMetadata.evaluateFreshness(at: start.advanced(by: .milliseconds(500)))
    #expect(noMetadata.state == .waitingMetadata)
    #expect(noMetadata.boundEpoch == epoch)
  }

  @Test
  func `empty detections are an explicit synchronized clear`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    #expect(session.insert(try frame(timestamp: 42, hasDetection: false), at: now) == .inserted)
    #expect(session.decision(forNativeTimestamp: 42, at: now) == .clear(.emptyDetections))
    #expect(session.state == .synchronized)
  }

  @Test
  func `metadata expires before lookup and ring remains bounded`() throws {
    var session = NativeOverlaySession(metadataCapacity: 2, metadataRetention: .seconds(6))
    let start = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    #expect(session.insert(try frame(timestamp: 1), at: start) == .inserted)
    #expect(
      session.insert(try frame(timestamp: 2), at: start.advanced(by: .milliseconds(1))) == .inserted
    )
    #expect(
      session.insert(try frame(timestamp: 3), at: start.advanced(by: .milliseconds(2))) == .inserted
    )
    #expect(
      session.decision(forNativeTimestamp: 1, at: start.advanced(by: .milliseconds(2)))
        == .clear(.missingMetadata))
    #expect(
      session.decision(forNativeTimestamp: 2, at: start.advanced(by: .seconds(7)))
        == .clear(.missingMetadata))
  }

  @Test
  func `conflicting metadata tears down overlay authority`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    #expect(session.insert(try frame(timestamp: 42, confidence: 0.9), at: now) == .inserted)
    #expect(session.insert(try frame(timestamp: 42, confidence: 0.8), at: now) == .conflict)
    #expect(session.state == .reconnecting)
    #expect(session.decision(forNativeTimestamp: 42, at: now) == .clear(.missingMetadata))
  }

  @Test
  func `same tuple with changed non-render payload is an integrity conflict`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock.now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    #expect(session.insert(try frame(timestamp: 42, timestampMs: 100), at: now) == .inserted)
    #expect(session.insert(try frame(timestamp: 42, timestampMs: 101), at: now) == .conflict)
  }

  @Test
  func `source payload digest catches changes in unknown additive fields`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock.now
    session.beginConnection()
    session.bind(answerEpoch: epoch)

    let first = try frame(timestamp: 42).attachingSourcePayloadSHA256(Data(repeating: 1, count: 32))
    let changed = try frame(timestamp: 42).attachingSourcePayloadSHA256(
      Data(repeating: 2, count: 32))
    #expect(session.insert(first, at: now) == .inserted)
    #expect(session.insert(changed, at: now) == .conflict)
  }

  @Test
  func `video and metadata watchdogs have separate teardown owners`() throws {
    let start = ContinuousClock().now
    var metadataFault = NativeOverlaySession()
    metadataFault.beginConnection()
    metadataFault.bind(answerEpoch: epoch)
    metadataFault.receiveVideo(at: start.advanced(by: .milliseconds(400)))
    #expect(metadataFault.insert(try frame(timestamp: 42), at: start) == .inserted)
    metadataFault.evaluateFreshness(at: start.advanced(by: .milliseconds(501)))
    #expect(metadataFault.state == .waitingMetadata)
    #expect(metadataFault.boundEpoch == epoch)

    var videoFault = NativeOverlaySession()
    videoFault.beginConnection()
    videoFault.bind(answerEpoch: epoch)
    videoFault.receiveVideo(at: start)
    #expect(
      videoFault.insert(try frame(timestamp: 42), at: start.advanced(by: .milliseconds(400)))
        == .inserted)
    videoFault.evaluateFreshness(at: start.advanced(by: .milliseconds(501)))
    #expect(videoFault.state == .reconnecting)
    #expect(videoFault.boundEpoch == nil)
  }

  @Test
  func `background clears epoch and a new generation cannot resume old state`() throws {
    var session = NativeOverlaySession()
    let now = ContinuousClock().now
    session.beginConnection()
    session.bind(answerEpoch: epoch)
    #expect(session.insert(try frame(timestamp: 42), at: now) == .inserted)
    let generation = session.generation

    session.enterBackground()

    #expect(session.state == .background)
    #expect(session.generation == generation + 1)
    #expect(session.boundEpoch == nil)
    #expect(session.decision(forNativeTimestamp: 42, at: now) == .clear(.missingEpoch))
  }

  @Test
  func `playout queue clamps depth drops oldest and waits for deadline`() {
    let start = ContinuousClock().now
    var queue = NativeVideoPlayoutQueue<Int>(target: .milliseconds(250), measuredSourceFPS: 20)
    #expect(queue.capacity == 9)
    for value in 0..<10 {
      queue.enqueue(value, at: start)
    }
    #expect(queue.items.count == 9)
    #expect(queue.overflowDropCount == 1)
    #expect(queue.dequeueDue(at: start.advanced(by: .milliseconds(249))) == nil)
    #expect(queue.dequeueDue(at: start.advanced(by: .milliseconds(250)))?.value == 1)

    let capped = NativeVideoPlayoutQueue<Int>(target: .milliseconds(350), measuredSourceFPS: 120)
    #expect(capped.capacity == 12)
    #expect(AtomicWebRTCMetalView.frameCapacity == 9)
    #expect(AtomicWebRTCMetalView.maxInFlightFrames == 2)
    #expect(AtomicWebRTCMetalView.retainedFrameHardCap == 12)
    #expect(
      AtomicWebRTCMetalView.maxRetainedFrameBytes
        * AtomicWebRTCMetalView.retainedFrameHardCap
        <= AtomicWebRTCMetalView.pixelBufferPoolByteCap
    )
  }

  private func frame(
    epoch: UUID? = nil,
    timestamp: UInt32,
    hasDetection: Bool = true,
    confidence: Double = 0.9,
    timestampMs: Int64? = nil
  ) throws -> DetectionFrame {
    let detections =
      hasDetection
      ? "[{\"classId\":1,\"confidence\":\(confidence),\"x\":1,\"y\":2,\"w\":3,\"h\":4}]"
      : "[]"
    let json = """
      {
        "schema": "swift-edge-vision.detection-frame/v2",
        "overlayIdentityStatus": "valid",
        "streamEpoch": "\((epoch ?? self.epoch).uuidString.lowercased())",
        "sourceRtpTimestamp90k": \(timestamp),
        "timestampMs": \(timestampMs.map(String.init) ?? "null"),
        "detections": \(detections)
      }
      """
    return try JSONDecoder().decode(DetectionFrame.self, from: Data(json.utf8))
  }

  private func unavailableFrame() throws -> DetectionFrame {
    try JSONDecoder().decode(
      DetectionFrame.self,
      from: Data(
        """
        {
          "schema": "swift-edge-vision.detection-frame/v2",
          "overlayIdentityStatus": "unavailable",
          "detections": []
        }
        """.utf8
      )
    )
  }
}
