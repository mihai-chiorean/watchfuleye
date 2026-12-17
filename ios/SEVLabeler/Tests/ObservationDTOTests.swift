internal import Foundation
internal import Testing

@testable import SEVLabeler

@Suite("Observation contract")
struct ObservationDTOTests {
  @Test
  func `observation materializes every required field`() throws {
    let request = try validRequest().validated()
    let data = try JSONEncoder().encode(request)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let clipWindow = try #require(root["clip_window"] as? [String: Any])

    #expect(root.keys.contains("occurred_at"))
    #expect(root.keys.contains("notes"))
    #expect(clipWindow["before_seconds"] as? Int == 30)
    #expect(clipWindow["after_seconds"] as? Int == 45)
    #expect(clipWindow["pin"] as? Bool == true)
  }

  @Test
  func `missing or null required observation fields fail decoding`() throws {
    let data = try JSONEncoder().encode(validRequest())
    var missing = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    missing.removeValue(forKey: "clip_window")
    var null = missing
    null["clip_window"] = NSNull()

    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(
        ObservationRequest.self,
        from: JSONSerialization.data(withJSONObject: missing)
      )
    }
    #expect(throws: (any Error).self) {
      try JSONDecoder().decode(
        ObservationRequest.self,
        from: JSONSerialization.data(withJSONObject: null)
      )
    }
  }

  @Test
  func `observation clip window enforces normative bounds`() {
    #expect(throws: ObservationValidationError.clipWindowOutOfRange) {
      try ObservationClipWindow(beforeSeconds: 121, afterSeconds: 0, pin: true).validated()
    }
    #expect(throws: ObservationValidationError.clipWindowTooLong) {
      try ObservationClipWindow(beforeSeconds: 100, afterSeconds: 100, pin: true).validated()
    }
  }

  private func validRequest() -> ObservationRequest {
    ObservationRequest(
      schema: "swift-edge-vision.observation/v1",
      observationID: "observation-id",
      operationID: "operation-id",
      taxonomyVersion: "1.0",
      occurredAt: RFC3339Timestamp("2026-01-15T18:05:00Z"),
      observedEventTypes: [.motorcycleReturned],
      motorcycleStateBefore: .absent,
      motorcycleStateAfter: .covered,
      certainty: .sure,
      clipWindow: ObservationClipWindow(beforeSeconds: 30, afterSeconds: 45, pin: true),
      notes: "",
      clientCreatedAt: RFC3339Timestamp("2026-01-15T18:06:00Z")
    )
  }
}
