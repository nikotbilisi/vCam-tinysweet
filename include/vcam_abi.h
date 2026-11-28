#ifndef VCAM_ABI_H
#define VCAM_ABI_H

#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* --------------------------------------------------------------------------
 * 1. Darwin notifyd channel names & constants
 * -------------------------------------------------------------------------- */
#define VCAM_NOTIFY_CONTROL       "com.tinysweet.vcamios.control"
#define VCAM_NOTIFY_RELOAD        "com.tinysweet.vcamios.reload"
#define VCAM_NOTIFY_DAEMON_HB     "com.tinysweet.vcamios.hb.vcamd"
#define VCAM_NOTIFY_DIAG1_CAP     "com.tinysweet.vcamios.diag1.cameracaptured"
#define VCAM_NOTIFY_DIAG2_CAP     "com.tinysweet.vcamios.diag2.cameracaptured"
#define VCAM_NOTIFY_DIAG1_MSD     "com.tinysweet.vcamios.diag1.mediaserverd"
#define VCAM_NOTIFY_DIAG2_MSD     "com.tinysweet.vcamios.diag2.mediaserverd"

/* Control channel bitflags */
#define VCAM_CTRL_ENABLED         (1ULL << 0)
#define VCAM_CTRL_PAUSED          (1ULL << 1)
#define VCAM_CTRL_MIRROR_HORIZ    (1ULL << 2)

/* Hook states (bits 0..3 of diag1) */
typedef enum {
    VCAM_HOOK_UNKNOWN        = 0,
    VCAM_HOOK_SEARCHING      = 1,
    VCAM_HOOK_INSTALLED      = 2,
    VCAM_HOOK_CLASS_MISSING  = 3,
    VCAM_HOOK_SEL_MISSING    = 4,
    VCAM_HOOK_FAILED         = 5
} vcam_hook_state_t;

/* vcamd media states (bits 21..24 of diag1) */
typedef enum {
    VCAM_MEDIA_IDLE          = 0,
    VCAM_MEDIA_DISABLED      = 1,
    VCAM_MEDIA_NO_FILE       = 2,
    VCAM_MEDIA_LOADING       = 3,
    VCAM_MEDIA_ACTIVE_IMAGE  = 4,
    VCAM_MEDIA_ACTIVE_VIDEO  = 5,
    VCAM_MEDIA_DECODE_ERR    = 6
} vcam_media_state_t;

/* --------------------------------------------------------------------------
 * 2. Lock-free 64-bit notifyd telemetry packing (zero bit-overlap verified)
 *
 * diag1 layout (64 bits):
 *   [ 3: 0] hook_state   (4 bits)
 *   [ 9: 4] attempts     (6 bits, 0..63)
 *   [10:10] enabled      (1 bit)
 *   [11:11] shm_mapped   (1 bit)
 *   [12:12] frame_fresh  (1 bit)
 *   [20:13] last_errno   (8 bits, 0..255)
 *   [24:21] media_state  (4 bits)
 *   [35:25] reserved     (11 bits)
 *   [49:36] cam_width    (14 bits, 0..16383)
 *   [63:50] cam_height   (14 bits, 0..16383)
 *
 * diag2 layout (64 bits):
 *   [19: 0] all_samples   (20 bits, clamped 0xFFFFF)
 *   [39:20] video_samples (20 bits, clamped 0xFFFFF)
 *   [59:40] rendered_ok   (20 bits, clamped 0xFFFFF)
 *   [63:60] render_errors (4 bits,  clamped 0xF)
 * -------------------------------------------------------------------------- */
typedef struct {
    uint8_t  hook_state;
    uint8_t  attempts;
    bool     enabled;
    bool     shm_mapped;
    bool     frame_fresh;
    uint8_t  last_errno;
    uint8_t  media_state;
    uint16_t cam_width;
    uint16_t cam_height;
} vcam_diag1_t;

typedef struct {
    uint32_t all_samples;
    uint32_t video_samples;
    uint32_t rendered_ok;
    uint8_t  render_errors;
} vcam_diag2_t;

#define VCAM_DIAG1_FULL_MASK ( \
    (0xFULL << 0)  | (0x3FULL << 4)  | (1ULL << 10)   | (1ULL << 11) | \
    (1ULL << 12)   | (0xFFULL << 13) | (0xFULL << 21) | (0x7FFULL << 25) | \
    (0x3FFFULL << 36) | (0x3FFFULL << 50) )

_Static_assert(VCAM_DIAG1_FULL_MASK == UINT64_MAX, "diag1 bitfields must partition all 64 bits");
_Static_assert(((0xFFFFFULL << 0) | (0xFFFFFULL << 20) | (0xFFFFFULL << 40) | (0xFULL << 60)) == UINT64_MAX,
               "diag2 bitfields must partition all 64 bits");

