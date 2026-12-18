internal import Foundation
internal import Security

/// The dashboard backend's shared token (`AUTH_MODE=token`). The secret is
/// only readable inside this file: it reaches the network as an
/// `Authorization: Bearer` header built by `GatewayAuthorization.authorize(_:)`, and
/// every textual form of the value is redacted so string interpolation,
/// `print`, `dump` and logging cannot reveal it.
struct GatewayAccessToken: Sendable, Hashable, CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  static let minimumLength = 32
  static let maximumLength = 256

  fileprivate let secret: String

  /// Accepts what the backend accepts: 32 to 256 printable ASCII characters
  /// (0x21–0x7E). Surrounding whitespace from a paste is trimmed.
  init(_ rawValue: String) throws {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw GatewayAccessTokenError.missing }
    let bytes = Array(trimmed.utf8)
    guard bytes.allSatisfy({ (0x21...0x7E).contains($0) }) else {
      throw GatewayAccessTokenError.invalidCharacters
    }
    guard (Self.minimumLength...Self.maximumLength).contains(bytes.count) else {
      throw GatewayAccessTokenError.invalidLength
    }
    secret = trimmed
  }

  var description: String { "<redacted token>" }
  var debugDescription: String { "<redacted token>" }
  var customMirror: Mirror { Mirror(self, children: [:]) }

  /// Replaces every occurrence of the secret in `text`.
  func redacting(_ text: String) -> String {
    text.replacingOccurrences(of: secret, with: "<redacted>")
  }

  fileprivate var keychainData: Data { Data(secret.utf8) }
}

enum GatewayAccessTokenError: Error, Sendable, Equatable {
  case missing
  case invalidCharacters
  case invalidLength

  var userMessage: String {
    switch self {
    case .missing:
      "Enter the backend token, or leave the field empty to use no token."
    case .invalidCharacters:
      "The token may contain only printable characters without spaces."
    case .invalidLength:
      "The token must be 32 to 256 characters long."
    }
  }
}

/// What the settings sheet asks the store to do with the token.
enum GatewayTokenInput: Sendable, Equatable {
  /// Keep the token saved for this origin. A token is never carried over to a
  /// different origin.
  case keepExisting
  case replace(String)
  case remove
}

// MARK: - Origin binding

enum GatewayOrigin {
  /// RFC 6454 origin equality: scheme, host and effective port.
  static func isSame(_ lhs: URL, _ rhs: URL) -> Bool {
    guard let lhsScheme = lhs.scheme?.lowercased(), let rhsScheme = rhs.scheme?.lowercased(),
      let lhsHost = lhs.host()?.lowercased(), let rhsHost = rhs.host()?.lowercased()
    else {
      return false
    }
    return lhsScheme == rhsScheme && lhsHost == rhsHost
      && effectivePort(lhs, scheme: lhsScheme) == effectivePort(rhs, scheme: rhsScheme)
  }

  private static func effectivePort(_ url: URL, scheme: String) -> Int? {
    if let port = url.port { return port }
    switch scheme {
    case "http": return 80
    case "https": return 443
    default: return nil
    }
  }
}

/// Binds an optional token to one origin. Every session that talks to the
/// backend builds its requests and follows redirects through this value.
struct GatewayAuthorization: Sendable, Hashable {
  let origin: URL
  let accessToken: GatewayAccessToken?

  init(origin: URL, accessToken: GatewayAccessToken?) {
    self.origin = origin
    self.accessToken = accessToken
  }

  /// Adds `Authorization: Bearer <token>` when a token is configured and the
  /// request targets this origin. For any other origin it removes an
  /// Authorization header instead, so the token cannot leave its origin.
  func authorize(_ request: inout URLRequest) {
    guard let accessToken, let url = request.url, GatewayOrigin.isSame(url, origin) else {
      request.setValue(nil, forHTTPHeaderField: "Authorization")
      return
    }
    request.setValue("Bearer \(accessToken.secret)", forHTTPHeaderField: "Authorization")
  }

  /// A request for `url` with the authorization applied.
  func request(for url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    authorize(&request)
    return request
  }

  /// Redirect policy: follow a redirect only within the origin (re-applying
  /// the token) and refuse any other. A refused redirect hands the 3xx
  /// response back to the caller, which treats it as a failed request.
  func redirectedRequest(_ proposed: URLRequest) -> URLRequest? {
    guard let url = proposed.url, GatewayOrigin.isSame(url, origin) else { return nil }
    var request = proposed
    authorize(&request)
    return request
  }

  /// A session whose redirects follow `redirectedRequest(_:)`.
  func makeSession(configuration: URLSessionConfiguration) -> URLSession {
    URLSession(
      configuration: configuration,
      delegate: GatewayRedirectGuard(authorization: self),
      delegateQueue: nil
    )
  }
}

extension GatewayEndpoint {
  var authorization: GatewayAuthorization {
    GatewayAuthorization(origin: baseURL, accessToken: accessToken)
  }
}

/// Session delegate that applies `GatewayAuthorization.redirectedRequest(_:)`.
final class GatewayRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
  let authorization: GatewayAuthorization

  init(authorization: GatewayAuthorization) {
    self.authorization = authorization
  }

  // The completion-handler form, not the `async` one: Swift 6.4 (Xcode 27.2)
  // crashes in SILGen emitting the Objective-C thunk for the async variant.
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(authorization.redirectedRequest(request))
  }
}

// MARK: - Redaction

enum GatewaySecretRedactor {
  /// Removes the configured token, any `Bearer` credential and any
  /// `access_token` query value from text that may leave the phone or reach a
  /// log, such as a client diagnostic.
  static func redact(_ text: String, token: GatewayAccessToken?) -> String {
    var result = token?.redacting(text) ?? text
    result = result.replacingOccurrences(
      of: #"(?i)bearer\s+[^\s,;"']+"#,
      with: "Bearer <redacted>",
      options: .regularExpression
    )
    result = result.replacingOccurrences(
      of: #"(?i)(access_token=)[^&\s"']+"#,
      with: "$1<redacted>",
      options: .regularExpression
    )
    return result
  }
}

// MARK: - Storage

protocol GatewayTokenStoring: Sendable {
  func token(forOrigin origin: URL) -> GatewayAccessToken?
  func save(_ token: GatewayAccessToken, forOrigin origin: URL) throws
  func removeToken(forOrigin origin: URL)
}

enum GatewayTokenStoreError: Error, Sendable, Equatable {
  case keychain(OSStatus)
}

/// Keeps one token per backend origin in the Keychain, readable after first
/// unlock, never synced and never migrated to another device.
struct KeychainGatewayTokenStore: GatewayTokenStoring {
  let service: String

  init(service: String = "SEVLabeler.dashboard-token") {
    self.service = service
  }

  func token(forOrigin origin: URL) -> GatewayAccessToken? {
    var query = baseQuery(origin)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data,
      let value = String(data: data, encoding: .utf8)
    else {
      return nil
    }
    return try? GatewayAccessToken(value)
  }

  func save(_ token: GatewayAccessToken, forOrigin origin: URL) throws {
    removeToken(forOrigin: origin)
    var attributes = baseQuery(origin)
    attributes[kSecValueData as String] = token.keychainData
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(attributes as CFDictionary, nil)
    guard status == errSecSuccess else { throw GatewayTokenStoreError.keychain(status) }
  }

  func removeToken(forOrigin origin: URL) {
    SecItemDelete(baseQuery(origin) as CFDictionary)
  }

  private func baseQuery(_ origin: URL) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: origin.absoluteString,
      kSecAttrSynchronizable as String: false,
    ]
  }
}
