// SceneFrameEndpoint.swift
// Transport-independent logic of GET /api/v1/scene/frame.jpg: feature switch,
// bearer-token check, status codes and response headers. HTTPServer.swift only
// adapts `SceneFrameHTTPResponse` to a Hummingbird `Response`.
//
// Contract:
//   SCENE_FRAME_TOKEN unset or empty -> 404 (feature off, no body)
//   missing / wrong bearer token     -> 401 (checked before any frame work)
//   no frame newer than 5 s          -> 503 {"error":"no_frame"}
//   otherwise                        -> 200 image/jpeg + X-Frame-* headers
// The token is never logged and never echoed.

import Crypto
import Foundation

public struct SceneFrameHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]
    public let body: [UInt8]

    public init(status: Int, headers: [String: String], body: [UInt8]) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public struct SceneFrameEndpoint: Sendable {
    public static let environmentKey = "SCENE_FRAME_TOKEN"

    private let token: String?
    private let service: SceneFrameService?

    /// - Parameter token: the configured secret; nil or empty turns the
    ///   endpoint off (every request answers 404).
    public init(token: String?, service: SceneFrameService?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty, service != nil {
            self.token = trimmed
            self.service = service
        } else {
            self.token = nil
            self.service = nil
        }
    }

    /// The token from the process environment, or nil when unset or blank.
    public static func token(fromEnvironment environment: [String: String]) -> String? {
        guard let raw = environment[environmentKey] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var isEnabled: Bool { token != nil }

    public func respond(authorization: String?) async -> SceneFrameHTTPResponse {
        guard let token, let service else {
            return SceneFrameHTTPResponse(status: 404, headers: [:], body: [])
        }
        guard Self.bearerToken(from: authorization).map({ Self.constantTimeEquals($0, token) }) == true else {
            return Self.json(
                status: 401,
                body: #"{"error":"unauthorized"}"#,
                extraHeaders: ["WWW-Authenticate": "Bearer"]
            )
        }
        switch await service.frame() {
        case .noFrame:
            return Self.json(status: 503, body: #"{"error":"no_frame"}"#)
        case .frame(let frame):
            return SceneFrameHTTPResponse(
                status: 200,
                headers: [
                    "Content-Type": "image/jpeg",
                    "Cache-Control": "no-store",
                    "X-Frame-Captured-At": SceneFrameTimestamp.rfc3339(
                        unixSeconds: frame.capturedAtUnixSeconds
                    ),
                    "X-Frame-Width": String(frame.width),
                    "X-Frame-Height": String(frame.height),
                ],
                body: frame.jpeg
            )
        }
    }

    // MARK: - Helpers

    private static func json(
        status: Int,
        body: String,
        extraHeaders: [String: String] = [:]
    ) -> SceneFrameHTTPResponse {
        var headers = extraHeaders
        headers["Content-Type"] = "application/json"
        headers["Cache-Control"] = "no-store"
        return SceneFrameHTTPResponse(status: status, headers: headers, body: Array(body.utf8))
    }

    /// Extracts the credentials of an `Authorization: Bearer <token>` header.
    /// The scheme is case-insensitive (RFC 7235).
    static func bearerToken(from header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let credentials = parts[1].trimmingCharacters(in: .whitespaces)
        return credentials.isEmpty ? nil : credentials
    }

    /// Compares SHA-256 digests with an accumulate-all XOR, so neither the
    /// position of the first difference nor the length of the presented token
    /// changes the work done.
    static func constantTimeEquals(_ presented: String, _ expected: String) -> Bool {
        let a = Array(SHA256.hash(data: Data(presented.utf8)))
        let b = Array(SHA256.hash(data: Data(expected.utf8)))
        var difference: UInt8 = 0
        for index in 0 ..< a.count {
            difference |= a[index] ^ b[index]
        }
        return difference == 0
    }
}

public enum SceneFrameTimestamp {
    /// RFC 3339 UTC with milliseconds, e.g. `2026-12-01T09:08:07.006Z`.
    /// Milliseconds are truncated, not rounded, so the stamp never reads later
    /// than the capture.
    public static func rfc3339(unixSeconds: Double) -> String {
        let totalMillis = Int64((unixSeconds * 1000).rounded(.down))
        let millis = Int(((totalMillis % 1000) + 1000) % 1000)
        let totalSeconds = (totalMillis - Int64(millis)) / 1000
        var days = totalSeconds / 86_400
        var secondOfDay = totalSeconds % 86_400
        if secondOfDay < 0 {
            secondOfDay += 86_400
            days -= 1
        }
        // Civil-from-days (proleptic Gregorian), after H. Hinnant.
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        let hour = secondOfDay / 3_600
        let minute = (secondOfDay % 3_600) / 60
        let second = secondOfDay % 60
        return String(
            format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld.%03dZ",
            Int64(year), Int64(month), Int64(day), Int64(hour), Int64(minute), Int64(second), millis
        )
    }
}
