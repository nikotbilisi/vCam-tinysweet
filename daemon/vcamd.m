#import <Foundation/Foundation.h>
#import <Accelerate/Accelerate.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <notify.h>
#import <pthread.h>
#import <signal.h>
#import <spawn.h>
#import <stdlib.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

#include "vcam_abi.h"

extern char **environ;

/* Retained for daemon lifetime so startup @autoreleasepool can drain before dispatch_main() */
static dispatch_source_t gTermSrc   = nil;
static dispatch_source_t gPumpTimer = nil;
static dispatch_queue_t  gStreamQ   = nil;

static pthread_mutex_t   gStreamLock    = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t  gStreamGen     = 0;
static _Atomic bool      gStreamHalted  = false;
static pid_t             gFfPid         = 0;
static uint8_t          *gLastRawFrame  = NULL;
static size_t            gLastRawBytes  = 0;
static uint32_t          gLastRawW      = 0;
static uint32_t          gLastRawH      = 0;
static bool              gLastRawValid  = false;
static int               gLastFfRot     = -1;
static bool              gLastFfMirror  = false;

static void vcamd_raise_jetsam_limit_pid_mb(pid_t pid, uint32_t limitMB) {
    typedef int (*vcam_memstatus_fn)(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
    const uint32_t kMemorystatusCmdSetJetsamTaskLimit = 6u;
    vcam_memstatus_fn fn = (vcam_memstatus_fn)dlsym(RTLD_DEFAULT, "memorystatus_control");
    if (fn && pid > 0) {
        (void)fn(kMemorystatusCmdSetJetsamTaskLimit, (int32_t)pid, limitMB, NULL, 0);
    }
}

static uint64_t vcamd_monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000000000ULL) + (uint64_t)ts.tv_nsec;
}

static NSString *vcamd_jb_root(void) {
    NSString *execPath = NSBundle.mainBundle.executablePath ?: @"";
    NSRange usrRange = [execPath rangeOfString:@"/usr/libexec/"];
    if (usrRange.location != NSNotFound && usrRange.location > 0) {
        return [execPath substringToIndex:usrRange.location];
    }
    return @"/var/jb";
}

static NSString *vcamd_run_directory(void) {
    return [vcamd_jb_root() stringByAppendingPathComponent:@"var/run/vcamd"];
}

static NSString *vcamd_find_ffmpeg(void) {
    NSString *jbRoot = vcamd_jb_root();
    NSArray<NSString *> *cands = @[
        [jbRoot stringByAppendingPathComponent:@"usr/bin/ffmpeg"],
        @"/var/jb/usr/bin/ffmpeg",
        @"/usr/bin/ffmpeg"
    ];
    for (NSString *c in cands) {
        if (access(c.fileSystemRepresentation, X_OK) == 0) return c;
    }
    return nil;
}

static bool vcamd_read_exact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = read(fd, p, rem);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        rem -= (size_t)n;
    }
    return true;
}

