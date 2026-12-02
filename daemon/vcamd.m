#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <notify.h>
#import <signal.h>
#import <stdlib.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

#include "vcam_abi.h"

/* Retained for daemon lifetime so startup @autoreleasepool can drain before dispatch_main() */
static dispatch_source_t gTermSrc   = nil;
static dispatch_source_t gPumpTimer = nil;

static void vcamd_raise_jetsam_limit_mb(uint32_t limitMB) {
    typedef int (*vcam_memstatus_fn)(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
    const uint32_t kMemorystatusCmdSetJetsamTaskLimit = 6u;
    vcam_memstatus_fn fn = (vcam_memstatus_fn)dlsym(RTLD_DEFAULT, "memorystatus_control");
    if (fn) {
        (void)fn(kMemorystatusCmdSetJetsamTaskLimit, getpid(), limitMB, NULL, 0);
    }
}

static uint64_t vcamd_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000000000ULL) + (uint64_t)ts.tv_nsec;
}

static NSString *vcamd_run_directory(void) {
    NSString *execPath = NSBundle.mainBundle.executablePath ?: @"";
    NSRange usrRange = [execPath rangeOfString:@"/usr/libexec/"];
    if (usrRange.location != NSNotFound && usrRange.location > 0) {
        NSString *jbPrefix = [execPath substringToIndex:usrRange.location];
        return [jbPrefix stringByAppendingPathComponent:@"var/run/vcamd"];
    }
    return @"/var/jb/var/run/vcamd";
}

