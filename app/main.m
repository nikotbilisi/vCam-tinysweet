#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <notify.h>
#import <signal.h>
#import <spawn.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

#include "vcam_abi.h"

extern char **environ;

static uint64_t vcam_app_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000ULL) + ((uint64_t)ts.tv_nsec / 1000000ULL);
}

/* Dynamic jbroot resolution without libroothide: walk 2 parents up from Applications/VCam.app */
static NSString *vcam_app_jb_root(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *jbRoot = [[bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    if (jbRoot.length > 1) {
        NSString *daemonBin = [jbRoot stringByAppendingPathComponent:@"usr/libexec/vcamd"];
        NSString *runCand = [jbRoot stringByAppendingPathComponent:@"var/run/vcamd"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:daemonBin] ||
            [[NSFileManager defaultManager] fileExistsAtPath:runCand]) {
            return jbRoot;
        }
    }
    return @"/var/jb";
}

static NSString *vcam_app_run_dir(void) {
    return [vcam_app_jb_root() stringByAppendingPathComponent:@"var/run/vcamd"];
}

static NSString *vcam_find_ffmpeg_path(void) {
    NSString *jbRoot = vcam_app_jb_root();
    NSArray<NSString *> *candidates = @[
        [jbRoot stringByAppendingPathComponent:@"usr/bin/ffmpeg"],
        @"/var/jb/usr/bin/ffmpeg",
        @"/usr/bin/ffmpeg"
    ];
    for (NSString *cand in candidates) {
        /* Use stat() instead of access(..., X_OK): iOS App Sandbox blocks process-exec X_OK checks */
        struct stat st;
        if (stat(cand.fileSystemRepresentation, &st) == 0 &&
            S_ISREG(st.st_mode) &&
            (st.st_mode & 0111) != 0) {
            return cand;
        }
    }
    return nil;
}

static NSString *vcam_hook_state_label(uint8_t state) {
    switch (state) {
        case VCAM_HOOK_SEARCHING:     return @"searching";
        case VCAM_HOOK_INSTALLED:     return @"installed";
        case VCAM_HOOK_CLASS_MISSING: return @"class-missing";
        case VCAM_HOOK_SEL_MISSING:   return @"sel-missing";
        case VCAM_HOOK_FAILED:        return @"failed";
        default:                      return @"unknown";
    }
}

static NSString *vcam_media_state_label(uint8_t state) {
    switch (state) {
        case VCAM_MEDIA_DISABLED:     return @"disabled";
        case VCAM_MEDIA_NO_FILE:      return @"no-file";
        case VCAM_MEDIA_LOADING:      return @"loading";
        case VCAM_MEDIA_ACTIVE_IMAGE: return @"photo-active";
        case VCAM_MEDIA_ACTIVE_VIDEO: return @"video-active";
        case VCAM_MEDIA_DECODE_ERR:   return @"decode-error";
        default:                      return @"idle";
    }
}

static NSString *vcam_describe_error(NSError *err) {
    if (!err) return @"unknown";
    NSError *under = err.userInfo[NSUnderlyingErrorKey];
    if ([under isKindOfClass:[NSError class]]) {
        return [NSString stringWithFormat:@"%@(%ld): %@ [%@:%ld]",
                err.domain, (long)err.code, err.localizedDescription ?: @"",
                under.domain, (long)under.code];
    }
    return [NSString stringWithFormat:@"%@(%ld): %@",
            err.domain, (long)err.code, err.localizedDescription ?: @""];
}

static int vcam_rotation_deg_from_transform(CGAffineTransform t) {
    const double kPi = 3.14159265358979323846;
    double rad = atan2(t.b, t.a);
    int deg = (int)llround(rad * (180.0 / kPi));
    deg = ((deg % 360) + 360) % 360;
    if (deg >= 45 && deg < 135)  return 90;
    if (deg >= 135 && deg < 225) return 180;
    if (deg >= 225 && deg < 315) return 270;
    return 0;
}

static bool vcam_write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = write(fd, p, rem);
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

static bool vcam_read_exact(int fd, void *buf, size_t len) {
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

static void vcam_fit_even_box(uint32_t srcW, uint32_t srcH, uint32_t maxSide, uint32_t *outW, uint32_t *outH) {
    if (srcW < 2u || srcH < 2u) {
        *outW = 720u;
        *outH = 1280u;
        return;
    }
    uint32_t w = srcW;
    uint32_t h = srcH;
    if (w > maxSide || h > maxSide) {
        if (w >= h) {
            h = (uint32_t)(((uint64_t)h * (uint64_t)maxSide) / (uint64_t)w);
            w = maxSide;
        } else {
            w = (uint32_t)(((uint64_t)w * (uint64_t)maxSide) / (uint64_t)h);
            h = maxSide;
        }
    }
    w &= ~1u;
    h &= ~1u;
    if (w < 16u) w = 16u;
    if (h < 16u) h = 16u;
    if (w > VCAM_MAX_WIDTH)  w = VCAM_MAX_WIDTH;
    if (h > VCAM_MAX_HEIGHT) h = VCAM_MAX_HEIGHT;
    *outW = w;
    *outH = h;
}

static bool vcam_bgra_has_nonzero(const uint8_t *bgra, size_t stride, uint32_t w, uint32_t h) {
    uint32_t stepY = h > 32u ? (h / 32u) : 1u;
    uint32_t stepX = w > 32u ? (w / 32u) : 1u;
    for (uint32_t y = 0; y < h; y += stepY) {
        const uint8_t *row = bgra + (size_t)y * stride;
        for (uint32_t x = 0; x < w; x += stepX) {
            if ((row[x * 4u + 0u] | row[x * 4u + 1u] | row[x * 4u + 2u]) != 0) {
                return true;
            }
        }
    }
    return false;
}

static bool vcam_render_cgimage_to_nv12(CGImageRef cgImg,
                                        uint32_t outW,
                                        uint32_t outH,
                                        uint8_t *nv12Out,
                                        bool *outNonZero) {
    if (!cgImg || !nv12Out || outW < 2u || outH < 2u) return false;
    size_t stride = (size_t)outW * 4u;
    uint8_t *bgra = (uint8_t *)calloc(outH, stride);
    if (!bgra) return false;

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        bgra, outW, outH, 8, stride, cs,
        (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(bgra);
        return false;
    }

    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)outW, (CGFloat)outH), cgImg);
    CGContextRelease(ctx);

    if (outNonZero) *outNonZero = vcam_bgra_has_nonzero(bgra, stride, outW, outH);
    vcam_bgra_to_nv12_planes(bgra, stride, outW, outH, nv12Out, nv12Out + (size_t)outW * (size_t)outH);
    free(bgra);
    return true;
}

