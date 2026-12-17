// SceneFrameHub.swift
// Bridge between the GStreamer streaming thread and the HTTP side for the
// on-request frame endpoint (GET /api/v1/scene/frame.jpg).
//
// The streaming thread never waits on anything here. `deliver` only takes a
// short mutex, moves the waiting continuations out and resumes them; the
// resumed tasks run on the Swift executor, not on the streaming thread.

import Foundation
import Synchronization

/// One full-resolution frame as copied off the surface by the C probe.
///
/// `nv12` is tight (no row padding): `width * height` luma bytes followed by
/// `width * (height / 2)` interleaved UV bytes. It owns the malloc'd buffer the
/// C probe produced (no second copy), and is released when the last reference
/// to this value goes away.
public struct RawSceneFrame: Sendable {
    public let width: Int
    public let height: Int
    public let nv12: Data
    /// CLOCK_REALTIME seconds since the Unix epoch when the probe took the frame.
    public let capturedAtUnixSeconds: Double
    /// Wall time the streaming thread spent inside the probe for this capture
    /// (diagnostics only; logged by the service, never on the streaming thread).
    public let captureMicros: Int64

    public init(
        width: Int,
        height: Int,
        nv12: Data,
        capturedAtUnixSeconds: Double,
        captureMicros: Int64 = 0
    ) {
        self.width = width
        self.height = height
        self.nv12 = nv12
        self.capturedAtUnixSeconds = capturedAtUnixSeconds
        self.captureMicros = captureMicros
    }
}

/// Asks the pipeline for one frame. The production implementation is
/// `SceneFrameHub`; tests use a fake.
public protocol SceneFrameCapturing: Sendable {
    /// Returns the next frame the pipeline produces, or nil if none arrives
    /// within `timeout` or the capture fails.
    func captureFrame(timeout: Duration) async -> RawSceneFrame?
}

public final class SceneFrameHub: SceneFrameCapturing, Sendable {
    private struct State {
        var nextID = 0
        var waiters: [Int: CheckedContinuation<RawSceneFrame?, Never>] = [:]
    }

    private let state = Mutex(State())
    private let arm: @Sendable () -> Void
    private let disarm: @Sendable () -> Void

    /// - Parameters:
    ///   - arm: asks the streaming thread to capture on its next buffer
    ///     (`sev_scene_frame_request`).
    ///   - disarm: withdraws an unserved request
    ///     (`sev_scene_frame_cancel`).
    public init(arm: @escaping @Sendable () -> Void, disarm: @escaping @Sendable () -> Void) {
        self.arm = arm
        self.disarm = disarm
    }

    public func captureFrame(timeout: Duration) async -> RawSceneFrame? {
        await withCheckedContinuation { (continuation: CheckedContinuation<RawSceneFrame?, Never>) in
            let id = state.withLock { s -> Int in
                s.nextID += 1
                s.waiters[s.nextID] = continuation
                return s.nextID
            }
            // Register first, then arm: a frame cannot be delivered to nobody.
            arm()
            Task { [self] in
                try? await Task.sleep(for: timeout)
                expire(id)
            }
        }
    }

    /// Called from the streaming thread. `nil` means the capture failed; the
    /// waiters are released immediately instead of waiting for their timeout.
    public func deliver(_ frame: RawSceneFrame?) {
        let waiters = state.withLock { s -> [CheckedContinuation<RawSceneFrame?, Never>] in
            let all = Array(s.waiters.values)
            s.waiters.removeAll()
            return all
        }
        for waiter in waiters {
            waiter.resume(returning: frame)
        }
    }

    private func expire(_ id: Int) {
        let (continuation, remaining) = state.withLock { s in
            (s.waiters.removeValue(forKey: id), s.waiters.count)
        }
        guard let continuation else { return }
        if remaining == 0 {
            disarm()
        }
        continuation.resume(returning: nil)
    }
}