static inline uint64_t vcam_pack_diag1(const vcam_diag1_t *d) {
    uint64_t hs  = (uint64_t)(d->hook_state & 0x0Fu);
    uint64_t att = (uint64_t)(d->attempts > 63u ? 63u : d->attempts);
    uint64_t en  = d->enabled ? 1ULL : 0ULL;
    uint64_t shm = d->shm_mapped ? 1ULL : 0ULL;
    uint64_t fr  = d->frame_fresh ? 1ULL : 0ULL;
    uint64_t err = (uint64_t)d->last_errno;
    uint64_t ms  = (uint64_t)(d->media_state & 0x0Fu);
    uint64_t w   = (uint64_t)(d->cam_width > 16383u ? 16383u : d->cam_width);
    uint64_t h   = (uint64_t)(d->cam_height > 16383u ? 16383u : d->cam_height);
    return hs | (att << 4) | (en << 10) | (shm << 11) | (fr << 12) |
           (err << 13) | (ms << 21) | (w << 36) | (h << 50);
}

static inline vcam_diag1_t vcam_unpack_diag1(uint64_t raw) {
    vcam_diag1_t d;
    memset(&d, 0, sizeof(d));
    d.hook_state  = (uint8_t)(raw & 0xFULL);
    d.attempts    = (uint8_t)((raw >> 4) & 0x3FULL);
    d.enabled     = ((raw >> 10) & 1ULL) != 0;
    d.shm_mapped  = ((raw >> 11) & 1ULL) != 0;
    d.frame_fresh = ((raw >> 12) & 1ULL) != 0;
    d.last_errno  = (uint8_t)((raw >> 13) & 0xFFULL);
    d.media_state = (uint8_t)((raw >> 21) & 0xFULL);
    d.cam_width   = (uint16_t)((raw >> 36) & 0x3FFFULL);
    d.cam_height  = (uint16_t)((raw >> 50) & 0x3FFFULL);
    return d;
}

static inline uint64_t vcam_pack_diag2(const vcam_diag2_t *d) {
    uint64_t a = d->all_samples   > 0xFFFFFu ? 0xFFFFFULL : (uint64_t)d->all_samples;
    uint64_t v = d->video_samples > 0xFFFFFu ? 0xFFFFFULL : (uint64_t)d->video_samples;
    uint64_t r = d->rendered_ok   > 0xFFFFFu ? 0xFFFFFULL : (uint64_t)d->rendered_ok;
    uint64_t e = d->render_errors > 0xFu     ? 0xFULL     : (uint64_t)d->render_errors;
    return a | (v << 20) | (r << 40) | (e << 60);
}

static inline vcam_diag2_t vcam_unpack_diag2(uint64_t raw) {
    vcam_diag2_t d;
    d.all_samples   = (uint32_t)(raw & 0xFFFFFULL);
    d.video_samples = (uint32_t)((raw >> 20) & 0xFFFFFULL);
    d.rendered_ok   = (uint32_t)((raw >> 40) & 0xFFFFFULL);
    d.render_errors = (uint8_t)((raw >> 60) & 0xFULL);
    return d;
}

/* --------------------------------------------------------------------------
 * 3. Monotonic PTS frame selector (handles VFR iPhone video + seamless loops)
 * -------------------------------------------------------------------------- */
static inline size_t vcam_pts_select_index(const double *pts_sec,
                                           size_t n_frames,
                                           double duration_sec,
                                           double elapsed_sec,
                                           bool loop_enabled) {
    if (!pts_sec || n_frames == 0) return 0;
    if (!(elapsed_sec > 0.0) || !(duration_sec > 0.0)) return 0;

    double target = elapsed_sec;
    if (loop_enabled) {
        target = fmod(elapsed_sec, duration_sec);
        if (target < 0.0) target += duration_sec;
    } else if (target >= duration_sec) {
        return n_frames - 1;
    }

    const double eps = 1e-6;
    if (target + eps < pts_sec[0]) return 0;

    size_t lo = 0;
    size_t hi = n_frames;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (pts_sec[mid] <= target + eps) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo > 0 ? lo - 1 : 0;
}

/* --------------------------------------------------------------------------
 * 4. Triple-buffered seqlock NV12 ('420f') shared memory arena
 * -------------------------------------------------------------------------- */
#define VCAM_SHM_MAGIC       0x5643414D32303031ULL /* "VCAM2001" */
#define VCAM_SHM_SLOTS       3u
#define VCAM_MAX_WIDTH       1920u
#define VCAM_MAX_HEIGHT      1920u
#define VCAM_Y_PLANE_MAX     (VCAM_MAX_WIDTH * VCAM_MAX_HEIGHT)
#define VCAM_UV_PLANE_MAX    (VCAM_MAX_WIDTH * (VCAM_MAX_HEIGHT / 2u))