static void vcamd_stop_ffmpeg_stream(void) {
    atomic_fetch_add_explicit(&gStreamGen, 1ULL, memory_order_release);
    atomic_store_explicit(&gStreamHalted, false, memory_order_release);
    pthread_mutex_lock(&gStreamLock);
    pid_t pid = gFfPid;
    gFfPid = 0;
    gLastRawValid = false;
    pthread_mutex_unlock(&gStreamLock);
    if (pid > 0) {
        kill(pid, SIGKILL);
    }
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

static void vcamd_publish_nv12_native(vcam_shm_arena_t *arena,
                                      const uint8_t *nv12,
                                      uint32_t srcW,
                                      uint32_t srcH,
                                      int rotDeg,
                                      bool mirrorHoriz,
                                      uint64_t ptsNs) {
    if (!arena || !nv12 || srcW < 2u || srcH < 2u) return;
    srcW &= ~1u;
    srcH &= ~1u;
    int rot = ((rotDeg % 360) + 360) % 360;
    uint32_t dstW = (rot == 90 || rot == 270) ? srcH : srcW;
    uint32_t dstH = (rot == 90 || rot == 270) ? srcW : srcH;
    size_t yBytes = (size_t)srcW * (size_t)srcH;
    size_t uvBytes = (size_t)srcW * (size_t)(srcH / 2u);

    if (dstW > VCAM_MAX_WIDTH || dstH > VCAM_MAX_HEIGHT) {
        vcam_publish_nv12_transformed_to_shm(
            arena, nv12, (size_t)srcW, nv12 + yBytes, (size_t)srcW,
            srcW, srcH, dstW, dstH, rot, mirrorHoriz, ptsNs
        );
        return;
    }

    uint32_t curSlot = atomic_load_explicit(&arena->active_slot, memory_order_relaxed);
    uint32_t nextIdx = (curSlot + 1u) % VCAM_SHM_SLOTS;
    vcam_shm_slot_t *slot = &arena->slots[nextIdx];

    uint64_t prevSeq = atomic_load_explicit(&slot->seq, memory_order_relaxed);
    uint64_t oddSeq = (prevSeq & ~1ULL) + 1ULL;
    atomic_store_explicit(&slot->seq, oddSeq, memory_order_release);

    slot->width     = dstW;
    slot->height    = dstH;
    slot->y_stride  = dstW;
    slot->uv_stride = dstW;
    slot->pts_ns    = ptsNs;

    bool ok = true;
    vImage_Buffer srcY = {
        .data = (void *)(uintptr_t)nv12,
        .height = (vImagePixelCount)srcH,
        .width = (vImagePixelCount)srcW,
        .rowBytes = (size_t)srcW
    };
    vImage_Buffer srcUV = {
        .data = (void *)(uintptr_t)(nv12 + yBytes),
        .height = (vImagePixelCount)(srcH / 2u),
        .width = (vImagePixelCount)(srcW / 2u),
        .rowBytes = (size_t)srcW
    };
    vImage_Buffer dstY = {
        .data = slot->y_plane,
        .height = (vImagePixelCount)dstH,
        .width = (vImagePixelCount)dstW,
        .rowBytes = (size_t)dstW
    };
    vImage_Buffer dstUV = {
        .data = slot->uv_plane,
        .height = (vImagePixelCount)(dstH / 2u),
        .width = (vImagePixelCount)(dstW / 2u),
        .rowBytes = (size_t)dstW
    };

    if (rot == 0 && !mirrorHoriz) {
        memcpy(slot->y_plane, nv12, yBytes);
        memcpy(slot->uv_plane, nv12 + yBytes, uvBytes);
    } else if (rot == 0 && mirrorHoriz) {
        ok = (vImageHorizontalReflect_Planar8(&srcY, &dstY, kvImageNoFlags) == kvImageNoError &&
              vImageHorizontalReflect_Planar16U(&srcUV, &dstUV, kvImageNoFlags) == kvImageNoError);
    } else {
        uint8_t rotConst = (rot == 90) ? kRotate90DegreesClockwise
                         : (rot == 180) ? kRotate180DegreesClockwise
                         : kRotate270DegreesClockwise;
        ok = (vImageRotate90_Planar8(&srcY, &dstY, rotConst, 0x00, kvImageNoFlags) == kvImageNoError &&
              vImageRotate90_Planar16U(&srcUV, &dstUV, rotConst, 0x8080, kvImageNoFlags) == kvImageNoError);
        if (ok && mirrorHoriz) {
            ok = (vImageHorizontalReflect_Planar8(&dstY, &dstY, kvImageNoFlags) == kvImageNoError &&
                  vImageHorizontalReflect_Planar16U(&dstUV, &dstUV, kvImageNoFlags) == kvImageNoError);
        }
    }

    if (!ok) {
        ok = vcam_nv12_transform_to_planes(
            nv12, (size_t)srcW, nv12 + yBytes, (size_t)srcW,
            srcW, srcH, slot->y_plane, slot->uv_plane,
            dstW, dstH, rot, mirrorHoriz
        );
    }

    if (ok) {
        atomic_store_explicit(&slot->seq, oddSeq + 1ULL, memory_order_release);
        atomic_store_explicit(&arena->active_slot, nextIdx, memory_order_release);
    } else {
        atomic_store_explicit(&slot->seq, prevSeq, memory_order_release);
    }
}

static void vcamd_publish_vcm_frame(vcam_shm_arena_t *arena,
                                    const uint8_t *vcmBytes,
                                    uint32_t frameIdx,
                                    int rotDeg,
                                    bool mirrorHoriz) {
    if (!arena || !vcmBytes) return;
    const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmBytes;
    if (frameIdx >= hdr->frame_count) frameIdx = 0;

    const uint64_t *ptsTable = (const uint64_t *)(const void *)(vcmBytes + hdr->pts_offset);
    const uint8_t *frameBase = vcmBytes + sizeof(vcam_vcm_header_t) +
                               (size_t)frameIdx * (size_t)hdr->frame_byte_size;
    vcamd_publish_nv12_native(arena, frameBase, hdr->width, hdr->height, rotDeg, mirrorHoriz, ptsTable[frameIdx]);

    /* Asynchronously prefetch the next VCM frame from NVMe so 30fps playback has zero page-fault stalls */
    if (hdr->frame_count > 1u) {
        uint32_t nextIdx = (frameIdx + 1u) % hdr->frame_count;
        const uint8_t *nextBase = vcmBytes + sizeof(vcam_vcm_header_t) +
                                  (size_t)nextIdx * (size_t)hdr->frame_byte_size;
        uintptr_t pAddr = (uintptr_t)nextBase & ~(uintptr_t)16383u;
        size_t pLen = (size_t)((uintptr_t)nextBase - pAddr) + (size_t)hdr->frame_byte_size;
        (void)madvise((void *)pAddr, pLen, MADV_WILLNEED);
    }
}

static void vcamd_launch_ffmpeg_stream(vcam_shm_arena_t *arena,
                                       int ctrlTok,
                                       NSString *ffmpegBin,
                                       NSString *videoPath,
                                       uint32_t reqW,
                                       uint32_t reqH,
                                       double reqFps) {
    uint32_t outW = 0, outH = 0;
    vcam_fit_shm_dims(reqW, reqH, &outW, &outH);
    if (!(reqFps >= 1.0 && reqFps <= 120.0)) reqFps = 30.0;
    uint64_t framePeriodNs = (uint64_t)(1000000000.0 / reqFps);
    if (framePeriodNs < 8000000ULL) framePeriodNs = 8000000ULL;
    uint64_t myGen = atomic_fetch_add_explicit(&gStreamGen, 1ULL, memory_order_acq_rel) + 1ULL;

    /* Support both physical jbroot path and RootHide vroot-relative path automatically */
    NSString *jbRoot = vcamd_jb_root();
    NSString *vrootInput = videoPath;
    if ([jbRoot containsString:@".jbroot-"]) {
        if ([videoPath hasPrefix:jbRoot]) {
            vrootInput = [videoPath substringFromIndex:jbRoot.length];
        } else if (![videoPath hasPrefix:@"/rootfs/"]) {
            vrootInput = [@"/rootfs" stringByAppendingString:videoPath];
        }
    }
    NSString *ffLogPath = [[videoPath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"ffmpeg.log"];

    dispatch_async(gStreamQ, ^{
        @autoreleasepool {
            size_t frameBytes = (size_t)outW * (size_t)outH + (size_t)outW * (size_t)(outH / 2u);
            uint8_t *readBuf = (uint8_t *)malloc(frameBytes);
            if (!readBuf) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                return;
            }

            pthread_mutex_lock(&gStreamLock);
            if (gLastRawBytes < frameBytes) {
                uint8_t *nb = (uint8_t *)realloc(gLastRawFrame, frameBytes);
                if (nb) {
                    gLastRawFrame = nb;
                    gLastRawBytes = frameBytes;
                }
            }
            gLastRawW = outW;
            gLastRawH = outH;
            gLastRawValid = false;
            gLastFfRot = -1;
            pthread_mutex_unlock(&gStreamLock);

            bool tryAltPath = false;
            while (atomic_load_explicit(&gStreamGen, memory_order_acquire) == myGen) {
                NSString *curInput = tryAltPath ? vrootInput : videoPath;
                int pfd[2];
                if (pipe(pfd) != 0) break;

                posix_spawn_file_actions_t actions;
                posix_spawn_file_actions_init(&actions);
                posix_spawn_file_actions_adddup2(&actions, pfd[1], STDOUT_FILENO);
                posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, ffLogPath.fileSystemRepresentation,
                                                 O_WRONLY | O_CREAT | O_TRUNC, 0644);
                posix_spawn_file_actions_addclose(&actions, pfd[0]);
                posix_spawn_file_actions_addclose(&actions, pfd[1]);

                /* Pipe backpressure + daemon monotonic pacing replaces -re/SIGSTOP:
                 * 0% idle CPU, exact native FPS cadence, zero burst on camera resume. */
                NSString *vfStr = [NSString stringWithFormat:@"scale=%u:%u:flags=fast_bilinear:out_range=full", outW, outH];
                char *argv[] = {
                    (char *)ffmpegBin.fileSystemRepresentation,
                    (char *)"-nostdin",
                    (char *)"-v", (char *)"error",
                    (char *)"-threads", (char *)"4",
                    (char *)"-stream_loop", (char *)"-1",
                    (char *)"-i", (char *)curInput.fileSystemRepresentation,
                    (char *)"-an", (char *)"-sn", (char *)"-dn",
                    (char *)"-vf", (char *)vfStr.UTF8String,
                    (char *)"-f", (char *)"rawvideo",
                    (char *)"-pix_fmt", (char *)"nv12",
                    (char *)"-",
                    NULL
                };

                pid_t pid = 0;
                int rc = posix_spawn(&pid, ffmpegBin.fileSystemRepresentation, &actions, NULL, argv, environ);
                posix_spawn_file_actions_destroy(&actions);
                close(pfd[1]);
                if (rc != 0) {
                    close(pfd[0]);
                    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                    break;
                }

                /* Raise child ffmpeg Jetsam cap to 256 MB so 1080p/2.5K decoding never OOMs */
                vcamd_raise_jetsam_limit_pid_mb(pid, 256u);

                pthread_mutex_lock(&gStreamLock);
                gFfPid = pid;
                pthread_mutex_unlock(&gStreamLock);

                uint64_t framesRead = 0;
                uint64_t nextDueNs = 0;
                while (atomic_load_explicit(&gStreamGen, memory_order_acquire) == myGen) {
                    /* Once frame 0 is published, sleep cleanly while halted; ffmpeg blocks in pipe write at 0% CPU */
                    if (framesRead > 0 && atomic_load_explicit(&gStreamHalted, memory_order_acquire)) {
                        while (atomic_load_explicit(&gStreamGen, memory_order_acquire) == myGen &&
                               atomic_load_explicit(&gStreamHalted, memory_order_acquire)) {
                            usleep(15000);
                        }
                        if (atomic_load_explicit(&gStreamGen, memory_order_acquire) != myGen) break;
                        nextDueNs = vcamd_monotonic_ns();
                    }

                    if (!vcamd_read_exact(pfd[0], readBuf, frameBytes)) break;
                    if (atomic_load_explicit(&gStreamGen, memory_order_acquire) != myGen) break;

                    if (framesRead > 0) {
                        uint64_t nowNs = vcamd_monotonic_ns();
                        while (nextDueNs > nowNs &&
                               atomic_load_explicit(&gStreamGen, memory_order_acquire) == myGen &&
                               !atomic_load_explicit(&gStreamHalted, memory_order_acquire)) {
                            uint64_t waitNs = nextDueNs - nowNs;
                            if (waitNs > 10000000ULL) waitNs = 10000000ULL;
                            struct timespec ts;
                            ts.tv_sec = (time_t)(waitNs / 1000000000ULL);
                            ts.tv_nsec = (long)(waitNs % 1000000000ULL);
                            nanosleep(&ts, NULL);
                            nowNs = vcamd_monotonic_ns();
                        }
                        if (atomic_load_explicit(&gStreamGen, memory_order_acquire) != myGen) break;
                        if (nowNs > nextDueNs + framePeriodNs * 2ULL) {
                            nextDueNs = nowNs;
                        }
                        nextDueNs += framePeriodNs;
                    } else {
                        nextDueNs = vcamd_monotonic_ns() + framePeriodNs;
                    }

                    uint64_t ctrl = 0;
                    if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrl);
                    int rotDeg = vcam_ctrl_rotation_deg(ctrl);
                    bool mirror = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;

                    pthread_mutex_lock(&gStreamLock);
                    if (gLastRawFrame && gLastRawBytes >= frameBytes) {
                        memcpy(gLastRawFrame, readBuf, frameBytes);
                        gLastRawValid = true;
                        gLastFfRot = rotDeg;
                        gLastFfMirror = mirror;
                    }
                    pthread_mutex_unlock(&gStreamLock);

                    vcamd_publish_nv12_native(arena, readBuf, outW, outH, rotDeg, mirror, vcamd_monotonic_ns());
                    if (framesRead == 0) {
                        atomic_store_explicit(&arena->media_state, VCAM_MEDIA_ACTIVE_VIDEO, memory_order_release);
                    }
                    framesRead++;
                }

                close(pfd[0]);
                kill(pid, SIGKILL);
                int status = 0;
                (void)waitpid(pid, &status, 0);

                pthread_mutex_lock(&gStreamLock);
                if (gFfPid == pid) {
                    gFfPid = 0;
                }
                pthread_mutex_unlock(&gStreamLock);

                if (atomic_load_explicit(&gStreamGen, memory_order_acquire) != myGen) break;
                if (framesRead == 0) {
                    if (!tryAltPath && ![vrootInput isEqualToString:videoPath]) {
                        tryAltPath = true;
                        continue;
                    }
                    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                    break;
                }
                usleep(200000);
            }

            free(readBuf);
        }
    });
}