static UIImage *vcam_make_preview_from_nv12(const uint8_t *nv12, uint32_t w, uint32_t h) {
    if (!nv12 || w < 2u || h < 2u) return nil;
    uint32_t pw = 0, ph = 0;
    vcam_fit_even_box(w, h, 480u, &pw, &ph);
    size_t stride = (size_t)pw * 4u;
    uint8_t *bgra = (uint8_t *)calloc(ph, stride);
    if (!bgra) return nil;

    const uint8_t *yPlane = nv12;
    const uint8_t *uvPlane = nv12 + (size_t)w * (size_t)h;
    for (uint32_t py = 0; py < ph; py++) {
        uint32_t sy = (uint32_t)(((uint64_t)py * h) / ph);
        uint8_t *drow = bgra + (size_t)py * stride;
        const uint8_t *yrow = yPlane + (size_t)sy * w;
        const uint8_t *uvrow = uvPlane + (size_t)(sy / 2u) * w;
        for (uint32_t px = 0; px < pw; px++) {
            uint32_t sx = (uint32_t)(((uint64_t)px * w) / pw);
            int yv = (int)yrow[sx];
            int cb = (int)uvrow[sx & ~1u] - 128;
            int cr = (int)uvrow[(sx & ~1u) + 1u] - 128;
            int r = yv + ((359 * cr) >> 8);
            int g = yv - ((88 * cb + 183 * cr) >> 8);
            int b = yv + ((454 * cb) >> 8);
            drow[px * 4u + 0u] = vcam_clamp_u8(b);
            drow[px * 4u + 1u] = vcam_clamp_u8(g);
            drow[px * 4u + 2u] = vcam_clamp_u8(r);
            drow[px * 4u + 3u] = 255u;
        }
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        bgra, pw, ph, 8, stride, cs,
        (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little
    );
    CGColorSpaceRelease(cs);
    UIImage *result = nil;
    if (ctx) {
        CGImageRef cg = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        if (cg) {
            result = [UIImage imageWithCGImage:cg];
            CGImageRelease(cg);
        }
    }
    free(bgra);
    return result;
}

static BOOL vcam_finalize_vcm_and_config(NSString *runDir,
                                         NSString *tmpVcmPath,
                                         NSString *summary,
                                         UIImage *previewImg,
                                         NSError **outErr) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *finalVcmPath = [runDir stringByAppendingPathComponent:@"selected.vcm"];
    chmod(tmpVcmPath.fileSystemRepresentation, 0644);

    if (rename(tmpVcmPath.fileSystemRepresentation, finalVcmPath.fileSystemRepresentation) != 0) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to atomically install selected.vcm"
            }];
        }
        return NO;
    }

    for (NSString *entry in ([fm contentsOfDirectoryAtPath:runDir error:nil] ?: @[])) {
        if ([entry hasPrefix:@"selected."] && ![entry isEqualToString:@"selected.vcm"]) {
            [fm removeItemAtPath:[runDir stringByAppendingPathComponent:entry] error:nil];
        }
    }

    NSString *previewPath = [runDir stringByAppendingPathComponent:@"preview.jpg"];
    if (previewImg) {
        NSData *jpg = UIImageJPEGRepresentation(previewImg, 0.85);
        if (jpg && [jpg writeToFile:previewPath atomically:YES]) {
            chmod(previewPath.fileSystemRepresentation, 0644);
        }
    } else {
        [fm removeItemAtPath:previewPath error:nil];
    }

    NSString *cfgPath = [runDir stringByAppendingPathComponent:@"active.plist"];
    NSDictionary *cfg = @{
        @"mediaFile": @"selected.vcm",
        @"mode": @"vcm",
        @"summary": summary ?: @"selected.vcm"
    };
    if (![cfg writeToFile:cfgPath atomically:YES]) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:2 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to write active.plist"
            }];
        }
        return NO;
    }
    chmod(cfgPath.fileSystemRepresentation, 0644);
    return YES;
}

/* Must be invoked after normalizing UIImage orientation to 8-bit sRGB on the main thread */
static BOOL vcam_write_vcm_from_normalized_cgimage(CGImageRef cgImg,
                                                   uint32_t outW,
                                                   uint32_t outH,
                                                   NSString *runDir,
                                                   NSString **outSummary,
                                                   UIImage **outPreview,
                                                   NSError **outErr) {
    size_t frameBytes = (size_t)outW * (size_t)outH + (size_t)outW * (size_t)(outH / 2u);
    uint8_t *nv12 = (uint8_t *)malloc(frameBytes);
    if (!cgImg || !nv12) {
        free(nv12);
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:11 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to allocate NV12 buffer for photo."
            }];
        }
        return NO;
    }

    bool nonZero = false;
    bool ok = vcam_render_cgimage_to_nv12(cgImg, outW, outH, nv12, &nonZero);
    if (!ok || !nonZero) {
        free(nv12);
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:12 userInfo:@{
                NSLocalizedDescriptionKey: @"Photo decoded to an empty/black buffer."
            }];
        }
        return NO;
    }

    NSString *tmpPath = [runDir stringByAppendingPathComponent:@".selected.vcm.tmp"];
    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        free(nv12);
        if (outErr) {
            *outErr = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
                NSLocalizedDescriptionKey: @"Cannot open temporary VCM output file."
            }];
        }
        return NO;
    }

    uint64_t rawEnd = (uint64_t)sizeof(vcam_vcm_header_t) + (uint64_t)frameBytes;
    uint64_t ptsOffset = (rawEnd + 7ULL) & ~7ULL;
    size_t padBytes = (size_t)(ptsOffset - rawEnd);
    uint8_t zeros[8] = {0};
    uint64_t pts0 = 0ULL;

    vcam_vcm_header_t hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = VCAM_VCM_MAGIC;
    hdr.width = outW;
    hdr.height = outH;
    hdr.frame_count = 1u;
    hdr.is_video = 0u;
    hdr.duration_ns = 0ULL;
    hdr.frame_byte_size = (uint64_t)frameBytes;
    hdr.pts_offset = ptsOffset;

    BOOL writeOK = vcam_write_all(fd, &hdr, sizeof(hdr)) &&
                   vcam_write_all(fd, nv12, frameBytes) &&
                   (padBytes == 0 || vcam_write_all(fd, zeros, padBytes)) &&
                   vcam_write_all(fd, &pts0, sizeof(pts0));
    close(fd);

    UIImage *preview = writeOK ? vcam_make_preview_from_nv12(nv12, outW, outH) : nil;
    free(nv12);
    if (!writeOK) {
        unlink(tmpPath.fileSystemRepresentation);
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:13 userInfo:@{
                NSLocalizedDescriptionKey: @"Disk write failed while saving photo."
            }];
        }
        return NO;
    }

    NSString *summary = [NSString stringWithFormat:@"Photo (%ux%u NV12)", outW, outH];
    if (!vcam_finalize_vcm_and_config(runDir, tmpPath, summary, preview, outErr)) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    if (outSummary) *outSummary = summary;
    if (outPreview) *outPreview = preview;
    return YES;
}

