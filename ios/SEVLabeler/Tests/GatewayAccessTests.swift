internal import Foundation
internal import Testing
@testable import SEVLabeler

/// Test double for the Keychain: one token per origin, in memory.
final class InMemoryGatewayTokenStore: GatewayTokenStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var tokens: [String: GatewayAccessToken] = [:]

  func token(forOrigin origin: URL) -> GatewayAccessToken? {
    lock.withLock { tokens[origin.absoluteString] }
  }

  func save(_ token: GatewayAccessToken, forOrigin origin: URL) throws {
    lock.withLock { tokens[origin.absoluteString] = token }
  }

  func removeToken(forOrigin origin: URL) {
    lock.withLock { tokens[origin.absoluteString] = nil }
  }

  var storedOrigins: Set<String> { lock.withLock { Set(tokens.keys) } }
}

@Suite("Backend token")
struct GatewayAccessTests {
  static let secret = "s3cr3t-0123456789abcdef0123456789abcdef"
  static let otherSecret = "other-fedcba9876543210fedcba9876543210"

  private func token(_ value: String = secret) throws -> GatewayAccessToken {
    try GatewayAccessToken(value)
  }

  @Test("tokens follow the backend's length and character rules")
  func validation() throws {
    #expect(throws: GatewayAccessTokenError.missing) { try GatewayAccessToken("  ") }
    #expect(throws: GatewayAccessTokenError.invalidLength) {
      try GatewayAccessToken(String(repeating: "a", count: 31))
    }
    #expect(throws: GatewayAccessTokenError.invalidLength) {
      try GatewayAccessToken(String(repeating: "a", count: 257))
    }
    #expect(throws: GatewayAccessTokenError.invalidCharacters) {
      try GatewayAccessToken("has a space" + String(repeating: "a", count: 32))
    }
    #expect(throws: GatewayAccessTokenError.invalidCharacters) {
      try GatewayAccessToken("é" + String(repeating: "a", count: 32))
    }
    _ = try GatewayAccessToken(String(repeating: "a", count: 32))
    _ = try GatewayAccessToken(String(repeating: "~", count: 256))
    _ = try GatewayAccessToken("\n" + Self.secret + "  ")
  }

  @Test("no textual form of a token reveals it")
  func textualFormsAreRedacted() throws {
    let value = try token()
    let endpoint = try GatewayEndpoint("http://10.0.0.20:8080", accessToken: value)
    var dumped = ""
    dump(endpoint, to: &dumped)
    for text in [
      "\(value)", String(describing: value), String(reflecting: value),
      "\(endpoint)", String(reflecting: endpoint), dumped,
    ] {
      #expect(!text.contains(Self.secret))
    }
  }

  @Test("requests to the backend origin carry the Bearer header")
  func sameOriginRequestsAreAuthorized() throws {
    let endpoint = try GatewayEndpoint("http://10.0.0.20:8080", accessToken: token())
    let urls = [
      GatewayAPIRoute.bootstrap(baseURL: endpoint.baseURL),
      endpoint.detectionStreamURL,
      endpoint.nativeWHEPURL,
      endpoint.turnCredentialsURL,
      endpoint.zoneSpecURL,
      endpoint.zoneBaselineURL(fresh: true),
      endpoint.zoneRegistrationSampleURL,
      endpoint.baseURL.appending(path: "api/v1/events/abc/clip"),
    ]
    for url in urls {
      let request = endpoint.authorization.request(for: url)
      #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.secret)")
      #expect(!(request.url?.absoluteString.contains(Self.secret) ?? true))
    }
  }

  @Test("without a token no Authorization header is sent")
  func noTokenNoHeader() throws {
    let endpoint = try GatewayEndpoint("http://10.0.0.20:8080")
    let request = endpoint.authorization.request(for: endpoint.zoneSpecURL)
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
  }

  @Test("the token never goes to another origin")
  func crossOriginRequestsAreNotAuthorized() throws {
    let authorization = try GatewayEndpoint("http://10.0.0.20:8080", accessToken: token())
      .authorization
    let foreign = [
      "http://10.0.0.21:8080/zones/spec.json",
      "http://10.0.0.20:8081/zones/spec.json",
      "https://10.0.0.20:8080/zones/spec.json",
      "http://10.0.0.20/zones/spec.json",
      "https://cdn.example/clip.mp4",
    ]
    for value in foreign {
      var request = URLRequest(url: try #require(URL(string: value)))
      request.setValue("Bearer \(Self.secret)", forHTTPHeaderField: "Authorization")
      authorization.authorize(&request)
      #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "\(value)")
    }
  }

  @Test("default ports compare equal to explicit ones")
  func effectivePorts() throws {
    let authorization = try GatewayEndpoint("https://gateway.example", accessToken: token())
      .authorization
    let request = authorization.request(
      for: try #require(URL(string: "https://GATEWAY.example:443/zones/status"))
    )
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.secret)")
  }

  @Test("redirects are followed only within the origin")
  func redirects() throws {
    let authorization = try GatewayEndpoint("http://10.0.0.20:8080", accessToken: token())
      .authorization

    var crossOrigin = URLRequest(url: try #require(URL(string: "http://10.0.0.99:8080/x")))
    crossOrigin.setValue("Bearer \(Self.secret)", forHTTPHeaderField: "Authorization")
    #expect(authorization.redirectedRequest(crossOrigin) == nil)

    let otherPort = URLRequest(url: try #require(URL(string: "http://10.0.0.20:9000/x")))
    #expect(authorization.redirectedRequest(otherPort) == nil)

    let sameOrigin = URLRequest(url: try #require(URL(string: "http://10.0.0.20:8080/y")))
    let followed = try #require(authorization.redirectedRequest(sameOrigin))
    #expect(followed.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.secret)")
  }

  @Test("the redirect guard is the session delegate")
  func sessionUsesRedirectGuard() throws {
    let authorization = try GatewayEndpoint("http://10.0.0.20:8080", accessToken: token())
      .authorization
    let session = authorization.makeSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let delegate = try #require(session.delegate as? GatewayRedirectGuard)
    #expect(delegate.authorization == authorization)
  }

  @Test("diagnostics redact the token, Bearer values and access_token parameters")
  func diagnosticsAreRedacted() throws {
    let value = try token()
    let diagnostic = ClientDiagnostic(
      schema: "swift-edge-vision.client-diagnostic/v1",
      kind: "clip_failure",
      eventKey: "k-\(Self.secret)",
      reason: "httpStatus(401)",
      detail:
        "GET /clip?access_token=\(Self.otherSecret)&x=1 Authorization: Bearer \(Self.otherSecret) raw \(Self.secret)",
      appVersion: "1.0"
    )
    let redacted = diagnostic.redacted(token: value)
    let encoded = try String(decoding: JSONEncoder().encode(redacted), as: UTF8.self)
    #expect(!encoded.contains(Self.secret))
    #expect(!encoded.contains(Self.otherSecret))
    #expect(redacted.detail.contains("access_token=<redacted>&x=1"))
    #expect(redacted.detail.contains("Bearer <redacted>"))
    #expect(redacted.reason == "httpStatus(401)")
  }

  @Test("settings keep the token in the token store, never in UserDefaults")
  @MainActor
  func settingsStoreTokenOutsideDefaults() throws {
    let suite = "GatewayAccessTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()

    let settings = GatewaySettings(defaults: defaults, tokenStore: store)
    try settings.save("http://10.0.0.20:8080", token: .replace(Self.secret))
    #expect(settings.hasAccessToken)
    #expect(store.storedOrigins == ["http://10.0.0.20:8080"])
    let persisted = defaults.persistentDomain(forName: suite) ?? [:]
    #expect(!"\(persisted)".contains(Self.secret))

    let restored = GatewaySettings(defaults: defaults, tokenStore: store)
    #expect(restored.endpoint?.accessToken == settings.endpoint?.accessToken)
  }

  @Test("keep, replace and remove apply to the same origin")
  @MainActor
  func keepReplaceRemove() throws {
    let suite = "GatewayAccessTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()
    let settings = GatewaySettings(defaults: defaults, tokenStore: store)

    try settings.save("http://10.0.0.20:8080", token: .replace(Self.secret))
    try settings.save("http://10.0.0.20:8080/")
    #expect(settings.endpoint?.accessToken == (try token()))

    try settings.save("http://10.0.0.20:8080", token: .replace(Self.otherSecret))
    #expect(settings.endpoint?.accessToken == (try token(Self.otherSecret)))

    try settings.save("http://10.0.0.20:8080", token: .remove)
    #expect(!settings.hasAccessToken)
    #expect(store.storedOrigins.isEmpty)
  }

  @Test("an invalid token is rejected before anything is saved")
  @MainActor
  func invalidTokenSavesNothing() throws {
    let suite = "GatewayAccessTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()
    let settings = GatewaySettings(defaults: defaults, tokenStore: store)

    #expect(throws: GatewayAccessTokenError.invalidLength) {
      try settings.save("http://10.0.0.20:8080", token: .replace("short"))
    }
    #expect(settings.endpoint == nil)
    #expect(store.storedOrigins.isEmpty)
  }

  @Test("changing the address drops the previous address's token")
  @MainActor
  func originChangeDropsToken() throws {
    let suite = "GatewayAccessTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()
    let settings = GatewaySettings(defaults: defaults, tokenStore: store)

    try settings.save("http://10.0.0.20:8080", token: .replace(Self.secret))
    try settings.save("https://gateway.example:8443")
    #expect(!settings.hasAccessToken)
    #expect(store.storedOrigins.isEmpty)

    try settings.save("https://gateway.example:8443", token: .replace(Self.secret))
    settings.clear()
    #expect(settings.endpoint == nil)
    #expect(store.storedOrigins.isEmpty)
  }

  @Test("a token change is a configuration change")
  func tokenChangesEndpointIdentity() throws {
    let bare = try GatewayEndpoint("http://10.0.0.20:8080")
    let withToken = bare.withAccessToken(try token())
    #expect(bare != withToken)
    #expect(withToken != bare.withAccessToken(try token(Self.otherSecret)))
  }

  @Test("only a 401 from bootstrap counts as a rejected token")
  func bootstrapTokenRejection() {
    func failure(_ status: Int) -> APIClientError {
      .httpStatus(APIHTTPFailure(statusCode: status, envelope: nil, responseETag: nil))
    }
    #expect(AppModel.isTokenRejection(failure(401)))
    #expect(!AppModel.isTokenRejection(failure(403)))
    #expect(!AppModel.isTokenRejection(failure(503)))
    #expect(!AppModel.isTokenRejection(URLError(.timedOut)))
  }

  @Test("clip 401 is a token problem and is not retried")
  func clipTokenRejection() {
    #expect(ClipFailureReason.classify(ClipTransferError.httpStatus(401)) == .tokenRejected)
    #expect(!ClipFailureReason.tokenRejected.isRetryable)
    #expect(ClipFailureReason.classify(ClipTransferError.httpStatus(403)) == .accessDenied)
  }
}

@Suite("Native live availability")
struct NativeLiveAvailabilityTests {
  @Test("a disabled native_live capability means no connection attempt")
  func disabledCapability() {
    let bootstrap = MobileBootstrap.testFixture(nativeLive: false)
    let availability = NativeLiveAvailability.resolve(bootstrap: bootstrap, access: .granted)
    #expect(availability == .unavailable(status: "disabled"))
    #expect(availability.title == "Live video is not available from this backend")
  }

  @Test("a ready native_live capability allows the relay path")
  func readyCapability() {
    let bootstrap = MobileBootstrap.testFixture(nativeLive: true)
    #expect(NativeLiveAvailability.resolve(bootstrap: bootstrap, access: .granted) == .ready)
  }

  @Test("access problems take precedence over a stale bootstrap")
  func accessStates() {
    let bootstrap = MobileBootstrap.testFixture(nativeLive: true)
    #expect(
      NativeLiveAvailability.resolve(bootstrap: bootstrap, access: .tokenRejected)
        == .tokenRejected)
    #expect(
      NativeLiveAvailability.resolve(bootstrap: nil, access: .unreachable)
        == .backendUnreachable)
    #expect(NativeLiveAvailability.resolve(bootstrap: nil, access: .unknown) == .checking)
    #expect(
      NativeLiveAvailability.resolve(bootstrap: bootstrap, access: .granted, isDemoMode: true)
        != .ready)
  }

  @Test("typed 503 native_live_unavailable stops the WebRTC loop")
  func typed503IsTerminal() throws {
    let url = try #require(URL(string: "http://10.0.0.20:8080/api/v1/live/whep"))
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
    let body = Data(
      #"{"error":{"code":"native_live_unavailable","message":"no relay"}}"#.utf8)
    #expect(throws: WHEPGatewayError.nativeLiveUnavailable) {
      try WHEPGatewayClient.requireStatus(response, data: body, expected: 201)
    }
    #expect(
      NativeLiveRetryPolicy.terminalMessage(for: WHEPGatewayError.nativeLiveUnavailable)
        == "Live video is not available from this backend")
  }

  @Test("other 503s and 401 are classified separately")
  func otherStatuses() throws {
    let url = try #require(URL(string: "http://10.0.0.20:8080/api/v1/live/turn-credentials"))
    let unavailable = try #require(
      HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
    #expect(throws: WHEPGatewayError.httpStatus(503)) {
      try WHEPGatewayClient.requireStatus(unavailable, data: Data("busy".utf8), expected: 200)
    }
    #expect(NativeLiveRetryPolicy.terminalMessage(for: WHEPGatewayError.httpStatus(503)) == nil)

    let unauthorized = try #require(
      HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
    #expect(throws: WHEPGatewayError.unauthorized) {
      try WHEPGatewayClient.requireStatus(unauthorized, data: Data(), expected: 200)
    }
    #expect(NativeLiveRetryPolicy.terminalMessage(for: WHEPGatewayError.unauthorized) != nil)
  }
}
