internal import Foundation

/// Owns native-live signaling requests. WebRTC media objects never enter this
/// actor; it returns only immutable Sendable values to the peer bridge.
actor WHEPGatewayClient: WHEPGatewayServing {
  private let endpoint: GatewayEndpoint
  private let session: URLSession
  private let decoder: JSONDecoder
  private let now: @Sendable () -> Date

  init(
    endpoint: GatewayEndpoint,
    configuration: URLSessionConfiguration = .ephemeral,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.endpoint = endpoint
    session = endpoint.authorization.makeSession(configuration: configuration)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    self.decoder = decoder
    self.now = now
  }

  deinit {
    session.invalidateAndCancel()
  }

  func fetchRelayConfiguration() async throws -> TURNRelayConfiguration {
    var request = endpoint.authorization.request(for: endpoint.turnCredentialsURL)
    request.timeoutInterval = 10
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await session.data(for: request)
    let http = try Self.requireStatus(response, data: data, expected: 200)
    guard Self.isNoStore(http) else {
      throw WHEPGatewayError.cacheableRelayConfiguration
    }
    return try Self.decodeRelayConfiguration(data, decoder: decoder, now: now())
  }

  func createSession(offerSDP: String) async throws -> WHEPAnswer {
    var request = endpoint.authorization.request(for: endpoint.nativeWHEPURL)
    request.httpMethod = "POST"
    request.timeoutInterval = 20
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
    request.setValue("application/sdp", forHTTPHeaderField: "Accept")
    request.httpBody = Data(offerSDP.utf8)

    let (data, response) = try await session.data(for: request)
    let http = try Self.requireStatus(response, data: data, expected: 201)
    return try Self.parseAnswer(data: data, response: http)
  }

  static func decodeRelayConfiguration(
    _ data: Data,
    decoder: JSONDecoder? = nil,
    now: Date
  ) throws -> TURNRelayConfiguration {
    let decoder =
      decoder
      ?? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
      }()
    let configuration = try decoder.decode(TURNRelayConfiguration.self, from: data)
    guard configuration.isUsable else {
      throw WHEPGatewayError.malformedRelayConfiguration
    }
    guard configuration.expiresAt > now, configuration.refreshAfter > now else {
      throw WHEPGatewayError.expiredRelayConfiguration
    }
    return configuration
  }

  static func parseAnswer(data: Data, response: HTTPURLResponse) throws -> WHEPAnswer {
    guard let answerSDP = String(data: data, encoding: .utf8), !answerSDP.isEmpty else {
      throw WHEPGatewayError.emptyAnswer
    }
    let epoch = response.value(forHTTPHeaderField: "X-SEV-Stream-Epoch")
      .flatMap(UUID.init(uuidString:))
    let noStore = isNoStore(response)
    return WHEPAnswer(answerSDP: answerSDP, streamEpoch: epoch, cacheControlNoStore: noStore)
  }

  static func isNoStore(_ response: HTTPURLResponse) -> Bool {
    let cacheControl = response.value(forHTTPHeaderField: "Cache-Control") ?? ""
    return cacheControl.split(separator: ",").contains {
      $0.trimmingCharacters(in: .whitespaces).lowercased() == "no-store"
    }
  }

  /// Maps the backend's answers. `401` means the token is missing or wrong;
  /// a `503` whose typed error code is `native_live_unavailable` means this
  /// backend does not serve native live video at all. Neither is retried.
  static func requireStatus(
    _ response: URLResponse,
    data: Data,
    expected: Int
  ) throws -> HTTPURLResponse {
    guard let http = response as? HTTPURLResponse else {
      throw WHEPGatewayError.invalidResponse
    }
    guard http.statusCode == expected else {
      if http.statusCode == 401 {
        throw WHEPGatewayError.unauthorized
      }
      if http.statusCode == 503,
        let envelope = try? JSONDecoder().decode(ErrorCodeEnvelope.self, from: data),
        envelope.error.code == "native_live_unavailable"
      {
        throw WHEPGatewayError.nativeLiveUnavailable
      }
      throw WHEPGatewayError.httpStatus(http.statusCode)
    }
    return http
  }

  private struct ErrorCodeEnvelope: Decodable {
    struct Detail: Decodable { let code: String }
    let error: Detail
  }
}
