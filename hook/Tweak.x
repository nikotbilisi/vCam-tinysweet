#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <notify.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

#include "vcam_abi.h"

/* Per-thread TLS re-entrancy guard (zero cross-thread frame drops or data races) */
static _Thread_local int gInCameraHook = 0;

static void vcam_guard_pop(const int *active) {
    if (active && *active) {
        gInCameraHook = 0;
    }
}

static uint64_t vcam_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000ULL) + ((uint64_t)ts.tv_nsec / 1000000ULL);
}

static int gCtrlToken  = NOTIFY_TOKEN_INVALID;
static int gDiag1Token = NOTIFY_TOKEN_INVALID;
static int gDiag2Token = NOTIFY_TOKEN_INVALID;

static _Atomic uint32_t gAllSamples     = 0;
static _Atomic uint32_t gVideoSamples   = 0;
static _Atomic uint32_t gRenderedOK     = 0;
static _Atomic uint32_t gRenderErrors   = 0;
static _Atomic uint8_t  gHookState      = VCAM_HOOK_SEARCHING;
static _Atomic uint8_t  gHookAttempts   = 0;
static _Atomic uint8_t  gLastErrno      = 0;
static _Atomic uint16_t gCamWidth       = 0;
static _Atomic uint16_t gCamHeight      = 0;
static _Atomic bool     gLastEnabled    = false;
static _Atomic bool     gLastFresh      = false;
static _Atomic uint8_t  gLastMediaState = VCAM_MEDIA_IDLE;
static _Atomic bool     gShmMappedFlag  = false;

/* Protected by gShmRwLock: concurrent readers share rdlock; rare remap takes wrlock */
static pthread_rwlock_t        gShmRwLock      = PTHREAD_RWLOCK_INITIALIZER;
static const vcam_shm_arena_t *gShmArena       = NULL;
static dev_t                   gShmDev         = 0;
static ino_t                   gShmIno         = 0;
static _Atomic uint64_t        gNextRemapTryMs = 0;

static void vcam_init_tokens_once(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"cameracaptured";
        BOOL isMsd = [proc isEqualToString:@"mediaserverd"];
        const char *d1 = isMsd ? VCAM_NOTIFY_DIAG1_MSD : VCAM_NOTIFY_DIAG1_CAP;
        const char *d2 = isMsd ? VCAM_NOTIFY_DIAG2_MSD : VCAM_NOTIFY_DIAG2_CAP;
        notify_register_check(VCAM_NOTIFY_CONTROL, &gCtrlToken);
        notify_register_check(d1, &gDiag1Token);
        notify_register_check(d2, &gDiag2Token);
    });
}

static NSString *vcam_resolve_shm_path(void) {
    Dl_info info;
    if (dladdr((const void *)&vcam_init_tokens_once, &info) && info.dli_fname) {
        NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
        NSArray<NSString *> *parts = dylibPath.pathComponents;
        NSString *accum = @"";
        for (NSString *comp in parts) {
            accum = accum.length ? [accum stringByAppendingPathComponent:comp] : comp;
            if ([comp hasPrefix:@".jbroot-"]) {
                return [accum stringByAppendingPathComponent:@"var/run/vcamd/frame.shm"];
            }
        }
        NSRange libRange = [dylibPath rangeOfString:@"/Library/"];
        if (libRange.location != NSNotFound && libRange.location > 1) {
            NSString *prefix = [dylibPath substringToIndex:libRange.location];
            return [prefix stringByAppendingPathComponent:@"var/run/vcamd/frame.shm"];
        }
    }
    return @"/var/jb/var/run/vcamd/frame.shm";
}

