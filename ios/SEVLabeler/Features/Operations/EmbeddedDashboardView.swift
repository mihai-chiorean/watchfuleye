internal import SwiftUI

// The live overlay contract requires an authoritative frame identity before any HLS surface may
// draw detector boxes. Keep the historical implementation available for
// reference, but exclude it from every build until that contract exists.
#if false
struct EmbeddedDashboardView: View {
  let target: EmbeddedDashboardTarget
  let settings: GatewaySettings
  let isActive: Bool

  @State private var loadModel = EmbeddedDashboardLoadModel()
  @State private var settingsPresented = false
  @State private var reloadGeneration = 0
  @State private var hasActivated = false

  var body: some View {
    NavigationStack {
      Group {
        if let endpoint = settings.endpoint {
          if isActive || (target == .zones && hasActivated) {
            ZStack {
              EmbeddedDashboardWebView(
                url: endpoint.dashboardURL(for: target),
                target: target,
                isActive: isActive,
                reloadGeneration: reloadGeneration,
                loadModel: loadModel
              )
              .ignoresSafeArea(edges: .bottom)

              if loadModel.isLoading {
                ProgressView("Connecting to private gateway…")
                  .padding(16)
                  .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
              }

              if let failure = loadModel.failure {
                ContentUnavailableView {
                  Label(failure.title, systemImage: failure.systemImage)
                } description: {
                  Text(failure.message)
                } actions: {
                  Button("Try again") { reloadGeneration += 1 }
                    .buttonStyle(.borderedProminent)
                  Button("Gateway settings") { settingsPresented = true }
                    .buttonStyle(.bordered)
                }
                .padding()
                .background(AppPalette.background.opacity(0.96))
              }
            }
          } else {
            AppPalette.background
          }
        } else {
          ContentUnavailableView {
            Label("Private gateway required", systemImage: target.systemImage)
          } description: {
            Text(setupMessage)
          } actions: {
            Button("Configure gateway") { settingsPresented = true }
              .buttonStyle(.borderedProminent)
          }
        }
      }
      .sevBackground()
      .navigationTitle(target.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if settings.endpoint != nil, target == .live {
          ToolbarItem(placement: .topBarTrailing) {
            Button("Reload", systemImage: "arrow.clockwise") {
              reloadGeneration += 1
            }
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Gateway settings", systemImage: "gearshape") {
            settingsPresented = true
          }
        }
      }
      .sheet(isPresented: $settingsPresented) {
        GatewaySettingsView(settings: settings)
      }
      .onChange(of: isActive, initial: true) { _, active in
        if active { hasActivated = true }
      }
    }
  }

  private var setupMessage: String {
    switch target {
    case .live:
      "Add the private dashboard backend address to stream video and synchronized detector boxes. The app never contacts the Jetson directly."
    case .zones:
      "Add the private dashboard backend address to load and safely revise the authoritative camera zones."
    }
  }
}
#endif

struct GatewaySettingsView: View {
  let settings: GatewaySettings

  @Environment(\.dismiss) private var dismiss
  @State private var rawValue = ""
  @State private var validationMessage: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("https://gateway.example", text: $rawValue)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .textContentType(.URL)

          if let validationMessage {
            Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(AppPalette.danger)
          }
        } header: {
          Text("Private gateway")
        } footer: {
          Text(
            "Use the dashboard backend origin only. Local and tailnet HTTP addresses are accepted; public addresses must use HTTPS. Credentials and tokens are not stored in this field."
          )
        }

        if settings.endpoint != nil {
          Section {
            Button("Remove gateway", role: .destructive) {
              settings.clear()
              rawValue = ""
              validationMessage = nil
              dismiss()
            }
          }
        }
      }
      .navigationTitle("Gateway")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }
            .fontWeight(.semibold)
        }
      }
      .onAppear {
        rawValue = settings.endpoint?.baseURL.absoluteString ?? ""
      }
    }
    .presentationDetents([.medium, .large])
  }

  private func save() {
    do {
      try settings.save(rawValue)
      validationMessage = nil
      dismiss()
    } catch let error as GatewayConfigurationError {
      validationMessage = error.userMessage
    } catch {
      validationMessage = GatewayConfigurationError.invalidURL.userMessage
    }
  }
}

#if false
@Observable
@MainActor
final class EmbeddedDashboardLoadModel {
  private(set) var isLoading = false
  private(set) var failure: EmbeddedDashboardFailure?

  func started() {
    isLoading = true
    failure = nil
  }

  func finished() {
    isLoading = false
    failure = nil
  }

  func failed(_ failure: EmbeddedDashboardFailure) {
    isLoading = false
    self.failure = failure
  }
}
#endif

