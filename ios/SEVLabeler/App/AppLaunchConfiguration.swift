internal import Foundation

enum EventInboxSource: Sendable, Equatable {
  case productionUnavailable
  case gateway
  case demoFixtures
}

/// Resolves once at launch so bundled sample data can never become a live-review
/// fallback. Demo fixtures are deliberately available only to explicit Debug runs.
struct AppLaunchConfiguration: Sendable, Equatable {
  let eventInboxSource: EventInboxSource

  init(arguments: [String], permitsDemoFixtures: Bool) {
    eventInboxSource =
      permitsDemoFixtures && arguments.contains("--demo-fixtures")
      ? .demoFixtures
      : .productionUnavailable
  }

  static func current(arguments: [String] = CommandLine.arguments) -> Self {
    #if DEBUG
      Self(arguments: arguments, permitsDemoFixtures: true)
    #else
      Self(arguments: arguments, permitsDemoFixtures: false)
    #endif
  }

  var isDemoMode: Bool {
    eventInboxSource == .demoFixtures
  }
}

enum EventInboxUnavailableError: Error, Sendable, Equatable {
  case productionIntegrationNotConfigured
  case gatewayConfigurationInvalid
  case gatewayBootstrapUnavailable
  case gatewayTokenRejected
  case gatewayCapabilityUnavailable(name: String, status: String)
}

actor EventInboxUnavailableRepository: EventRepository {
  private let error: EventInboxUnavailableError

  init(error: EventInboxUnavailableError = .productionIntegrationNotConfigured) {
    self.error = error
  }

  func loadEvents() throws -> [EventRecord] {
    throw error
  }
}

enum EventInboxRepositoryFactory {
  static func make(
    source: EventInboxSource,
    resourceDirectory: URL
  ) -> any EventRepository {
    switch source {
    case .productionUnavailable:
      EventInboxUnavailableRepository()
    case .gateway:
      EventInboxUnavailableRepository(error: .gatewayConfigurationInvalid)
    case .demoFixtures:
      FixtureEventRepository(resourceDirectory: resourceDirectory)
    }
  }

  static func makeGatewayAPIClient(for endpoint: GatewayEndpoint) throws -> APIClient {
    try APIClient(
      baseURL: endpoint.baseURL,
      accessToken: endpoint.accessToken,
      allowsInsecureHTTP: endpoint.baseURL.scheme?.lowercased() == "http"
    )
  }
}
