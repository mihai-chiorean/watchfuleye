internal import Foundation

/// What the last bootstrap attempt said about access to the backend.
enum GatewayAccessState: Sendable, Equatable {
  case unknown
  case granted
  /// Bootstrap answered `401`: the token is missing or wrong.
  case tokenRejected
  case unreachable
}

/// Whether the Live tab may start WebRTC. Only a backend whose bootstrap
/// reports `native_live` as enabled and ready gets a connection attempt; every
/// other state is shown as-is, with no retry loop.
enum NativeLiveAvailability: Sendable, Equatable {
  case checking
  case ready
  case unavailable(status: String)
  case tokenRejected
  case backendUnreachable

  static func resolve(
    bootstrap: MobileBootstrap?,
    access: GatewayAccessState,
    isDemoMode: Bool = false
  ) -> Self {
    if isDemoMode { return .unavailable(status: "not checked in demo mode") }
    switch access {
    case .tokenRejected: return .tokenRejected
    case .unreachable: return .backendUnreachable
    case .unknown, .granted: break
    }
    guard let bootstrap else { return .checking }
    guard bootstrap.hasRecognizedEnvelope else {
      return .unavailable(status: "an unsupported bootstrap version")
    }
    let capability = bootstrap.capabilities.nativeLive
    return capability.isReady ? .ready : .unavailable(status: capability.status)
  }

  var title: String {
    switch self {
    case .checking: "Checking the backend"
    case .ready: "Live video available"
    case .unavailable: "Live video is not available from this backend"
    case .tokenRejected: "Token missing or wrong"
    case .backendUnreachable: "Backend not reachable"
    }
  }

  var message: String {
    switch self {
    case .checking:
      "Live video starts once the backend confirms it serves native live video."
    case .ready:
      "The backend serves native live video through its relay."
    case .unavailable(let status):
      "The backend reports native live video as \(status). The app plays live video only through a TURN relay, which this backend does not provide. Events, clips and zones are not affected."
    case .tokenRejected:
      "The backend refused the request. Open the backend settings and enter the DASHBOARD_TOKEN value configured on the backend."
    case .backendUnreachable:
      "The backend could not be reached or did not answer as expected. Check the address and the network, then try again."
    }
  }
}
