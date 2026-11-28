#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <math.h>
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

static int vcamd_rotation_degrees_from_transform(CGAffineTransform t) {
    const double kPi = 3.14159265358979323846;
    double rad = atan2(t.b, t.a);
    int deg = (int)llround(rad * (180.0 / kPi));
    deg = ((deg % 360) + 360) % 360;
    if (deg >= 45 && deg < 135)  return 90;
    if (deg >= 135 && deg < 225) return 180;
    if (deg >= 225 && deg < 315) return 270;
    return 0;
}

/* Pure CPU ImageIO + CoreGraphics aspect-fill render -> C11 BGRA-to-NV12 shm publish.
 * Uses unlinked MAP_SHARED vnode backing for transient BGRA rasterization and releases
 * CGImageRef immediately so steady-state dirty RAM stays < 2 MB even under strict Jetsam caps. */
static bool vcamd_publish_image_file_to_shm(vcam_shm_arena_t *arena,
                                            NSString *runDir,
                                            NSString *imagePath,
                                            uint32_t targetW,
                                            uint32_t targetH,
                                            bool mirrorHoriz) {
    if (!arena || !runDir || imagePath.length == 0) return false;
    targetW = (targetW < 16 || targetW > VCAM_MAX_WIDTH)  ? 1080 : (targetW & ~1u);
    targetH = (targetH < 16 || targetH > VCAM_MAX_HEIGHT) ? 1920 : (targetH & ~1u);

    bool published = false;
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:imagePath];
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!src) return false;

        uint32_t maxDim = targetW > targetH ? targetW : targetH;
        NSDictionary *opts = @{
            (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDim)
        };
        CGImageRef cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        CFRelease(src);
        if (!cgImg) return false;

        size_t srcW = CGImageGetWidth(cgImg);
        size_t srcH = CGImageGetHeight(cgImg);
        if (srcW < 2 || srcH < 2) {
            CGImageRelease(cgImg);
            return false;
        }

        size_t stride = (size_t)targetW * 4u;
        size_t bufBytes = stride * (size_t)targetH;
        uint8_t *bgra = NULL;
        bool bgraMmap = false;

        NSString *scratchPath = [runDir stringByAppendingPathComponent:@".scratch_bgra.tmp"];
        int sfd = open(scratchPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (sfd >= 0) {
            (void)unlink(scratchPath.fileSystemRepresentation);
            if (ftruncate(sfd, (off_t)bufBytes) == 0) {
                void *m = mmap(NULL, bufBytes, PROT_READ | PROT_WRITE, MAP_SHARED, sfd, 0);
                if (m != MAP_FAILED) {
                    bgra = (uint8_t *)m;
                    bgraMmap = true;
                }
            }
            close(sfd);
        }
        if (!bgra) {
            bgra = (uint8_t *)calloc(targetH, stride);
        }

        if (bgra) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(
                bgra, targetW, targetH, 8, stride, cs,
                (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little
            );
            CGColorSpaceRelease(cs);

            if (ctx) {
                CGContextClearRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)targetW, (CGFloat)targetH));
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                if (mirrorHoriz) {
                    CGContextTranslateCTM(ctx, (CGFloat)targetW, 0.0);
                    CGContextScaleCTM(ctx, -1.0, 1.0);
                }
                CGFloat sx = (CGFloat)targetW / (CGFloat)srcW;
                CGFloat sy = (CGFloat)targetH / (CGFloat)srcH;
                CGFloat scale = MAX(sx, sy);
                CGFloat drawW = (CGFloat)srcW * scale;
                CGFloat drawH = (CGFloat)srcH * scale;
                CGFloat drawX = ((CGFloat)targetW - drawW) * 0.5;
                CGFloat drawY = ((CGFloat)targetH - drawH) * 0.5;
                CGContextDrawImage(ctx, CGRectMake(drawX, drawY, drawW, drawH), cgImg);
                CGContextRelease(ctx);

                vcam_publish_bgra_to_shm(arena, bgra, stride, targetW, targetH, 0ULL);
                published = true;
            }

            if (bgraMmap) {
                munmap(bgra, bufBytes);
            } else {
                free(bgra);
            }
        }
        CGImageRelease(cgImg);
    }
    return published;
}