/* Safely map (or remap after reinstall/new inode) frame.shm under exclusive wrlock */
static void vcam_try_remap_shm_wrlock(bool forceCheckInode) {
    uint64_t nowMs = vcam_monotonic_ms();
    if (nowMs < atomic_load_explicit(&gNextRemapTryMs, memory_order_relaxed)) return;
    if (pthread_rwlock_wrlock(&gShmRwLock) != 0) return;

    if (gShmArena != NULL && !forceCheckInode) {
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }
    if (nowMs < atomic_load_explicit(&gNextRemapTryMs, memory_order_relaxed)) {
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }
    atomic_store_explicit(&gNextRemapTryMs, nowMs + 2000ULL, memory_order_relaxed);

    NSString *shmPath = vcam_resolve_shm_path();
    const char *cpath = shmPath.fileSystemRepresentation;
    struct stat diskSt;
    if (stat(cpath, &diskSt) != 0) {
        atomic_store_explicit(&gLastErrno, (uint8_t)(errno & 0xFF), memory_order_relaxed);
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }
    if (gShmArena != NULL && diskSt.st_ino == gShmIno && diskSt.st_dev == gShmDev) {
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }

    int fd = open(cpath, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        atomic_store_explicit(&gLastErrno, (uint8_t)(errno & 0xFF), memory_order_relaxed);
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }

    struct stat fdSt;
    if (fstat(fd, &fdSt) != 0 || fdSt.st_size < (off_t)sizeof(vcam_shm_arena_t)) {
        close(fd);
        atomic_store_explicit(&gLastErrno, (uint8_t)EAGAIN, memory_order_relaxed);
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }

    void *mapped = mmap(NULL, sizeof(vcam_shm_arena_t), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) {
        atomic_store_explicit(&gLastErrno, (uint8_t)(errno & 0xFF), memory_order_relaxed);
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }

    const vcam_shm_arena_t *candidate = (const vcam_shm_arena_t *)mapped;
    if (candidate->magic != VCAM_SHM_MAGIC) {
        munmap(mapped, sizeof(vcam_shm_arena_t));
        pthread_rwlock_unlock(&gShmRwLock);
        return;
    }

    if (gShmArena != NULL) {
        munmap((void *)(uintptr_t)gShmArena, sizeof(vcam_shm_arena_t));
    }
    gShmArena = candidate;
    gShmDev = fdSt.st_dev;
    gShmIno = fdSt.st_ino;
    atomic_store_explicit(&gLastErrno, 0, memory_order_relaxed);
    atomic_store_explicit(&gShmMappedFlag, true, memory_order_relaxed);
    pthread_rwlock_unlock(&gShmRwLock);
}

static void vcam_flush_telemetry(void) {
    if (gDiag1Token != NOTIFY_TOKEN_INVALID) {
        vcam_diag1_t d1 = {
            .hook_state  = atomic_load_explicit(&gHookState, memory_order_relaxed),
            .attempts    = atomic_load_explicit(&gHookAttempts, memory_order_relaxed),
            .enabled     = atomic_load_explicit(&gLastEnabled, memory_order_relaxed),
            .shm_mapped  = atomic_load_explicit(&gShmMappedFlag, memory_order_relaxed),
            .frame_fresh = atomic_load_explicit(&gLastFresh, memory_order_relaxed),
            .last_errno  = atomic_load_explicit(&gLastErrno, memory_order_relaxed),
            .media_state = atomic_load_explicit(&gLastMediaState, memory_order_relaxed),
            .cam_width   = atomic_load_explicit(&gCamWidth, memory_order_relaxed),
            .cam_height  = atomic_load_explicit(&gCamHeight, memory_order_relaxed),
        };
        notify_set_state(gDiag1Token, vcam_pack_diag1(&d1));
    }
    if (gDiag2Token != NOTIFY_TOKEN_INVALID) {
        vcam_diag2_t d2 = {
            .all_samples   = atomic_load_explicit(&gAllSamples, memory_order_relaxed),
            .video_samples = atomic_load_explicit(&gVideoSamples, memory_order_relaxed),
            .rendered_ok   = atomic_load_explicit(&gRenderedOK, memory_order_relaxed),
            .render_errors = (uint8_t)atomic_load_explicit(&gRenderErrors, memory_order_relaxed),
        };
        notify_set_state(gDiag2Token, vcam_pack_diag2(&d2));
    }
}

