#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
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

static double vcamd_host_seconds(void) {
    return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
}

static uint64_t vcamd_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000ULL) + ((uint64_t)ts.tv_nsec / 1000000ULL);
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
    [[NSFileManager defaultManager] createDirectoryAtPath:runDir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @0755}
                                                    error:nil];
    chmod(runDir.fileSystemRepresentation, 0755);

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
    atomic_store_explicit(&arena->writer_heartbeat_ms, vcamd_monotonic_ms(), memory_order_release);
    arena->magic = VCAM_SHM_MAGIC;
    return arena;
}

static void vcamd_publish_ciimage_to_shm(vcam_shm_arena_t *arena,
                                         CIContext *ciCtx,
                                         CIImage *srcImage,
                                         uint32_t targetW,
                                         uint32_t targetH,
                                         bool mirrorHoriz,
                                         uint64_t ptsNs) {
    if (!arena || !ciCtx || !srcImage) return;
    targetW = (targetW < 16 || targetW > VCAM_MAX_WIDTH)  ? 1080 : (targetW & ~1u);
    targetH = (targetH < 16 || targetH > VCAM_MAX_HEIGHT) ? 1920 : (targetH & ~1u);

    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    };
    CVPixelBufferRef nv12 = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, targetW, targetH,
                            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            (__bridge CFDictionaryRef)attrs, &nv12) != kCVReturnSuccess || !nv12) {
        return;
    }

    CGRect extent = srcImage.extent;
    if (extent.size.width > 1.0 && extent.size.height > 1.0) {
        CGFloat sx = (CGFloat)targetW / extent.size.width;
        CGFloat sy = (CGFloat)targetH / extent.size.height;
        CGFloat scale = MAX(sx, sy);
        CIImage *scaled = [srcImage imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
        CGFloat ox = (scaled.extent.size.width - (CGFloat)targetW) * 0.5 + scaled.extent.origin.x;
        CGFloat oy = (scaled.extent.size.height - (CGFloat)targetH) * 0.5 + scaled.extent.origin.y;
        CIImage *cropped = [[scaled imageByCroppingToRect:CGRectMake(ox, oy, targetW, targetH)]
            imageByApplyingTransform:CGAffineTransformMakeTranslation(-ox, -oy)];
        if (mirrorHoriz) {
            cropped = [[cropped imageByApplyingTransform:CGAffineTransformMakeScale(-1.0, 1.0)]
                imageByApplyingTransform:CGAffineTransformMakeTranslation((CGFloat)targetW, 0.0)];
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        [ciCtx render:cropped toCVPixelBuffer:nv12 bounds:CGRectMake(0, 0, targetW, targetH) colorSpace:cs];
        CGColorSpaceRelease(cs);
    }

    if (CVPixelBufferLockBaseAddress(nv12, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        uint32_t curSlot = atomic_load_explicit(&arena->active_slot, memory_order_relaxed);
        uint32_t nextIdx = (curSlot + 1u) % VCAM_SHM_SLOTS;
        vcam_shm_slot_t *slot = &arena->slots[nextIdx];

        uint64_t prevSeq = atomic_load_explicit(&slot->seq, memory_order_relaxed);
        uint64_t oddSeq = (prevSeq & ~1ULL) + 1ULL;
        atomic_store_explicit(&slot->seq, oddSeq, memory_order_release);

        slot->width     = targetW;
        slot->height    = targetH;
        slot->y_stride  = targetW;
        slot->uv_stride = targetW;
        slot->pts_ns    = ptsNs;

        const uint8_t *srcY  = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(nv12, 0);
        const uint8_t *srcUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(nv12, 1);
        size_t sStrideY  = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0);
        size_t sStrideUV = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1);

        for (uint32_t y = 0; y < targetH; y++) {
            memcpy(slot->y_plane + (size_t)y * targetW, srcY + (size_t)y * sStrideY, targetW);
        }
        for (uint32_t y = 0; y < targetH / 2u; y++) {
            memcpy(slot->uv_plane + (size_t)y * targetW, srcUV + (size_t)y * sStrideUV, targetW);
        }

        atomic_store_explicit(&slot->seq, oddSeq + 1ULL, memory_order_release);
        atomic_store_explicit(&arena->active_slot, nextIdx, memory_order_release);
        CVPixelBufferUnlockBaseAddress(nv12, kCVPixelBufferLock_ReadOnly);
    }
    CVPixelBufferRelease(nv12);
}

