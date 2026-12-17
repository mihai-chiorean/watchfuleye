internal import Foundation
internal import Testing
@testable import SEVLabeler

@Suite("Private gateway configuration")
struct GatewayConfigurationTests {
  @Test("private and secure gateway origins are accepted")
  func acceptedOrigins() throws {
    let origins = [
      "https://gateway.example",
      "http://172.16.0.10:8002",
      "http://100.64.0.10:8002",
      "http://gateway-host.local:8002",
      "http://gateway-host:8002",
      "http://[::1]:8002",
      "http://[fd7a:115c:a1e0::1]:8002",
      "http://[fe80::1]:8002",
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

  @Test("embedded dashboard routes select only their operational surface")
  func embeddedRoutes() throws {
    let endpoint = try GatewayEndpoint("https://gateway.example")
    #expect(endpoint.dashboardURL(for: .live).fragment == "embed=live&live=mse&src=relayed")
    #expect(endpoint.dashboardURL(for: .zones).fragment == "embed=zones")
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

    let settings = GatewaySettings(defaults: defaults, defaultOrigin: nil)
    #expect(settings.endpoint == nil)
    try settings.save("http://172.16.0.10:8002/")
    #expect(settings.endpoint?.baseURL.absoluteString == "http://172.16.0.10:8002")

    let restored = GatewaySettings(defaults: defaults, defaultOrigin: nil)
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
    let fallback = "http://100.64.0.10:8002"

    let initial = GatewaySettings(defaults: defaults, defaultOrigin: fallback)
    #expect(initial.endpoint?.baseURL.absoluteString == fallback)

    defaults.set("not a valid gateway", forKey: "private-gateway-origin")
    let recovered = GatewaySettings(defaults: defaults, defaultOrigin: fallback)
    #expect(recovered.endpoint?.baseURL.absoluteString == fallback)

    try initial.save("http://172.16.0.10:8002")
    let overridden = GatewaySettings(defaults: defaults, defaultOrigin: fallback)
    #expect(overridden.endpoint?.baseURL.absoluteString == "http://172.16.0.10:8002")

    overridden.clear()
    let removed = GatewaySettings(defaults: defaults, defaultOrigin: fallback)
    #expect(removed.endpoint == nil)
  }

  @Test("user-facing web failures do not expose raw network diagnostics")
  func failureClassification() {
    #expect(
      EmbeddedDashboardFailure.classify(URLError(.notConnectedToInternet))?.kind
        == .connection
    )
    #expect(EmbeddedDashboardFailure.classify(URLError(.timedOut))?.kind == .timeout)
    #expect(
      EmbeddedDashboardFailure.classify(
        URLError(.appTransportSecurityRequiresSecureConnection)
      )?.kind == .transportSecurity
    )
    #expect(
      EmbeddedDashboardFailure.classify(URLError(.serverCertificateUntrusted))?.kind
        == .secureConnection
    )
    #expect(EmbeddedDashboardFailure.classify(URLError(.cancelled)) == nil)
  }
}
