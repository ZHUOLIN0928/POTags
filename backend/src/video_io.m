#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>
#import <math.h>

static NSURL *videoFileURL(const char *path) {
    return [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
}

// 复用现代 macOS 15+/27 loadTracksWithMediaType 异步 API（零废弃告警）
static NSArray<AVAssetTrack *> *loadTracksSync(AVAsset *asset, AVMediaType mediaType) {
    __block NSArray<AVAssetTrack *> *result = @[];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [asset loadTracksWithMediaType:mediaType completionHandler:^(NSArray<AVAssetTrack *> *tracks, NSError *err) {
        if (!err && tracks) result = tracks;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    return result;
}

static CGImageRef copyFrameSync(AVAssetImageGenerator *gen, CMTime requested) {
    __block CGImageRef out = NULL;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [gen generateCGImageAsynchronouslyForTime:requested completionHandler:^(CGImageRef image, CMTime actualTime, NSError *error) {
        (void)actualTime;
        if (!error && image) out = CGImageRetain(image);
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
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
        CGImageRef image = copyFrameSync(gen, requested);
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

        for (size_t i = 0; i < count; i++) {
            @autoreleasepool {
                CMTime requested = CMTimeMake((int64_t)times_ms[i], 1000);
                CGImageRef image = copyFrameSync(gen, requested);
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

// 复用 AVAssetReader 提取 16kHz 单声道 PCM 0.5 秒滑窗能量包络，定位有声/人声活跃段 [start_ms, end_ms]。
size_t potags_video_audio_activity(
    const char *path,
    uint64_t *out_pairs_ms,
    size_t max_segments
) {
    @autoreleasepool {
        if (!out_pairs_ms || max_segments == 0) return 0;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFileURL(path) options:nil];
        NSArray<AVAssetTrack *> *audioTracks = loadTracksSync(asset, AVMediaTypeAudio);
        if (audioTracks.count == 0) return 0;

        NSError *error = nil;
        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
        if (!reader || error) return 0;

        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVSampleRateKey: @(16000),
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
        if (![reader canAddOutput:output]) return 0;
        [reader addOutput:output];
        if (![reader startReading]) return 0;

        const size_t window_samples = 8000;
        double sum_sq = 0.0;
        size_t in_window = 0;
        uint64_t window_idx = 0;
        bool active = false;
        uint64_t seg_start_ms = 0;
        size_t count = 0;

        while (reader.status == AVAssetReaderStatusReading && count < max_segments) {
            CMSampleBufferRef sbuf = [output copyNextSampleBuffer];
            if (!sbuf) break;
            CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sbuf);
            if (block) {
                size_t total_len = 0;
                char *raw = NULL;
                if (CMBlockBufferGetDataPointer(block, 0, NULL, &total_len, &raw) == kCMBlockBufferNoErr && raw) {
                    const int16_t *samples = (const int16_t *)raw;
                    size_t n = total_len / sizeof(int16_t);
                    for (size_t i = 0; i < n; i++) {
                        double v = (double)samples[i] / 32768.0;
                        sum_sq += v * v;
                        in_window++;
                        if (in_window >= window_samples) {
                            double rms = sqrt(sum_sq / (double)in_window);
                            uint64_t t_ms = window_idx * 500;
                            if (rms >= 0.005) {
                                if (!active) { active = true; seg_start_ms = t_ms; }
                            } else if (active) {
                                out_pairs_ms[count * 2] = seg_start_ms;
                                out_pairs_ms[count * 2 + 1] = t_ms;
                                count++;
                                active = false;
                                if (count >= max_segments) break;
                            }
                            sum_sq = 0.0;
                            in_window = 0;
                            window_idx++;
                        }
                    }
                }
            }
            CFRelease(sbuf);
        }
        if (active && count < max_segments) {
            out_pairs_ms[count * 2] = seg_start_ms;
            out_pairs_ms[count * 2 + 1] = (window_idx + 1) * 500;
            count++;
        }
        [reader cancelReading];
        return count;
    }
}