int main(void) {
    @autoreleasepool {
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        signal(SIGPIPE, SIG_IGN);

        vcamd_raise_jetsam_limit_pid_mb(getpid(), 256u);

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

        gStreamQ = dispatch_queue_create("com.tinysweet.vcamd.stream", DISPATCH_QUEUE_SERIAL);

        int ctrlTok = NOTIFY_TOKEN_INVALID;
        int reloadTok = NOTIFY_TOKEN_INVALID;
        int hbTok = NOTIFY_TOKEN_INVALID;
        int diag2CapTok = NOTIFY_TOKEN_INVALID;
        int diag2MsdTok = NOTIFY_TOKEN_INVALID;

        notify_register_check(VCAM_NOTIFY_CONTROL, &ctrlTok);
        notify_register_check(VCAM_NOTIFY_RELOAD, &reloadTok);
        notify_register_check(VCAM_NOTIFY_DAEMON_HB, &hbTok);
        notify_register_check(VCAM_NOTIFY_DIAG2_CAP, &diag2CapTok);
        notify_register_check(VCAM_NOTIFY_DIAG2_MSD, &diag2MsdTok);

        uint64_t bootNs = vcamd_monotonic_ns();
        uint64_t bootMs = bootNs / 1000000ULL;
        atomic_store_explicit(&arena->writer_heartbeat_ms, bootMs, memory_order_release);
        if (hbTok != NOTIFY_TOKEN_INVALID) notify_set_state(hbTok, bootMs);

        __block uint8_t *vcmMap = NULL;
        __block size_t vcmMapSize = 0;
        __block bool isLiveStream = false;
        __block uint64_t mediaGen = 0;
        __block uint64_t lastPubGen = 0;
        __block uint32_t lastPubFrame = UINT32_MAX;
        __block int lastPubRot = -1;
        __block bool lastPubMirror = false;
        __block uint64_t clipStartNs = bootNs;
        __block uint64_t pausedElapsedNs = 0;
        __block uint32_t lastSeenCamSamples = 0;
        __block uint64_t lastCamActivityNs = bootNs;
        __block bool videoPausedForIdle = false;
        __block bool wasHalted = false;

        NSString *configPath = [runDir stringByAppendingPathComponent:@"active.plist"];

        void (^unloadAll)(void) = ^{
            vcamd_stop_ffmpeg_stream();
            isLiveStream = false;
            if (vcmMap) {
                munmap(vcmMap, vcmMapSize);
                vcmMap = NULL;
                vcmMapSize = 0;
            }
        };

        void (^reloadMedia)(void) = ^{
            unloadAll();
            mediaGen++;
            lastPubFrame = UINT32_MAX;
            pausedElapsedNs = 0;
            clipStartNs = vcamd_monotonic_ns();
            lastCamActivityNs = clipStartNs;
            videoPausedForIdle = false;

            uint64_t ctrlNow = 0;
            if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrlNow);
            bool mirrorNow = (ctrlNow & VCAM_CTRL_MIRROR_HORIZ) != 0;
            int rotNow = vcam_ctrl_rotation_deg(ctrlNow);

            NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:configPath];
            NSString *mediaFile = [cfg[@"mediaFile"] isKindOfClass:[NSString class]] ? cfg[@"mediaFile"] : @"";
            NSString *modeStr = [cfg[@"mode"] isKindOfClass:[NSString class]] ? cfg[@"mode"] : @"vcm";
            NSString *mediaPath = @"";
            if (mediaFile.length > 0 &&
                [mediaFile rangeOfString:@"/"].location == NSNotFound &&
                [mediaFile rangeOfString:@".."].location == NSNotFound) {
                mediaPath = [runDir stringByAppendingPathComponent:mediaFile];
            }
            if (mediaPath.length == 0 || access(mediaPath.fileSystemRepresentation, R_OK) != 0) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_NO_FILE, memory_order_release);
                return;
            }

            if ([modeStr isEqualToString:@"ffmpeg"]) {
                NSString *ffmpegBin = vcamd_find_ffmpeg();
                uint32_t reqW = [cfg[@"width"] respondsToSelector:@selector(unsignedIntValue)] ? [cfg[@"width"] unsignedIntValue] : 1080u;
                uint32_t reqH = [cfg[@"height"] respondsToSelector:@selector(unsignedIntValue)] ? [cfg[@"height"] unsignedIntValue] : 1920u;
                double reqFps = [cfg[@"fps"] respondsToSelector:@selector(doubleValue)] ? [cfg[@"fps"] doubleValue] : 30.0;
                if (!ffmpegBin) {
                    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                    return;
                }
                isLiveStream = true;
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_LOADING, memory_order_release);
                vcamd_launch_ffmpeg_stream(arena, ctrlTok, ffmpegBin, mediaPath, reqW, reqH, reqFps);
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

            (void)madvise(mapped, fileSz, MADV_SEQUENTIAL);
            vcmMap = (uint8_t *)mapped;
            vcmMapSize = fileSz;
            const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmMap;

            vcamd_publish_vcm_frame(arena, vcmMap, 0u, rotNow, mirrorNow);
            lastPubGen = mediaGen;
            lastPubFrame = 0u;
            lastPubRot = rotNow;
            lastPubMirror = mirrorNow;

            uint32_t stVal = hdr->is_video ? VCAM_MEDIA_ACTIVE_VIDEO : VCAM_MEDIA_ACTIVE_IMAGE;
            atomic_store_explicit(&arena->media_state, stVal, memory_order_release);
        };

        reloadMedia();

        gTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(gTermSrc, ^{
            unloadAll();
            atomic_store_explicit(&arena->writer_heartbeat_ms, 0, memory_order_release);
            munmap(arena, sizeof(vcam_shm_arena_t));
            _exit(0);
        });
        dispatch_resume(gTermSrc);

        /* 120 Hz low-jitter heartbeat + control/idle supervisor + zero-judder VCM pump */
        gPumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(gPumpTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 120, 200 * NSEC_PER_USEC);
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

                uint64_t ctrl = 0;
                if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrl);
                bool enabled = (ctrl & VCAM_CTRL_ENABLED) != 0;
                bool paused  = (ctrl & VCAM_CTRL_PAUSED) != 0;
                bool mirror  = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
                int rotDeg   = vcam_ctrl_rotation_deg(ctrl);

                uint32_t camSamples = vcamd_read_total_video_samples(diag2CapTok, diag2MsdTok);
                if (camSamples != lastSeenCamSamples) {
                    lastSeenCamSamples = camSamples;
                    lastCamActivityNs = nowNs;
                    if (videoPausedForIdle) {
                        videoPausedForIdle = false;
                        clipStartNs = (nowNs >= pausedElapsedNs) ? (nowNs - pausedElapsedNs) : nowNs;
                    }
                } else if (nowNs > lastCamActivityNs && (nowNs - lastCamActivityNs) > 3000000000ULL) {
                    if (!videoPausedForIdle) {
                        pausedElapsedNs = (nowNs >= clipStartNs) ? (nowNs - clipStartNs) : 0ULL;
                        videoPausedForIdle = true;
                    }
                }

                if (isLiveStream) {
                    bool haltStream = (!enabled || paused || videoPausedForIdle);
                    atomic_store_explicit(&gStreamHalted, haltStream, memory_order_release);

                    /* If user rotates/mirrors while paused or idle, immediately refresh last frame */
                    pthread_mutex_lock(&gStreamLock);
                    if (gLastRawValid && gLastRawFrame &&
                        (gLastFfRot != rotDeg || gLastFfMirror != mirror)) {
                        vcamd_publish_nv12_native(arena, gLastRawFrame, gLastRawW, gLastRawH, rotDeg, mirror, nowNs);
                        gLastFfRot = rotDeg;
                        gLastFfMirror = mirror;
                    }
                    pthread_mutex_unlock(&gStreamLock);
                    return;
                }

                if (!vcmMap) return;

                if (!enabled || paused) {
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

                const vcam_vcm_header_t *hdr = (const vcam_vcm_header_t *)(const void *)vcmMap;
                uint32_t frameIdx = 0u;
                if (hdr->frame_count > 1u) {
                    if (videoPausedForIdle && lastPubGen == mediaGen &&
                        lastPubRot == rotDeg && lastPubMirror == mirror) {
                        return;
                    }
                    uint64_t elapsedNs = (nowNs >= clipStartNs) ? (nowNs - clipStartNs) : 0ULL;
                    const uint64_t *ptsTable = (const uint64_t *)(const void *)(vcmMap + hdr->pts_offset);
                    frameIdx = vcam_vcm_select_frame(hdr, ptsTable, elapsedNs + 4000000ULL);
                }

                if (lastPubGen != mediaGen || lastPubFrame != frameIdx ||
                    lastPubRot != rotDeg || lastPubMirror != mirror) {
                    vcamd_publish_vcm_frame(arena, vcmMap, frameIdx, rotDeg, mirror);
                    lastPubGen = mediaGen;
                    lastPubFrame = frameIdx;
                    lastPubRot = rotDeg;
                    lastPubMirror = mirror;
                }
            }
        });
        dispatch_resume(gPumpTimer);
    }
    dispatch_main();
}
