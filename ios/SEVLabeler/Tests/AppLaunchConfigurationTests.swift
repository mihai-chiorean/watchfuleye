internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Safe event inbox launch configuration")
struct AppLaunchConfigurationTests {
  @Test
  func `demo fixtures require an explicit debug-only launch argument`() {
    let ordinaryDebugLaunch = AppLaunchConfiguration(
      arguments: ["SEVLabeler"],
      permitsDemoFixtures: true
    )
    let screenshotLaunch = AppLaunchConfiguration(
      arguments: ["SEVLabeler", "--screenshot-route", "interaction"],
      permitsDemoFixtures: true
    )
    let explicitDemoLaunch = AppLaunchConfiguration(
      arguments: ["SEVLabeler", "--demo-fixtures"],
      permitsDemoFixtures: true
    )

    #expect(ordinaryDebugLaunch.eventInboxSource == .productionUnavailable)
    #expect(screenshotLaunch.eventInboxSource == .productionUnavailable)
    #expect(explicitDemoLaunch.eventInboxSource == .demoFixtures)
    #expect(explicitDemoLaunch.isDemoMode)
  }

  @Test
  func `a production launch cannot enable bundled fixtures`() {
    let configuration = AppLaunchConfiguration(
      arguments: ["SEVLabeler", "--demo-fixtures"],
      permitsDemoFixtures: false
    )

    #expect(configuration.eventInboxSource == .productionUnavailable)
    #expect(!configuration.isDemoMode)
  }

  @Test
  @MainActor
  func `unconfigured production review leaves the inbox empty`() async {
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: InMemoryPendingFeedbackStore(),
      eventInboxSource: .productionUnavailable
    )

    await model.load()

    #expect(model.events.isEmpty)
    #expect(model.eventLoadFailure?.kind == .configuration)
    #expect(!model.isDemoMode)
    #expect(model.record(for: .interaction) == nil)
  }

  @Test
  @MainActor
  func `explicit demo mode uses the bundled fixture repository`() async throws {
    let repository = EventInboxRepositoryFactory.make(
      source: .demoFixtures,
      resourceDirectory: FixtureTestSupport.fixtureDirectory
    )
    let model = AppModel(
      eventRepository: repository,
      feedbackStore: InMemoryPendingFeedbackStore(),
      eventInboxSource: .demoFixtures
    )

    await model.load()

    #expect(model.events.count == 5)
    #expect(model.eventLoadFailure == nil)
    #expect(model.isDemoMode)
    #expect(model.record(for: .interaction)?.fixtureName == "interaction-observed")
  }

  @Test
  @MainActor
  func `configured gateway replaces the unavailable production inbox`() async throws {
    let client = TestGatewayAPIClient(bootstrap: .testFixture(events: true))
    let model = AppModel(
      eventRepository: EventInboxUnavailableRepository(),
      feedbackStore: InMemoryPendingFeedbackStore(),
      gatewayAPIClientFactory: { _ in client },
      eventInboxSource: .productionUnavailable
    )

    await model.configureProductionGateway(
      try GatewayEndpoint("http://100.64.0.10:8080")
    )

    #expect(model.eventInboxSource == .gateway)
    #expect(model.mobileBootstrap?.supportsEvents == true)
    #expect(!model.isDemoMode)
  }

  @Test
  func `release project configuration excludes fixtures and private gateway defaults`() throws {
    let projectRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let projectYAML = try String(
      contentsOf: projectRoot.appending(path: "project.yml"),
      encoding: .utf8
    )
    let fixtureNames = [
      "bike-gone.json",
      "camera-incident.json",
      "example-zone-spec.json",
      "interaction-observed.json",
      "malformed-optional-evidence.json",
      "person-at-bike.json",
    ]

    #expect(projectYAML.contains("Release:\n      SEV_DEFAULT_GATEWAY_ORIGIN: \"\""))
    #expect(
      projectYAML.contains(
        "Debug:\n      SEV_DEFAULT_GATEWAY_ORIGIN: \"\""
      )
    )
    for fixtureName in fixtureNames {
      #expect(projectYAML.contains("            - \(fixtureName)"))
    }
  }
}
