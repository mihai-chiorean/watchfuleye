internal import Observation
internal import SwiftUI
internal import UIKit

struct NativeLiveView: View {
  let settings: GatewaySettings
  let isActive: Bool
  /// From the backend's bootstrap. WebRTC starts only when this is `.ready`.
  let availability: NativeLiveAvailability
  let onRetryAvailability: () -> Void

  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @State private var settingsPresented = false

  private var usesLandscapeWorkspace: Bool {
    isActive && verticalSizeClass == .compact
  }

  var body: some View {
    NavigationStack {
      Group {
        if let endpoint = settings.endpoint {
          if availability != .ready {
            unavailableState
          } else if isActive {
            NativeLiveSurface(
              endpoint: endpoint,
              usesLandscapeWorkspace: usesLandscapeWorkspace
            )
            .id(endpoint)
          } else {
            AppPalette.background
          }
        } else {
          ContentUnavailableView {
            Label("Private gateway required", systemImage: "video.fill")
          } description: {
            Text(
              "Add the dashboard backend address to view live video. The app never contacts the Jetson directly."
            )
          } actions: {
            Button("Configure gateway") { settingsPresented = true }
              .buttonStyle(.borderedProminent)
          }
        }
      }
      .sevBackground()
      .navigationTitle("Live")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(usesLandscapeWorkspace ? .hidden : .visible, for: .navigationBar)
      .toolbar(usesLandscapeWorkspace ? .hidden : .visible, for: .tabBar)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Gateway settings", systemImage: "gearshape") {
            settingsPresented = true
          }
        }
      }
      .sheet(isPresented: $settingsPresented) {
        GatewaySettingsView(settings: settings)
      }
    }
  }

  @ViewBuilder
  private var unavailableState: some View {
    ContentUnavailableView {
      Label(availability.title, systemImage: unavailableSymbol)
    } description: {
      Text(availability.message)
    } actions: {
      switch availability {
      case .checking:
        ProgressView()
      case .tokenRejected:
        Button("Enter token") { settingsPresented = true }
          .buttonStyle(.borderedProminent)
      case .backendUnreachable:
        Button("Try again") { onRetryAvailability() }
          .buttonStyle(.borderedProminent)
      case .unavailable, .ready:
        EmptyView()
      }
    }
  }

  private var unavailableSymbol: String {
    switch availability {
    case .checking: "hourglass"
    case .tokenRejected: "key.slash"
    case .backendUnreachable: "wifi.exclamationmark"
    case .unavailable, .ready: "video.slash"
    }
  }
}

private struct NativeLiveSurface: View {
  @State private var model: NativeLiveModel
  let usesLandscapeWorkspace: Bool

  init(endpoint: GatewayEndpoint, usesLandscapeWorkspace: Bool) {
    self.usesLandscapeWorkspace = usesLandscapeWorkspace
    _model = State(initialValue: NativeLiveModel(endpoint: endpoint))
  }

  var body: some View {
    Group {
      if usesLandscapeWorkspace {
        LiveLandscapeWorkspace(model: model)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            LiveVideoViewport(
              renderer: model.renderer,
              overlayNotice: model.overlayNotice,
              allowsZoom: false,
              cornerRadius: 18
            )
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .background(
              AppPalette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            if let scene = model.latestFrame?.sceneValidity {
              SceneValidityCard(scene: scene)
            }

            SectionCard("Connection", eyebrow: "Private gateway") {
              HStack(spacing: 10) {
                StatusPill(
                  text: model.detectionStatusText,
                  color: model.detectionStatusColor,
                  systemImage: "scope"
                )
                Text(model.detectionMessage)
                  .font(.footnote)
                  .foregroundStyle(AppPalette.muted)
              }
              Button("Reconnect live view", systemImage: "arrow.clockwise") {
                model.reload()
              }
              .buttonStyle(.bordered)
              .tint(AppPalette.signal)
            }
          }
          .padding(16)
        }
      }
    }
    .sevBackground()
    .task(id: model.connectionGeneration) {
      await model.run()
    }
    .onDisappear {
      model.stopImmediately()
    }
  }
}

private struct LiveLandscapeWorkspace: View {
  let model: NativeLiveModel

