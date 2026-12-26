#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#import <math.h>
#include "video_audio.h"

static NSURL *videoFileURL(const char *path) {
    return [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
}

// 复用现代 macOS 15+/27 loadTracksWithMediaType 异步 API（零废弃告警）
static NSArray<AVAssetTrack *> *loadTracksSync(AVAsset *asset, AVMediaType mediaType) {
    __block os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    __block bool timedOut = false;
    __block NSArray<AVAssetTrack *> *result = @[];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [asset loadTracksWithMediaType:mediaType completionHandler:^(NSArray<AVAssetTrack *> *tracks, NSError *err) {
        bool shouldSignal = false;
        os_unfair_lock_lock(&lock);
        if (!timedOut) {
            if (!err && tracks) result = tracks;
            shouldSignal = true;
        }
        os_unfair_lock_unlock(&lock);
        if (shouldSignal) dispatch_semaphore_signal(sem);
    }];
    long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    NSArray<AVAssetTrack *> *out = @[];
    os_unfair_lock_lock(&lock);
    if (waitRes != 0) {
        timedOut = true;
    } else {
        out = result;
    }
    os_unfair_lock_unlock(&lock);
    return out;
}

static CGImageRef copyFrameSync(AVAssetImageGenerator *gen, CMTime requested, bool *outTimedOut) {
    if (outTimedOut) *outTimedOut = false;
    __block os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    __block bool timedOut = false;
    __block CGImageRef out = NULL;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [gen generateCGImageAsynchronouslyForTime:requested completionHandler:^(CGImageRef image, CMTime actualTime, NSError *error) {
        (void)actualTime;
        bool shouldSignal = false;
        os_unfair_lock_lock(&lock);
        if (!timedOut) {
            if (!error && image) out = CGImageRetain(image);
            shouldSignal = true;
        }
        os_unfair_lock_unlock(&lock);
        if (shouldSignal) dispatch_semaphore_signal(sem);
    }];
    long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    if (waitRes != 0) {
        os_unfair_lock_lock(&lock);
        timedOut = true;
        CGImageRef stray = out;
        out = NULL;
        os_unfair_lock_unlock(&lock);
        if (stray) CGImageRelease(stray);
        [gen cancelAllCGImageGeneration];
        if (outTimedOut) *outTimedOut = true;
        return NULL;
    }
    return out;
}

// 读取视频时长(ms)、自然旋转后宽高、帧率(fps*100)及是否含音轨。
bool potags_video_probe(
    const char *path,
    uint64_t *out_duration_ms,
    uint32_t *out_width,
    uint32_t *out_height,
    uint32_t *out_fps_x100,
    bool *out_has_audio
) {
    @autoreleasepool {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFileURL(path)
                                                options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
        if (!asset) return false;
        CMTime duration = asset.duration;
        if (!CMTIME_IS_NUMERIC(duration)) return false;
        double seconds = CMTimeGetSeconds(duration);
        if (!isfinite(seconds) || seconds < 0.0) seconds = 0.0;
        *out_duration_ms = (uint64_t)llround(seconds * 1000.0);

        NSArray<AVAssetTrack *> *videoTracks = loadTracksSync(asset, AVMediaTypeVideo);
        if (videoTracks.count == 0) return false;
        AVAssetTrack *vtrack = videoTracks.firstObject;
        CGSize natural = vtrack.naturalSize;
        CGRect transformed = CGRectApplyAffineTransform(
            CGRectMake(0, 0, natural.width, natural.height),
            vtrack.preferredTransform
        );
        *out_width = (uint32_t)llround(fabs(transformed.size.width));
        *out_height = (uint32_t)llround(fabs(transformed.size.height));
        float fps = vtrack.nominalFrameRate;
        *out_fps_x100 = (fps > 0.0f && isfinite(fps)) ? (uint32_t)llround(fps * 100.0) : 0;

        NSArray<AVAssetTrack *> *audioTracks = loadTracksSync(asset, AVMediaTypeAudio);
        *out_has_audio = audioTracks.count > 0;
        return *out_width > 0 && *out_height > 0;
    }
}

// 复用 VideoToolbox 硬件加速 AVAssetImageGenerator 抽取单帧至调用方 RGBX 缓冲，零磁盘临时文件。
bool potags_video_frame_rgbx(
    const char *path,
    uint64_t time_ms,
    void *buffer,
    size_t max_edge,
    uint32_t *out_size
) {
    @autoreleasepool {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFileURL(path) options:nil];
        if (!asset) return false;
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake((CGFloat)max_edge, (CGFloat)max_edge);
        CMTime tolerance = CMTimeMakeWithSeconds(0.25, 600);
        gen.requestedTimeToleranceBefore = tolerance;
        gen.requestedTimeToleranceAfter = tolerance;

        CMTime requested = CMTimeMake((int64_t)time_ms, 1000);
        CGImageRef image = copyFrameSync(gen, requested, NULL);
        if (!image) return false;

        size_t width = CGImageGetWidth(image);
        size_t height = CGImageGetHeight(image);
        if (width == 0 || height == 0 || width > max_edge || height > max_edge) {
            CGImageRelease(image);
            return false;
        }
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(
            buffer, width, height, 8, width * 4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast
        );
        CGColorSpaceRelease(rgb);
        if (!ctx) {
            CGImageRelease(image);
            return false;
        }
        CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
        CGContextRelease(ctx);
        CGImageRelease(image);
        out_size[0] = (uint32_t)width;
        out_size[1] = (uint32_t)height;
        return true;
    }
}

