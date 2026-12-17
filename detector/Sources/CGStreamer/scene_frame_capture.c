// scene_frame_capture.c -- see scene_frame_capture.h for the contract.

#include "scene_frame_capture.h"

#include <gstnvdsmeta.h>
#include <nvbufsurface.h>
#include <nvbufsurftransform.h>
#include <nvdsmeta.h>

#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Refuse absurd sizes before allocating (production is 1920x1080).
#define SCENE_FRAME_MAX_WIDTH  4096
#define SCENE_FRAME_MAX_HEIGHT 2304
// Defensive floor between two captures on the streaming thread, independent of
// the Swift service's own 1 s reuse window.
#define SCENE_FRAME_MIN_INTERVAL_US 200000

// NvBufSurface / NvBufSurfTransform are resolved with dlopen, once, when the
// sink is registered (start-up, not the streaming thread), instead of being
// linked. In the DeepStream 9.1 image libnvbufsurface.so and
// libnvbufsurftransform.so under deepstream/lib are dangling symlinks into
// /usr/lib/aarch64-linux-gnu/tegra/, which only the NVIDIA CDI injects at run
// time; a hard link dependency cannot be satisfied at image build time and
// would stop the detector from starting if the library were absent on a host.
// Unresolved means every capture fails and the endpoint answers 503.
static struct {
    __typeof__(&NvBufSurfaceCreate) create;
    __typeof__(&NvBufSurfaceDestroy) destroy;
    __typeof__(&NvBufSurfaceMap) map;
    __typeof__(&NvBufSurfaceUnMap) unmap;
    __typeof__(&NvBufSurfaceSyncForCpu) sync_for_cpu;
    __typeof__(&NvBufSurfTransform) transform;
} s_nv;
static int s_nv_ready = 0;

static void *open_first(const char *const *names, int flags) {
    for (; *names; names++) {
        void *h = dlopen(*names, flags);
        if (h) return h;
    }
    return NULL;
}

static int resolve_nvbuf(void) {
    // Same file the DeepStream plugins already load: the Tegra copy the CDI
    // mounts. Bare sonames first so an already-loaded copy is reused.
    static const char *const surf_names[] = {
        "libnvbufsurface.so", "libnvbufsurface.so.1.0.0",
        "/usr/lib/aarch64-linux-gnu/tegra/libnvbufsurface.so", NULL};
    static const char *const xform_names[] = {
        "libnvbufsurftransform.so", "libnvbufsurftransform.so.1.0.0",
        "/usr/lib/aarch64-linux-gnu/tegra/libnvbufsurftransform.so", NULL};
    void *surf = open_first(surf_names, RTLD_NOW | RTLD_LOCAL);
    void *xform = open_first(xform_names, RTLD_NOW | RTLD_LOCAL);
    if (!surf || !xform) return 0;
    s_nv.create = (__typeof__(s_nv.create))dlsym(surf, "NvBufSurfaceCreate");
    s_nv.destroy = (__typeof__(s_nv.destroy))dlsym(surf, "NvBufSurfaceDestroy");
    s_nv.map = (__typeof__(s_nv.map))dlsym(surf, "NvBufSurfaceMap");
    s_nv.unmap = (__typeof__(s_nv.unmap))dlsym(surf, "NvBufSurfaceUnMap");
    s_nv.sync_for_cpu = (__typeof__(s_nv.sync_for_cpu))dlsym(surf, "NvBufSurfaceSyncForCpu");
    s_nv.transform = (__typeof__(s_nv.transform))dlsym(xform, "NvBufSurfTransform");
    return s_nv.create && s_nv.destroy && s_nv.map && s_nv.unmap &&
           s_nv.sync_for_cpu && s_nv.transform;
}

int sev_scene_frame_available(void) { return s_nv_ready; }

static atomic_int s_requested = 0;

static pthread_mutex_t s_sink_lock = PTHREAD_MUTEX_INITIALIZER;
static SEVSceneFrameSink s_sink = NULL;
static void *s_sink_user = NULL;

// Only touched on the streaming thread of the nvtracker src pad.
static int64_t s_last_capture_us = 0;

void sev_scene_frame_set_sink(SEVSceneFrameSink sink, void *user_data) {
    if (sink && !s_nv_ready) s_nv_ready = resolve_nvbuf();
    pthread_mutex_lock(&s_sink_lock);
    s_sink = sink;
    s_sink_user = user_data;
    pthread_mutex_unlock(&s_sink_lock);
}

void sev_scene_frame_request(void) {
    atomic_store_explicit(&s_requested, 1, memory_order_release);
}

void sev_scene_frame_cancel(void) {
    atomic_store_explicit(&s_requested, 0, memory_order_release);
}

static int64_t monotonic_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static double realtime_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// Copy `rows` rows of `row_bytes` from a pitched plane into a tight buffer.
static void copy_plane(uint8_t *dst, const uint8_t *src, uint32_t row_bytes,
                       uint32_t pitch, uint32_t rows) {
    for (uint32_t r = 0; r < rows; r++) {
        memcpy(dst + (size_t)r * row_bytes, src + (size_t)r * pitch, row_bytes);
    }
}