/* Pure CPU NEON fallback via RootHide/Procursus ffmpeg if native Apple decoders fail */
static uint32_t vcam_decode_video_with_ffmpeg(NSString *ffmpegBin,
                                              NSString *videoPath,
                                              int outFd,
                                              uint32_t outW,
                                              uint32_t outH,
                                              double targetFps,
                                              uint32_t maxFrames,
                                              uint8_t *nv12Frame,
                                              size_t frameBytes,
                                              uint64_t *ptsTable,
                                              uint64_t *outLastPtsNs,
                                              UIImage **outPreview,
                                              void (^progressBlock)(NSString *status)) {
    if (!ffmpegBin || !videoPath || outFd < 0) return 0u;

    /* RootHide Procursus binaries run in vroot: real rootfs paths require /rootfs prefix */
    NSString *jbRoot = vcam_app_jb_root();
    NSString *ffInputPath = videoPath;
    if ([jbRoot containsString:@".jbroot-"]) {
        if ([videoPath hasPrefix:jbRoot]) {
            ffInputPath = [videoPath substringFromIndex:jbRoot.length];
        } else if (![videoPath hasPrefix:@"/rootfs/"]) {
            ffInputPath = [@"/rootfs" stringByAppendingString:videoPath];
        }
    }

    int pfd[2];
    if (pipe(pfd) != 0) return 0u;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&actions, pfd[0]);
    posix_spawn_file_actions_addclose(&actions, pfd[1]);

    NSString *vfStr = [NSString stringWithFormat:@"fps=%.2f,scale=%u:%u:flags=bilinear", targetFps, outW, outH];
    NSString *vframesStr = [NSString stringWithFormat:@"%u", maxFrames];
    char *argv[] = {
        (char *)ffmpegBin.fileSystemRepresentation,
        (char *)"-nostdin",
        (char *)"-v", (char *)"error",
        (char *)"-i", (char *)ffInputPath.fileSystemRepresentation,
        (char *)"-vf", (char *)vfStr.UTF8String,
        (char *)"-frames:v", (char *)vframesStr.UTF8String,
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
        return 0u;
    }

    uint32_t written = 0u;
    uint64_t stepNs = (uint64_t)(1e9 / fmax(targetFps, 1.0));
    while (written < maxFrames) {
        if (!vcam_read_exact(pfd[0], nv12Frame, frameBytes)) break;
        if (!vcam_write_all(outFd, nv12Frame, frameBytes)) break;
        uint64_t pns = (uint64_t)written * stepNs;
        ptsTable[written] = pns;
        if (outLastPtsNs) *outLastPtsNs = pns;
        if (outPreview && !(*outPreview)) {
            *outPreview = vcam_make_preview_from_nv12(nv12Frame, outW, outH);
        }
        written++;
        if (progressBlock && (written == 1u || (written % 15u) == 0u)) {
            progressBlock([NSString stringWithFormat:@"FFmpeg decode: %u frames...", written]);
        }
    }

    close(pfd[0]);
    if (written >= maxFrames) {
        kill(pid, SIGTERM);
    }
    int status = 0;
    (void)waitpid(pid, &status, 0);
    return written;
}

/* Fast original-resolution live video import when ffmpeg is installed (zero downscale, zero wait) */
static BOOL vcam_install_original_video_for_ffmpeg(NSString *tempVideoPath,
                                                   NSString *runDir,
                                                   NSString *ffmpegBin,
                                                   NSString **outSummary,
                                                   UIImage **outPreview,
                                                   NSError **outErr) {
    NSURL *srcURL = [NSURL fileURLWithPath:tempVideoPath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:srcURL options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!asset || !track) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:30 userInfo:@{
                NSLocalizedDescriptionKey: @"No video track found in selected file."
            }];
        }
        return NO;
    }

    int rotDeg = vcam_rotation_deg_from_transform(track.preferredTransform);
    CGSize natSize = track.naturalSize;
    uint32_t rawW = (uint32_t)llround(fabs(natSize.width));
    uint32_t rawH = (uint32_t)llround(fabs(natSize.height));
    uint32_t dispW = (rotDeg == 90 || rotDeg == 270) ? rawH : rawW;
    uint32_t dispH = (rotDeg == 90 || rotDeg == 270) ? rawW : rawH;
    uint32_t outW = 0, outH = 0;
    vcam_fit_even_box(dispW, dispH, VCAM_MAX_WIDTH, &outW, &outH);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *ext = tempVideoPath.pathExtension.lowercaseString;
    if (ext.length == 0) ext = @"mov";
    NSString *fileName = [NSString stringWithFormat:@"selected.%@", ext];
    NSString *destPath = [runDir stringByAppendingPathComponent:fileName];
    NSString *tmpDest = [runDir stringByAppendingPathComponent:@".selected_video.tmp"];
    [fm removeItemAtPath:tmpDest error:nil];

    NSError *cpErr = nil;
    if (![fm copyItemAtPath:tempVideoPath toPath:tmpDest error:&cpErr]) {
        if (outErr) *outErr = cpErr;
        return NO;
    }
    chmod(tmpDest.fileSystemRepresentation, 0644);
    if (rename(tmpDest.fileSystemRepresentation, destPath.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:tmpDest error:nil];
        if (outErr) {
            *outErr = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to atomically install original video."
            }];
        }
        return NO;
    }

    for (NSString *entry in ([fm contentsOfDirectoryAtPath:runDir error:nil] ?: @[])) {
        if ([entry hasPrefix:@"selected."] && ![entry isEqualToString:fileName]) {
            [fm removeItemAtPath:[runDir stringByAppendingPathComponent:entry] error:nil];
        }
    }

    /* Extract 1 preview frame (native ImgGen first, 1-frame ffmpeg fallback) */
    UIImage *preview = nil;
    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    gen.appliesPreferredTrackTransform = YES;
    gen.maximumSize = CGSizeMake(480.0, 480.0);
    CGImageRef cg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
    if (cg) {
        preview = [UIImage imageWithCGImage:cg];
        CGImageRelease(cg);
    }
    if (!preview && ffmpegBin) {
        uint32_t pw = 0, ph = 0;
        vcam_fit_even_box(outW, outH, 480u, &pw, &ph);
        size_t fbytes = (size_t)pw * (size_t)ph + (size_t)pw * (size_t)(ph / 2u);
        uint8_t *buf = (uint8_t *)malloc(fbytes);
        uint64_t pts0 = 0;
        int nullFd = open("/dev/null", O_WRONLY);
        if (buf && nullFd >= 0) {
            (void)vcam_decode_video_with_ffmpeg(ffmpegBin, destPath, nullFd, pw, ph, 1.0, 1u,
                                                buf, fbytes, &pts0, NULL, &preview, nil);
        }
        if (nullFd >= 0) close(nullFd);
        free(buf);
    }

    NSString *previewPath = [runDir stringByAppendingPathComponent:@"preview.jpg"];
    if (preview) {
        NSData *jpg = UIImageJPEGRepresentation(preview, 0.85);
        if (jpg && [jpg writeToFile:previewPath atomically:YES]) {
            chmod(previewPath.fileSystemRepresentation, 0644);
        }
    }

    double nativeFps = (track.nominalFrameRate >= 1.0f && track.nominalFrameRate <= 120.0f)
        ? (double)track.nominalFrameRate
        : 30.0;
    NSString *summary = [NSString stringWithFormat:@"Video Original (%ux%u @ %.0ffps · live stream)",
                         outW, outH, nativeFps];
    NSString *cfgPath = [runDir stringByAppendingPathComponent:@"active.plist"];
    NSDictionary *cfg = @{
        @"mediaFile": fileName,
        @"mode": @"ffmpeg",
        @"width": @(outW),
        @"height": @(outH),
        @"fps": @(nativeFps),
        @"summary": summary
    };
    if (![cfg writeToFile:cfgPath atomically:YES]) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:31 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to write active.plist"
            }];
        }
        return NO;
    }
    chmod(cfgPath.fileSystemRepresentation, 0644);
    if (outSummary) *outSummary = summary;
    if (outPreview) *outPreview = preview;
    return YES;
}