static void vcam_process_sample_buffer(id outputNode, CMSampleBufferRef sampleBuffer) {
    /* Scope-bound TLS guard: always clears gInCameraHook on return or Obj-C exception */
    int reentrancyGuard __attribute__((cleanup(vcam_guard_pop))) = 1;
    (void)reentrancyGuard;
    gInCameraHook = 1;

    uint32_t mediaType = ((uint32_t (*)(id, SEL))objc_msgSend)(
        outputNode, sel_registerName("mediaType")
    );
    uint32_t total = atomic_fetch_add_explicit(&gAllSamples, 1, memory_order_relaxed) + 1;
    if (mediaType != kCMMediaType_Video) {
        if ((total & 63u) == 0) vcam_flush_telemetry();
        return;
    }

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer || CVPixelBufferGetPlaneCount(pixelBuffer) < 2) {
        return;
    }

    OSType pxFmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    bool is8BitNV12 = (pxFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                       pxFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    bool is10BitP010 = (pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                        pxFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    if (!is8BitNV12 && !is10BitP010) {
        return;
    }

    size_t dstW = CVPixelBufferGetWidth(pixelBuffer);
    size_t dstH = CVPixelBufferGetHeight(pixelBuffer);
    atomic_store_explicit(&gCamWidth, (uint16_t)(dstW > 16383 ? 16383 : dstW), memory_order_relaxed);
    atomic_store_explicit(&gCamHeight, (uint16_t)(dstH > 16383 ? 16383 : dstH), memory_order_relaxed);
    uint32_t vidCount = atomic_fetch_add_explicit(&gVideoSamples, 1, memory_order_relaxed) + 1;

    uint64_t ctrl = 0;
    if (gCtrlToken != NOTIFY_TOKEN_INVALID) {
        notify_get_state(gCtrlToken, &ctrl);
    }
    bool enabled = (ctrl & VCAM_CTRL_ENABLED) != 0;
    bool fresh = false;
    uint8_t mstate = VCAM_MEDIA_DISABLED;

    if (enabled) {
        bool needRemap = false;
        if (pthread_rwlock_rdlock(&gShmRwLock) == 0) {
            if (gShmArena == NULL) {
                needRemap = true;
            } else {
                uint64_t hbMs = atomic_load_explicit(&gShmArena->writer_heartbeat_ms, memory_order_relaxed);
                uint64_t nowMs = vcam_monotonic_ms();
                fresh = vcam_heartbeat_is_fresh(hbMs, nowMs, 3000ULL);
                mstate = (uint8_t)atomic_load_explicit(&gShmArena->media_state, memory_order_relaxed);
                if (!fresh) {
                    needRemap = true;
                } else if (CVPixelBufferLockBaseAddress(pixelBuffer, 0) == kCVReturnSuccess) {
                    uint8_t *dstY  = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
                    uint8_t *dstUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
                    size_t strideY  = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
                    size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);

                    bool fitLetterbox = (ctrl & VCAM_CTRL_FIT_LETTERBOX) != 0;
                    bool copied = false;
                    for (int attempt = 0; attempt < 3 && !copied; attempt++) {
                        copied = is8BitNV12
                            ? vcam_shm_copy_nv12_to_planes_ex(gShmArena, dstY, strideY, dstUV, strideUV, dstW, dstH, fitLetterbox)
                            : vcam_shm_copy_nv12_to_p010_planes_ex(gShmArena, dstY, strideY, dstUV, strideUV, dstW, dstH, fitLetterbox);
                    }
                    if (copied) {
                        atomic_fetch_add_explicit(&gRenderedOK, 1, memory_order_relaxed);
                    } else {
                        atomic_fetch_add_explicit(&gRenderErrors, 1, memory_order_relaxed);
                    }
                    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
                }
            }
            pthread_rwlock_unlock(&gShmRwLock);
        }

        if (needRemap) {
            vcam_try_remap_shm_wrlock(true);
        }
    }

    atomic_store_explicit(&gLastEnabled, enabled, memory_order_relaxed);
    atomic_store_explicit(&gLastFresh, fresh, memory_order_relaxed);
    atomic_store_explicit(&gLastMediaState, mstate, memory_order_relaxed);

    if (vidCount == 1 || (vidCount & 31u) == 0) {
        vcam_flush_telemetry();
    }
}

%group CameraPipeline

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (sampleBuffer && !gInCameraHook) {
        vcam_process_sample_buffer(self, sampleBuffer);
    }
    %orig(sampleBuffer);
}

%end

%end

static void vcam_try_install_hook(int attempt) {
    atomic_store_explicit(&gHookAttempts, (uint8_t)(attempt > 63 ? 63 : attempt), memory_order_relaxed);
    Class cls = objc_getClass("BWNodeOutput");
    if (!cls) {
        if (attempt >= 20) {
            atomic_store_explicit(&gHookState, VCAM_HOOK_CLASS_MISSING, memory_order_relaxed);
            vcam_flush_telemetry();
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            vcam_try_install_hook(attempt + 1);
        });
        return;
    }

    if (!class_getInstanceMethod(cls, sel_registerName("emitSampleBuffer:"))) {
        atomic_store_explicit(&gHookState, VCAM_HOOK_SEL_MISSING, memory_order_relaxed);
        vcam_flush_telemetry();
        return;
    }

    %init(CameraPipeline);
    atomic_store_explicit(&gHookState, VCAM_HOOK_INSTALLED, memory_order_relaxed);
    vcam_flush_telemetry();
}

%ctor {
    @autoreleasepool {
        vcam_init_tokens_once();
        vcam_flush_telemetry();
        vcam_try_install_hook(1);
    }
}
