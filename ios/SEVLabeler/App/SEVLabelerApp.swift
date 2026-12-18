internal import SwiftUI

@main
struct SEVLabelerApp: App {
  @Environment(\.scenePhase) private var scenePhase
  @State private var model: AppModel
  @State private var gatewaySettings: GatewaySettings

  init() {
    let launchConfiguration = AppLaunchConfiguration.current()
    let resourceDirectory = Bundle.main.resourceURL ?? Bundle.main.bundleURL
    let defaultGatewayOrigin =
      Bundle.main.object(forInfoDictionaryKey: "SEVDefaultGatewayOrigin") as? String
    let applicationSupport =
      FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
      ).first ?? FileManager.default.temporaryDirectory
    let feedbackFilename =
      launchConfiguration.isDemoMode
      ? "pending-demo-feedback.json"
      : "pending-production-feedback.json"
    let storeURL =
      applicationSupport
      .appending(path: "SEVLabeler", directoryHint: .isDirectory)
      .appending(path: feedbackFilename)
    let clipStorageDirectory =
      applicationSupport
      .appending(path: "SEVLabeler", directoryHint: .isDirectory)
      .appending(path: "ProtectedClips", directoryHint: .isDirectory)
    _model = State(
      initialValue: AppModel(
        eventRepository: EventInboxRepositoryFactory.make(
          source: launchConfiguration.eventInboxSource,
          resourceDirectory: resourceDirectory
        ),
        feedbackStore: FilePendingFeedbackStore(fileURL: storeURL),
        clipRepositoryFactory: GatewayClipRepositoryFactory(storageDirectory: clipStorageDirectory),
        screenshotRoute: ScreenshotRoute.commandLineValue(CommandLine.arguments),
        eventInboxSource: launchConfiguration.eventInboxSource,
        dismissedEventKeys: AppModel.persistedDismissedEventKeys(),
        pendingInboxDispositions: AppModel.persistedPendingInboxDispositions()
      )
    )
    _gatewaySettings = State(
      initialValue: GatewaySettings(defaultOrigin: defaultGatewayOrigin)
    )
  }

  var body: some Scene {
    WindowGroup {
      AppRootView(model: model, gatewaySettings: gatewaySettings)
        .overlay {
          if scenePhase != .active {
            PrivacyCover()
          }
        }
    }
  }
}

private struct PrivacyCover: View {
  var body: some View {
    ZStack {
      AppPalette.background.ignoresSafeArea()
      VStack(spacing: 14) {
        Image(systemName: "eye.slash.fill")
          .font(.system(size: 38, weight: .semibold))
          .foregroundStyle(AppPalette.signal)
        Text("Edge Vision")
          .font(.title2.bold())
          .foregroundStyle(AppPalette.ink)
        Text("Protected while the app is inactive")
          .font(.subheadline)
          .foregroundStyle(AppPalette.muted)
      }
    }
    .accessibilityHidden(true)
  }
}

struct AppRootView: View {
  let model: AppModel
  let gatewaySettings: GatewaySettings
  @Environment(\.scenePhase) private var scenePhase
  @State private var reviewPresented = false
  @State private var didPresentScreenshotReview = false
  @State private var refreshRequest = 0
  @State private var selectedTab: AppTab

  init(model: AppModel, gatewaySettings: GatewaySettings) {
    self.model = model
    self.gatewaySettings = gatewaySettings
    let initialTab: AppTab
    switch model.screenshotRoute {
    case .live: initialTab = .live
    case .zones: initialTab = .zones
    default: initialTab = .events
    }
    _selectedTab = State(initialValue: initialTab)
  }

  var body: some View {
    Group {
      if model.screenshotRoute == .inbox || model.screenshotRoute == .live
        || model.screenshotRoute == .zones
      {
        TabView(selection: $selectedTab) {
          eventsNavigation
            .tabItem { Label("Events", systemImage: "tray.full.fill") }
            .tag(AppTab.events)

          NativeLiveView(
            settings: gatewaySettings,
            isActive: selectedTab == .live && scenePhase == .active,
            availability: model.nativeLiveAvailability,
            onRetryAvailability: { refreshRequest += 1 }
          )
          .tabItem { Label("Live", systemImage: "video.fill") }
          .tag(AppTab.live)

          NativeZonesView(
            settings: gatewaySettings,
            isActive: selectedTab == .zones && scenePhase == .active
          )
          .tabItem { Label("Zones", systemImage: "point.3.connected.trianglepath.dotted") }
          .tag(AppTab.zones)
        }
      } else {
        eventsNavigation
      }
    }
    .tint(AppPalette.signal)
    .task(id: refreshRequest) {
      guard scenePhase == .active else { return }
      await refreshProductionSession()
      if model.screenshotRoute == .review, !didPresentScreenshotReview {
        do {
          try await Task.sleep(for: .milliseconds(350))
          try Task.checkCancellation()
          didPresentScreenshotReview = true
          reviewPresented = true
        } catch is CancellationError {
          return
        } catch {
          return
        }
      }
    }
    .task(id: model.feedbackSyncRequest) {
      guard scenePhase == .active, model.feedbackSyncRequest > 0 else { return }
      await model.syncPendingFeedback()
    }
    .task(id: model.inboxDispositionSyncRequest) {
      guard scenePhase == .active, model.inboxDispositionSyncRequest > 0 else { return }
      await model.syncInboxDispositions()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        refreshRequest += 1
      }
    }
    .onChange(of: gatewaySettings.endpoint) { _, _ in
      refreshRequest += 1
    }
    .sheet(isPresented: $reviewPresented) {
      if let record = model.record(for: .review) {
        QuickReviewView(record: record, model: model)
          .presentationDetents([.large])
          .presentationDragIndicator(.visible)
      }
    }
  }

  private var eventsNavigation: some View {
    NavigationStack {
      Group {
        if (model.isLoading || model.isAwaitingInitialEventLoad) && model.events.isEmpty {
          ProgressView("Loading event review…")
            .tint(AppPalette.signal)
            .foregroundStyle(AppPalette.ink)
        } else if let failure = model.eventLoadFailure, model.events.isEmpty {
          ContentUnavailableView {
            Label(failure.title, systemImage: "exclamationmark.triangle")
          } description: {
            Text(failure.message)
          } actions: {
            Button("Try again") { refreshRequest += 1 }
              .buttonStyle(.borderedProminent)
          }
        } else if let record = model.record(for: model.screenshotRoute) {
          EventDetailView(
            record: record,
            model: model,
            focusOnFSM: model.screenshotRoute == .interaction || model.screenshotRoute == .camera,
            showsReviewButton: model.screenshotRoute != .camera
          )
        } else {
          InboxView(
            model: model,
            onRetry: { refreshRequest += 1 },
            onRefresh: refreshProductionSession
          )
        }
      }
      .sevBackground()
    }
    .demoDataDisclosure(isPresented: model.isDemoMode)
  }

  @MainActor
  private func refreshProductionSession() async {
    // Local review state must be visible even when bootstrap is offline or
    // spending its bounded read-retry budget.
    await model.loadPersistedFeedbackIfNeeded()
    await model.configureProductionGateway(gatewaySettings.endpoint)
    await model.syncInboxDispositions()
    await model.load()
    await model.syncPendingFeedback()
  }
}

private enum AppTab: Hashable {
  case events
  case live
  case zones
}
