internal import Foundation
internal import Network

struct TURNRelayConfiguration: Codable, Sendable, Equatable {
  let schema: String
  let iceServers: [TURNICEServer]
  let relayPolicy: TURNRelayPolicy
  let expiresAt: Date
  let refreshAfter: Date

  var isUsable: Bool {
    schema == "swift-edge-vision.turn-credentials/v1"
      && iceServers.count == 1
      && iceServers[0].isRelayOnly
      && relayPolicy.isValid
      && refreshAfter < expiresAt
  }
}

struct TURNRelayPolicy: Codable, Sendable, Equatable {
  let relayIpv4: String
  let relayMinPort: Int
  let relayMaxPort: Int
  let peerIpv4: String
  let peerPort: Int

  var isValid: Bool {
    IPv4Address(relayIpv4) != nil
      && IPv4Address(peerIpv4) != nil
      && (1024...65_535).contains(relayMinPort)
      && (relayMinPort...65_535).contains(relayMaxPort)
      && (1...65_535).contains(peerPort)
  }

  func authorizes(localCandidateSDP: String, remoteCandidateSDP: String) -> Bool {
    guard let local = ICECandidateDescription(localCandidateSDP),
      let remote = ICECandidateDescription(remoteCandidateSDP)
    else { return false }
    let relayAddress = relayIpv4.lowercased()
    let isAdvertisedAllocation =
      local.type == "relay"
      && local.address == relayAddress
      && (relayMinPort...relayMaxPort).contains(local.port)
    // The contained TURN relay is source-NATed on its gateway-to-Jetson
    // leg. libwebrtc therefore reports that same path as a peer-reflexive
    // gateway candidate with the post-NAT port. The offer was already gated
    // on an in-range relay allocation; keep this selected-pair exception
    // bounded to the exact relay and Jetson addresses.
    let isRelayNATReflection =
      local.type == "prflx"
      && local.address == relayAddress
      && (1...65_535).contains(local.port)
    return (isAdvertisedAllocation || isRelayNATReflection)
      && remote.address == peerIpv4.lowercased()
      && remote.port == peerPort
  }

  func authorizes(localCandidateSDP: String) -> Bool {
    guard let local = ICECandidateDescription(localCandidateSDP) else { return false }
    return local.type == "relay"
      && local.address == relayIpv4.lowercased()
      && (relayMinPort...relayMaxPort).contains(local.port)
  }

  func containsAuthorizedRelayCandidate(in sessionDescription: String) -> Bool {
    sessionDescription.split(whereSeparator: \Character.isNewline).contains { rawLine in
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard line.hasPrefix("a=candidate:") else { return false }
      return authorizes(localCandidateSDP: String(line.dropFirst(2)))
    }
  }
}

struct ICECandidateDescription: Sendable, Equatable {
  let address: String
  let port: Int
  let type: String

  init?(_ sdp: String) {
    let parts = sdp.split(whereSeparator: \Character.isWhitespace)
    guard parts.count >= 8,
      let port = Int(parts[5]),
      let typeIndex = parts.firstIndex(of: "typ"),
      parts.indices.contains(typeIndex + 1)
    else { return nil }
    address = String(parts[4]).lowercased()
    self.port = port
    type = String(parts[typeIndex + 1]).lowercased()
  }
}

struct TURNICEServer: Codable, Sendable, Equatable {
  let urls: [String]
  let username: String
  let credential: String
  let credentialType: String

  var isRelayOnly: Bool {
    guard urls.count == 1,
      credentialType == "password",
      !username.isEmpty,
      !credential.isEmpty,
      let endpoint = Self.parseRelayUDPURL(urls[0]),
      endpoint.port == 3478,
      let address = IPv4Address(endpoint.host)
    else { return false }
    let octets = [UInt8](address.rawValue)
    return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
  }

  private static func parseRelayUDPURL(_ rawValue: String) -> (host: String, port: Int)? {
    let pieces = rawValue.split(separator: "?", omittingEmptySubsequences: false)
    guard pieces.count == 2, pieces[1] == "transport=udp",
      pieces[0].hasPrefix("turn:")
    else { return nil }
    let authority = pieces[0].dropFirst("turn:".count)
    guard let components = URLComponents(string: "turn://\(authority)"),
      let host = components.host,
      let port = components.port,
      components.user == nil,
      components.password == nil,
      components.path.isEmpty
    else { return nil }
    return (host, port)
  }
}

struct WHEPAnswer: Sendable, Equatable {
  let answerSDP: String
  let streamEpoch: UUID?
  let cacheControlNoStore: Bool
}

enum WHEPGatewayError: Error, Sendable, Equatable {
  case invalidResponse
  case httpStatus(Int)
  /// `401`: the backend token is missing or wrong.
  case unauthorized
  /// Typed `503 native_live_unavailable`: the backend has no relay path.
  case nativeLiveUnavailable
  case malformedRelayConfiguration
  case expiredRelayConfiguration
  case cacheableRelayConfiguration
  case emptyAnswer
}

protocol WHEPGatewayServing: Sendable {
  func fetchRelayConfiguration() async throws -> TURNRelayConfiguration
  func createSession(offerSDP: String) async throws -> WHEPAnswer
}
