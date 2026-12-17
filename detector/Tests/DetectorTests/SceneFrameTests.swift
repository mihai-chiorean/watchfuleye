// SceneFrameTests.swift
// GET /api/v1/scene/frame.jpg: auth, staleness, single-flight, reuse window,
// header formats, the capture hub, and the real TurboJPEG encoder (skipped
// when libturbojpeg is not installed). All frames are synthetic.

import Foundation
import Synchronization
import Testing

@testable import DetectorCore

// MARK: - Fakes

private final class FakeCapturer: SceneFrameCapturing, Sendable {
    private let calls = Mutex(0)
    private let supplier: @Sendable (Int) async -> RawSceneFrame?

    init(_ supplier: @escaping @Sendable (Int) async -> RawSceneFrame?) {
        self.supplier = supplier
    }

    var callCount: Int { calls.withLock { $0 } }

    func captureFrame(timeout: Duration) async -> RawSceneFrame? {
        let n = calls.withLock { value -> Int in
            value += 1
            return value
        }
        return await supplier(n)
    }
}

private final class FakeEncoder: SceneFrameJPEGEncoding, Sendable {
    struct Failure: Error {}
    private let calls = Mutex(0)
    private let fail: Bool

    init(fail: Bool = false) { self.fail = fail }

    var callCount: Int { calls.withLock { $0 } }

    func encodeJPEG(_ frame: RawSceneFrame, quality: Int) throws -> [UInt8] {
        calls.withLock { $0 += 1 }
        if fail { throw Failure() }
        return [0xFF, 0xD8, UInt8(truncatingIfNeeded: quality), 0xFF, 0xD9]
    }
}

private final class TestClock: Sendable {
    private let value: Mutex<Double>
    init(_ start: Double) { value = Mutex(start) }
    var now: Double { value.withLock { $0 } }
    func advance(_ seconds: Double) { value.withLock { $0 += seconds } }
}

private let epoch = 1_796_116_087.0 // 2026-12-01T09:08:07Z

private func rawFrame(capturedAt: Double, width: Int = 1920, height: Int = 1080) -> RawSceneFrame {
    RawSceneFrame(
        width: width,
        height: height,
        nv12: Data(), // fakes never read pixels
        capturedAtUnixSeconds: capturedAt
    )
}

private func makeService(
    capturer: FakeCapturer,
    encoder: FakeEncoder = FakeEncoder(),
    clock: TestClock = TestClock(1_000),
    wall: @escaping @Sendable () -> Double = { epoch },
    reuseWindow: TimeInterval = 1
) -> SceneFrameService {
    SceneFrameService(
        capturer: capturer,
        encoder: encoder,
        reuseWindow: reuseWindow,
        monotonicNow: { clock.now },
        wallNow: wall
    )
}

private let goodToken = "s3cret-token-value"

// MARK: - Endpoint: auth

@Suite("SceneFrameEndpoint auth")
struct SceneFrameEndpointAuthTests {

    @Test("unset, empty or blank token answers 404 and never captures", arguments: [nil, "", "  \n"] as [String?])
    func disabled(token: String?) async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let endpoint = SceneFrameEndpoint(token: token, service: makeService(capturer: capturer))
        #expect(endpoint.isEnabled == false)

        let withHeader = await endpoint.respond(authorization: "Bearer anything")
        let without = await endpoint.respond(authorization: nil)
        #expect(withHeader.status == 404)
        #expect(without.status == 404)
        #expect(withHeader.body.isEmpty)
        #expect(capturer.callCount == 0)
    }

    @Test("token from environment is trimmed; unset and blank mean off")
    func environment() {
        #expect(SceneFrameEndpoint.token(fromEnvironment: [:]) == nil)
        #expect(SceneFrameEndpoint.token(fromEnvironment: ["SCENE_FRAME_TOKEN": ""]) == nil)
        #expect(SceneFrameEndpoint.token(fromEnvironment: ["SCENE_FRAME_TOKEN": " \n"]) == nil)
        #expect(SceneFrameEndpoint.token(fromEnvironment: ["SCENE_FRAME_TOKEN": "abc\n"]) == "abc")
    }

    @Test(
        "missing, malformed or wrong credentials answer 401 before any capture",
        arguments: [
            nil,
            "",
            "Bearer",
            "Bearer ",
            "Bearer wrong",
            "Bearer s3cret-token-valu",     // prefix of the real token
            "Bearer s3cret-token-valueX",   // real token plus a byte
            "Basic s3cret-token-value",
            "s3cret-token-value",
        ] as [String?]
    )
    func unauthorized(header: String?) async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let endpoint = SceneFrameEndpoint(token: goodToken, service: makeService(capturer: capturer))

        let response = await endpoint.respond(authorization: header)
        #expect(response.status == 401)
        #expect(response.headers["WWW-Authenticate"] == "Bearer")
        #expect(String(decoding: response.body, as: UTF8.self) == #"{"error":"unauthorized"}"#)
        #expect(!String(decoding: response.body, as: UTF8.self).contains(goodToken))
        #expect(capturer.callCount == 0)
    }

    @Test("right token answers 200; scheme is case-insensitive")
    func authorized() async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let endpoint = SceneFrameEndpoint(token: goodToken, service: makeService(capturer: capturer))

        let upper = await endpoint.respond(authorization: "Bearer \(goodToken)")
        let lower = await endpoint.respond(authorization: "bearer \(goodToken)")
        #expect(upper.status == 200)
        #expect(lower.status == 200)
    }

    @Test("constant-time compare agrees with equality")
    func compare() {
        #expect(SceneFrameEndpoint.constantTimeEquals("a", "a"))
        #expect(!SceneFrameEndpoint.constantTimeEquals("a", "b"))
        #expect(!SceneFrameEndpoint.constantTimeEquals("", "a"))
        #expect(!SceneFrameEndpoint.constantTimeEquals("abc", "abcd"))
        #expect(SceneFrameEndpoint.constantTimeEquals(goodToken, goodToken))
    }
}

