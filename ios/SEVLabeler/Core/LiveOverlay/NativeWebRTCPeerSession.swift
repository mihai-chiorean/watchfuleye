internal import Foundation
internal import OSLog
@preconcurrency internal import WebRTC

enum NativePeerConnectionState: Sendable, Equatable {
  case new
  case connecting
  case connected
  case disconnected
  case failed
  case closed
}

enum NativePeerEvent: Sendable, Equatable {
  case connection(generation: UInt64, state: NativePeerConnectionState)
  case selectedPair(generation: UInt64, localCandidateSDP: String, remoteCandidateSDP: String)
}

struct NativePeerConnection: Sendable {
  let generation: UInt64
  let events: AsyncStream<NativePeerEvent>
  let refreshAfter: Date
}

enum NativeWebRTCError: Error, Sendable, Equatable {
  case peerCreationFailed
  case transceiverCreationFailed
  case offerCreationFailed(String)
  case localDescriptionFailed(String)
  case iceGatheringTimedOut
  case missingLocalDescription
  case missingStreamEpoch
  case cacheableSignalingResponse
  case remoteDescriptionFailed(String)
  case unauthorizedSelectedPair
  case credentialRefreshRequired
  case connectionEnded
}

/// Owns all RTCPeerConnection and signaling state. The only WebRTC object that
/// leaves this actor is the explicitly documented renderer boundary used by
/// the decoder callback.
actor NativeWebRTCPeerSession {
  private static let sslInitialization = OSAllocatedUnfairLock(initialState: false)
  private static let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "SEVLabeler",
    category: "native-webrtc"
  )

  private let gateway: any WHEPGatewayServing
  private let renderer: any NativeOverlayRendering
  private var factory: RTCPeerConnectionFactory?
  private var peer: RTCPeerConnection?
  private var bridge: NativePeerDelegateBridge?
  private var relayPolicy: TURNRelayPolicy?
  private var generation: UInt64 = 0
  private var ownerGeneration: Int?

  init(gateway: any WHEPGatewayServing, renderer: any NativeOverlayRendering) {
    self.gateway = gateway
    self.renderer = renderer
  }

  func connect(ownerGeneration: Int) async throws -> NativePeerConnection {
    generation &+= 1
    let attempt = generation
    tearDownOwnedState()
    self.ownerGeneration = ownerGeneration
    renderer.beginConnection()
    Self.initializeSSLOnce()

    let relay = try await gateway.fetchRelayConfiguration()
    try requireCurrent(attempt)
    let ice = relay.iceServers[0]
    let configuration = RTCConfiguration()
    configuration.sdpSemantics = .unifiedPlan
    configuration.iceTransportPolicy = .relay
    configuration.bundlePolicy = .maxBundle
    configuration.rtcpMuxPolicy = .require
    configuration.tcpCandidatePolicy = .disabled
    configuration.continualGatheringPolicy = .gatherOnce
    configuration.shouldPruneTurnPorts = true
    configuration.iceServers = [
      RTCIceServer(
        urlStrings: ice.urls,
        username: ice.username,
        credential: ice.credential
      )
    ]

    let factory = RTCPeerConnectionFactory()
    let bridge = NativePeerDelegateBridge(generation: attempt, renderer: renderer)
    let constraints = RTCMediaConstraints(
      mandatoryConstraints: nil,
      optionalConstraints: ["DtlsSrtpKeyAgreement": "true"]
    )
    guard
      let peer = factory.peerConnection(
        with: configuration,
        constraints: constraints,
        delegate: bridge
      )
    else {
      throw NativeWebRTCError.peerCreationFailed
    }
    let transceiver = RTCRtpTransceiverInit()
    transceiver.direction = .recvOnly
    guard peer.addTransceiver(of: .video, init: transceiver) != nil else {
      peer.close()
      throw NativeWebRTCError.transceiverCreationFailed
    }
    self.factory = factory
    self.peer = peer
    self.bridge = bridge
    relayPolicy = relay.relayPolicy

    let offer = try await createOffer(peer: peer, constraints: constraints)
    try requireCurrent(attempt)
    try await setLocalDescription(offer, peer: peer)
    try requireCurrent(attempt)
    try await waitForAuthorizedRelayCandidate(peer: peer, policy: relay.relayPolicy)
    try requireCurrent(attempt)
    guard let localOffer = peer.localDescription?.sdp, !localOffer.isEmpty else {
      throw NativeWebRTCError.missingLocalDescription
    }

    let answer = try await gateway.createSession(offerSDP: localOffer)
    try requireCurrent(attempt)
    guard answer.cacheControlNoStore else {
      throw NativeWebRTCError.cacheableSignalingResponse
    }
    renderer.bind(streamEpoch: answer.streamEpoch)
    let remote = RTCSessionDescription(type: .answer, sdp: answer.answerSDP)
    try await setRemoteDescription(remote, peer: peer)
    try requireCurrent(attempt)
    return NativePeerConnection(
      generation: attempt,
      events: bridge.events,
      refreshAfter: relay.refreshAfter
    )
  }

  func authorizeSelectedPair(
    generation eventGeneration: UInt64,
    localCandidateSDP: String,
    remoteCandidateSDP: String
  ) throws {
    guard eventGeneration == generation,
      let relayPolicy,
      relayPolicy.authorizes(
        localCandidateSDP: localCandidateSDP,
        remoteCandidateSDP: remoteCandidateSDP
      )
    else {
      renderer.authorizeRelay(false)
      peer?.close()
      throw NativeWebRTCError.unauthorizedSelectedPair
    }
    renderer.authorizeRelay(true)
  }

  func stop(ownerGeneration: Int) {
    guard self.ownerGeneration == ownerGeneration else { return }
    generation &+= 1
    tearDownOwnedState()
  }

  private func tearDownOwnedState() {
    peer?.delegate = nil
    peer?.close()
    bridge?.finish()
    peer = nil
    bridge = nil
    factory = nil
    relayPolicy = nil
    ownerGeneration = nil
    renderer.stopRendering()
  }

  private func requireCurrent(_ attempt: UInt64) throws {
    guard attempt == generation else { throw CancellationError() }
  }

  private static func initializeSSLOnce() {
    sslInitialization.withLock { initialized in
      guard !initialized else { return }
      guard RTCInitializeSSL() else {
        logger.error("WebRTC SSL initialization returned false")
        return
      }
      initialized = true
    }
  }

  private func createOffer(
    peer: RTCPeerConnection,
    constraints: RTCMediaConstraints
  ) async throws -> RTCSessionDescription {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<RTCSessionDescription, any Error>) in
      peer.offer(for: constraints) { description, error in
        if let description {
          continuation.resume(returning: description)
        } else {
          continuation.resume(
            throwing: NativeWebRTCError.offerCreationFailed(
              error?.localizedDescription ?? "unknown")
          )
        }
      }
    }
  }

  private func setLocalDescription(
    _ description: RTCSessionDescription,
    peer: RTCPeerConnection
  ) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, any Error>) in
      peer.setLocalDescription(description) { error in
        if let error {
          continuation.resume(
            throwing: NativeWebRTCError.localDescriptionFailed(error.localizedDescription)
          )
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func setRemoteDescription(
    _ description: RTCSessionDescription,
    peer: RTCPeerConnection
  ) async throws {
    try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Void, any Error>) in
      peer.setRemoteDescription(description) { error in
        if let error {
          continuation.resume(
            throwing: NativeWebRTCError.remoteDescriptionFailed(error.localizedDescription)
          )
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func waitForAuthorizedRelayCandidate(
    peer: RTCPeerConnection,
    policy: TURNRelayPolicy
  ) async throws {
    for _ in 0..<200 {
      try Task.checkCancellation()
      if let localDescription = peer.localDescription?.sdp,
        policy.containsAuthorizedRelayCandidate(in: localDescription)
      {
        return
      }
      if peer.iceGatheringState == .complete {
        throw NativeWebRTCError.iceGatheringTimedOut
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw NativeWebRTCError.iceGatheringTimedOut
  }
}

/// WebRTC calls this NSObject on its own queues. It deliberately contains no
/// application state: it attaches the thread-safe renderer and emits immutable
/// event values through AsyncStream. The unchecked conformance is confined to
/// this Objective-C delegate bridge.
private final class NativePeerDelegateBridge: NSObject, RTCPeerConnectionDelegate,
  @unchecked Sendable
{
  let events: AsyncStream<NativePeerEvent>
  private let continuation: AsyncStream<NativePeerEvent>.Continuation
  private let generation: UInt64
  private let videoRenderer: NativeVideoRendererBridge
  private let tracks = NativeTrackAttachmentGate<RTCVideoTrack> { lhs, rhs in
    lhs.isEqual(rhs)
  }

  init(generation: UInt64, renderer: any NativeOverlayRendering) {
    self.generation = generation
    videoRenderer = NativeVideoRendererBridge(target: renderer)
    (events, continuation) = AsyncStream.makeStream(
      of: NativePeerEvent.self,
      bufferingPolicy: .bufferingNewest(32)
    )
    super.init()
  }

  func finish() {
    videoRenderer.deactivate()
    tracks.finish { [videoRenderer] track in
      track.remove(videoRenderer)
    }
    continuation.finish()
  }

  func peerConnection(_: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

  func peerConnection(_: RTCPeerConnection, didAdd stream: RTCMediaStream) {
    guard isCurrent else { return }
    for track in stream.videoTracks {
      attach(track)
    }
  }

  func peerConnection(_: RTCPeerConnection, didRemove stream: RTCMediaStream) {
    guard isCurrent else { return }
    for track in stream.videoTracks {
      detach(track)
    }
  }

  func peerConnectionShouldNegotiate(_: RTCPeerConnection) {}

  func peerConnection(_: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}

  func peerConnection(_: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

  func peerConnection(_: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}

  func peerConnection(_: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

  func peerConnection(_: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

  func peerConnection(_: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
    guard isCurrent else { return }
    let result = continuation.yield(
      .connection(generation: generation, state: Self.state(newState)))
    if case .terminated = result { finish() }
  }

  func peerConnection(
    _: RTCPeerConnection,
    didAdd rtpReceiver: RTCRtpReceiver,
    streams _: [RTCMediaStream]
  ) {
    guard isCurrent else { return }
    attach(rtpReceiver.track as? RTCVideoTrack)
  }

  func peerConnection(
    _: RTCPeerConnection,
    didStartReceivingOn transceiver: RTCRtpTransceiver
  ) {
    guard isCurrent else { return }
    attach(transceiver.receiver.track as? RTCVideoTrack)
  }

  func peerConnection(_: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {
    guard isCurrent else { return }
    detach(rtpReceiver.track as? RTCVideoTrack)
  }

  func peerConnection(
    _: RTCPeerConnection,
    didChangeLocalCandidate local: RTCIceCandidate,
    remoteCandidate remote: RTCIceCandidate,
    lastReceivedMs _: Int32,
    changeReason _: String
  ) {
    guard isCurrent else { return }
    let result = continuation.yield(
      .selectedPair(
        generation: generation,
        localCandidateSDP: local.sdp,
        remoteCandidateSDP: remote.sdp
      )
    )
    if case .terminated = result { finish() }
  }

  private var isCurrent: Bool { tracks.isActive }

  private func attach(_ track: RTCVideoTrack?) {
    guard let track else { return }
    tracks.attach(
      track,
      add: { [videoRenderer] track in track.add(videoRenderer) },
      remove: { [videoRenderer] track in track.remove(videoRenderer) }
    )
  }

  private func detach(_ track: RTCVideoTrack?) {
    guard let track else { return }
    tracks.detach(track) { [videoRenderer] track in
      track.remove(videoRenderer)
    }
  }

  private static func state(_ state: RTCPeerConnectionState) -> NativePeerConnectionState {
    switch state {
    case .new: .new
    case .connecting: .connecting
    case .connected: .connected
    case .disconnected: .disconnected
    case .failed: .failed
    case .closed: .closed
    @unknown default: .failed
    }
  }
}

/// Owns the two-phase attachment of a foreign callback source to its sink.
/// `add` cannot run under the lock because a foreign SDK may call back
/// synchronously. The post-add ownership check closes the teardown race: if
/// `finish` or `detach` won while `add` was in flight, the just-added sink is
/// removed again before this method returns.
final class NativeTrackAttachmentGate<Track: AnyObject>: @unchecked Sendable {
  private final class TrackBox: @unchecked Sendable {
    let value: Track

    init(_ value: Track) {
      self.value = value
    }
  }

  private struct State: Sendable {
    var isActive = true
    var retained: [TrackBox] = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let matches: @Sendable (Track, Track) -> Bool

  init(matches: @escaping @Sendable (Track, Track) -> Bool) {
    self.matches = matches
  }

  var isActive: Bool { state.withLock { $0.isActive } }

  func attach(
    _ track: Track,
    add: (Track) -> Void,
    remove: (Track) -> Void
  ) {
    let candidate = TrackBox(track)
    let shouldAttach = state.withLock { state in
      guard state.isActive,
        !state.retained.contains(where: { matches($0.value, candidate.value) })
      else { return false }
      state.retained.append(candidate)
      return true
    }
    guard shouldAttach else { return }

    add(candidate.value)
    let stillOwned = state.withLock { state in
      state.isActive
        && state.retained.contains(where: { matches($0.value, candidate.value) })
    }
    if !stillOwned {
      remove(candidate.value)
    }
  }

  func detach(_ track: Track, remove: (Track) -> Void) {
    let candidate = TrackBox(track)
    let retained = state.withLock { state -> TrackBox? in
      guard
        let index = state.retained.firstIndex(where: {
          matches($0.value, candidate.value)
        })
      else { return nil }
      return state.retained.remove(at: index)
    }
    if let retained {
      remove(retained.value)
    }
  }

  func finish(remove: (Track) -> Void) {
    let retained = state.withLock { state in
      state.isActive = false
      let retained = state.retained
      state.retained.removeAll(keepingCapacity: false)
      return retained
    }
    for track in retained {
      remove(track.value)
    }
  }
}

/// Serializes callback admission with teardown. Once `deactivate()` returns,
/// no admitted callback can still be running and no later callback can begin.
final class NativeCallbackLifetimeGate: @unchecked Sendable {
  private let active = OSAllocatedUnfairLock(initialState: true)

  func performIfActive(_ operation: @Sendable () -> Void) {
    active.withLock { isActive in
      guard isActive else { return }
      operation()
    }
  }

  func deactivate() {
    active.withLock { $0 = false }
  }
}

/// Keeps the Objective-C WebRTC callback surface independent from the
/// MainActor-isolated Metal view. The target's callback methods are
/// nonisolated and serialize their state through their own lock.
private final class NativeVideoRendererBridge: NSObject, RTCVideoRenderer, @unchecked Sendable {
  private final class FrameBox: @unchecked Sendable {
    let value: RTCVideoFrame?

    init(_ value: RTCVideoFrame?) {
      self.value = value
    }
  }

  private let target: any NativeOverlayRendering
  private let lifetime = NativeCallbackLifetimeGate()

  init(target: any NativeOverlayRendering) {
    self.target = target
    super.init()
  }

  nonisolated func setSize(_ size: CGSize) {
    lifetime.performIfActive { [target] in target.setSize(size) }
  }

  nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
    let frame = FrameBox(frame)
    lifetime.performIfActive { [target, frame] in target.renderFrame(frame.value) }
  }

  nonisolated func deactivate() {
    lifetime.deactivate()
  }
}