// 批量复用单个 AVURLAsset + AVAssetImageGenerator 流式抽取多时间点视频帧（零重复建解码器、单帧缓冲防爆内存）。
typedef void (*potags_video_frame_cb)(
    void *ctx,
    size_t index,
    uint32_t width,
    uint32_t height,
    const uint8_t *rgbx
);

size_t potags_video_frames_batch(
    const char *path,
    const uint64_t *times_ms,
    size_t count,
    size_t max_edge,
    potags_video_frame_cb cb,
    void *ctx
) {
    @autoreleasepool {
        if (!path || !times_ms || count == 0 || max_edge == 0 || !cb) return 0;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFileURL(path) options:nil];
        if (!asset) return 0;
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.maximumSize = CGSizeMake((CGFloat)max_edge, (CGFloat)max_edge);
        CMTime tolerance = CMTimeMakeWithSeconds(0.25, 600);
        gen.requestedTimeToleranceBefore = tolerance;
        gen.requestedTimeToleranceAfter = tolerance;

        uint8_t *buffer = (uint8_t *)malloc(max_edge * max_edge * 4);
        if (!buffer) return 0;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        size_t extracted = 0;
        size_t consecutiveTimeouts = 0;

        for (size_t i = 0; i < count; i++) {
            @autoreleasepool {
                CMTime requested = CMTimeMake((int64_t)times_ms[i], 1000);
                bool timedOut = false;
                CGImageRef image = copyFrameSync(gen, requested, &timedOut);
                if (timedOut) {
                    consecutiveTimeouts++;
                    if (consecutiveTimeouts >= 3) {
                        break;
                    }
                    continue;
                }
                consecutiveTimeouts = 0;
                if (!image) continue;
                size_t width = CGImageGetWidth(image);
                size_t height = CGImageGetHeight(image);
                if (width > 0 && height > 0 && width <= max_edge && height <= max_edge) {
                    CGContextRef cgctx = CGBitmapContextCreate(
                        buffer, width, height, 8, width * 4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast
                    );
                    if (cgctx) {
                        CGContextDrawImage(cgctx, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
                        CGContextRelease(cgctx);
                        cb(ctx, i, (uint32_t)width, (uint32_t)height, buffer);
                        extracted++;
                    }
                }
                CGImageRelease(image);
            }
        }
        CGColorSpaceRelease(rgb);
        free(buffer);
        return extracted;
    }
}