static BOOL vcam_write_vcm_from_video(NSURL *videoURL,
                                      NSString *runDir,
                                      void (^progressBlock)(NSString *status),
                                      NSString **outSummary,
                                      UIImage **outPreview,
                                      NSError **outErr) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!asset || !track) {
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:20 userInfo:@{
                NSLocalizedDescriptionKey: @"No video track found in selected file."
            }];
        }
        return NO;
    }

    int rotDeg = vcam_rotation_deg_from_transform(track.preferredTransform);
    CGSize natSize = track.naturalSize;
    uint32_t rawW = (uint32_t)llround(fabs(natSize.width));
    uint32_t rawH = (uint32_t)llround(fabs(natSize.height));
    uint32_t dispW = (rotDeg == 90 || rotDeg == 270) ? rawH : rawW;
    uint32_t dispH = (rotDeg == 90 || rotDeg == 270) ? rawW : rawH;
    double durSec = CMTimeGetSeconds(asset.duration);
    if (!(durSec > 0.0) || isnan(durSec) || isinf(durSec)) durSec = 5.0;

    /* VCM is lazily mmap'd by vcamd (clean file pages, not anonymous RAM): allow up to 1.5 GB
     * so 10-16s Full HD 1080x1920 @ 30fps stays 100% original resolution & FPS even without ffmpeg. */
    const uint64_t kMaxBytes = 1536ULL * 1024ULL * 1024ULL;
    const uint32_t kMaxFrames = 1200u;
    const uint32_t candSides[9] = { 1920u, 1920u, 1440u, 1440u, 1280u, 1280u, 1080u, 960u, 720u };
    const double   candFps[9]   = {  30.0,  24.0,  30.0,  24.0,  30.0,  24.0,  24.0, 24.0, 20.0 };

    double srcNominalFps = track.nominalFrameRate > 1.0f ? (double)track.nominalFrameRate : 30.0;
    uint32_t outW = 720u, outH = 1280u;
    double targetFps = 20.0;
    for (int i = 0; i < 9; i++) {
        uint32_t cw = 0, ch = 0;
        vcam_fit_even_box(dispW, dispH, candSides[i], &cw, &ch);
        double effFps = fmin(srcNominalFps, candFps[i]);
        if (effFps < 1.0) effFps = 24.0;
        uint64_t fbytes = (uint64_t)cw * (uint64_t)ch + (uint64_t)cw * (uint64_t)(ch / 2u);
        uint32_t estFrames = (uint32_t)ceil(durSec * effFps);
        if (estFrames < 1u) estFrames = 1u;
        outW = cw;
        outH = ch;
        targetFps = candFps[i];
        if (estFrames <= kMaxFrames && (uint64_t)estFrames * fbytes <= kMaxBytes) {
            break;
        }
    }
    bool downsampleFps = (srcNominalFps > targetFps + 2.5);

    size_t frameBytes = (size_t)outW * (size_t)outH + (size_t)outW * (size_t)(outH / 2u);
    uint32_t maxFramesBySize = (uint32_t)(kMaxBytes / (uint64_t)frameBytes);
    uint32_t maxFrames = maxFramesBySize < kMaxFrames ? maxFramesBySize : kMaxFrames;
    if (maxFrames < 1u) maxFrames = 1u;
    double minStepSec = 1.0 / targetFps;

    uint8_t *nv12Frame = (uint8_t *)malloc(frameBytes);
    uint64_t *ptsTable = (uint64_t *)calloc(maxFrames, sizeof(uint64_t));
    if (!nv12Frame || !ptsTable) {
        free(nv12Frame);
        free(ptsTable);
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:21 userInfo:@{
                NSLocalizedDescriptionKey: @"Out of memory allocating video transcoder buffer."
            }];
        }
        return NO;
    }

    NSString *tmpPath = [runDir stringByAppendingPathComponent:@".selected.vcm.tmp"];
    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        free(nv12Frame);
        free(ptsTable);
        if (outErr) {
            *outErr = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
                NSLocalizedDescriptionKey: @"Cannot create temporary VCM video file."
            }];
        }
        return NO;
    }

    vcam_vcm_header_t hdr;
    memset(&hdr, 0, sizeof(hdr));
    if (!vcam_write_all(fd, &hdr, sizeof(hdr))) {
        close(fd);
        unlink(tmpPath.fileSystemRepresentation);
        free(nv12Frame);
        free(ptsTable);
        return NO;
    }

    uint32_t writtenFrames = 0u;
    uint64_t lastPtsNs = 0ULL;
    UIImage *firstPreview = nil;
    NSMutableArray<NSString *> *attemptErrors = [NSMutableArray array];

    /* Attempt 1: native AVAssetReader -> 420f NV12 (hardware accelerated) */
    {
        NSError *rErr = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&rErr];
        NSDictionary *pix = @{(NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
        AVAssetReaderTrackOutput *out = reader ? [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:pix] : nil;
        if (reader && out && [reader canAddOutput:out]) {
            out.alwaysCopiesSampleData = NO;
            [reader addOutput:out];
            if ([reader startReading]) {
                double firstPts = -1.0;
                double nextAcceptSec = -1.0;
                while (writtenFrames < maxFrames) {
                    @autoreleasepool {
                        CMSampleBufferRef sample = [out copyNextSampleBuffer];
                        if (!sample) break;
                        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
                        double ptsSec = CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) : 0.0;
                        if (firstPts < 0.0) firstPts = ptsSec;
                        double relSec = ptsSec - firstPts;
                        if (relSec < 0.0) relSec = 0.0;

                        if (!downsampleFps || nextAcceptSec < 0.0 || relSec + 0.002 >= nextAcceptSec) {
                            CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sample);
                            if (ib && CVPixelBufferGetPlaneCount(ib) >= 2 &&
                                CVPixelBufferLockBaseAddress(ib, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
                                const uint8_t *sY  = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(ib, 0);
                                const uint8_t *sUV = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(ib, 1);
                                size_t sYStr  = CVPixelBufferGetBytesPerRowOfPlane(ib, 0);
                                size_t sUVStr = CVPixelBufferGetBytesPerRowOfPlane(ib, 1);
                                uint32_t sW   = (uint32_t)CVPixelBufferGetWidth(ib);
                                uint32_t sH   = (uint32_t)CVPixelBufferGetHeight(ib);

                                bool transformed = vcam_nv12_transform_to_planes(
                                    sY, sYStr, sUV, sUVStr, sW, sH,
                                    nv12Frame, nv12Frame + (size_t)outW * (size_t)outH,
                                    outW, outH, rotDeg, false
                                );
                                CVPixelBufferUnlockBaseAddress(ib, kCVPixelBufferLock_ReadOnly);

                                if (transformed && vcam_write_all(fd, nv12Frame, frameBytes)) {
                                    uint64_t pns = (uint64_t)(relSec * 1e9);
                                    if (writtenFrames > 0u && pns <= ptsTable[writtenFrames - 1u]) {
                                        pns = ptsTable[writtenFrames - 1u] + 1000000ULL;
                                    }
                                    ptsTable[writtenFrames] = pns;
                                    lastPtsNs = pns;
                                    if (!firstPreview) {
                                        firstPreview = vcam_make_preview_from_nv12(nv12Frame, outW, outH);
                                    }
                                    writtenFrames++;
                                    if (nextAcceptSec < 0.0) {
                                        nextAcceptSec = relSec + minStepSec;
                                    } else {
                                        nextAcceptSec += minStepSec;
                                        if (nextAcceptSec < relSec) nextAcceptSec = relSec + minStepSec;
                                    }
                                    if (progressBlock && (writtenFrames == 1u || (writtenFrames % 15u) == 0u)) {
                                        int pct = (int)llround(fmin(100.0, (relSec / fmax(durSec, 0.1)) * 100.0));
                                        progressBlock([NSString stringWithFormat:@"Importing video: %d%% (%u frames)...", pct, writtenFrames]);
                                    }
                                }
                            }
                        }
                        CFRelease(sample);
                    }
                }
                if (writtenFrames == 0u) {
                    [attemptErrors addObject:[NSString stringWithFormat:@"Reader420f(st=%ld): %@",
                                              (long)reader.status, vcam_describe_error(reader.error)]];
                }
                [reader cancelReading];
            } else {
                [attemptErrors addObject:[NSString stringWithFormat:@"Start420f: %@", vcam_describe_error(reader.error)]];
            }
        } else {
            [attemptErrors addObject:[NSString stringWithFormat:@"Init420f: %@", vcam_describe_error(rErr)]];
        }
    }

    /* Attempt 2: AVAssetImageGenerator fallback */
    if (writtenFrames == 0u) {
        lseek(fd, (off_t)sizeof(vcam_vcm_header_t), SEEK_SET);
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        gen.maximumSize = CGSizeMake(outW, outH);

        uint32_t totalSteps = (uint32_t)ceil(durSec * targetFps);
        if (totalSteps < 1u) totalSteps = 1u;
        if (totalSteps > maxFrames) totalSteps = maxFrames;

        for (uint32_t i = 0; i < totalSteps; i++) {
            @autoreleasepool {
                double tSec = (double)i * minStepSec;
                if (tSec > durSec) break;
                CMTime req = CMTimeMakeWithSeconds(tSec, 600);
                NSError *gErr = nil;
                CGImageRef cg = [gen copyCGImageAtTime:req actualTime:NULL error:&gErr];
                if (cg) {
                    bool nonZero = false;
                    if (vcam_render_cgimage_to_nv12(cg, outW, outH, nv12Frame, &nonZero) &&
                        vcam_write_all(fd, nv12Frame, frameBytes)) {
                        uint64_t pns = (uint64_t)(tSec * 1e9);
                        ptsTable[writtenFrames] = pns;
                        lastPtsNs = pns;
                        if (!firstPreview) {
                            firstPreview = vcam_make_preview_from_nv12(nv12Frame, outW, outH);
                        }
                        writtenFrames++;
                        if (progressBlock && (writtenFrames == 1u || (writtenFrames % 10u) == 0u)) {
                            int pct = (int)llround(((double)i / (double)totalSteps) * 100.0);
                            progressBlock([NSString stringWithFormat:@"Fallback decode: %d%% (%u frames)...", pct, writtenFrames]);
                        }
                    }
                    CGImageRelease(cg);
                } else {
                    if (gErr && attemptErrors.count < 3) {
                        [attemptErrors addObject:[NSString stringWithFormat:@"ImgGen: %@", vcam_describe_error(gErr)]];
                    }
                    if (i >= 2u && writtenFrames == 0u) break;
                }
            }
        }
    }

    /* Attempt 3: Pure NEON CPU ffmpeg fallback (zero VideoToolbox/mediaserverd dependency) */
    if (writtenFrames == 0u) {
        NSString *ffmpegBin = vcam_find_ffmpeg_path();
        if (ffmpegBin) {
            lseek(fd, (off_t)sizeof(vcam_vcm_header_t), SEEK_SET);
            if (progressBlock) progressBlock(@"Decoding with FFmpeg (CPU)...");
            writtenFrames = vcam_decode_video_with_ffmpeg(
                ffmpegBin, videoURL.path, fd, outW, outH, targetFps, maxFrames,
                nv12Frame, frameBytes, ptsTable, &lastPtsNs, &firstPreview, progressBlock
            );
            if (writtenFrames == 0u) {
                [attemptErrors addObject:@"FFmpeg: 0 frames produced"];
            }
        } else {
            [attemptErrors addObject:@"FFmpeg not installed (tip: sudo apt install -y ffmpeg)"];
        }
    }

    free(nv12Frame);

    if (writtenFrames == 0u) {
        close(fd);
        unlink(tmpPath.fileSystemRepresentation);
        free(ptsTable);
        if (outErr) {
            NSString *detail = attemptErrors.count
                ? [attemptErrors componentsJoinedByString:@"\n"]
                : @"0 video frames could be decoded.";
            *outErr = [NSError errorWithDomain:@"VCam" code:22 userInfo:@{
                NSLocalizedDescriptionKey: detail
            }];
        }
        return NO;
    }

    uint64_t rawEnd = (uint64_t)sizeof(vcam_vcm_header_t) + (uint64_t)writtenFrames * (uint64_t)frameBytes;
    uint64_t ptsOffset = (rawEnd + 7ULL) & ~7ULL;
    size_t padBytes = (size_t)(ptsOffset - rawEnd);
    uint8_t zeros[8] = {0};

    uint64_t stepNs = (uint64_t)(minStepSec * 1e9);
    uint64_t totalDurNs = lastPtsNs + (stepNs > 0ULL ? stepNs : 33333333ULL);

    hdr.magic = VCAM_VCM_MAGIC;
    hdr.width = outW;
    hdr.height = outH;
    hdr.frame_count = writtenFrames;
    hdr.is_video = (writtenFrames > 1u) ? 1u : 0u;
    hdr.duration_ns = totalDurNs;
    hdr.frame_byte_size = (uint64_t)frameBytes;
    hdr.pts_offset = ptsOffset;

    BOOL tailOK = (padBytes == 0 || vcam_write_all(fd, zeros, padBytes)) &&
                  vcam_write_all(fd, ptsTable, (size_t)writtenFrames * sizeof(uint64_t));
    BOOL headOK = tailOK && (pwrite(fd, &hdr, sizeof(hdr), 0) == (ssize_t)sizeof(hdr));
    close(fd);
    free(ptsTable);

    if (!headOK) {
        unlink(tmpPath.fileSystemRepresentation);
        if (outErr) {
            *outErr = [NSError errorWithDomain:@"VCam" code:23 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed writing VCM trailer/header."
            }];
        }
        return NO;
    }

    NSString *summary = [NSString stringWithFormat:@"Video (%ux%u · %u frames · %.1fs)",
                         outW, outH, writtenFrames, (double)totalDurNs / 1e9];
    if (!vcam_finalize_vcm_and_config(runDir, tmpPath, summary, firstPreview, outErr)) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    if (outSummary) *outSummary = summary;
    if (outPreview) *outPreview = firstPreview;
    return YES;
}

