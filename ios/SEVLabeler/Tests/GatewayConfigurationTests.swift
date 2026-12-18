internal import Foundation
internal import Testing
@testable import SEVLabeler

@Suite("Private gateway configuration")
struct GatewayConfigurationTests {
  @Test("private and secure gateway origins are accepted")
  func acceptedOrigins() throws {
    let origins = [
      "https://gateway.example",
      "http://172.16.0.10:8080",
      "http://100.64.0.10:8080",
      "http://gateway-host.local:8080",
      "http://gateway-host:8080",
      "http://[::1]:8080",
      "http://[fd7a:115c:a1e0::1]:8080",
      "http://[fe80::1]:8080",
    ]

    for origin in origins {
      #expect(try GatewayEndpoint(origin).baseURL.host() != nil)
    }
  }

  @Test("insecure public gateway origins are rejected")
  func rejectsPublicHTTP() {
    let publicOrigins = [
      "http://gateway.example",
      "http://fc-public.example",
      "http://fd-public.example",
      "http://fe80-public.example",
      "http://8.8.8.8",
      "http://[2001:4860:4860::8888]",
    ]
    for origin in publicOrigins {
      #expect(throws: GatewayConfigurationError.insecurePublicHTTP) {
        try GatewayEndpoint(origin)
      }
    }
  }

  @Test("gateway field cannot carry credentials or hidden routing data")
  func rejectsCredentialsAndRoutingData() {
    let invalid = [
      "https://owner:secret@gateway.example",
      "https://gateway.example?token=secret",
      "https://gateway.example#token=secret",
    ]
    for value in invalid {
      #expect(throws: GatewayConfigurationError.credentialsInURL) {
        try GatewayEndpoint(value)
      }
    }
    #expect(throws: GatewayConfigurationError.unsupportedPath) {
      try GatewayEndpoint("https://gateway.example/dashboard")
    }
  }

  @Test("application transport policy permits supported private HTTP ranges")
  func privateHTTPTransportPolicy() throws {
    let transportSecurity = try #require(
      Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity")
        as? [String: Any]
    )
    let exceptionDomains = try #require(
      transportSecurity["NSExceptionDomains"] as? [String: Any]
    )
    let expectedRanges = [
      "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
      "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "fe80::/10",
    ]

    for range in expectedRanges {
      let exception = try #require(exceptionDomains[range] as? [String: Any])
      #expect(exception["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true)
    }
  }

  @Test("gateway preference persists and can be removed")
  @MainActor
  func persistence() throws {
    let suite = "GatewayConfigurationTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()

    let settings = GatewaySettings(defaults: defaults, defaultOrigin: nil, tokenStore: store)
    #expect(settings.endpoint == nil)
    try settings.save("http://172.16.0.10:8080/")
    #expect(settings.endpoint?.baseURL.absoluteString == "http://172.16.0.10:8080")

    let restored = GatewaySettings(defaults: defaults, defaultOrigin: nil, tokenStore: store)
    #expect(restored.endpoint == settings.endpoint)
    restored.clear()
    #expect(restored.endpoint == nil)
  }

  @Test("bundled fallback is used until explicitly overridden or removed")
  @MainActor
  func bundledFallback() throws {
    let suite = "GatewayConfigurationTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = InMemoryGatewayTokenStore()
    let fallback = "http://100.64.0.10:8080"

    let initial = GatewaySettings(defaults: defaults, defaultOrigin: fallback, tokenStore: store)
    #expect(initial.endpoint?.baseURL.absoluteString == fallback)

    defaults.set("not a valid gateway", forKey: "private-gateway-origin")
    let recovered = GatewaySettings(defaults: defaults, defaultOrigin: fallback, tokenStore: store)
    #expect(recovered.endpoint?.baseURL.absoluteString == fallback)

    try initial.save("http://172.16.0.10:8080")
    let overridden = GatewaySettings(defaults: defaults, defaultOrigin: fallback, tokenStore: store)
    #expect(overridden.endpoint?.baseURL.absoluteString == "http://172.16.0.10:8080")

    overridden.clear()
    let removed = GatewaySettings(defaults: defaults, defaultOrigin: fallback, tokenStore: store)
    #expect(removed.endpoint == nil)
  }
}