typedef struct {
    _Atomic uint64_t seq;         /* odd = writer active, even = coherent */
    uint32_t         width;
    uint32_t         height;
    uint32_t         y_stride;
    uint32_t         uv_stride;
    uint64_t         pts_ns;
    uint8_t          y_plane[VCAM_Y_PLANE_MAX];
    uint8_t          uv_plane[VCAM_UV_PLANE_MAX];
} vcam_shm_slot_t;

typedef struct {
    uint64_t         magic;
    _Atomic uint32_t active_slot;
    _Atomic uint32_t media_state;
    _Atomic uint64_t writer_heartbeat_ms; /* CLOCK_MONOTONIC milliseconds (NTP-immune) */
    vcam_shm_slot_t  slots[VCAM_SHM_SLOTS];
} vcam_shm_arena_t;

_Static_assert(sizeof(vcam_shm_slot_t) % 8 == 0, "vcam_shm_slot_t must remain 8-byte aligned");
_Static_assert(sizeof(vcam_shm_arena_t) % 8 == 0, "vcam_shm_arena_t must remain 8-byte aligned");

static inline bool vcam_heartbeat_is_fresh(uint64_t hb_ms, uint64_t now_ms, uint64_t ttl_ms) {
    return hb_ms > 0 && now_ms >= hb_ms && (now_ms - hb_ms) <= ttl_ms;
}

/* Convert 8-bit sample to MSB-aligned 10-bit P010/x420 sample (0 -> 0x0000, 255 -> 0xFFC0) */
static inline uint16_t vcam_u8_to_p010(uint8_t v) {
    return (uint16_t)((((uint16_t)v << 8) | (uint16_t)v) & 0xFFC0u);
}

/* Tear-free 8-bit NV12 ('420f'/'420v') reader with dimension-transition scaling */
static inline bool vcam_shm_copy_nv12_to_planes(const vcam_shm_arena_t *arena,
                                                uint8_t *dst_y,  size_t dst_y_stride,
                                                uint8_t *dst_uv, size_t dst_uv_stride,
                                                size_t dst_w,    size_t dst_h) {
    if (!arena || arena->magic != VCAM_SHM_MAGIC || !dst_y || !dst_uv || dst_w < 2 || dst_h < 2) {
        return false;
    }
    size_t uv_row_bytes = dst_w & ~(size_t)1;
    if (dst_y_stride < dst_w || dst_uv_stride < uv_row_bytes) {
        return false;
    }
    uint32_t idx = atomic_load_explicit(&arena->active_slot, memory_order_acquire);
    if (idx >= VCAM_SHM_SLOTS) return false;

    const vcam_shm_slot_t *slot = &arena->slots[idx];
    uint64_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
    if (s1 == 0 || (s1 & 1ULL) != 0) return false;

    uint32_t src_w = slot->width;
    uint32_t src_h = slot->height;
    uint32_t src_ys = slot->y_stride;
    uint32_t src_uvs = slot->uv_stride;
    if (src_w < 2 || src_h < 2 || src_w > VCAM_MAX_WIDTH || src_h > VCAM_MAX_HEIGHT ||
        src_ys < src_w || src_ys > VCAM_MAX_WIDTH || src_uvs < src_w || src_uvs > VCAM_MAX_WIDTH) {
        return false;
    }

    if (src_w == dst_w && src_h == dst_h) {
        for (size_t y = 0; y < dst_h; y++) {
            memcpy(dst_y + y * dst_y_stride, slot->y_plane + y * src_ys, dst_w);
        }
        size_t uv_h = dst_h / 2;
        for (size_t y = 0; y < uv_h; y++) {
            memcpy(dst_uv + y * dst_uv_stride, slot->uv_plane + y * src_uvs, uv_row_bytes);
        }
    } else {
        for (size_t y = 0; y < dst_h; y++) {
            size_t sy = (y * src_h) / dst_h;
            const uint8_t *srow = slot->y_plane + sy * src_ys;
            uint8_t *drow = dst_y + y * dst_y_stride;
            for (size_t x = 0; x < dst_w; x++) {
                drow[x] = srow[(x * src_w) / dst_w];
            }
        }
        size_t dst_uv_h = dst_h / 2;
        size_t src_uv_h = src_h / 2;
        size_t dst_uv_pairs = dst_w / 2;
        size_t src_uv_pairs = src_w / 2;
        for (size_t y = 0; y < dst_uv_h; y++) {
            size_t sy = (y * src_uv_h) / dst_uv_h;
            const uint8_t *srow = slot->uv_plane + sy * src_uvs;
            uint8_t *drow = dst_uv + y * dst_uv_stride;
            for (size_t p = 0; p < dst_uv_pairs; p++) {
                size_t sp = (p * src_uv_pairs) / dst_uv_pairs;
                drow[p * 2]     = srow[sp * 2];
                drow[p * 2 + 1] = srow[sp * 2 + 1];
            }
        }
    }

    uint64_t s2 = atomic_load_explicit(&slot->seq, memory_order_acquire);
    return s1 == s2;
}

