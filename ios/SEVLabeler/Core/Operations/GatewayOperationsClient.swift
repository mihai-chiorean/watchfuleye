internal import CryptoKit
internal import Foundation

protocol LiveGatewayServing: Sendable {
  func consumeDetections(
    _ receive: @escaping @Sendable (DetectionFrame) async -> Void
  ) async throws
}

protocol ZoneGatewayServing: Sendable {
  func loadZoneSpec() async throws -> ZoneSpecResponse
  func loadZoneRuntimeStatus() async throws -> ZoneRuntimeStatus
  func loadZoneBaseline(fresh: Bool) async throws -> Data
  func loadZoneRegistration() async throws -> ZoneRegistrationReport
  func requestZoneRegistrationSample() async throws -> ZoneRegistrationSampleRequest
  func saveZoneSpec(_ document: ZoneSpecDocument, ifMatch eTag: String) async throws
    -> ZoneSaveResponse
}

/// Owns every URLSession request made by the operational surfaces. The SwiftUI
/// models only receive Sendable snapshots and never contact the Jetson directly.
actor GatewayOperationsClient: LiveGatewayServing, ZoneGatewayServing {
  private let endpoint: GatewayEndpoint
  private let session: URLSession
  private let decoder: JSONDecoder

  init(
    endpoint: GatewayEndpoint,
    configuration: URLSessionConfiguration = .ephemeral
  ) {
    self.endpoint = endpoint
    session = endpoint.authorization.makeSession(configuration: configuration)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    self.decoder = decoder
  }

  deinit {
    session.invalidateAndCancel()
  }

  func consumeDetections(
    _ receive: @escaping @Sendable (DetectionFrame) async -> Void
  ) async throws {
    var request = endpoint.authorization.request(for: endpoint.detectionStreamURL)
    request.timeoutInterval = 20
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

    let (bytes, response) = try await session.bytes(for: request)
    _ = try validateSuccess(response)

    for try await line in bytes.lines {
      try Task.checkCancellation()
      guard line.hasPrefix("data:") else { continue }
      let payload = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
      guard !payload.isEmpty, let data = payload.data(using: .utf8),
        let decoded = try? decoder.decode(DetectionFrame.self, from: data)
      else {
        continue
      }
      let frame = decoded.attachingSourcePayloadSHA256(Data(SHA256.hash(data: data)))
      await receive(frame)
    }
    throw GatewayOperationsError.streamEnded
  }

  func loadZoneSpec() async throws -> ZoneSpecResponse {
    var request = endpoint.authorization.request(for: endpoint.zoneSpecURL)
    request.timeoutInterval = 15
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await session.data(for: request)
    let http = try validateSuccess(response)
    guard let eTag = http.value(forHTTPHeaderField: "ETag"), Self.isStrongETag(eTag) else {
      throw GatewayOperationsError.missingETag
    }
    return try ZoneSpecResponse(document: ZoneSpecDocument(data: data), eTag: eTag)
  }

  func loadZoneRuntimeStatus() async throws -> ZoneRuntimeStatus {
    var request = endpoint.authorization.request(for: endpoint.zoneRuntimeStatusURL)
    request.timeoutInterval = 12
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await session.data(for: request)
    _ = try validateSuccess(response)
    return try decoder.decode(ZoneRuntimeStatus.self, from: data)
  }

  func loadZoneBaseline(fresh: Bool = false) async throws -> Data {
    var request = endpoint.authorization.request(for: endpoint.zoneBaselineURL(fresh: fresh))
    request.timeoutInterval = 15
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await session.data(for: request)
    _ = try validateSuccess(response)
    guard data.count >= 1_024, data.starts(with: [0xFF, 0xD8, 0xFF]) else {
      throw GatewayOperationsError.invalidResponse
    }
    return data
  }

  func loadZoneRegistration() async throws -> ZoneRegistrationReport {
    var request = endpoint.authorization.request(for: endpoint.zoneRegistrationURL)
    request.timeoutInterval = 12
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, response) = try await session.data(for: request)
    _ = try validateSuccess(response)
    return try decoder.decode(ZoneRegistrationReport.self, from: data)
  }

  func requestZoneRegistrationSample() async throws -> ZoneRegistrationSampleRequest {
    var request = endpoint.authorization.request(for: endpoint.zoneRegistrationSampleURL)
    request.httpMethod = "POST"
    request.timeoutInterval = 12
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await session.data(for: request)
    _ = try validateSuccess(response)
    return try decoder.decode(ZoneRegistrationSampleRequest.self, from: data)
  }

  func saveZoneSpec(_ document: ZoneSpecDocument, ifMatch eTag: String) async throws
    -> ZoneSaveResponse
  {
    guard Self.isStrongETag(eTag) else { throw GatewayOperationsError.missingETag }
    var request = endpoint.authorization.request(for: endpoint.zoneSpecURL)
    request.httpMethod = "PUT"
    request.timeoutInterval = 30
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(eTag, forHTTPHeaderField: "If-Match")
    request.httpBody = try document.encodedData()

    let (_, response) = try await session.data(for: request)
    let http = try validateSuccess(response)
    guard let updatedETag = http.value(forHTTPHeaderField: "ETag"), Self.isStrongETag(updatedETag)
    else {
      throw GatewayOperationsError.missingETag
    }
    return ZoneSaveResponse(
      eTag: updatedETag,
      deviceUpdate: http.value(forHTTPHeaderField: "X-Device-Update")
    )
  }

  private func validateSuccess(_ response: URLResponse) throws -> HTTPURLResponse {
    guard let response = response as? HTTPURLResponse else {
      throw GatewayOperationsError.invalidResponse
    }
    guard (200...299).contains(response.statusCode) else {
      throw GatewayOperationsError.httpStatus(response.statusCode)
    }
    return response
  }

  private static func isStrongETag(_ value: String) -> Bool {
    let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.count == 66 && value.first == "\"" && value.last == "\""
  }
}