static void vcamd_read_active_camera_size(int diagCapTok, int diagMsdTok, uint32_t *outW, uint32_t *outH) {
    uint64_t raw = 0;
    if (diagCapTok != NOTIFY_TOKEN_INVALID && notify_get_state(diagCapTok, &raw) == NOTIFY_STATUS_OK && raw != 0) {
        vcam_diag1_t d = vcam_unpack_diag1(raw);
        if (d.cam_width >= 16 && d.cam_height >= 16) {
            *outW = d.cam_width;
            *outH = d.cam_height;
            return;
        }
    }
    if (diagMsdTok != NOTIFY_TOKEN_INVALID && notify_get_state(diagMsdTok, &raw) == NOTIFY_STATUS_OK && raw != 0) {
        vcam_diag1_t d = vcam_unpack_diag1(raw);
        if (d.cam_width >= 16 && d.cam_height >= 16) {
            *outW = d.cam_width;
            *outH = d.cam_height;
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

int main(void) {
    @autoreleasepool {
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);

        /* Raise default 6 MB LaunchDaemon Jetsam cap to 128 MB for 1080p AVAssetReader + CoreImage */
        vcamd_raise_jetsam_limit_mb(128u);

        NSString *runDir = vcamd_run_directory();
        vcam_shm_arena_t *arena = vcamd_open_shm_arena(runDir);
        if (!arena) return 1;

        /* Strictly CPU software renderer: headless iOS daemons crash in CI::GLContext/EAGL with GPU @NO */
        CIContext *ciCtx = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @YES,
            kCIContextCacheIntermediates: @NO
        }];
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

        __block AVURLAsset *videoAsset = nil;
        __block AVAssetTrack *videoTrack = nil;
        __block AVAssetReader *videoReader = nil;
        __block AVAssetReaderTrackOutput *videoOut = nil;
        __block CMSampleBufferRef stagedSample = NULL;
        __block CIImage *staticImage = nil;
        __block uint64_t mediaGen = 0;
        __block uint64_t staticPublishedGen = 0;
        __block uint32_t staticPublishedW = 0;
        __block uint32_t staticPublishedH = 0;
        __block bool staticPublishedMirror = false;
        __block double clipStartHost = 0.0;
        __block double clipFirstPts = -1.0;
        __block uint32_t targetW = 1080;
        __block uint32_t targetH = 1920;
        __block uint32_t lastSeenCamSamples = 0;
        __block double lastCamActivityHost = vcamd_host_seconds();
        __block bool videoPausedForIdle = false;
        __block bool videoPrimedFrame = false;

        NSString *configPath = [runDir stringByAppendingPathComponent:@"active.plist"];

        /* Fast loop restart: reuses open AVURLAsset & AVAssetTrack without re-parsing disk plist */
        BOOL (^restartVideoReader)(void) = ^BOOL(void) {
            if (stagedSample) { CFRelease(stagedSample); stagedSample = NULL; }
            if (videoReader) { [videoReader cancelReading]; videoReader = nil; }
            videoOut = nil;
            clipFirstPts = -1.0;
            if (!videoAsset || !videoTrack) return NO;

            NSError *readerErr = nil;
            AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:videoAsset error:&readerErr];
            if (!reader) {
                if (readerErr) NSLog(@"[vcamd] AVAssetReader restart error: %@", readerErr);
                return NO;
            }
            NSDictionary *pix = @{(NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
            AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:videoTrack outputSettings:pix];
            if (!out || ![reader canAddOutput:out]) return NO;
            out.alwaysCopiesSampleData = NO;
            [reader addOutput:out];
            if (![reader startReading]) return NO;

            videoReader = reader;
            videoOut = out;
            clipStartHost = vcamd_host_seconds();
            return YES;
        };

        void (^reloadMedia)(void) = ^{
            if (stagedSample) { CFRelease(stagedSample); stagedSample = NULL; }
            if (videoReader) { [videoReader cancelReading]; videoReader = nil; }
            videoOut = nil;
            videoTrack = nil;
            videoAsset = nil;
            staticImage = nil;
            clipFirstPts = -1.0;
            videoPrimedFrame = false;
            mediaGen++;

            NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:configPath];
            NSString *mediaFile = [cfg[@"mediaFile"] isKindOfClass:[NSString class]] ? cfg[@"mediaFile"] : @"";
            NSString *mediaPath = @"";
            if (mediaFile.length > 0 &&
                [mediaFile rangeOfString:@"/"].location == NSNotFound &&
                [mediaFile rangeOfString:@".."].location == NSNotFound) {
                mediaPath = [runDir stringByAppendingPathComponent:mediaFile];
            }
            if (mediaPath.length == 0 || ![[NSFileManager defaultManager] isReadableFileAtPath:mediaPath]) {
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_NO_FILE, memory_order_release);
                return;
            }

            atomic_store_explicit(&arena->media_state, VCAM_MEDIA_LOADING, memory_order_release);
            NSString *ext = mediaPath.pathExtension.lowercaseString;
            if ([@[@"mp4", @"mov", @"m4v"] containsObject:ext]) {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:mediaPath] options:nil];
                AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
                if (asset && track) {
                    videoAsset = asset;
                    videoTrack = track;
                    if (restartVideoReader()) {
                        atomic_store_explicit(&arena->media_state, VCAM_MEDIA_ACTIVE_VIDEO, memory_order_release);
                        return;
                    }
                    videoAsset = nil;
                    videoTrack = nil;
                }
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
            } else {
                CIImage *img = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:mediaPath]
                                                       options:@{kCIImageApplyOrientationProperty: @YES}];
                if (img) {
                    staticImage = img;
                    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_ACTIVE_IMAGE, memory_order_release);
                } else {
                    atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
                }
            }
        };

        reloadMedia();

        gTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(gTermSrc, ^{
            if (stagedSample) { CFRelease(stagedSample); stagedSample = NULL; }
            if (videoReader) { [videoReader cancelReading]; videoReader = nil; }
            atomic_store_explicit(&arena->writer_heartbeat_ms, 0, memory_order_release);
            munmap(arena, sizeof(vcam_shm_arena_t));
            _exit(0);
        });
        dispatch_resume(gTermSrc);

        /* 60 Hz monotonic PTS-paced pump with automatic camera-idle power gating */
        gPumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(gPumpTimer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, 1 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gPumpTimer, ^{
            @autoreleasepool {
                uint64_t nowMs = vcamd_monotonic_ms();
                double nowHost = vcamd_host_seconds();
                atomic_store_explicit(&arena->writer_heartbeat_ms, nowMs, memory_order_release);
                if (hbTok != NOTIFY_TOKEN_INVALID) notify_set_state(hbTok, nowMs);

                int changed = 0;
                if (reloadTok != NOTIFY_TOKEN_INVALID && notify_check(reloadTok, &changed) == NOTIFY_STATUS_OK && changed) {
                    reloadMedia();
                }

                uint64_t ctrl = 0;
                if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrl);
                if ((ctrl & VCAM_CTRL_ENABLED) == 0 || (ctrl & VCAM_CTRL_PAUSED) != 0) {
                    return;
                }

                bool mirror = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
                vcamd_read_active_camera_size(diagCapTok, diagMsdTok, &targetW, &targetH);

                if (staticImage) {
                    if (staticPublishedGen != mediaGen || staticPublishedW != targetW ||
                        staticPublishedH != targetH || staticPublishedMirror != mirror) {
                        vcamd_publish_ciimage_to_shm(arena, ciCtx, staticImage, targetW, targetH, mirror, 0);
                        staticPublishedGen = mediaGen;
                        staticPublishedW = targetW;
                        staticPublishedH = targetH;
                        staticPublishedMirror = mirror;
                    }
                    return;
                }

                uint32_t camSamples = vcamd_read_total_video_samples(diag2CapTok, diag2MsdTok);
                if (camSamples != lastSeenCamSamples) {
                    lastSeenCamSamples = camSamples;
                    lastCamActivityHost = nowHost;
                    if (videoPausedForIdle) {
                        videoPausedForIdle = false;
                        clipStartHost = nowHost;
                        clipFirstPts = -1.0;
                    }
                } else if (videoPrimedFrame && (nowHost - lastCamActivityHost) > 2.5) {
                    videoPausedForIdle = true;
                    return;
                }

                if (videoReader && videoOut) {
                    double elapsed = nowHost - clipStartHost;
                    CMSampleBufferRef dueSample = NULL;

                    for (int step = 0; step < 4; step++) {
                        if (!stagedSample) {
                            stagedSample = [videoOut copyNextSampleBuffer];
                            if (!stagedSample && videoReader.status == AVAssetReaderStatusCompleted && videoAsset && videoTrack) {
                                if (restartVideoReader()) {
                                    elapsed = 0.0;
                                    stagedSample = videoOut ? [videoOut copyNextSampleBuffer] : NULL;
                                }
                            }
                            if (!stagedSample) break;
                        }
                        CMTime pts = CMSampleBufferGetPresentationTimeStamp(stagedSample);
                        double ptsSec = CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) : 0.0;
                        if (clipFirstPts < 0.0) clipFirstPts = ptsSec;
                        double relPts = ptsSec - clipFirstPts;
                        if (relPts <= elapsed + 0.002) {
                            if (dueSample) CFRelease(dueSample);
                            dueSample = stagedSample;
                            stagedSample = NULL;
                        } else {
                            break;
                        }
                    }

                    if (dueSample) {
                        CVImageBufferRef ib = CMSampleBufferGetImageBuffer(dueSample);
                        CMTime pts = CMSampleBufferGetPresentationTimeStamp(dueSample);
                        double ptsSec = CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) : 0.0;
                        if (ib) {
                            CIImage *frameImg = [[CIImage imageWithCVPixelBuffer:ib]
                                imageByApplyingTransform:videoTrack.preferredTransform];
                            uint64_t ptsNs = ptsSec > 0.0 ? (uint64_t)(ptsSec * 1e9) : 0ULL;
                            vcamd_publish_ciimage_to_shm(arena, ciCtx, frameImg, targetW, targetH, mirror, ptsNs);
                            videoPrimedFrame = true;
                        }
                        CFRelease(dueSample);
                    }
                }
            }
        });
        dispatch_resume(gPumpTimer);
    }
    dispatch_main();
    return 0;
}