static void vcamd_publish_video_sample_to_shm(vcam_shm_arena_t *arena,
                                              CMSampleBufferRef sample,
                                              uint32_t targetW,
                                              uint32_t targetH,
                                              int rotDeg,
                                              bool mirrorHoriz) {
    if (!arena || !sample) return;
    CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sample);
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    double ptsSec = CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) : 0.0;
    if (ib && CVPixelBufferGetPlaneCount(ib) >= 2 &&
        CVPixelBufferLockBaseAddress(ib, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        const uint8_t *srcY  = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(ib, 0);
        const uint8_t *srcUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(ib, 1);
        size_t strideY  = CVPixelBufferGetBytesPerRowOfPlane(ib, 0);
        size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(ib, 1);
        uint32_t srcW   = (uint32_t)CVPixelBufferGetWidth(ib);
        uint32_t srcH   = (uint32_t)CVPixelBufferGetHeight(ib);
        uint64_t ptsNs  = ptsSec > 0.0 ? (uint64_t)(ptsSec * 1e9) : 0ULL;

        vcam_publish_nv12_transformed_to_shm(
            arena, srcY, strideY, srcUV, strideUV,
            srcW, srcH, targetW, targetH, rotDeg, mirrorHoriz, ptsNs
        );
        CVPixelBufferUnlockBaseAddress(ib, kCVPixelBufferLock_ReadOnly);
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
    atomic_store_explicit(&arena->writer_heartbeat_ms, vcamd_monotonic_ms(), memory_order_release);
    arena->magic = VCAM_SHM_MAGIC;
    return arena;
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

        /* 1. Raise Jetsam cap to 256 MB, prepare runDir, drop to mobile (501) if started as root */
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

        /* Publish initial heartbeat immediately before entering timer loop */
        uint64_t bootMs = vcamd_monotonic_ms();
        atomic_store_explicit(&arena->writer_heartbeat_ms, bootMs, memory_order_release);
        if (hbTok != NOTIFY_TOKEN_INVALID) notify_set_state(hbTok, bootMs);

        __block AVURLAsset *videoAsset = nil;
        __block AVAssetTrack *videoTrack = nil;
        __block AVAssetReader *videoReader = nil;
        __block AVAssetReaderTrackOutput *videoOut = nil;
        __block CMSampleBufferRef stagedSample = NULL;
        __block NSString *staticImagePath = nil;
        __block int videoRotDeg = 0;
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
        __block bool wasHalted = false;

        NSString *configPath = [runDir stringByAppendingPathComponent:@"active.plist"];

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
            staticImagePath = nil;
            clipFirstPts = -1.0;
            videoPrimedFrame = false;
            mediaGen++;

            uint64_t ctrlNow = 0;
            if (ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(ctrlTok, &ctrlNow);
            bool mirrorNow = (ctrlNow & VCAM_CTRL_MIRROR_HORIZ) != 0;
            vcamd_read_active_camera_size(diagCapTok, diagMsdTok, &targetW, &targetH);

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
                    videoRotDeg = vcamd_rotation_degrees_from_transform(track.preferredTransform);
                    if (restartVideoReader()) {
                        CMSampleBufferRef first = [videoOut copyNextSampleBuffer];
                        if (first) {
                            vcamd_publish_video_sample_to_shm(arena, first, targetW, targetH, videoRotDeg, mirrorNow);
                            CFRelease(first);
                            videoPrimedFrame = true;
                            clipStartHost = vcamd_host_seconds();
                        }
                        atomic_store_explicit(&arena->media_state, VCAM_MEDIA_ACTIVE_VIDEO, memory_order_release);
                        return;
                    }
                    videoAsset = nil;
                    videoTrack = nil;
                }
                atomic_store_explicit(&arena->media_state, VCAM_MEDIA_DECODE_ERR, memory_order_release);
            } else {
                if (vcamd_publish_image_file_to_shm(arena, runDir, mediaPath, targetW, targetH, mirrorNow)) {
                    staticImagePath = mediaPath;
                    staticPublishedGen = mediaGen;
                    staticPublishedW = targetW;
                    staticPublishedH = targetH;
                    staticPublishedMirror = mirrorNow;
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
                    wasHalted = true;
                    return;
                }
                if (wasHalted) {
                    wasHalted = false;
                    clipStartHost = nowHost;
                    clipFirstPts = -1.0;
                }

                bool mirror = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
                vcamd_read_active_camera_size(diagCapTok, diagMsdTok, &targetW, &targetH);

                if (staticImagePath) {
                    if (staticPublishedGen != mediaGen || staticPublishedW != targetW ||
                        staticPublishedH != targetH || staticPublishedMirror != mirror) {
                        if (vcamd_publish_image_file_to_shm(arena, runDir, staticImagePath, targetW, targetH, mirror)) {
                            staticPublishedGen = mediaGen;
                            staticPublishedW = targetW;
                            staticPublishedH = targetH;
                            staticPublishedMirror = mirror;
                        }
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
                        vcamd_publish_video_sample_to_shm(arena, dueSample, targetW, targetH, videoRotDeg, mirror);
                        videoPrimedFrame = true;
                        CFRelease(dueSample);
                    }
                }
            }
        });
        dispatch_resume(gPumpTimer);
    }
    dispatch_main();
}