@interface VCamMainViewController : UIViewController <UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property (nonatomic, assign) int ctrlTok;
@property (nonatomic, assign) int hbTok;
@property (nonatomic, assign) int capD1Tok;
@property (nonatomic, assign) int capD2Tok;
@property (nonatomic, assign) int msdD1Tok;
@property (nonatomic, assign) int msdD2Tok;
@property (nonatomic, assign) BOOL isImporting;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UILabel *mediaLabel;
@property (nonatomic, strong) UILabel *diagLabel;
@property (nonatomic, strong) UIImageView *previewImageView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISwitch *pauseSwitch;
@property (nonatomic, strong) UISwitch *mirrorSwitch;
@property (nonatomic, strong) UISwitch *fitSwitch;
@property (nonatomic, strong) UISegmentedControl *rotationControl;
@property (nonatomic, strong) UIButton *photosBtn;
@property (nonatomic, strong) UIButton *filesBtn;
@end

@implementation VCamMainViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        _ctrlTok = NOTIFY_TOKEN_INVALID;
        _hbTok = NOTIFY_TOKEN_INVALID;
        _capD1Tok = NOTIFY_TOKEN_INVALID;
        _capD2Tok = NOTIFY_TOKEN_INVALID;
        _msdD1Tok = NOTIFY_TOKEN_INVALID;
        _msdD2Tok = NOTIFY_TOKEN_INVALID;
        notify_register_check(VCAM_NOTIFY_CONTROL, &_ctrlTok);
        notify_register_check(VCAM_NOTIFY_DAEMON_HB, &_hbTok);
        notify_register_check(VCAM_NOTIFY_DIAG1_CAP, &_capD1Tok);
        notify_register_check(VCAM_NOTIFY_DIAG2_CAP, &_capD2Tok);
        notify_register_check(VCAM_NOTIFY_DIAG1_MSD, &_msdD1Tok);
        notify_register_check(VCAM_NOTIFY_DIAG2_MSD, &_msdD2Tok);
    }
    return self;
}

