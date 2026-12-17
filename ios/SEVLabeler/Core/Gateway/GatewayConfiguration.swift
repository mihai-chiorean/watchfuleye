internal import Foundation
internal import Network
internal import Observation

enum EmbeddedDashboardTarget: String, Sendable, CaseIterable {
  case live
  case zones

  var title: String {
    switch self {
    case .live: "Live"
    case .zones: "Zones"
    }
  }

  var systemImage: String {
    switch self {
    case .live: "video.fill"
    case .zones: "point.3.connected.trianglepath.dotted"
    }
  }
}

enum GatewayConfigurationError: Error, Sendable, Equatable {
  case missingURL
  case invalidURL
  case credentialsInURL
  case unsupportedPath
  case insecurePublicHTTP

  var userMessage: String {
    switch self {
    case .missingURL:
      "Enter the private gateway address."
    case .invalidURL:
      "Enter a complete HTTP or HTTPS gateway address."
    case .credentialsInURL:
      "Do not put a username, password, token, query, or fragment in the gateway address."
    case .unsupportedPath:
      "Use the gateway origin without an additional path."
    case .insecurePublicHTTP:
      "Plain HTTP is allowed only for a local, private, or tailnet address. Use HTTPS elsewhere."
    }
  }
}

struct GatewayEndpoint: Sendable, Equatable {
  let baseURL: URL

  init(_ rawValue: String) throws {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw GatewayConfigurationError.missingURL }
    guard var components = URLComponents(string: trimmed),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = components.host,
      !host.isEmpty,
      components.url != nil
    else {
      throw GatewayConfigurationError.invalidURL
    }
    guard components.user == nil, components.password == nil,
      components.query == nil, components.fragment == nil
    else {
      throw GatewayConfigurationError.credentialsInURL
    }
    guard components.path.isEmpty || components.path == "/" else {
      throw GatewayConfigurationError.unsupportedPath
    }
    guard scheme == "https" || Self.isPrivateHost(host) else {
      throw GatewayConfigurationError.insecurePublicHTTP
    }

    components.scheme = scheme
    components.path = ""
    guard let normalized = components.url else {
      throw GatewayConfigurationError.invalidURL
    }
    baseURL = normalized
  }

  var displayOrigin: String {
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
    components?.user = nil
    components?.password = nil
    components?.query = nil
    components?.fragment = nil
    return components?.string ?? "Private gateway"
  }

  func dashboardURL(for target: EmbeddedDashboardTarget) -> URL {
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
    switch target {
    case .live:
      components.fragment = "embed=live&live=mse&src=relayed"
    case .zones:
      components.fragment = "embed=zones"
    }
    return components.url!
  }

  var liveHLSURL: URL {
    let streamURL = baseURL.appending(path: "webrtc/api/stream.m3u8")
    var components = URLComponents(url: streamURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "src", value: "relayed")]
    return components.url!
  }

  var nativeWHEPURL: URL {
    baseURL.appending(path: "api/v1/live/whep")
  }

  var turnCredentialsURL: URL {
    baseURL.appending(path: "api/v1/live/turn-credentials")
  }

  var detectionStreamURL: URL {
    baseURL.appending(path: "detector/api/detections/stream")
  }

  var zoneSpecURL: URL {
    baseURL.appending(path: "zones/spec.json")
  }

  var zoneRuntimeStatusURL: URL {
    baseURL.appending(path: "zones/status")
  }

  var zoneBaselineURL: URL {
    baseURL.appending(path: "zones/baseline.jpg")
  }

  func zoneBaselineURL(fresh: Bool) -> URL {
    guard fresh else { return zoneBaselineURL }
    var components = URLComponents(url: zoneBaselineURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "fresh", value: "1")]
    return components.url!
  }

  var zoneRegistrationURL: URL {
    baseURL.appending(path: "detector/api/zones/registration")
  }

  var zoneRegistrationSampleURL: URL {
    baseURL.appending(path: "detector/api/zones/registration/sample")
  }

  private static func isPrivateHost(_ rawHost: String) -> Bool {
    let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if host == "localhost" || host.hasSuffix(".local") {
      return true
    }

    if let ipv4 = IPv4Address(host) {
      let bytes = [UInt8](ipv4.rawValue)
      guard bytes.count == 4 else { return false }
      switch bytes[0] {
      case 10, 127:
        return true
      case 169:
        return bytes[1] == 254
      case 172:
        return (16...31).contains(bytes[1])
      case 192:
        return bytes[1] == 168
      case 100:
        return (64...127).contains(bytes[1])
      default:
        return false
      }
    }

    if let ipv6 = IPv6Address(host) {
      let bytes = [UInt8](ipv6.rawValue)
      guard bytes.count == 16 else { return false }
      let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
      let isUniqueLocal = bytes[0] & 0xfe == 0xfc
      let isLinkLocal = bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
      return isLoopback || isUniqueLocal || isLinkLocal
    }

    // Single-label names are private network names. Numeric addresses have
    // already been parsed structurally above, so IPv6 cannot fall through here.
    return !host.contains(".") && !host.contains(":")
  }
}

@Observable
@MainActor
final class GatewaySettings {
  private static let endpointKey = "private-gateway-origin"
  private static let endpointDisabledKey = "private-gateway-origin-disabled"

  private(set) var endpoint: GatewayEndpoint?
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard, defaultOrigin: String? = nil) {
    self.defaults = defaults
    if defaults.bool(forKey: Self.endpointDisabledKey) {
      endpoint = nil
    } else if let stored = defaults.string(forKey: Self.endpointKey),
      let storedEndpoint = try? GatewayEndpoint(stored)
    {
      endpoint = storedEndpoint
    } else if let defaultOrigin {
      endpoint = try? GatewayEndpoint(defaultOrigin)
    }
  }

  func save(_ rawValue: String) throws {
    let validated = try GatewayEndpoint(rawValue)
    defaults.set(validated.baseURL.absoluteString, forKey: Self.endpointKey)
    defaults.removeObject(forKey: Self.endpointDisabledKey)
    endpoint = validated
  }

  func clear() {
    defaults.removeObject(forKey: Self.endpointKey)
    defaults.set(true, forKey: Self.endpointDisabledKey)
    endpoint = nil
  }
}