struct EmbeddedDashboardFailure: Sendable, Equatable {
  enum Kind: Sendable, Equatable {
    case connection
    case timeout
    case transportSecurity
    case secureConnection
    case webContent
    case unknown
  }

  let kind: Kind

  var title: String {
    switch kind {
    case .connection: "Private gateway unreachable"
    case .timeout: "Gateway did not respond"
    case .transportSecurity: "Gateway connection blocked"
    case .secureConnection: "Secure connection failed"
    case .webContent: "Live surface stopped"
    case .unknown: "Live surface unavailable"
    }
  }

  var message: String {
    switch kind {
    case .connection:
      "Check Wi-Fi or Tailscale and confirm the dashboard backend is running, then try again."
    case .timeout:
      "The connection was bounded so the app would not remain blocked. Try again when the private gateway is reachable."
    case .transportSecurity:
      "iOS blocked plain HTTP to this address. Use a private local or tailnet address supported by the app, or configure an HTTPS gateway."
    case .secureConnection:
      "The gateway certificate could not be verified. Check the configured address and its TLS setup."
    case .webContent:
      "The embedded video process ended. Reloading creates a fresh stream without affecting saved reviews."
    case .unknown:
      "Reload the surface or check the private gateway settings."
    }
  }

  var systemImage: String {
    switch kind {
    case .connection: "wifi.exclamationmark"
    case .timeout: "clock.badge.exclamationmark"
    case .transportSecurity: "network.badge.shield.half.filled"
    case .secureConnection: "lock.trianglebadge.exclamationmark"
    case .webContent: "video.slash.fill"
    case .unknown: "exclamationmark.triangle.fill"
    }
  }

  static func classify(_ error: any Error) -> Self? {
    guard let urlError = error as? URLError else { return Self(kind: .unknown) }
    switch urlError.code {
    case .cancelled:
      return nil
    case .timedOut:
      return Self(kind: .timeout)
    case .appTransportSecurityRequiresSecureConnection:
      return Self(kind: .transportSecurity)
    case .secureConnectionFailed, .serverCertificateHasBadDate,
      .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid, .clientCertificateRejected,
      .clientCertificateRequired:
      return Self(kind: .secureConnection)
    case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
      .dnsLookupFailed, .resourceUnavailable, .notConnectedToInternet,
      .dataNotAllowed, .backgroundSessionWasDisconnected:
      return Self(kind: .connection)
    default:
      return Self(kind: .unknown)
    }
  }
}

#if false
@MainActor
private struct EmbeddedDashboardWebView: UIViewRepresentable {
  let url: URL
  let target: EmbeddedDashboardTarget
  let isActive: Bool
  let reloadGeneration: Int
  let loadModel: EmbeddedDashboardLoadModel

  func makeCoordinator() -> Coordinator {
    Coordinator(loadModel: loadModel)
  }