- (void)dealloc {
    [_pollTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_ctrlTok != NOTIFY_TOKEN_INVALID) notify_cancel(_ctrlTok);
    if (_hbTok != NOTIFY_TOKEN_INVALID) notify_cancel(_hbTok);
    if (_capD1Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_capD1Tok);
    if (_capD2Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_capD2Tok);
    if (_msdD1Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_msdD1Tok);
    if (_msdD2Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_msdD2Tok);
}

- (UIView *)buildSwitchRowWithTitle:(NSString *)title switchOut:(UISwitch **)switchOut {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    lbl.textColor = UIColor.labelColor;

    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [sw addTarget:self action:@selector(controlChanged:) forControlEvents:UIControlEventValueChanged];
    if (switchOut) *switchOut = sw;

    [row addSubview:lbl];
    [row addSubview:sw];
    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [sw.topAnchor constraintEqualToAnchor:row.topAnchor constant:4.0],
        [sw.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-4.0],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-12.0],
    ]];
    return row;
}

- (UIButton *)buildModernButtonWithTitle:(NSString *)title filled:(BOOL)filled action:(SEL)action {
    UIButtonConfiguration *cfg = filled
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    cfg.title = title;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(12.0, 16.0, 12.0, 16.0);
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.title = @"VCam";

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12.0;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:14.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16.0],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
    ]];

    UILabel *header = [[UILabel alloc] init];
    header.text = @"VCam Control (Zero-Codec)";
    header.font = [UIFont systemFontOfSize:22.0 weight:UIFontWeightBold];
    header.textColor = UIColor.labelColor;
    [stack addArrangedSubview:header];

    self.badgeLabel = [[UILabel alloc] init];
    self.badgeLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.badgeLabel.numberOfLines = 0;
    self.badgeLabel.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:self.badgeLabel];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14.0;
    UIStackView *cardStack = [[UIStackView alloc] init];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.spacing = 10.0;
    [card addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12.0],
    ]];

    UISwitch *enSw = nil, *paSw = nil, *miSw = nil, *fitSw = nil;
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Enable Virtual Camera" switchOut:&enSw]];
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Pause Playback" switchOut:&paSw]];
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Mirror Horizontally" switchOut:&miSw]];
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Keep Full Frame (No Crop)" switchOut:&fitSw]];
    self.enableSwitch = enSw;
    self.pauseSwitch = paSw;
    self.mirrorSwitch = miSw;
    self.fitSwitch = fitSw;

    UILabel *rotLbl = [[UILabel alloc] init];
    rotLbl.text = @"Rotation (adjust if camera preview is sideways)";
    rotLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    rotLbl.textColor = UIColor.secondaryLabelColor;
    [cardStack addArrangedSubview:rotLbl];

    self.rotationControl = [[UISegmentedControl alloc] initWithItems:@[@"0°", @"90°", @"180°", @"270°"]];
    self.rotationControl.selectedSegmentIndex = 0;
    [self.rotationControl addTarget:self action:@selector(controlChanged:) forControlEvents:UIControlEventValueChanged];
    [cardStack addArrangedSubview:self.rotationControl];
    [stack addArrangedSubview:card];

    self.previewImageView = [[UIImageView alloc] init];
    self.previewImageView.translatesAutoresizingMaskIntoConstraints = NO;
    self.previewImageView.contentMode = UIViewContentModeScaleAspectFit;
    self.previewImageView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.previewImageView.layer.cornerRadius = 12.0;
    self.previewImageView.clipsToBounds = YES;
    [self.previewImageView.heightAnchor constraintEqualToConstant:150.0].active = YES;
    [stack addArrangedSubview:self.previewImageView];

    UIStackView *statusRow = [[UIStackView alloc] init];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 8.0;
    statusRow.alignment = UIStackViewAlignmentCenter;
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.mediaLabel = [[UILabel alloc] init];
    self.mediaLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    self.mediaLabel.textColor = UIColor.secondaryLabelColor;
    self.mediaLabel.numberOfLines = 0;
    [statusRow addArrangedSubview:self.spinner];
    [statusRow addArrangedSubview:self.mediaLabel];
    [stack addArrangedSubview:statusRow];

    self.photosBtn = [self buildModernButtonWithTitle:@"Select from Photos (Gallery)" filled:YES action:@selector(pickFromPhotosTapped)];
    [stack addArrangedSubview:self.photosBtn];

    self.filesBtn = [self buildModernButtonWithTitle:@"From Files" filled:NO action:@selector(pickFromFilesTapped)];
    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.filesBtn,
        [self buildModernButtonWithTitle:@"Clear Media" filled:NO action:@selector(clearMediaTapped)],
    ]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 10.0;
    [stack addArrangedSubview:btnRow];

    [stack addArrangedSubview:[self buildModernButtonWithTitle:@"Copy Diagnostics" filled:NO action:@selector(copyDiagnosticsTapped)]];

    self.diagLabel = [[UILabel alloc] init];
    self.diagLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    self.diagLabel.textColor = UIColor.labelColor;
    self.diagLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.diagLabel];

    [self loadSavedPreview];
    [self syncSwitchesFromNotify];
    [self refreshStatus];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshStatus)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                     repeats:YES
                                                       block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        [strongSelf refreshStatus];
    }];
}

- (void)loadSavedPreview {
    NSString *previewPath = [vcam_app_run_dir() stringByAppendingPathComponent:@"preview.jpg"];
    self.previewImageView.image = [UIImage imageWithContentsOfFile:previewPath];
}

- (void)setImportBusy:(BOOL)busy message:(NSString *)msg {
    self.isImporting = busy;
    self.photosBtn.enabled = !busy;
    self.filesBtn.enabled = !busy;
    if (busy) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
    if (msg.length > 0) {
        self.mediaLabel.text = msg;
    }
}

