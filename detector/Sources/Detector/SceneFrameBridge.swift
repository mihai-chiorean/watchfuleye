// SceneFrameBridge.swift
// Wires the on-request frame endpoint (GET /api/v1/scene/frame.jpg) to the C
// probe in CGStreamer/scene_frame_capture.c.
//
// With SCENE_FRAME_TOKEN unset or empty nothing is created and no sink is
// registered: the route answers 404 and the probe's only cost is its one atomic
// load per buffer.

import CGStreamer
import DetectorCore
import Logging

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if canImport(FoundationEssentials)
    internal import FoundationEssentials
#else
    internal import Foundation
#endif

enum SceneFrameBridge {
    /// Streaming-thread entry. Takes ownership of the malloc'd NV12 buffer
    /// (wrapped without a copy) and hands it to the hub, which only resumes
    /// waiting continuations. Nothing here blocks or logs.
    private static let sink: SEVSceneFrameSink = { nv12, width, height, capturedAt, micros, userData in
        guard let userData else {
            free(nv12)
            return
        }
        let hub = Unmanaged<SceneFrameHub>.fromOpaque(userData).takeUnretainedValue()
        guard let nv12, width > 0, height > 0 else {
            hub.deliver(nil)
            return
        }
        let count = Int(width) * Int(height) * 3 / 2
        hub.deliver(RawSceneFrame(
            width: Int(width),
            height: Int(height),
            nv12: Data(bytesNoCopy: nv12, count: count, deallocator: .free),
            capturedAtUnixSeconds: capturedAt,
            captureMicros: micros
        ))
    }

    static func makeEndpoint(environment: [String: String], logger: Logger) -> SceneFrameEndpoint {
        guard let token = SceneFrameEndpoint.token(fromEnvironment: environment) else {
            logger.info("Scene frame endpoint disabled (\(SceneFrameEndpoint.environmentKey) not set)")
            return SceneFrameEndpoint(token: nil, service: nil)
        }
        let hub = SceneFrameHub(
            arm: { sev_scene_frame_request() },
            disarm: { sev_scene_frame_cancel() }
        )
        // Retained for the life of the process; the probe holds the raw pointer.
        sev_scene_frame_set_sink(sink, Unmanaged.passRetained(hub).toOpaque())
        let service = SceneFrameService(
            capturer: hub,
            encoder: TurboJPEGSceneFrameEncoder(),
            logger: Logger(label: "detector.scene-frame")
        )
        if sev_scene_frame_available() == 0 {
            logger.warning("Scene frame endpoint enabled but libnvbufsurface/libnvbufsurftransform could not be loaded; requests will answer 503")
        }
        if !TurboJPEGSceneFrameEncoder.isAvailable {
            logger.warning("Scene frame endpoint enabled but libturbojpeg could not be loaded; requests will answer 503")
        }
        // The token itself is never logged.
        logger.info("Scene frame endpoint enabled", metadata: ["path": "/api/v1/scene/frame.jpg"])
        return SceneFrameEndpoint(token: token, service: service)
    }
}
