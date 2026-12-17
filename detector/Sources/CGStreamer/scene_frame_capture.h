// scene_frame_capture.h
// On-request, one-shot full-resolution frame capture for
// GET /api/v1/scene/frame.jpg.
//
// Nothing here runs per frame unless a caller has asked. The pad probe on the
// nvtracker src pad calls sev_scene_frame_probe() for every buffer;
// while no request is pending that call is one atomic load and a return.
// There is no tee branch, no encoder element and no per-frame copy of pixels.
//
// When a request is pending the probe, on the GStreamer streaming thread and
// for exactly one buffer:
//   1. NvBufSurfaceCreate  one pitch-linear NV12 surface (same WxH as the batch
//                          buffer; 1920x1080 with the production nvstreammux).
//   2. NvBufSurfTransform  the batch-1 source surface into it (block-linear to
//                          pitch-linear copy, same size, no scaling).
//   3. NvBufSurfaceMap + SyncForCpu, then a row-by-row copy of both planes into
//                          one malloc'd tight NV12 buffer (W*H*3/2 bytes).
//   4. Unmap, NvBufSurfaceDestroy.
//   5. Hand the malloc'd buffer to the registered sink, which takes ownership
//      (and must free() it). No JPEG work, no blocking I/O.
// JPEG encoding happens later, on a Swift task, never on this thread.
//
// The sink is registered by function pointer (not a direct symbol) so that
// DetectorReplay, which compiles this file but defines no Swift entry point,
// still links.

#pragma once

#include <gst/gst.h>
#include <stdint.h>

// `nv12` is a malloc'd tight NV12 buffer (Y plane width*height bytes, then the
// interleaved UV plane width*(height/2) bytes) and is OWNED by the sink, which
// must free() it. On failure `nv12` is NULL and width/height are 0; the sink
// is still called so that a waiting request fails fast instead of timing out.
// `captured_unix_seconds` is CLOCK_REALTIME at the moment the probe ran.
// `capture_micros` is the wall time spent inside the probe for this capture.
typedef void (*SEVSceneFrameSink)(uint8_t *nv12,
                                          int32_t width,
                                          int32_t height,
                                          double captured_unix_seconds,
                                          int64_t capture_micros,
                                          void *user_data);

// Register (or clear, with NULL) the sink. Call before starting the pipeline.
void sev_scene_frame_set_sink(SEVSceneFrameSink sink,
                                       void *user_data);

// 1 if the NvBufSurface libraries were found and resolved by
// sev_scene_frame_set_sink (they are dlopen'ed, not linked), else 0;
// when 0 every capture fails and the endpoint answers 503.
int sev_scene_frame_available(void);

// Ask for one capture on the next buffer. Safe from any thread. Requests
// coalesce.
void sev_scene_frame_request(void);

// Withdraw a pending request that has not been served yet.
void sev_scene_frame_cancel(void);

// Called from the nvtracker src pad probe for every buffer.
void sev_scene_frame_probe(GstBuffer *buf);