// Returns a malloc'd tight NV12 buffer, or NULL on any failure.
static uint8_t *capture_nv12(GstBuffer *buf, int32_t *width_out, int32_t *height_out) {
    NvDsBatchMeta *bm = gst_buffer_get_nvds_batch_meta(buf);
    if (!bm || !bm->frame_meta_list) return NULL;

    GstMapInfo map;
    if (!gst_buffer_map(buf, &map, GST_MAP_READ)) return NULL;

    uint8_t *out = NULL;
    NvBufSurface *dst = NULL;
    int mapped = 0;

    do {
        if (map.size < sizeof(NvBufSurface)) break;
        NvBufSurface *src = (NvBufSurface *)map.data;
        // The production mux is batch-size=1. Anything else is not what this
        // path was written for; fail rather than guess which entry is wanted.
        if (!src->surfaceList || src->numFilled != 1) break;

        const NvBufSurfaceParams *sp = &src->surfaceList[0];
        uint32_t w = sp->width, h = sp->height;
        if (w < 2 || h < 2 || (w & 1) || (h & 1)) break;
        if (w > SCENE_FRAME_MAX_WIDTH || h > SCENE_FRAME_MAX_HEIGHT) break;

        NvBufSurfaceCreateParams cp;
        memset(&cp, 0, sizeof cp);
        cp.gpuId = src->gpuId;
        cp.width = w;
        cp.height = h;
        cp.colorFormat = NVBUF_COLOR_FORMAT_NV12;
        cp.layout = NVBUF_LAYOUT_PITCH;
        cp.memType = NVBUF_MEM_DEFAULT;
        if (!s_nv_ready) break;
        if (s_nv.create(&dst, 1, &cp) != 0) { dst = NULL; break; }
        dst->numFilled = 1;

        NvBufSurfTransformParams tp;
        memset(&tp, 0, sizeof tp);
        tp.transform_flag = NVBUFSURF_TRANSFORM_FILTER;
        tp.transform_filter = NvBufSurfTransformInter_Default;
        if (s_nv.transform(src, dst, &tp) != NvBufSurfTransformError_Success) break;

        if (s_nv.map(dst, 0, -1, NVBUF_MAP_READ) != 0) break;
        mapped = 1;
        if (s_nv.sync_for_cpu(dst, 0, -1) != 0) break;

        const NvBufSurfaceParams *dp = &dst->surfaceList[0];
        const NvBufSurfacePlaneParams *pp = &dp->planeParams;
        if (pp->num_planes < 2) break;
        const uint8_t *y = (const uint8_t *)dp->mappedAddr.addr[0];
        const uint8_t *uv = (const uint8_t *)dp->mappedAddr.addr[1];
        if (!y || !uv) break;
        // Plane 0: w bytes x h rows. Plane 1: interleaved UV, w bytes x h/2 rows.
        uint32_t y_row = pp->width[0] * pp->bytesPerPix[0];
        uint32_t uv_row = pp->width[1] * pp->bytesPerPix[1];
        if (pp->width[0] != w || pp->height[0] != h || y_row != w) break;
        if (pp->height[1] != h / 2 || uv_row != w) break;
        if (pp->pitch[0] < y_row || pp->pitch[1] < uv_row) break;

        out = (uint8_t *)malloc((size_t)w * h * 3 / 2);
        if (!out) break;
        copy_plane(out, y, w, pp->pitch[0], h);
        copy_plane(out + (size_t)w * h, uv, w, pp->pitch[1], h / 2);
        *width_out = (int32_t)w;
        *height_out = (int32_t)h;
    } while (0);

    if (mapped) s_nv.unmap(dst, 0, -1);
    if (dst) s_nv.destroy(dst);
    gst_buffer_unmap(buf, &map);
    return out;
}

void sev_scene_frame_probe(GstBuffer *buf) {
    // Hot path while nobody is asking: one atomic load.
    if (!atomic_load_explicit(&s_requested, memory_order_acquire)) return;
    if (!atomic_exchange_explicit(&s_requested, 0, memory_order_acq_rel)) return;
    if (!buf) return;

    int64_t t0 = monotonic_us();
    double captured_at = realtime_seconds();

    int32_t w = 0, h = 0;
    uint8_t *nv12 = NULL;
    if (s_last_capture_us == 0 || t0 - s_last_capture_us >= SCENE_FRAME_MIN_INTERVAL_US) {
        nv12 = capture_nv12(buf, &w, &h);
        s_last_capture_us = t0;
    }
    int64_t elapsed = monotonic_us() - t0;

    pthread_mutex_lock(&s_sink_lock);
    SEVSceneFrameSink sink = s_sink;
    void *user = s_sink_user;
    pthread_mutex_unlock(&s_sink_lock);

    if (!sink) {
        free(nv12);
        return;
    }
    if (!nv12) { w = 0; h = 0; }
    sink(nv12, w, h, captured_at, elapsed, user);
}
