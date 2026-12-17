// SceneFrameService.swift
// Single-flight, short-lived-cache producer of JPEG frames for
// GET /api/v1/scene/frame.jpg.
//
// Rules (from the endpoint contract):
//   - at most one capture+encode in flight; concurrent callers share it
//   - a finished result is reusable for `reuseWindow` (1 s), then dropped
//   - a frame older than `maxFrameAge` (5 s) is never served
//   - the raw 1920x1080 buffer lives only for the duration of one encode; the
//     JPEG is released when the reuse window ends

import Foundation
import Logging

public protocol SceneFrameJPEGEncoding: Sendable {
    /// Encodes a full-colour JPEG. Runs off the streaming thread.
    func encodeJPEG(_ frame: RawSceneFrame, quality: Int) throws -> [UInt8]
}

public struct EncodedSceneFrame: Sendable, Equatable {
    public let jpeg: [UInt8]
    public let width: Int
    public let height: Int
    public let capturedAtUnixSeconds: Double

    public init(jpeg: [UInt8], width: Int, height: Int, capturedAtUnixSeconds: Double) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.capturedAtUnixSeconds = capturedAtUnixSeconds
    }
}

public enum SceneFrameOutcome: Sendable, Equatable {
    case frame(EncodedSceneFrame)
    case noFrame(SceneFrameFailure)
}

/// Why there is no frame. All of them answer 503 {"error":"no_frame"}; the
/// reason only goes to the log.
public enum SceneFrameFailure: String, Sendable, Equatable {
    case captureFailedOrTimedOut = "capture_failed_or_timed_out"
    case stale = "stale"
    case encodeFailed = "encode_failed"
}

public actor SceneFrameService {
    public static let defaultQuality = 92
    public static let defaultMaxFrameAge: TimeInterval = 5
    public static let defaultReuseWindow: TimeInterval = 1
    public static let defaultCaptureTimeout: Duration = .seconds(2)

    private struct Cached {
        let frame: EncodedSceneFrame
        let producedAt: TimeInterval
        let generation: UInt64
    }

    private let capturer: any SceneFrameCapturing
    private let encoder: any SceneFrameJPEGEncoding
    private let quality: Int
    private let maxFrameAge: TimeInterval
    private let reuseWindow: TimeInterval
    private let captureTimeout: Duration
    private let monotonicNow: @Sendable () -> TimeInterval
    private let wallNow: @Sendable () -> TimeInterval
    private let logger: Logger

    private var cached: Cached?
    private var inflight: Task<SceneFrameOutcome, Never>?
    private var generation: UInt64 = 0

    public init(
        capturer: any SceneFrameCapturing,
        encoder: any SceneFrameJPEGEncoding,
        quality: Int = SceneFrameService.defaultQuality,
        maxFrameAge: TimeInterval = SceneFrameService.defaultMaxFrameAge,
        reuseWindow: TimeInterval = SceneFrameService.defaultReuseWindow,
        captureTimeout: Duration = SceneFrameService.defaultCaptureTimeout,
        monotonicNow: @escaping @Sendable () -> TimeInterval = {
            var ts = timespec()
            clock_gettime(CLOCK_MONOTONIC, &ts)
            return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
        },
        wallNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        logger: Logger = Logger(label: "detector.scene-frame")
    ) {
        self.capturer = capturer
        self.encoder = encoder
        self.quality = quality
        self.maxFrameAge = maxFrameAge
        self.reuseWindow = reuseWindow
        self.captureTimeout = captureTimeout
        self.monotonicNow = monotonicNow
        self.wallNow = wallNow
        self.logger = logger
    }

    public func frame() async -> SceneFrameOutcome {
        if let cached, isReusable(cached) {
            return .frame(cached.frame)
        }
        if let inflight {
            return await inflight.value
        }
        let work = Task<SceneFrameOutcome, Never> { [self] in
            let outcome = await produce()
            finish(outcome)
            return outcome
        }
        inflight = work
        return await work.value
    }

    private func isReusable(_ entry: Cached) -> Bool {
        let age = monotonicNow() - entry.producedAt
        return age >= 0 && age < reuseWindow
    }

    /// Capture and encode. Not isolated work: the encode itself is dispatched
    /// to a detached utility task so the actor and the cooperative pool's
    /// latency-sensitive work are not held for the JPEG.
    private func produce() async -> SceneFrameOutcome {
        guard let raw = await capturer.captureFrame(timeout: captureTimeout) else {
            return .noFrame(.captureFailedOrTimedOut)
        }
        if wallNow() - raw.capturedAtUnixSeconds > maxFrameAge {
            return .noFrame(.stale)
        }
        let encoder = self.encoder
        let quality = self.quality
        let encodeStart = monotonicNow()
        let encoded = await Task.detached(priority: .utility) { () -> Result<[UInt8], Error> in
            Result { try encoder.encodeJPEG(raw, quality: quality) }
        }.value
        let jpeg: [UInt8]
        switch encoded {
        case .success(let bytes) where !bytes.isEmpty:
            jpeg = bytes
        case .success:
            logger.error("scene frame encoder returned no data")
            return .noFrame(.encodeFailed)
        case .failure(let error):
            logger.error("scene frame encode failed", metadata: ["error": "\(error)"])
            return .noFrame(.encodeFailed)
        }
        logger.info("scene frame produced", metadata: [
            "width": "\(raw.width)",
            "height": "\(raw.height)",
            "capture_us": "\(raw.captureMicros)",
            "encode_ms": "\(Int((monotonicNow() - encodeStart) * 1000))",
            "jpeg_bytes": "\(jpeg.count)",
        ])
        return .frame(EncodedSceneFrame(
            jpeg: jpeg,
            width: raw.width,
            height: raw.height,
            capturedAtUnixSeconds: raw.capturedAtUnixSeconds
        ))
    }

    private func finish(_ outcome: SceneFrameOutcome) {
        inflight = nil
        switch outcome {
        case .frame(let frame):
            generation &+= 1
            let entry = Cached(frame: frame, producedAt: monotonicNow(), generation: generation)
            cached = entry
            // Release the JPEG when the reuse window ends, even if nobody asks
            // again.
            let window = reuseWindow
            Task { [self] in
                try? await Task.sleep(for: .seconds(window))
                expire(generation: entry.generation)
            }
        case .noFrame(let reason):
            cached = nil
            logger.warning("scene frame unavailable", metadata: ["reason": "\(reason.rawValue)"])
        }
    }

    private func expire(generation expired: UInt64) {
        if let cached, cached.generation == expired {
            self.cached = nil
        }
    }

    /// Whether a JPEG is currently held for reuse (tests, diagnostics).
    public var holdsCachedFrame: Bool { cached != nil }
}
