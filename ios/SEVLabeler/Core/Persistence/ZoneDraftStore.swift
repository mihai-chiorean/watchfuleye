internal import Foundation

protocol ZoneDraftStoring: Sendable {
  func loadDraft(for gateway: GatewayEndpoint) async throws -> ZoneDraft?
  func saveDraft(_ draft: ZoneDraft, for gateway: GatewayEndpoint) async throws
  func removeDraft(for gateway: GatewayEndpoint) async
}

actor UserDefaultsZoneDraftStore: ZoneDraftStoring {
  private let defaults: UserDefaults
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  init(suiteName: String? = nil) {
    if let suiteName, let suiteDefaults = UserDefaults(suiteName: suiteName) {
      defaults = suiteDefaults
    } else {
      defaults = .standard
    }
  }

  func loadDraft(for gateway: GatewayEndpoint) throws -> ZoneDraft? {
    guard let data = defaults.data(forKey: key(for: gateway)) else { return nil }
    return try decoder.decode(ZoneDraft.self, from: data)
  }

  func saveDraft(_ draft: ZoneDraft, for gateway: GatewayEndpoint) throws {
    defaults.set(try encoder.encode(draft), forKey: key(for: gateway))
  }

  func removeDraft(for gateway: GatewayEndpoint) {
    defaults.removeObject(forKey: key(for: gateway))
  }

  private func key(for gateway: GatewayEndpoint) -> String {
    "native-zone-draft-v1-\(gateway.baseURL.absoluteString)"
  }
}