  func makeUIView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.allowsInlineMediaPlayback = true
    configuration.mediaTypesRequiringUserActionForPlayback = []

    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = context.coordinator
    webView.uiDelegate = context.coordinator
    webView.isOpaque = false
    webView.backgroundColor = .clear
    webView.scrollView.backgroundColor = .clear
    webView.allowsLinkPreview = false
    context.coordinator.load(
      url: url,
      target: target,
      reloadGeneration: reloadGeneration,
      isActive: isActive,
      in: webView
    )
    return webView
  }

  func updateUIView(_ webView: WKWebView, context: Context) {
    context.coordinator.loadModel = loadModel
    context.coordinator.load(
      url: url,
      target: target,
      reloadGeneration: reloadGeneration,
      isActive: isActive,
      in: webView
    )
  }

  static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
    coordinator.setActive(false, in: webView)
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
  }

  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    var loadModel: EmbeddedDashboardLoadModel
    private var loadedURL: URL?
    private var loadedTarget: EmbeddedDashboardTarget?
    private var loadedReloadGeneration: Int?
    private var active: Bool?

    init(loadModel: EmbeddedDashboardLoadModel) {
      self.loadModel = loadModel
    }

    func load(
      url: URL,
      target: EmbeddedDashboardTarget,
      reloadGeneration: Int,
      isActive: Bool,
      in webView: WKWebView
    ) {
      let requiresLoad =
        loadedURL != url || loadedTarget != target
        || loadedReloadGeneration != reloadGeneration
      loadedTarget = target
      if requiresLoad {
        loadedURL = url
        loadedReloadGeneration = reloadGeneration
        active = isActive
        loadModel.started()
        webView.load(
          URLRequest(
            url: url,
            cachePolicy: .reloadRevalidatingCacheData,
            timeoutInterval: 20
          )
        )
      } else if active != isActive {
        active = isActive
        setActive(isActive, in: webView)
      }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      loadModel.started()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      loadModel.finished()
      installEmbedding(for: loadedTarget ?? .live, in: webView)
      setActive(active ?? true, in: webView)
    }

    func webView(
      _ webView: WKWebView,
      didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: any Error
    ) {
      if let failure = EmbeddedDashboardFailure.classify(error) {
        loadModel.failed(failure)
      }
    }

    func webView(
      _ webView: WKWebView,
      didFail navigation: WKNavigation!,
      withError error: any Error
    ) {
      if let failure = EmbeddedDashboardFailure.classify(error) {
        loadModel.failed(failure)
      }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      loadModel.failed(EmbeddedDashboardFailure(kind: .webContent))
    }

    func webView(
      _ webView: WKWebView,
      createWebViewWith configuration: WKWebViewConfiguration,
      for navigationAction: WKNavigationAction,
      windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      if navigationAction.targetFrame == nil, let requestURL = navigationAction.request.url,
        requestURL.scheme == "https" || requestURL.scheme == "http"
      {
        webView.load(navigationAction.request)
      }
      return nil
    }

    func setActive(_ isActive: Bool, in webView: WKWebView) {
      let literal = isActive ? "true" : "false"
      webView.evaluateJavaScript(
        "if (window.sevEmbeddedSetActive) { window.sevEmbeddedSetActive(\(literal)); } else if (!\(literal)) { document.querySelectorAll('video').forEach(v => v.pause()); }"
      )
    }

    private func installEmbedding(
      for target: EmbeddedDashboardTarget,
      in webView: WKWebView
    ) {
      let targetName = target.rawValue
      let script = """
        (() => {
          document.body.classList.add('embed-mode', 'embed-\(targetName)');
          if (!document.getElementById('sev-native-embed-style')) {
            const style = document.createElement('style');
            style.id = 'sev-native-embed-style';
            style.textContent = `
              body.embed-mode .header, body.embed-mode .actions,
              body.embed-mode .tab-nav, body.embed-mode #debug-panel { display:none!important; }
              body.embed-mode .container { max-width:none!important; padding:0!important; }
              body.embed-live .grid, body.embed-live #logs-card { display:none!important; }
              body.embed-live #tab-live > .card.full-width { border:0!important; border-radius:0!important; margin:0!important; padding:10px!important; }
              body.embed-zones #tab-zones { padding:10px!important; }
              body.embed-zones .zones-layout { flex-direction:column!important; }
              body.embed-zones .zones-legend { box-sizing:border-box!important; flex:0 0 auto!important; width:100%!important; }
              body.embed-zones .btn { min-height:44px!important; }
              body.embed-zones #zones-overlay { touch-action:none!important; }
            `;
            document.head.appendChild(style);
          }
          if (typeof switchTab === 'function') switchTab('\(targetName)');

          // WKWebView on iPhone does not reliably expose the MSE player used by
          // desktop browsers. Keep media same-origin through the dashboard backend, but
          // use WebKit's native HLS pipeline. The dashboard's existing video
          // listeners and detection canvas continue to own box rendering.
          if ('\(targetName)' === 'live' && !window.sevNativeHLS) {
            const hadEmbeddedLifecycle =
              typeof window.sevEmbeddedSetActive === 'function';
            window.sevNativeHLS = true;
            window.sevNativeHLSActive = true;
            const statusBanner = document.getElementById('webrtc-status-banner');
            const errorPanel = document.getElementById('video-error');
            const setNativeHLSStatus = text => {
              if (statusBanner) statusBanner.textContent = text;
            };
            const showNativeHLSError = () => {
              setNativeHLSStatus('Native HLS | interrupted — retrying');
              if (!errorPanel) return;
              const message = errorPanel.querySelector('p');
              const command = errorPanel.querySelector('code');
              if (message) {
                message.textContent =
                  'Live stream is unavailable through the configured gateway. Retrying…';
              }
              if (command) command.style.display = 'none';
              errorPanel.style.display = 'flex';
            };
            const hideNativeHLSError = () => {
              if (errorPanel) errorPanel.style.display = 'none';
            };
            const startNativeHLS = async () => {
              if (!window.sevNativeHLSActive) return;
              if (window.sevNativeHLSRetry) {
                clearTimeout(window.sevNativeHLSRetry);
                window.sevNativeHLSRetry = null;
              }
              setNativeHLSStatus('Native HLS | connecting through gateway');
              if (window.dashAuth && typeof window.dashAuth.whenReady === 'function') {
                await window.dashAuth.whenReady();
              }
              const video = document.getElementById('webrtc-video');
              if (!video) return;
              if (!video.dataset.nativeHLSStatus) {
                video.dataset.nativeHLSStatus = 'true';
                video.addEventListener('playing', () => {
                  setNativeHLSStatus('Native HLS | gateway-proxied | detection overlay');
                  hideNativeHLSError();
                });
                video.addEventListener('waiting', () => {
                  setNativeHLSStatus('Native HLS | buffering through gateway');
                });
                video.addEventListener('stalled', () => {
                  setNativeHLSStatus('Native HLS | stream stalled — recovering');
                });
                video.addEventListener('error', () => {
                  if (!window.sevNativeHLSActive) return;
                  showNativeHLSError();
                  if (window.sevNativeHLSRetry) {
                    clearTimeout(window.sevNativeHLSRetry);
                  }
                  window.sevNativeHLSRetry = setTimeout(startNativeHLS, 3000);
                });
              }
              try {
                if (typeof mseWS !== 'undefined' && mseWS) {
                  mseWS.onclose = null; mseWS.close(); mseWS = null;
                }
              } catch (_) {}
              try {
                if (typeof peerConnection !== 'undefined' && peerConnection) {
                  peerConnection.close(); peerConnection = null;
                }
              } catch (_) {}
              const source = typeof liveSrc !== 'undefined' ? liveSrc : 'relayed';
              const rawPath = `/webrtc/api/stream.m3u8?src=${encodeURIComponent(source)}`;
              const streamPath = window.dashAuth && typeof window.dashAuth.streamUrl === 'function'
                ? window.dashAuth.streamUrl(rawPath)
                : rawPath;
              video.srcObject = null;
              video.src = new URL(streamPath, window.location.href).toString();
              video.load();
              try { await video.play(); } catch (_) {}
            };
            window.connectLive = startNativeHLS;
            if (!hadEmbeddedLifecycle) startNativeHLS();
          }

          // Compatibility shim for a gateway that has not yet received the
          // native-embed lifecycle update. The current dashboard provides its
          // own stronger implementation, so this only fills the older gap.
          if (!window.sevEmbeddedSetActive) {
            let wasSuspended = false;
            const stopEmbeddedMedia = () => {
              try {
                if (typeof detectionES !== 'undefined' && detectionES) {
                  detectionES.close(); detectionES = null;
                }
              } catch (_) {}
              try {
                if (typeof mseWS !== 'undefined' && mseWS) {
                  mseWS.onclose = null; mseWS.close(); mseWS = null;
                }
              } catch (_) {}
              try {
                if (typeof peerConnection !== 'undefined' && peerConnection) {
                  peerConnection.close(); peerConnection = null;
                }
              } catch (_) {}
              document.querySelectorAll('video').forEach(v => {
                try { v.pause(); } catch (_) {}
                v.srcObject = null;
              });
            };
            window.sevEmbeddedSetActive = active => {
              if (!active) {
                wasSuspended = true;
                stopEmbeddedMedia();
              } else if ('\(targetName)' === 'zones') {
                stopEmbeddedMedia();
              } else if (wasSuspended) {
                wasSuspended = false;
                try { if (typeof connectLive === 'function') connectLive(); } catch (_) {}
                try { if (typeof connectDetectionSSE === 'function') connectDetectionSSE(); } catch (_) {}
              }
            };
          }

          if ('\(targetName)' === 'live' && window.sevNativeHLS &&
              window.sevEmbeddedSetActive &&
              !window.sevNativeHLSLifecycleInstalled) {
            window.sevNativeHLSLifecycleInstalled = true;
            const setGatewayActive = window.sevEmbeddedSetActive;
            window.sevEmbeddedSetActive = active => {
              window.sevNativeHLSActive = active;
              if (!active && window.sevNativeHLSRetry) {
                clearTimeout(window.sevNativeHLSRetry);
                window.sevNativeHLSRetry = null;
              }
              setGatewayActive(active);
              if (!active) {
                const video = document.getElementById('webrtc-video');
                if (video) {
                  try { video.pause(); } catch (_) {}
                  video.removeAttribute('src');
                  video.load();
                }
              }
            };
          }

          if ('\(targetName)' === 'zones' && !window.sevZonePointerEditing) {
            const canvas = document.getElementById('zones-overlay');
            if (canvas && 'PointerEvent' in window && !canvas.dataset.nativePointerEditing &&
                typeof _zonesCanvasMousedown === 'function') {
              canvas.dataset.nativePointerEditing = 'true';
              canvas.addEventListener('pointerdown', e => {
                try { canvas.setPointerCapture(e.pointerId); } catch (_) {}
                _zonesCanvasMousedown(e);
              });
              canvas.addEventListener('pointermove', _zonesCanvasMousemove);
              canvas.addEventListener('pointerup', _zonesCanvasMouseup);
              canvas.addEventListener('pointercancel', _zonesCanvasMouseup);
            }
          }
        })();
        """
      webView.evaluateJavaScript(script)
    }
  }
}
#endif