- (void)syncSwitchesFromNotify {
    uint64_t ctrl = 0;
    if (self.ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(self.ctrlTok, &ctrl);
    self.enableSwitch.on = (ctrl & VCAM_CTRL_ENABLED) != 0;
    self.pauseSwitch.on  = (ctrl & VCAM_CTRL_PAUSED) != 0;
    self.mirrorSwitch.on = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
    self.fitSwitch.on    = (ctrl & VCAM_CTRL_FIT_LETTERBOX) != 0;
    NSInteger rotIdx = (NSInteger)((ctrl & VCAM_CTRL_ROT_MASK) >> VCAM_CTRL_ROT_SHIFT);
    if (rotIdx >= 0 && rotIdx < 4) self.rotationControl.selectedSegmentIndex = rotIdx;
}

- (void)pushControlFlags {
    uint64_t flags = 0;
    if (self.enableSwitch.isOn) flags |= VCAM_CTRL_ENABLED;
    if (self.pauseSwitch.isOn)  flags |= VCAM_CTRL_PAUSED;
    if (self.mirrorSwitch.isOn) flags |= VCAM_CTRL_MIRROR_HORIZ;
    if (self.fitSwitch.isOn)    flags |= VCAM_CTRL_FIT_LETTERBOX;
    NSInteger rotIdx = self.rotationControl.selectedSegmentIndex;
    if (rotIdx >= 0 && rotIdx < 4) {
        flags |= ((uint64_t)rotIdx << VCAM_CTRL_ROT_SHIFT);
    }
    if (self.ctrlTok != NOTIFY_TOKEN_INVALID) {
        notify_set_state(self.ctrlTok, flags);
    }
}

- (void)postReloadDoubleTap {
    notify_post(VCAM_NOTIFY_RELOAD);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        notify_post(VCAM_NOTIFY_RELOAD);
    });
}

- (void)controlChanged:(id)sender {
    (void)sender;
    [self pushControlFlags];
    [self refreshStatus];
}

- (void)pickFromPhotosTapped {
    if (self.isImporting) return;
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    /* Current mode delivers the untouched original video file (no iOS recompression/downscale).
     * For photos, loadDataRepresentation requests UTTypeJPEG/PNG so HEIC still decodes cleanly. */
    config.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    config.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
        PHPickerFilter.imagesFilter,
        PHPickerFilter.videosFilter
    ]];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)pickFromFilesTapped {
    if (self.isImporting) return;
    NSArray<UTType *> *types = @[UTTypeImage, UTTypeMovie];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)clearMediaTapped {
    if (self.isImporting) return;
    NSString *runDir = vcam_app_run_dir();
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:[runDir stringByAppendingPathComponent:@"active.plist"] error:nil];
    [fm removeItemAtPath:[runDir stringByAppendingPathComponent:@"preview.jpg"] error:nil];
    for (NSString *entry in ([fm contentsOfDirectoryAtPath:runDir error:nil] ?: @[])) {
        if ([entry hasPrefix:@"selected."]) {
            [fm removeItemAtPath:[runDir stringByAppendingPathComponent:entry] error:nil];
        }
    }
    self.previewImageView.image = nil;
    [self postReloadDoubleTap];
    [self refreshStatus];
}

- (void)copyDiagnosticsTapped {
    UIPasteboard.generalPasteboard.string = self.diagLabel.text ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Copied"
                                                                   message:@"Live diagnostics copied to clipboard."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)completeImportOK:(BOOL)ok summary:(NSString *)summary preview:(UIImage *)preview error:(NSError *)err {
    [self setImportBusy:NO message:nil];
    if (ok) {
        if (preview) self.previewImageView.image = preview;
        self.enableSwitch.on = YES;
        self.pauseSwitch.on = NO;
        [self pushControlFlags];
        [self postReloadDoubleTap];
        if (summary.length > 0) {
            self.mediaLabel.text = [NSString stringWithFormat:@"Active media: %@", summary];
        }
    } else {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Import Failed"
                                                                       message:err.localizedDescription ?: @"Could not decode selected media."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
    [self refreshStatus];
}

- (void)startPhotoImportWithImage:(UIImage *)img {
    if (!img || img.size.width < 2.0 || img.size.height < 2.0) {
        NSError *err = [NSError errorWithDomain:@"VCam" code:10 userInfo:@{
            NSLocalizedDescriptionKey: @"Selected image could not be decoded."
        }];
        [self completeImportOK:NO summary:nil preview:nil error:err];
        return;
    }

    NSString *runDir = vcam_app_run_dir();
    [[NSFileManager defaultManager] createDirectoryAtPath:runDir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @0755}
                                                    error:nil];
    chmod(runDir.fileSystemRepresentation, 0755);

    [self setImportBusy:YES message:@"Encoding photo to NV12..."];

    /* Normalize EXIF orientation + Display P3 -> 8-bit sRGB up to 2560px on main UIKit thread */
    uint32_t srcW = (uint32_t)llround(img.size.width * img.scale);
    uint32_t srcH = (uint32_t)llround(img.size.height * img.scale);
    uint32_t outW = 0, outH = 0;
    vcam_fit_even_box(srcW, srcH, VCAM_MAX_WIDTH, &outW, &outH);

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    fmt.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outW, outH) format:fmt];
    UIImage *normalized = [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
        (void)rctx;
        [img drawInRect:CGRectMake(0.0, 0.0, (CGFloat)outW, (CGFloat)outH)];
    }];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *summary = nil;
        UIImage *preview = nil;
        NSError *err = nil;
        BOOL ok = vcam_write_vcm_from_normalized_cgimage(normalized.CGImage, outW, outH, runDir, &summary, &preview, &err);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf completeImportOK:ok summary:summary preview:preview error:err];
            }
        });
    });
}