// A fragmented CMBlockBuffer can be longer than the region at its first pointer.
static bool pushAudioBuffer(POTagsAudioWindows *windows, CMSampleBufferRef buffer) {
    if (CMSampleBufferGetNumSamples(buffer) == 0) return true;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
    if (!block) return false;
    CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(buffer),
                                    POTAGS_AUDIO_HZ, kCMTimeRoundingMethod_Default);
    if (!CMTIME_IS_NUMERIC(pts)) return false;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(buffer);
    const AudioStreamBasicDescription *desc = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
    if (!desc || desc->mSampleRate != POTAGS_AUDIO_HZ || desc->mChannelsPerFrame != 1 ||
        desc->mBytesPerFrame != 2 || desc->mBitsPerChannel != 16) return false;
    size_t contiguous = 0, total = 0;
    char *raw = NULL;
    if (CMBlockBufferGetDataPointer(block, 0, &contiguous, &total, &raw) != kCMBlockBufferNoErr ||
        !raw || !total || total % 2 != 0) return false;
    if (contiguous == total) {
        potags_audio_push(windows, pts.value, (const uint8_t *)raw, total / 2);
    } else {
        // Bound scratch storage even for a fragmented long packet.
        uint8_t scratch[8192];
        for (size_t offset = 0; offset < total && windows->count < windows->capacity;) {
            size_t n = MIN(sizeof scratch, total - offset);
            if (CMBlockBufferCopyDataBytes(block, offset, n, scratch) != kCMBlockBufferNoErr) return false;
            potags_audio_push(windows, pts.value, scratch, n / 2);
            if (pts.value > INT64_MAX - (int64_t)(n / 2)) return false;
            pts.value += (int64_t)(n / 2);
            offset += n;
        }
    }
    return true;
}

// 已探测存在音轨：0 表示静音；SIZE_MAX 表示提取失败，不能当成静音。
size_t potags_video_audio_activity(
    const char *path,
    uint64_t *out_pairs_ms,
    size_t max_segments
) {
    @autoreleasepool {
        if (!out_pairs_ms || max_segments == 0) return SIZE_MAX;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFileURL(path) options:nil];
        NSArray<AVAssetTrack *> *audioTracks = loadTracksSync(asset, AVMediaTypeAudio);
        if (audioTracks.count == 0) return SIZE_MAX;

        NSError *error = nil;
        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
        if (!reader || error) return SIZE_MAX;

        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVSampleRateKey: @(POTAGS_AUDIO_HZ),
            AVNumberOfChannelsKey: @(1),
            AVLinearPCMBitDepthKey: @(16),
            AVLinearPCMIsFloatKey: @NO,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };
        AVAssetReaderTrackOutput *output =
            [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:audioTracks.firstObject
                                                       outputSettings:settings];
        output.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:output]) return SIZE_MAX;
        [reader addOutput:output];
        if (![reader startReading]) return SIZE_MAX;

        POTagsAudioWindows windows = { .pairs = out_pairs_ms, .capacity = max_segments };
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 15.0;
        while (reader.status == AVAssetReaderStatusReading && windows.count < max_segments) {
            if (CFAbsoluteTimeGetCurrent() >= deadline) {
                [reader cancelReading];
                return SIZE_MAX;
            }
            @autoreleasepool {
                CMSampleBufferRef sbuf = [output copyNextSampleBuffer];
                if (!sbuf) break;
                bool ok = pushAudioBuffer(&windows, sbuf);
                CFRelease(sbuf);
                if (!ok) {
                    [reader cancelReading];
                    return SIZE_MAX;
                }
            }
        }
        if (windows.count == max_segments) {
            [reader cancelReading];
        } else {
            if (reader.status != AVAssetReaderStatusCompleted) return SIZE_MAX;
            potags_audio_finish(&windows);
        }
        return windows.count;
    }
}