// MARK: - Endpoint: response shape

@Suite("SceneFrameEndpoint response")
struct SceneFrameEndpointResponseTests {

    @Test("200 carries the contract headers and the JPEG bytes")
    func headers() async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch + 0.0069) }
        let endpoint = SceneFrameEndpoint(token: goodToken, service: makeService(capturer: capturer))

        let response = await endpoint.respond(authorization: "Bearer \(goodToken)")
        #expect(response.status == 200)
        #expect(response.headers["Content-Type"] == "image/jpeg")
        #expect(response.headers["Cache-Control"] == "no-store")
        #expect(response.headers["X-Frame-Width"] == "1920")
        #expect(response.headers["X-Frame-Height"] == "1080")
        // Milliseconds are truncated: .0069 -> .006
        #expect(response.headers["X-Frame-Captured-At"] == "2026-12-01T09:08:07.006Z")
        // The fake encoder echoes the quality as its third byte.
        #expect(response.body == [0xFF, 0xD8, 92, 0xFF, 0xD9])
    }

    @Test("503 is JSON no_frame")
    func noFrame() async {
        let capturer = FakeCapturer { _ in nil }
        let endpoint = SceneFrameEndpoint(token: goodToken, service: makeService(capturer: capturer))

        let response = await endpoint.respond(authorization: "Bearer \(goodToken)")
        #expect(response.status == 503)
        #expect(response.headers["Content-Type"] == "application/json")
        #expect(response.headers["Cache-Control"] == "no-store")
        #expect(String(decoding: response.body, as: UTF8.self) == #"{"error":"no_frame"}"#)
    }

    @Test("RFC 3339 millisecond timestamps")
    func timestamps() {
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: 0) == "1970-01-01T00:00:00.000Z")
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: 1.9999) == "1970-01-01T00:00:01.999Z")
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: 951_868_799.5) == "2000-02-29T23:59:59.500Z")
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: 1_735_689_599.25) == "2024-12-31T23:59:59.250Z")
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: 1_735_689_600) == "2025-01-01T00:00:00.000Z")
        #expect(SceneFrameTimestamp.rfc3339(unixSeconds: epoch) == "2026-12-01T09:08:07.000Z")
    }
}

// MARK: - Service: staleness, single-flight, reuse

@Suite("SceneFrameService")
struct SceneFrameServiceTests {

