internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Gateway-only WHEP contract")
struct WHEPContractTests {
  @Test
  func `native signaling and credentials remain gateway relative`() throws {
    let endpoint = try GatewayEndpoint("https://gateway.example:8443")

    #expect(
      endpoint.nativeWHEPURL.absoluteString
        == "https://gateway.example:8443/api/v1/live/whep"
    )
    #expect(
      endpoint.turnCredentialsURL.absoluteString
        == "https://gateway.example:8443/api/v1/live/turn-credentials"
    )
  }

  @Test
  func `relay configuration accepts one UDP TURN server and rejects direct alternatives`() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-09-02T17:00:00Z"))
    let valid = Data(
      """
      {
        "schema":"swift-edge-vision.turn-credentials/v1",
        "ice_servers":[{
          "urls":["turn:100.64.0.10:3478?transport=udp"],
          "username":"1788369000:owner:nonce",
          "credential":"ephemeral",
          "credential_type":"password"
        }],
        "relay_policy":{
          "relay_ipv4":"192.0.2.1",
          "relay_min_port":49160,
          "relay_max_port":49179,
          "peer_ipv4":"192.0.2.28",
          "peer_port":8555
        },
        "expires_at":"2026-09-02T17:10:00Z",
        "refresh_after":"2026-09-02T17:08:00Z"
      }
      """.utf8)

    let decoded = try WHEPGatewayClient.decodeRelayConfiguration(valid, now: now)
    #expect(decoded.isUsable)

    let direct = Data(
      String(decoding: valid, as: UTF8.self).replacingOccurrences(
        of: "turn:100.64.0.10:3478?transport=udp",
        with: "stun:stun.example:3478"
      ).utf8)
    #expect(throws: WHEPGatewayError.malformedRelayConfiguration) {
      try WHEPGatewayClient.decodeRelayConfiguration(direct, now: now)
    }
    #expect(throws: WHEPGatewayError.expiredRelayConfiguration) {
      try WHEPGatewayClient.decodeRelayConfiguration(
        valid,
        now: try #require(ISO8601DateFormatter().date(from: "2026-09-02T17:11:00Z"))
      )
    }
    #expect(throws: WHEPGatewayError.expiredRelayConfiguration) {
      try WHEPGatewayClient.decodeRelayConfiguration(
        valid,
        now: try #require(ISO8601DateFormatter().date(from: "2026-09-02T17:08:00Z"))
      )
    }
    let publicRelay = Data(
      String(decoding: valid, as: UTF8.self).replacingOccurrences(
        of: "turn:100.64.0.10:3478?transport=udp",
        with: "turn:203.0.113.7:3478?transport=udp"
      ).utf8)
    #expect(throws: WHEPGatewayError.malformedRelayConfiguration) {
      try WHEPGatewayClient.decodeRelayConfiguration(publicRelay, now: now)
    }
  }

  @Test
  func `producer epoch is bound only from the same no-store signaling response`() throws {
    let url = try #require(URL(string: "https://gateway.example/webrtc/api/webrtc"))
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 201,
        httpVersion: "HTTP/1.1",
        headerFields: [
          "X-SEV-Stream-Epoch": "de305d54-75b4-431b-adb2-eb6b9e546014",
          "Cache-Control": "private, no-store",
        ]
      ))

    let answer = try WHEPGatewayClient.parseAnswer(data: Data("v=0\r\n".utf8), response: response)

    #expect(answer.streamEpoch?.uuidString.lowercased() == "de305d54-75b4-431b-adb2-eb6b9e546014")
    #expect(answer.cacheControlNoStore)
  }

  @Test
  func `missing or malformed epoch never gets synthesized`() throws {
    let url = try #require(URL(string: "https://gateway.example/webrtc/api/webrtc"))
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 201,
        httpVersion: nil,
        headerFields: ["X-SEV-Stream-Epoch": "not-an-epoch"]
      ))

    let answer = try WHEPGatewayClient.parseAnswer(data: Data("v=0\r\n".utf8), response: response)
    #expect(answer.streamEpoch == nil)
    #expect(!answer.cacheControlNoStore)
  }

  @Test
  func `selected pair must match the bounded relay allocation and Jetson peer`() {
    let policy = TURNRelayPolicy(
      relayIpv4: "192.0.2.1",
      relayMinPort: 49_160,
      relayMaxPort: 49_179,
      peerIpv4: "192.0.2.28",
      peerPort: 8_555
    )
    let relay = "candidate:1 1 udp 1677734910 192.0.2.1 49160 typ relay raddr 0.0.0.0 rport 0"
    let peer = "candidate:3 1 udp 2122260223 192.0.2.28 8555 typ host generation 0"
    let host = "candidate:2 1 udp 2122260223 172.16.1.10 52000 typ host generation 0"
    let reflectedRelay =
      "candidate:4 1 udp 1677734910 192.0.2.1 38533 typ prflx raddr 172.16.0.2 rport 49160"

    #expect(policy.authorizes(localCandidateSDP: relay, remoteCandidateSDP: peer))
    #expect(policy.authorizes(localCandidateSDP: reflectedRelay, remoteCandidateSDP: peer))
    #expect(!policy.authorizes(localCandidateSDP: host, remoteCandidateSDP: peer))
    #expect(
      !policy.authorizes(
        localCandidateSDP: relay.replacingOccurrences(of: "49160", with: "49180"),
        remoteCandidateSDP: peer
      ))
    #expect(
      !policy.authorizes(
        localCandidateSDP: relay,
        remoteCandidateSDP: peer.replacingOccurrences(of: "8555", with: "8556")
      ))
    #expect(!policy.authorizes(localCandidateSDP: "candidate:malformed", remoteCandidateSDP: peer))
    #expect(
      !policy.authorizes(
        localCandidateSDP: reflectedRelay.replacingOccurrences(
          of: "192.0.2.1", with: "192.0.2.9"),
        remoteCandidateSDP: peer
      ))
  }

  @Test
  func `non trickle offer can proceed once its bounded relay candidate is present`() {
    let policy = TURNRelayPolicy(
      relayIpv4: "192.0.2.1",
      relayMinPort: 49_160,
      relayMaxPort: 49_179,
      peerIpv4: "192.0.2.28",
      peerPort: 8_555
    )
    let authorized = """
      v=0\r
      a=candidate:1 1 udp 1677734910 192.0.2.1 49172 typ relay raddr 0.0.0.0 rport 0\r
      """
    let hostOnly = """
      v=0\r
      a=candidate:2 1 udp 2122260223 172.16.1.10 52000 typ host generation 0\r
      """
    let outOfRange = authorized.replacingOccurrences(of: "49172", with: "49180")

    #expect(policy.containsAuthorizedRelayCandidate(in: authorized))
    #expect(!policy.containsAuthorizedRelayCandidate(in: hostOnly))
    #expect(!policy.containsAuthorizedRelayCandidate(in: outOfRange))
  }

  @Test
  func `track attachment cannot outlive concurrent teardown or detach`() {
    let callbackLifetime = NativeCallbackLifetimeGate()
    let callbackProbe = CallbackProbe()
    let finishingGate = NativeTrackAttachmentGate<TrackProbe> { $0 === $1 }
    let finishingTrack = TrackProbe()
    var finishOperations: [String] = []

    finishingGate.attach(
      finishingTrack,
      add: { track in
        callbackLifetime.deactivate()
        finishingGate.finish { removed in
          #expect(removed === track)
          finishOperations.append("finish-remove")
        }
        callbackLifetime.performIfActive { callbackProbe.callCount += 1 }
        finishOperations.append("add-return")
      },
      remove: { removed in
        #expect(removed === finishingTrack)
        finishOperations.append("stale-remove")
      }
    )

    #expect(finishOperations == ["finish-remove", "add-return", "stale-remove"])
    #expect(!finishingGate.isActive)
    #expect(callbackProbe.callCount == 0)

    let detachingGate = NativeTrackAttachmentGate<TrackProbe> { $0 === $1 }
    let detachingTrack = TrackProbe()
    var detachOperations: [String] = []

    detachingGate.attach(
      detachingTrack,
      add: { track in
        detachingGate.detach(track) { _ in detachOperations.append("detach-remove") }
        detachOperations.append("add-return")
      },
      remove: { _ in detachOperations.append("stale-remove") }
    )

    #expect(detachOperations == ["detach-remove", "add-return", "stale-remove"])
  }
}

private final class TrackProbe {}
private final class CallbackProbe: @unchecked Sendable {
  var callCount = 0
}