/* Tear-free 10-bit biplanar ('x420' / P010) writer from 8-bit NV12 shared memory */
static inline bool vcam_shm_copy_nv12_to_p010_planes(const vcam_shm_arena_t *arena,
                                                     uint8_t *dst_y,  size_t dst_y_stride,
                                                     uint8_t *dst_uv, size_t dst_uv_stride,
                                                     size_t dst_w,    size_t dst_h) {
    if (!arena || arena->magic != VCAM_SHM_MAGIC || !dst_y || !dst_uv || dst_w < 2 || dst_h < 2) {
        return false;
    }
    size_t y_row_bytes  = dst_w * sizeof(uint16_t);
    size_t uv_row_bytes = (dst_w & ~(size_t)1) * sizeof(uint16_t);
    if (dst_y_stride < y_row_bytes || dst_uv_stride < uv_row_bytes) {
        return false;
    }
    if ((((uintptr_t)dst_y | dst_y_stride | (uintptr_t)dst_uv | dst_uv_stride) & 1u) != 0) {
        return false;
    }

    uint32_t idx = atomic_load_explicit(&arena->active_slot, memory_order_acquire);
    if (idx >= VCAM_SHM_SLOTS) return false;

    const vcam_shm_slot_t *slot = &arena->slots[idx];
    uint64_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
    if (s1 == 0 || (s1 & 1ULL) != 0) return false;

    uint32_t src_w = slot->width;
    uint32_t src_h = slot->height;
    uint32_t src_ys = slot->y_stride;
    uint32_t src_uvs = slot->uv_stride;
    if (src_w < 2 || src_h < 2 || src_w > VCAM_MAX_WIDTH || src_h > VCAM_MAX_HEIGHT ||
        src_ys < src_w || src_ys > VCAM_MAX_WIDTH || src_uvs < src_w || src_uvs > VCAM_MAX_WIDTH) {
        return false;
    }

    if (src_w == dst_w && src_h == dst_h) {
        for (size_t y = 0; y < dst_h; y++) {
            const uint8_t *srow = slot->y_plane + y * src_ys;
            uint16_t *drow = (uint16_t *)(void *)(dst_y + y * dst_y_stride);
            for (size_t x = 0; x < dst_w; x++) {
                drow[x] = vcam_u8_to_p010(srow[x]);
            }
        }
        size_t uv_h = dst_h / 2;
        size_t uv_elems = dst_w & ~(size_t)1;
        for (size_t y = 0; y < uv_h; y++) {
            const uint8_t *srow = slot->uv_plane + y * src_uvs;
            uint16_t *drow = (uint16_t *)(void *)(dst_uv + y * dst_uv_stride);
            for (size_t i = 0; i < uv_elems; i++) {
                drow[i] = vcam_u8_to_p010(srow[i]);
            }
        }
    } else {
        for (size_t y = 0; y < dst_h; y++) {
            size_t sy = (y * src_h) / dst_h;
            const uint8_t *srow = slot->y_plane + sy * src_ys;
            uint16_t *drow = (uint16_t *)(void *)(dst_y + y * dst_y_stride);
            for (size_t x = 0; x < dst_w; x++) {
                drow[x] = vcam_u8_to_p010(srow[(x * src_w) / dst_w]);
            }
        }
        size_t dst_uv_h = dst_h / 2;
        size_t src_uv_h = src_h / 2;
        size_t dst_uv_pairs = dst_w / 2;
        size_t src_uv_pairs = src_w / 2;
        for (size_t y = 0; y < dst_uv_h; y++) {
            size_t sy = (y * src_uv_h) / dst_uv_h;
            const uint8_t *srow = slot->uv_plane + sy * src_uvs;
            uint16_t *drow = (uint16_t *)(void *)(dst_uv + y * dst_uv_stride);
            for (size_t p = 0; p < dst_uv_pairs; p++) {
                size_t sp = (p * src_uv_pairs) / dst_uv_pairs;
                drow[p * 2]     = vcam_u8_to_p010(srow[sp * 2]);
                drow[p * 2 + 1] = vcam_u8_to_p010(srow[sp * 2 + 1]);
            }
        }
    }

    uint64_t s2 = atomic_load_explicit(&slot->seq, memory_order_acquire);
    return s1 == s2;
}

#ifdef __cplusplus
}
#endif

#endif /* VCAM_ABI_H */