    @Test("a frame older than 5 s is never served; 5 s exactly is")
    func staleness() async {
        for (age, expectFrame) in [(6.0, false), (5.001, false), (5.0, true), (0.2, true)] {
            let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch - age) }
            let encoder = FakeEncoder()
            let service = makeService(capturer: capturer, encoder: encoder)
            let outcome = await service.frame()
            switch outcome {
            case .frame: #expect(expectFrame, "age \(age) served but should be refused")
            case .noFrame(let why):
                #expect(!expectFrame, "age \(age) refused (\(why)) but should be served")
                #expect(why == .stale)
                #expect(encoder.callCount == 0, "stale frames must not be encoded")
            }
        }
    }

    @Test("no capture, or an encoder failure, is no_frame and is not cached")
    func failures() async {
        let none = FakeCapturer { _ in nil }
        let service1 = makeService(capturer: none)
        #expect(await service1.frame() == .noFrame(.captureFailedOrTimedOut))
        #expect(await service1.holdsCachedFrame == false)

        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let service2 = makeService(capturer: capturer, encoder: FakeEncoder(fail: true))
        #expect(await service2.frame() == .noFrame(.encodeFailed))
        #expect(await service2.holdsCachedFrame == false)
        // Not cached: the next call tries again.
        _ = await service2.frame()
        #expect(capturer.callCount == 2)
    }

    @Test("concurrent callers share one capture and one encode")
    func singleFlight() async {
        let gate = AsyncGate()
        let capturer = FakeCapturer { _ in
            await gate.wait()
            return rawFrame(capturedAt: epoch)
        }
        let encoder = FakeEncoder()
        let service = makeService(capturer: capturer, encoder: encoder)

        let results = await withTaskGroup(of: SceneFrameOutcome.self) { group in
            for _ in 0 ..< 8 { group.addTask { await service.frame() } }
            // Let every caller reach the service while the capture is held.
            try? await Task.sleep(for: .milliseconds(150))
            await gate.open()
            var all: [SceneFrameOutcome] = []
            for await result in group { all.append(result) }
            return all
        }

        #expect(results.count == 8)
        #expect(capturer.callCount == 1)
        #expect(encoder.callCount == 1)
        #expect(Set(results.map { "\($0)" }).count == 1)
        for result in results {
            guard case .frame = result else {
                Issue.record("expected a frame, got \(result)")
                continue
            }
        }
    }

    @Test("a result is reused for under 1 s, then a new capture is made")
    func reuseWindow() async {
        let clock = TestClock(1_000)
        let capturer = FakeCapturer { n in rawFrame(capturedAt: epoch + Double(n)) }
        let encoder = FakeEncoder()
        let service = makeService(capturer: capturer, encoder: encoder, clock: clock, wall: { epoch + 3 })

        let first = await service.frame()
        clock.advance(0.9)
        let second = await service.frame()
        #expect(first == second, "within 1 s the same result, same capture time")
        #expect(capturer.callCount == 1)
        #expect(encoder.callCount == 1)

        clock.advance(0.1) // exactly 1.0 s after production: expired
        let third = await service.frame()
        #expect(capturer.callCount == 2)
        #expect(third != first)
        guard case .frame(let a) = first, case .frame(let c) = third else {
            Issue.record("expected frames")
            return
        }
        #expect(c.capturedAtUnixSeconds > a.capturedAtUnixSeconds)
    }

    @Test("the JPEG is released when the reuse window ends")
    func cacheIsFreed() async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let service = SceneFrameService(
            capturer: capturer,
            encoder: FakeEncoder(),
            reuseWindow: 0.05,
            wallNow: { epoch }
        )
        _ = await service.frame()
        #expect(await service.holdsCachedFrame == true)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(await service.holdsCachedFrame == false)
    }

    @Test("the encoder is asked for quality 92")
    func quality() async {
        let capturer = FakeCapturer { _ in rawFrame(capturedAt: epoch) }
        let service = makeService(capturer: capturer)
        guard case .frame(let frame) = await service.frame() else {
            Issue.record("expected a frame")
            return
        }
        #expect(frame.jpeg[2] == 92)
        #expect(SceneFrameService.defaultQuality >= 92)
    }
}

// MARK: - Hub

@Suite("SceneFrameHub")
struct SceneFrameHubTests {

    @Test("arming happens after the waiter is registered; deliver resumes it")
    func armAndDeliver() async {
        let armed = Mutex(0)
        let hubBox = Mutex<SceneFrameHub?>(nil)
        let hub = SceneFrameHub(
            arm: {
                armed.withLock { $0 += 1 }
                // Simulate the streaming thread answering immediately.
                hubBox.withLock { $0 }?.deliver(rawFrame(capturedAt: epoch))
            },
            disarm: {}
        )
        hubBox.withLock { $0 = hub }

        let frame = await hub.captureFrame(timeout: .seconds(5))
        #expect(frame?.capturedAtUnixSeconds == epoch)
        #expect(armed.withLock { $0 } == 1)
    }