  var body: some View {
    GeometryReader { proxy in
      let frameSize = fittedVideoSize(in: proxy.size)
      ZStack {
        Color.black.ignoresSafeArea()
        LiveVideoViewport(
          renderer: model.renderer,
          overlayNotice: model.overlayNotice,
          allowsZoom: true,
          cornerRadius: 0
        )
        .frame(width: frameSize.width, height: frameSize.height)

        VStack {
          HStack(alignment: .top) {
            StatusPill(
              text: model.videoStatusText,
              color: model.videoStatusColor,
              systemImage: "video.fill"
            )
            Spacer()
            StatusPill(
              text: model.detectionStatusText,
              color: model.detectionStatusColor,
              systemImage: "scope"
            )
          }
          .padding(12)
          Spacer()
          HStack {
            Text("Pinch to zoom · double-tap to reset")
              .font(.caption.weight(.medium))
              .foregroundStyle(.white.opacity(0.9))
            Spacer()
            Button("Reconnect", systemImage: "arrow.clockwise") {
              model.reload()
            }
            .buttonStyle(.bordered)
            .tint(AppPalette.signal)
          }
          .padding(12)
          .background(.black.opacity(0.62), in: Capsule())
          .padding(12)
        }
      }
    }
    .ignoresSafeArea()
  }

  private func fittedVideoSize(in available: CGSize) -> CGSize {
    let aspectRatio = 16.0 / 9.0
    let width = min(available.width, available.height * aspectRatio)
    return CGSize(width: width, height: width / aspectRatio)
  }
}

private struct LiveVideoViewport: View {
  let renderer: AtomicWebRTCMetalView
  let overlayNotice: String
  let allowsZoom: Bool
  let cornerRadius: CGFloat

  @State private var magnification = 1.0
  @State private var settledMagnification = 1.0

  var body: some View {
    if allowsZoom {
      viewport
        .gesture(magnificationGesture)
        .onTapGesture(count: 2) {
          resetZoom()
        }
    } else {
      viewport
    }
  }