static vcam_shm_arena_t *vcamd_open_shm_arena(NSString *runDir) {
    NSString *shmPath = [runDir stringByAppendingPathComponent:@"frame.shm"];
    int fd = open(shmPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return NULL;
    fchmod(fd, 0644);
    if (ftruncate(fd, (off_t)sizeof(vcam_shm_arena_t)) != 0) {
        close(fd);
        return NULL;
    }

    void *ptr = mmap(NULL, sizeof(vcam_shm_arena_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) return NULL;

    vcam_shm_arena_t *arena = (vcam_shm_arena_t *)ptr;
    memset(arena, 0, offsetof(vcam_shm_arena_t, slots));
    for (uint32_t i = 0; i < VCAM_SHM_SLOTS; i++) {
        atomic_store_explicit(&arena->slots[i].seq, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&arena->active_slot, 0, memory_order_relaxed);
    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_IDLE, memory_order_relaxed);
    atomic_store_explicit(&arena->writer_heartbeat_ms, vcamd_monotonic_ns() / 1000000ULL, memory_order_release);
    arena->magic = VCAM_SHM_MAGIC;
    return arena;
}

static void vcamd_read_active_camera_size(int diagCapTok, int diagMsdTok, uint32_t *outW, uint32_t *outH) {
    uint64_t raw = 0;
    if (diagCapTok != NOTIFY_TOKEN_INVALID && notify_get_state(diagCapTok, &raw) == NOTIFY_STATUS_OK && raw != 0) {
        vcam_diag1_t d = vcam_unpack_diag1(raw);
        if (d.cam_width >= 16 && d.cam_height >= 16) {
            vcam_fit_shm_dims(d.cam_width, d.cam_height, outW, outH);
            return;
        }
    }
    if (diagMsdTok != NOTIFY_TOKEN_INVALID && notify_get_state(diagMsdTok, &raw) == NOTIFY_STATUS_OK && raw != 0) {
        vcam_diag1_t d = vcam_unpack_diag1(raw);
        if (d.cam_width >= 16 && d.cam_height >= 16) {
            vcam_fit_shm_dims(d.cam_width, d.cam_height, outW, outH);
            return;
        }
    }
}

static uint32_t vcamd_read_total_video_samples(int diag2CapTok, int diag2MsdTok) {
    uint32_t total = 0;
    uint64_t raw = 0;
    if (diag2CapTok != NOTIFY_TOKEN_INVALID && notify_get_state(diag2CapTok, &raw) == NOTIFY_STATUS_OK) {
        total += vcam_unpack_diag2(raw).video_samples;
    }
    if (diag2MsdTok != NOTIFY_TOKEN_INVALID && notify_get_state(diag2MsdTok, &raw) == NOTIFY_STATUS_OK) {
        total += vcam_unpack_diag2(raw).video_samples;
    }
    return total;
}

static void vcamd_publish_vcm_frame(vcam_shm_arena_t *arena,
                                    const uint8_t *vcmBytes,
                                    uint32_t frameIdx,
                                    uint32_t targetW,
                                    uint32_t targetH,
                                    int rotDeg,
                                    bool mirrorHoriz) {
    if (!arena || !vcmBytes) return;
    const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmBytes;
    if (frameIdx >= hdr->frame_count) frameIdx = 0;

    const uint64_t *ptsTable = (const uint64_t *)(const void *)(vcmBytes + hdr->pts_offset);
    const uint8_t *frameBase = vcmBytes + sizeof(vcam_vcm_header_t) +
                               (size_t)frameIdx * (size_t)hdr->frame_byte_size;
    size_t yBytes = (size_t)hdr->width * (size_t)hdr->height;
    const uint8_t *srcY  = frameBase;
    const uint8_t *srcUV = frameBase + yBytes;

    vcam_publish_nv12_transformed_to_shm(
        arena, srcY, (size_t)hdr->width, srcUV, (size_t)hdr->width,
        hdr->width, hdr->height, targetW, targetH,
        rotDeg, mirrorHoriz, ptsTable[frameIdx]
    );
}

int main(void) {
    @autoreleasepool {
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);

        vcamd_raise_jetsam_limit_mb(256u);

        NSString *runDir = vcamd_run_directory();
        [[NSFileManager defaultManager] createDirectoryAtPath:runDir
                                  withIntermediateDirectories:YES
                                                   attributes:@{NSFilePosixPermissions: @0755}
                                                        error:nil];
        chmod(runDir.fileSystemRepresentation, 0755);
        if (getuid() == 0) {
            (void)chown(runDir.fileSystemRepresentation, 501, 501);
            NSString *shmExisting = [runDir stringByAppendingPathComponent:@"frame.shm"];
            (void)chown(shmExisting.fileSystemRepresentation, 501, 501);
            (void)setgid(501);
            (void)setuid(501);
        }

        vcam_shm_arena_t *arena = vcamd_open_shm_arena(runDir);
        if (!arena) return 1;

        int ctrlTok = NOTIFY_TOKEN_INVALID;
        int reloadTok = NOTIFY_TOKEN_INVALID;
        int hbTok = NOTIFY_TOKEN_INVALID;
        int diagCapTok = NOTIFY_TOKEN_INVALID;
        int diagMsdTok = NOTIFY_TOKEN_INVALID;
        int diag2CapTok = NOTIFY_TOKEN_INVALID;
        int diag2MsdTok = NOTIFY_TOKEN_INVALID;

        notify_register_check(VCAM_NOTIFY_CONTROL, &ctrlTok);
        notify_register_check(VCAM_NOTIFY_RELOAD, &reloadTok);
        notify_register_check(VCAM_NOTIFY_DAEMON_HB, &hbTok);
        notify_register_check(VCAM_NOTIFY_DIAG1_CAP, &diagCapTok);
        notify_register_check(VCAM_NOTIFY_DIAG1_MSD, &diagMsdTok);
        notify_register_check(VCAM_NOTIFY_DIAG2_CAP, &diag2CapTok);
        notify_register_check(VCAM_NOTIFY_DIAG2_MSD, &diag2MsdTok);

        uint64_t bootNs = vcamd_monotonic_ns();
        uint64_t bootMs = bootNs / 1000000ULL;
        atomic_store_explicit(&arena->writer_heartbeat_ms, bootMs, memory_order_release);
        if (hbTok != NOTIFY_TOKEN_INVALID) notify_set_state(hbTok, bootMs);

        __block uint8_t *vcmMap = NULL;
        __block size_t vcmMapSize = 0;
        __block uint64_t mediaGen = 0;
        __block uint64_t lastPubGen = 0;
        __block uint32_t lastPubFrame = UINT32_MAX;
        __block uint32_t lastPubW = 0;
        __block uint32_t lastPubH = 0;
        __block int lastPubRot = -1;
        __block bool lastPubMirror = false;
        __block uint32_t targetW = 1080;
        __block uint32_t targetH = 1920;
        __block uint64_t clipStartNs = bootNs;
        __block uint64_t pausedElapsedNs = 0;
        __block uint32_t lastSeenCamSamples = 0;
        __block uint64_t lastCamActivityNs = bootNs;
        __block bool videoPausedForIdle = false;
        __block bool wasHalted = false;

        NSString *configPath = [runDir stringByAppendingPathComponent:@"active.plist"];

        void (^unloadVcm)(void) = ^{
            if (vcmMap) {
                munmap(vcmMap, vcmMapSize);
                vcmMap = NULL;
                vcmMapSize = 0;
            }
        };

        void (^reloadMedia)(void) = ^{
            unloadVcm();
            mediaGen++;
            lastPubFrame = UINT32_MAX;
            pausedElapsedNs = 0;
            clipStartNs = vcamd_monotonic_ns();

            uint64_t ctrlNow = 0;
            if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrlNow);
            bool mirrorNow = (ctrlNow & VCAM_CTRL_MIRROR_HORIZ) != 0;
            int rotNow = vcam_ctrl_rotation_deg(ctrlNow);
            vcamd_read_active_camera_size(diagCapTok, diagMsdTok, &targetW, &targetH);

            NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:configPath];
            NSString *mediaFile = [cfg[@"mediaFile"] isKindOfClass:[NSString class]] ? cfg[@"mediaFile"] : @"";
            NSString *mediaPath = @"";
            if (mediaFile.length > 0 &&
                [mediaFile rangeOfString:@"/"].location == NSNotFound &&
                [mediaFile rangeOfString:@".."].location == NSNotFound) {
                mediaPath = [runDir stringByAppendingPathComponent:mediaFile];
            }
            if (mediaPath.length == 0) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_NO_FILE, memory_order_release);
                return;
            }

            int fd = open(mediaPath.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
            if (fd < 0) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_NO_FILE, memory_order_release);
                return;
            }

            struct stat st;
            if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(vcam_vcm_header_t)) {
                close(fd);
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                return;
            }

            size_t fileSz = (size_t)st.st_size;
            void *mapped = mmap(NULL, fileSz, PROT_READ, MAP_SHARED, fd, 0);
            close(fd);
            if (mapped == MAP_FAILED) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                return;
            }

            if (!vcam_vcm_validate(mapped, fileSz)) {
                munmap(mapped, fileSz);
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                return;
            }

            vcmMap = (uint8_t *)mapped;
            vcmMapSize = fileSz;
            const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmMap;

            /* Prime frame 0 immediately so frame.shm is coherent before the first camera frame */
            vcamd_publish_vcm_frame(arena, vcmMap, 0u, targetW, targetH, rotNow, mirrorNow);
            lastPubGen = mediaGen;
            lastPubFrame = 0u;
            lastPubW = targetW;
            lastPubH = targetH;
            lastPubRot = rotNow;
            lastPubMirror = mirrorNow;

            uint32_t stVal = hdr->is_video ? VCAM_MEDIA_ACTIVE_VIDEO : VCAM_MEDIA_ACTIVE_IMAGE;
            atomic_store_explicit(&arena->media_state, stVal, memory_order_release);
        };

        reloadMedia();

        gTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(gTermSrc, ^{
            unloadVcm();
            atomic_store_explicit(&arena->writer_heartbeat_ms, 0, memory_order_release);
            munmap(arena, sizeof(vcam_shm_arena_t));
            _exit(0);
        });
        dispatch_resume(gTermSrc);

        /* 60 Hz zero-codec mmap VCM pump with automatic camera-idle power gating */
        gPumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(gPumpTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, 1 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gPumpTimer, ^{
            @autoreleasepool {
                uint64_t nowNs = vcamd_monotonic_ns();
                uint64_t nowMs = nowNs / 1000000ULL;
                atomic_store_explicit(&arena->writer_heartbeat_ms, nowMs, memory_order_release);
                if (hbTok != NOTIFY_TOKEN_INVALID) notify_set_state(hbTok, nowMs);

                int changed = 0;
                if (reloadTok != NOTIFY_TOKEN_INVALID && notify_check(reloadTok, &changed) == NOTIFY_STATUS_OK && changed) {
                    reloadMedia();
                }

                if (!vcmMap) return;

                uint64_t ctrl = 0;
                if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrl);
                if ((ctrl & VCAM_CTRL_ENABLED) == 0 || (ctrl & VCAM_CTRL_PAUSED) != 0) {
                    if (!wasHalted) {
                        pausedElapsedNs = (nowNs >= clipStartNs) ? (nowNs - clipStartNs) : 0ULL;
                        wasHalted = true;
                    }
                    return;
                }
                if (wasHalted) {
                    wasHalted = false;
                    clipStartNs = (nowNs >= pausedElapsedNs) ? (nowNs - pausedElapsedNs) : nowNs;
                }

                bool mirror = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
                int rotDeg = vcam_ctrl_rotation_deg(ctrl);
                vcamd_read_active_camera_size(diagCapTok, diagMsdTok, &targetW, &targetH);

                const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmMap;
                uint32_t frameIdx = 0u;

                if (hdr->frame_count > 1u) {
                    uint32_t camSamples = vcamd_read_total_video_samples(diag2CapTok, diag2MsdTok);
                    if (camSamples != lastSeenCamSamples) {
                        lastSeenCamSamples = camSamples;
                        lastCamActivityNs = nowNs;
                        if (videoPausedForIdle) {
                            videoPausedForIdle = false;
                            clipStartNs = (nowNs >= pausedElapsedNs) ? (nowNs - pausedElapsedNs) : nowNs;
                        }
                    } else if (lastPubFrame != UINT32_MAX &&
                               nowNs > lastCamActivityNs &&
                               (nowNs - lastCamActivityNs) > 2500000000ULL) {
                        if (!videoPausedForIdle) {
                            pausedElapsedNs = (nowNs >= clipStartNs) ? (nowNs - clipStartNs) : 0ULL;
                            videoPausedForIdle = true;
                        }
                        /* Still republish frame if user changed rotation/mirror/camera size while idle */
                        if (lastPubGen == mediaGen && lastPubW == targetW &&
                            lastPubH == targetH && lastPubRot == rotDeg && lastPubMirror == mirror) {
                            return;
                        }
                    }

                    uint64_t elapsedNs = (nowNs >= clipStartNs) ? (nowNs - clipStartNs) : 0ULL;
                    const uint64_t *ptsTable = (const uint64_t *)(const void *)(vcmMap + hdr->pts_offset);
                    frameIdx = vcam_vcm_select_frame(hdr, ptsTable, elapsedNs);
                }

                if (lastPubGen != mediaGen || lastPubFrame != frameIdx ||
                    lastPubW != targetW || lastPubH != targetH ||
                    lastPubRot != rotDeg || lastPubMirror != mirror) {
                    vcamd_publish_vcm_frame(arena, vcmMap, frameIdx, targetW, targetH, rotDeg, mirror);
                    lastPubGen = mediaGen;
                    lastPubFrame = frameIdx;
                    lastPubW = targetW;
                    lastPubH = targetH;
                    lastPubRot = rotDeg;
                    lastPubMirror = mirror;
                }
            }
        });
        dispatch_resume(gPumpTimer);
    }
    dispatch_main();
}