    @Test("a failed capture releases the waiter at once")
    func failedCapture() async {
        let hubBox = Mutex<SceneFrameHub?>(nil)
        let hub = SceneFrameHub(arm: { hubBox.withLock { $0 }?.deliver(nil) }, disarm: {})
        hubBox.withLock { $0 = hub }
        let start = ContinuousClock.now
        let frame = await hub.captureFrame(timeout: .seconds(30))
        #expect(frame == nil)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("a timeout returns nil and withdraws the request")
    func timeout() async {
        let disarmed = Mutex(0)
        let hub = SceneFrameHub(arm: {}, disarm: { disarmed.withLock { $0 += 1 } })
        let frame = await hub.captureFrame(timeout: .milliseconds(50))
        #expect(frame == nil)
        #expect(disarmed.withLock { $0 } == 1)
    }

    @Test("delivery with nobody waiting is dropped without effect")
    func lateDelivery() {
        let hub = SceneFrameHub(arm: {}, disarm: {})
        hub.deliver(rawFrame(capturedAt: epoch))
        hub.deliver(nil)
    }
}

/// One-shot async gate for holding a fake capture open.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

// MARK: - Real encoder

@Suite("TurboJPEGSceneFrameEncoder")
struct TurboJPEGSceneFrameEncoderTests {

    /// Synthetic NV12: a luma ramp with a flat chroma pair. No camera data.
    private func syntheticNV12(width: Int, height: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 3 / 2)
        for y in 0 ..< height {
            for x in 0 ..< width {
                bytes[y * width + x] = UInt8((x + y) & 0xFF)
            }
        }
        for index in stride(from: width * height, to: bytes.count, by: 2) {
            bytes[index] = 90
            bytes[index + 1] = 160
        }
        return Data(bytes)
    }

    @Test(
        "encodes a full-resolution colour 4:2:0 JPEG at quality 92",
        .enabled(if: TurboJPEGSceneFrameEncoder.isAvailable, "libturbojpeg not installed")
    )
    func encodes() throws {
        let frame = RawSceneFrame(
            width: 1920,
            height: 1080,
            nv12: syntheticNV12(width: 1920, height: 1080),
            capturedAtUnixSeconds: epoch
        )
        let jpeg = try TurboJPEGSceneFrameEncoder().encodeJPEG(frame, quality: 92)

        #expect(jpeg.starts(with: [0xFF, 0xD8]))
        #expect(Array(jpeg.suffix(2)) == [0xFF, 0xD9])

        let info = try #require(JPEGInspector.inspect(jpeg))
        #expect(info.width == 1920)
        #expect(info.height == 1080)
        #expect(info.components == 3, "colour, not greyscale")
        #expect(info.firstComponentSampling == 0x22, "4:2:0")
        // libjpeg scales the standard luma table's first entry (16) to 3 at
        // quality 92: (16 * (200 - 2*92) + 50) / 100.
        #expect(info.firstLumaQuantizer == 3)
    }

    @Test(
        "rejects frames whose buffer does not match their size",
        .enabled(if: TurboJPEGSceneFrameEncoder.isAvailable, "libturbojpeg not installed")
    )
    func rejectsBadFrames() {
        let encoder = TurboJPEGSceneFrameEncoder()
        let short = RawSceneFrame(width: 64, height: 64, nv12: Data(count: 10), capturedAtUnixSeconds: epoch)
        let odd = RawSceneFrame(width: 63, height: 64, nv12: Data(count: 63 * 64 * 3 / 2), capturedAtUnixSeconds: epoch)
        #expect(throws: SceneFrameJPEGError.invalidFrame) { try encoder.encodeJPEG(short, quality: 92) }
        #expect(throws: SceneFrameJPEGError.invalidFrame) { try encoder.encodeJPEG(odd, quality: 92) }
    }
}

/// Minimal JPEG marker walker: enough to read the frame header and the first
/// quantisation table without a decoder.
private enum JPEGInspector {
    struct Info {
        var width = 0
        var height = 0
        var components = 0
        var firstComponentSampling: UInt8 = 0
        var firstLumaQuantizer: UInt8 = 0
    }

    static func inspect(_ bytes: [UInt8]) -> Info? {
        var info = Info()
        var i = 2
        var sawFrame = false
        var sawTable = false
        while i + 4 <= bytes.count {
            guard bytes[i] == 0xFF else { return nil }
            let marker = bytes[i + 1]
            let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            let body = i + 4
            if marker == 0xDB, !sawTable, body + 1 < bytes.count {
                // bytes[body] = precision/table id; the first quantiser follows.
                info.firstLumaQuantizer = bytes[body + 1]
                sawTable = true
            }
            if marker == 0xC0 || marker == 0xC1 || marker == 0xC2, body + 8 < bytes.count {
                info.height = Int(bytes[body + 1]) << 8 | Int(bytes[body + 2])
                info.width = Int(bytes[body + 3]) << 8 | Int(bytes[body + 4])
                info.components = Int(bytes[body + 5])
                info.firstComponentSampling = bytes[body + 7]
                sawFrame = true
            }
            if marker == 0xDA { break }
            i += 2 + length
        }
        return sawFrame && sawTable ? info : nil
    }
}