  private var viewport: some View {
    ZStack(alignment: .bottomLeading) {
      Color.black
      ZStack(alignment: .bottomLeading) {
        AtomicWebRTCView(renderer: renderer)
        VStack(alignment: .leading, spacing: 6) {
          Text(overlayNotice)
            .font(.caption2.weight(.medium))
            .foregroundStyle(AppPalette.ink)
        }
        .padding(10)
        .background(
          .black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .padding(10)
      }
      .scaleEffect(magnification)
      .animation(.snappy(duration: 0.18), value: magnification)
      if allowsZoom, magnification > 1.01 {
        Button("\(magnification, format: .number.precision(.fractionLength(1)))×") {
          resetZoom()
        }
        .font(.caption.weight(.bold))
        .buttonStyle(.borderedProminent)
        .tint(AppPalette.signal)
        .padding(12)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .contentShape(Rectangle())
  }

  private var magnificationGesture: some Gesture {
    MagnifyGesture()
      .onChanged { value in
        magnification = min(max(1, settledMagnification * value.magnification), 4)
      }
      .onEnded { _ in
        settledMagnification = magnification
      }
  }

  private func resetZoom() {
    withAnimation(.snappy(duration: 0.18)) {
      magnification = 1
      settledMagnification = 1
    }
  }
}

/// Signaling answers that retrying cannot fix. The WebRTC loop stops on them
/// and shows the message until the user reconnects or the settings change.
enum NativeLiveRetryPolicy {
  static func terminalMessage(for error: any Error) -> String? {
    switch error {
    case WHEPGatewayError.unauthorized:
      "Token missing or wrong · enter the backend token in settings"
    case WHEPGatewayError.nativeLiveUnavailable:
      "Live video is not available from this backend"
    default:
      nil
    }
  }
}

@Observable
@MainActor
private final class NativeLiveModel {
  enum VideoConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case recovering
    /// A terminal answer (token rejected, native live unavailable). No retry
    /// until the user reconnects or the configuration changes.
    case stopped
  }

  enum DetectionConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case recovering
    case tokenRejected
  }

  let renderer: AtomicWebRTCMetalView
  private let endpoint: GatewayEndpoint
  private let gateway: any LiveGatewayServing
  private let peer: NativeWebRTCPeerSession
  private(set) var latestFrame: DetectionFrame?
  private(set) var connectionState: DetectionConnectionState = .idle
  private(set) var videoConnectionState: VideoConnectionState = .idle
  private(set) var overlaySessionState: NativeLiveSessionState = .idle
  private(set) var videoFailureMessage: String?
  private(set) var connectionGeneration = 0
  private var latestFrameReceivedAt: Date?
  private var detectionAttemptStartedAt: Date?

  init(endpoint: GatewayEndpoint, gateway: (any LiveGatewayServing)? = nil) {
    self.endpoint = endpoint
    self.gateway = gateway ?? GatewayOperationsClient(endpoint: endpoint)
    let renderer = AtomicWebRTCMetalView()
    self.renderer = renderer
    peer = NativeWebRTCPeerSession(
      gateway: WHEPGatewayClient(endpoint: endpoint),
      renderer: renderer
    )
  }

  var videoStatusText: String {
    switch videoConnectionState {
    case .idle: "Video paused"
    case .connecting: "Connecting WebRTC"
    case .connected: "Native live video"
    case .recovering: "Recovering video"
    case .stopped: "Video stopped"
    }
  }

  var videoStatusColor: Color {
    switch videoConnectionState {
    case .connected: AppPalette.teal
    case .connecting, .recovering: AppPalette.warning
    case .stopped: AppPalette.danger
    case .idle: AppPalette.muted
    }
  }

  var detectionStatusText: String {
    switch connectionState {
    case .idle: "Detections paused"
    case .connecting: "Connecting detections"
    case .connected: "Detections connected"
    case .recovering: "Detections recovering"
    case .tokenRejected: "Token missing or wrong"
    }
  }

  var detectionStatusColor: Color {
    switch connectionState {
    case .connected: AppPalette.teal
    case .connecting, .recovering: AppPalette.warning
    case .tokenRejected: AppPalette.danger
    case .idle: AppPalette.muted
    }
  }

  var detectionMessage: String {
    switch connectionState {
    case .idle:
      "The Live tab is not consuming camera or detector resources."
    case .connecting:
      "Opening the gateway’s exact-frame detector stream."
    case .connected:
      switch latestFrame?.overlayIdentityValidation {
      case .qualified:
        "Detector metadata has source-frame identity and is joined only to an exact WebRTC frame."
      case .unavailable, .invalid, .malformed, .unknownStatus, .v1OrUnknownSchema, .none:
        "Detector stream is current, but this frame cannot authorize boxes. Video remains visible."
      }
    case .recovering:
      "The detector stream ended or stalled. Retrying with bounded backoff."
    case .tokenRejected:
      "The backend answered 401. Enter the backend's token in the settings, then reconnect."
    }
  }

  var overlayNotice: String {
    if let videoFailureMessage,
      videoConnectionState == .recovering || videoConnectionState == .stopped
    {
      return videoFailureMessage
    }
    switch overlaySessionState {
    case .synchronized:
      return "WebRTC relay · exact-frame overlay"
    case .waitingSameEpoch:
      return "WebRTC relay · waiting for same-epoch metadata"
    case .waitingMetadata:
      return "WebRTC relay · metadata stale, boxes cleared"
    case .noFrameIdentity:
      return "WebRTC video · signaling epoch unavailable, boxes cleared"
    case .connecting:
      return "Connecting through the private WebRTC relay"
    case .reconnecting:
      return "Native video stalled · reconnecting"
    case .background, .idle:
      return "Native live view paused"
    }
  }

  func run() async {
    let runGeneration = connectionGeneration
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await self.consumeWebRTC(runGeneration: runGeneration) }
      group.addTask { await self.consumeDetections(runGeneration: runGeneration) }
      group.addTask { await self.watchFreshness(runGeneration: runGeneration) }
      await group.waitForAll()
    }
    guard runGeneration == connectionGeneration else { return }
    await peer.stop(ownerGeneration: runGeneration)
    renderer.stopRendering()
  }

  func stopImmediately() {
    let stoppedGeneration = connectionGeneration
    connectionGeneration += 1
    renderer.stopRendering()
    discardLatestFrame()
    connectionState = .idle
    videoConnectionState = .idle
    overlaySessionState = .idle
    Task { await peer.stop(ownerGeneration: stoppedGeneration) }
  }

  func reload() {
    let stoppedGeneration = connectionGeneration
    discardLatestFrame()
    connectionState = .connecting
    videoConnectionState = .connecting
    connectionGeneration += 1
    Task { await peer.stop(ownerGeneration: stoppedGeneration) }
  }

  private func consumeWebRTC(runGeneration: Int) async {
    var retryAttempt = 0
    while !Task.isCancelled, runGeneration == connectionGeneration {
      videoConnectionState = retryAttempt == 0 ? .connecting : .recovering
      videoFailureMessage = nil
      do {
        let connection = try await peer.connect(ownerGeneration: runGeneration)
        try await consume(connection, runGeneration: runGeneration)
      } catch is CancellationError {
        break
      } catch {
        await peer.stop(ownerGeneration: runGeneration)
        guard !Task.isCancelled else { break }
        if let terminal = NativeLiveRetryPolicy.terminalMessage(for: error) {
          videoConnectionState = .stopped
          videoFailureMessage = terminal
          break
        }
        videoConnectionState = .recovering
        videoFailureMessage = Self.userMessage(for: error)
        retryAttempt = min(retryAttempt + 1, 5)
        do {
          try await Task.sleep(for: .seconds(Double(1 << min(retryAttempt - 1, 4))))
        } catch {
          break
        }
      }
    }
    await peer.stop(ownerGeneration: runGeneration)
  }

  private func consumeDetections(runGeneration: Int) async {
    var retryAttempt = 0
    while !Task.isCancelled, runGeneration == connectionGeneration {
      connectionState = retryAttempt == 0 ? .connecting : .recovering
      detectionAttemptStartedAt = Date()
      do {
        try await consumeOneDetectionStream(runGeneration: runGeneration)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        discardLatestFrame()
        if (error as? GatewayOperationsError)?.isUnauthorized == true {
          connectionState = .tokenRejected
          return
        }
        connectionState = .recovering
        retryAttempt = min(retryAttempt + 1, 5)
        do {
          try await Task.sleep(for: .seconds(Double(1 << min(retryAttempt, 4))))
        } catch is CancellationError {
          return
        } catch {
          return
        }
      }
    }
  }

  private func consumeOneDetectionStream(runGeneration: Int) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await self.gateway.consumeDetections { [weak self] frame in
          await self?.received(frame, runGeneration: runGeneration)
        }
        throw GatewayOperationsError.streamEnded
      }
      group.addTask {
        while !Task.isCancelled {
          try await Task.sleep(for: .milliseconds(100))
          if await self.isDetectionStreamStale(runGeneration: runGeneration) {
            throw GatewayOperationsError.streamEnded
          }
        }
      }
      _ = try await group.next()
      group.cancelAll()
    }
  }

  private func isDetectionStreamStale(runGeneration: Int) -> Bool {
    guard runGeneration == connectionGeneration else { return true }
    let reference = latestFrameReceivedAt ?? detectionAttemptStartedAt
    return reference.map { Date().timeIntervalSince($0) >= 5 } ?? false
  }

  private func received(_ frame: DetectionFrame, runGeneration: Int) {
    guard runGeneration == connectionGeneration else { return }
    latestFrame = frame
    latestFrameReceivedAt = Date()
    connectionState = .connected
    if renderer.insert(metadata: frame) == .conflict {
      videoFailureMessage = "Conflicting frame identity received · reconnecting safely"
      connectionGeneration += 1
    }
  }

  private func consume(
    _ connection: NativePeerConnection,
    runGeneration: Int
  ) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        for await event in connection.events {
          try Task.checkCancellation()
          try await self.handle(
            event,
            expectedPeerGeneration: connection.generation,
            runGeneration: runGeneration
          )
        }
        throw NativeWebRTCError.connectionEnded
      }
      group.addTask {
        let delay = max(0, connection.refreshAfter.timeIntervalSinceNow)
        try await Task.sleep(for: .seconds(delay))
        throw NativeWebRTCError.credentialRefreshRequired
      }
      _ = try await group.next()
      group.cancelAll()
    }
  }

  private func handle(
    _ event: NativePeerEvent,
    expectedPeerGeneration: UInt64,
    runGeneration: Int
  ) async throws {
    guard runGeneration == connectionGeneration else { throw CancellationError() }
    switch event {
    case .connection(let generation, .connected) where generation == expectedPeerGeneration:
      videoConnectionState = .connected
    case .connection(let generation, let state) where generation == expectedPeerGeneration:
      switch state {
      case .failed, .disconnected, .closed:
        throw NativeWebRTCError.connectionEnded
      case .new, .connecting:
        videoConnectionState = .connecting
      case .connected:
        videoConnectionState = .connected
      }
    case .selectedPair(
      let generation,
      let localCandidateSDP,
      let remoteCandidateSDP
    ) where generation == expectedPeerGeneration:
      try await peer.authorizeSelectedPair(
        generation: generation,
        localCandidateSDP: localCandidateSDP,
        remoteCandidateSDP: remoteCandidateSDP
      )
    default:
      return
    }
  }

  private func watchFreshness(runGeneration: Int) async {
    while !Task.isCancelled, runGeneration == connectionGeneration {
      do {
        try await Task.sleep(for: .milliseconds(100))
      } catch {
        return
      }
      // A terminal signaling answer has stopped video; do not restart it.
      if videoConnectionState == .stopped { return }
      overlaySessionState = renderer.evaluateFreshness()
      if overlaySessionState == .reconnecting {
        videoFailureMessage = "Decoded video stopped for 500 ms · reconnecting"
        videoConnectionState = .recovering
        connectionGeneration += 1
        return
      }
    }
  }

  private static func userMessage(for error: any Error) -> String {
    switch error {
    case NativeWebRTCError.cacheableSignalingResponse:
      "Gateway signaling was cacheable · rejected and retrying"
    case NativeWebRTCError.unauthorizedSelectedPair:
      "WebRTC selected an unexpected relay path · rejected and retrying"
    case NativeWebRTCError.credentialRefreshRequired:
      "Refreshing the private relay session"
    case WHEPGatewayError.httpStatus(404):
      "Gateway needs the native-live update · retrying"
    case WHEPGatewayError.httpStatus:
      "Gateway refused native live signaling · retrying"
    case WHEPGatewayError.malformedRelayConfiguration:
      "Gateway returned an unsafe TURN route · rejected and retrying"
    case WHEPGatewayError.expiredRelayConfiguration:
      "Gateway returned expired TURN credentials · retrying"
    case WHEPGatewayError.cacheableRelayConfiguration:
      "Gateway TURN credentials were cacheable · rejected and retrying"
    case URLError.notConnectedToInternet:
      "No route to the private gateway · retrying"
    default:
      "Native WebRTC interrupted · retrying"
    }
  }

  private func discardLatestFrame() {
    latestFrame = nil
    latestFrameReceivedAt = nil
    detectionAttemptStartedAt = nil
  }
}