- (void)startVideoImportFromCopiedPath:(NSString *)tempVideoPath {
    NSString *runDir = vcam_app_run_dir();
    [[NSFileManager defaultManager] createDirectoryAtPath:runDir
                              withIntermediateDirectories:YES
                                               attributes:@{NSFilePosixPermissions: @0755}
                                                    error:nil];
    chmod(runDir.fileSystemRepresentation, 0755);

    NSString *ffmpegBin = vcam_find_ffmpeg_path();
    [self setImportBusy:YES message:(ffmpegBin ? @"Loading original video..." : @"Decoding video frames (0%)...")];
    UIBackgroundTaskIdentifier bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *summary = nil;
        UIImage *preview = nil;
        NSError *err = nil;
        BOOL ok = NO;
        if (ffmpegBin) {
            ok = vcam_install_original_video_for_ffmpeg(tempVideoPath, runDir, ffmpegBin, &summary, &preview, &err);
        }
        if (!ok) {
            err = nil;
            ok = vcam_write_vcm_from_video(
                [NSURL fileURLWithPath:tempVideoPath],
                runDir,
                ^(NSString *status) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) s = weakSelf;
                        if (s && s.isImporting) s.mediaLabel.text = status;
                    });
                },
                &summary,
                &preview,
                &err
            );
        }
        [[NSFileManager defaultManager] removeItemAtPath:tempVideoPath error:nil];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf completeImportOK:ok summary:summary preview:preview error:err];
            }
            if (bgTask != UIBackgroundTaskInvalid) {
                [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            }
        });
    });
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;

    NSItemProvider *provider = result.itemProvider;
    __weak typeof(self) weakSelf = self;

    if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        [self setImportBusy:YES message:@"Copying video from Photos..."];
        [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:^(NSURL *url, NSError *loadErr) {
            NSError *copyErr = loadErr;
            NSString *tmpVideo = nil;
            if (url && !loadErr) {
                /* Stage inside app container NSTemporaryDirectory() so mediaserverd/VideoToolbox can read it */
                NSString *ext = url.pathExtension.lowercaseString.length ? url.pathExtension.lowercaseString : @"mov";
                tmpVideo = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"vcam_import.%@", ext]];
                [[NSFileManager defaultManager] removeItemAtPath:tmpVideo error:nil];
                if (![[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:tmpVideo] error:&copyErr]) {
                    tmpVideo = nil;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                if (tmpVideo) {
                    [strongSelf startVideoImportFromCopiedPath:tmpVideo];
                } else {
                    [strongSelf completeImportOK:NO summary:nil preview:nil error:copyErr];
                }
            });
        }];
        return;
    }

    /* Photos: prefer Compatible JPEG/PNG bytes via loadDataRepresentation (avoids iOS 16-18 loadObject HEIC bugs) */
    NSString *photoTypeId = nil;
    if ([provider hasItemConformingToTypeIdentifier:UTTypeJPEG.identifier]) {
        photoTypeId = UTTypeJPEG.identifier;
    } else if ([provider hasItemConformingToTypeIdentifier:UTTypePNG.identifier]) {
        photoTypeId = UTTypePNG.identifier;
    } else if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
        photoTypeId = UTTypeImage.identifier;
    } else {
        photoTypeId = provider.registeredTypeIdentifiers.firstObject;
    }
    if (!photoTypeId) return;

    [self setImportBusy:YES message:@"Loading photo from Photos..."];
    [provider loadDataRepresentationForTypeIdentifier:photoTypeId completionHandler:^(NSData *data, NSError *loadErr) {
        UIImage *img = (data.length > 0 && !loadErr) ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (img) {
                [strongSelf startPhotoImportWithImage:img];
            } else {
                [strongSelf completeImportOK:NO summary:nil preview:nil error:loadErr];
            }
        });
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *sourceURL = urls.firstObject;
    if (!sourceURL) return;

    BOOL scoped = [sourceURL startAccessingSecurityScopedResource];
    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if ([@[@"mp4", @"mov", @"m4v"] containsObject:ext]) {
        NSString *tmpVideo = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"vcam_import.%@", ext]];
        [[NSFileManager defaultManager] removeItemAtPath:tmpVideo error:nil];
        NSError *copyErr = nil;
        BOOL copied = [[NSFileManager defaultManager] copyItemAtURL:sourceURL toURL:[NSURL fileURLWithPath:tmpVideo] error:&copyErr];
        if (scoped) [sourceURL stopAccessingSecurityScopedResource];
        if (copied) {
            [self startVideoImportFromCopiedPath:tmpVideo];
        } else {
            [self completeImportOK:NO summary:nil preview:nil error:copyErr];
        }
    } else {
        NSData *data = [NSData dataWithContentsOfURL:sourceURL];
        if (scoped) [sourceURL stopAccessingSecurityScopedResource];
        UIImage *img = data.length > 0 ? [UIImage imageWithData:data] : nil;
        if (img) {
            [self startPhotoImportWithImage:img];
        } else {
            NSError *err = [NSError errorWithDomain:@"VCam" code:15 userInfo:@{
                NSLocalizedDescriptionKey: @"Selected file is not a readable image."
            }];
            [self completeImportOK:NO summary:nil preview:nil error:err];
        }
    }
}

- (void)refreshStatus {
    uint64_t hbMs = 0, cap1Raw = 0, cap2Raw = 0, msd1Raw = 0, msd2Raw = 0;
    if (self.hbTok != NOTIFY_TOKEN_INVALID) notify_get_state(self.hbTok, &hbMs);
    if (self.capD1Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.capD1Tok, &cap1Raw);
    if (self.capD2Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.capD2Tok, &cap2Raw);
    if (self.msdD1Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.msdD1Tok, &msd1Raw);
    if (self.msdD2Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.msdD2Tok, &msd2Raw);

    uint64_t nowMs = vcam_app_monotonic_ms();
    bool vcamdAlive = vcam_heartbeat_is_fresh(hbMs, nowMs, 5000ULL);
    vcam_diag1_t cap1 = vcam_unpack_diag1(cap1Raw);
    vcam_diag2_t cap2 = vcam_unpack_diag2(cap2Raw);
    vcam_diag1_t msd1 = vcam_unpack_diag1(msd1Raw);
    vcam_diag2_t msd2 = vcam_unpack_diag2(msd2Raw);

    self.badgeLabel.text = vcamdAlive ? @"vcamd: ALIVE (zero-codec daemon)" : @"vcamd: DOWN (check LaunchDaemon)";
    self.badgeLabel.textColor = vcamdAlive ? UIColor.systemGreenColor : UIColor.systemRedColor;

    if (!self.isImporting) {
        NSString *cfgPath = [vcam_app_run_dir() stringByAppendingPathComponent:@"active.plist"];
        NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:cfgPath];
        NSString *summary = [cfg[@"summary"] isKindOfClass:[NSString class]] ? cfg[@"summary"] : nil;
        NSString *mediaFile = [cfg[@"mediaFile"] isKindOfClass:[NSString class]] ? cfg[@"mediaFile"] : @"";
        NSString *display = summary.length ? summary : mediaFile;
        self.mediaLabel.text = display.length
            ? [NSString stringWithFormat:@"Active media: %@", display]
            : @"Active media: none selected";
    }

    NSString *ffFound = vcam_find_ffmpeg_path();
    self.diagLabel.text = [NSString stringWithFormat:
        @"Run dir: %@\n"
        @"ffmpeg: %@\n"
        @"cameracaptured: hook=%@(try=%u) en=%@ shm=%@ fresh=%@ err=%u state=%@ %ux%u | ren=%u/%u (err=%u)\n"
        @"mediaserverd:   hook=%@(try=%u) en=%@ shm=%@ fresh=%@ err=%u state=%@ %ux%u | ren=%u/%u (err=%u)",
        vcam_app_run_dir(),
        ffFound ? ffFound : @"NOT INSTALLED (fallback .vcm)",
        vcam_hook_state_label(cap1.hook_state), (unsigned)cap1.attempts,
        cap1.enabled ? @"ON" : @"OFF", cap1.shm_mapped ? @"OK" : @"NO",
        cap1.frame_fresh ? @"Y" : @"N", (unsigned)cap1.last_errno,
        vcam_media_state_label(cap1.media_state), (unsigned)cap1.cam_width, (unsigned)cap1.cam_height,
        (unsigned)cap2.rendered_ok, (unsigned)cap2.video_samples, (unsigned)cap2.render_errors,
        vcam_hook_state_label(msd1.hook_state), (unsigned)msd1.attempts,
        msd1.enabled ? @"ON" : @"OFF", msd1.shm_mapped ? @"OK" : @"NO",
        msd1.frame_fresh ? @"Y" : @"N", (unsigned)msd1.last_errno,
        vcam_media_state_label(msd1.media_state), (unsigned)msd1.cam_width, (unsigned)msd1.cam_height,
        (unsigned)msd2.rendered_ok, (unsigned)msd2.video_samples, (unsigned)msd2.render_errors];
}

@end

@interface VCamAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation VCamAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[VCamMainViewController alloc] init]];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([VCamAppDelegate class]));
    }
}