private struct SceneValidityCard: View {
  let scene: SceneValidity

  var body: some View {
    let isValid = scene.level == "valid"
    SectionCard("Scene registration", eyebrow: "Detector") {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: isValid ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
          .foregroundStyle(isValid ? AppPalette.teal : AppPalette.warning)
        VStack(alignment: .leading, spacing: 4) {
          Text(isValid ? "Spatial alerts available" : "Spatial alerts paused")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.ink)
          Text(
            scene.reason?.replacingOccurrences(of: "_", with: " ") ?? "Scene status not supplied"
          )
          .font(.footnote)
          .foregroundStyle(AppPalette.muted)
          if let confident = scene.confidentLandmarks, let total = scene.totalLandmarks {
            Text("Landmarks: \(confident)/\(total)")
              .font(.caption.monospacedDigit())
              .foregroundStyle(AppPalette.muted)
          }
          if scene.reason == "automatic_registration_applied" {
            let values = [
              scene.translationXPx.map {
                "x \($0.formatted(.number.precision(.fractionLength(1)))) px"
              },
              scene.translationYPx.map {
                "y \($0.formatted(.number.precision(.fractionLength(1)))) px"
              },
              scene.residualPx.map {
                "residual \($0.formatted(.number.precision(.fractionLength(1)))) px"
              },
            ]
            .compactMap { $0 }
            if !values.isEmpty {
              Text("Runtime-only correction: \(values.joined(separator: " · "))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(AppPalette.muted)
            }
          }
        }
      }
    }
  }
}
