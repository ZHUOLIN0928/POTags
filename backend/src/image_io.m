#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreImage/CoreImage.h>

static NSURL *fileURL(const char *path) {
    if (!path || !*path) return nil;
    return [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
}

// 复用单一静态 CIContext（避免每张图新建 Metal 上下文导致进程 RSS 膨胀）
static CIContext *potags_shared_ci_context(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}];
    });
    return context;
}

size_t potags_xmp(const char *path, void *buffer, size_t capacity) {
    @autoreleasepool {
        NSURL *url = fileURL(path);
        if (!url) return 0;
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!src) return 0;
        CGImageMetadataRef metadata = CGImageSourceCopyMetadataAtIndex(src, 0, NULL);
        CFRelease(src);
        if (!metadata) return 0;
        NSData *data = CFBridgingRelease(CGImageMetadataCreateXMPData(metadata, NULL));
        CFRelease(metadata);
        if (data.length <= capacity) [data getBytes:buffer length:data.length];
        return data.length;
    }
}

// The two detectors share one oriented preview. Face alignment samples the original.
bool potags_preview(const char *path, void *buffer, size_t edge, uint32_t *size) {
    @autoreleasepool {
        NSURL *url = fileURL(path);
        if (!url) return false;
        NSDictionary *srcOpts = @{(id)kCGImageSourceShouldCache:@NO};
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
        if (!src) return false;
        NSDictionary *options = @{(id)kCGImageSourceShouldCache:@NO,
            (id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
            (id)kCGImageSourceThumbnailMaxPixelSize:@(edge),
            (id)kCGImageSourceCreateThumbnailWithTransform:@YES};
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)options);
        CFRelease(src);
        if (!image) return false;
        size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = width <= edge && height <= edge ?
            CGBitmapContextCreate(buffer,width,height,8,width*4,rgb,(CGBitmapInfo)kCGImageAlphaNoneSkipLast) : NULL;
        CGColorSpaceRelease(rgb);
        if (ctx) {
            CGContextDrawImage(ctx,CGRectMake(0,0,width,height),image);
            CGContextRelease(ctx);
            size[0] = width;
            size[1] = height;
        }
        CGImageRelease(image);
        return ctx != NULL;
    }
}

bool potags_image_dimensions(const char *path, uint32_t *size) {
    @autoreleasepool {
        NSURL *url = fileURL(path);
        if (!url) return false;
        NSDictionary *srcOpts = @{(id)kCGImageSourceShouldCache:@NO};
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
        if (!src) return false;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, (__bridge CFDictionaryRef)srcOpts));
        CFRelease(src);
        if (!props) return false;
        NSNumber *w = props[(id)kCGImagePropertyPixelWidth];
        NSNumber *h = props[(id)kCGImagePropertyPixelHeight];
        if (!w || !h || w.unsignedIntValue == 0 || h.unsignedIntValue == 0) return false;
        NSNumber *orient = props[(id)kCGImagePropertyOrientation];
        int o = orient ? orient.intValue : 1;
        // EXIF orientations 5..8 rotate 90°/270° and swap visual width/height.
        if (o >= 5 && o <= 8) {
            size[0] = h.unsignedIntValue;
            size[1] = w.unsignedIntValue;
        } else {
            size[0] = w.unsignedIntValue;
            size[1] = h.unsignedIntValue;
        }
        return true;
    }
}

static CGRect clampCropRect(CGRect extent, uint32_t imgHeight, const uint32_t *rect, CGRect *outRaw) {
    CGRect raw = CGRectMake(
        extent.origin.x + (CGFloat)rect[0],
        extent.origin.y + (CGFloat)imgHeight - (CGFloat)rect[1] - (CGFloat)rect[3],
        (CGFloat)rect[2],
        (CGFloat)rect[3]
    );
    if (outRaw) *outRaw = raw;
    return CGRectIntersection(raw, extent);
}

bool potags_crop(const char *path, void *buffer, uint32_t *size, const uint32_t *rect) {
    @autoreleasepool {
        NSURL *url = fileURL(path);
        if (!url) return false;
        CIImage *image = [CIImage imageWithContentsOfURL:url
            options:@{kCIImageApplyOrientationProperty:@YES}];
        if (!image) return false;
        CGRect extent = image.extent;
        size[0] = extent.size.width;
        size[1] = extent.size.height;
        if (!rect) return true;
        if (rect[2] == 0 || rect[3] == 0) return false;
        CGRect rawBounds = CGRectZero;
        CGRect bounds = clampCropRect(extent, size[1], rect, &rawBounds);
        if (CGRectIsEmpty(bounds) || CGRectIsNull(bounds)) return false;
        CIContext *context = potags_shared_ci_context();
        CGImageRef crop = [context createCGImage:image fromRect:bounds];
        if (!crop) return false;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(buffer,rect[2],rect[3],8,rect[2]*4,rgb,(CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(rgb);
        if (ctx) {
            CGRect dst = CGRectMake(0, 0, rect[2], rect[3]);
            if (!CGRectEqualToRect(bounds, rawBounds)) {
                CGContextClearRect(ctx, dst);
                dst = CGRectMake(bounds.origin.x - rawBounds.origin.x, bounds.origin.y - rawBounds.origin.y, bounds.size.width, bounds.size.height);
            }
            CGContextDrawImage(ctx, dst, crop);
            CGContextRelease(ctx);
        }
        CGImageRelease(crop);
        return ctx != NULL;
    }
}

bool potags_crop_multi(const char *path, uint32_t *size, size_t count, const uint32_t *rects, uint8_t *const *buffers) {
    @autoreleasepool {
        NSURL *url = fileURL(path);
        if (!url) return false;
        CIImage *image = [CIImage imageWithContentsOfURL:url
            options:@{kCIImageApplyOrientationProperty:@YES}];
        if (!image) return false;
        CGRect extent = image.extent;
        size[0] = extent.size.width;
        size[1] = extent.size.height;
        if (count == 0) return true;
        CIContext *context = potags_shared_ci_context();
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        bool all_ok = true;
        for (size_t i = 0; i < count; i++) {
            const uint32_t *r = rects + i * 4;
            uint8_t *buf = buffers[i];
            if (!buf || r[2] == 0 || r[3] == 0) { all_ok = false; continue; }
            CGRect rawBounds = CGRectZero;
            CGRect bounds = clampCropRect(extent, size[1], r, &rawBounds);
            if (CGRectIsEmpty(bounds) || CGRectIsNull(bounds)) { all_ok = false; continue; }
            CGImageRef crop = [context createCGImage:image fromRect:bounds];
            if (!crop) { all_ok = false; continue; }
            CGContextRef ctx = CGBitmapContextCreate(buf, r[2], r[3], 8, r[2]*4, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
            if (ctx) {
                CGRect dst = CGRectMake(0, 0, r[2], r[3]);
                if (!CGRectEqualToRect(bounds, rawBounds)) {
                    CGContextClearRect(ctx, dst);
                    dst = CGRectMake(bounds.origin.x - rawBounds.origin.x, bounds.origin.y - rawBounds.origin.y, bounds.size.width, bounds.size.height);
                }
                CGContextDrawImage(ctx, dst, crop);
                CGContextRelease(ctx);
            } else {
                all_ok = false;
            }
            CGImageRelease(crop);
        }
        CGColorSpaceRelease(rgb);
        return all_ok;
    }
}

bool potags_write_image_note(const char *src_path, const char *dst_path, const char *note_utf8) {
    @autoreleasepool {
        if (!src_path || !dst_path) return false;
        NSURL *srcURL = fileURL(src_path);
        NSURL *dstURL = fileURL(dst_path);
        if (!srcURL || !dstURL) return false;
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)srcURL, NULL);
        if (!src) return false;
        CFStringRef uti = CGImageSourceGetType(src);
        if (!uti) { CFRelease(src); return false; }
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)dstURL, uti, 1, NULL);
        if (!dst) { CFRelease(src); return false; }

        CGImageMetadataRef existing = CGImageSourceCopyMetadataAtIndex(src, 0, NULL);
        CGMutableImageMetadataRef meta = existing ? CGImageMetadataCreateMutableCopy(existing) : CGImageMetadataCreateMutable();
        if (existing) CFRelease(existing);
        if (!meta) { CFRelease(dst); CFRelease(src); return false; }

        CGImageMetadataRegisterNamespaceForPrefix(meta, kCGImageMetadataNamespaceDublinCore, kCGImageMetadataPrefixDublinCore, NULL);
        CGImageMetadataRegisterNamespaceForPrefix(meta, kCGImageMetadataNamespaceTIFF, kCGImageMetadataPrefixTIFF, NULL);
        CGImageMetadataRegisterNamespaceForPrefix(meta, kCGImageMetadataNamespaceExif, kCGImageMetadataPrefixExif, NULL);

        NSString *note = note_utf8 ? [NSString stringWithUTF8String:note_utf8] : @"";
        BOOL clearing = (note.length == 0);
        if (clearing) {
            CGImageMetadataRemoveTagWithPath(meta, NULL, CFSTR("dc:description"));
            CGImageMetadataRemoveTagWithPath(meta, NULL, CFSTR("tiff:ImageDescription"));
            CGImageMetadataRemoveTagWithPath(meta, NULL, CFSTR("exif:UserComment"));
        } else {
            CFStringRef cfNote = (__bridge CFStringRef)note;
            CGImageMetadataRemoveTagWithPath(meta, NULL, CFSTR("dc:description"));
            CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract, cfNote);
            CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription, cfNote);
            CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment, cfNote);
        }

        // Lossless metadata rewrite: copy compressed image data directly without re-encoding pixels.
        // Clearing uses merge=@NO against our mutable copy so removed rdf:Alt tags do not linger.
        NSDictionary *opts = @{
            (id)kCGImageDestinationMetadata: (__bridge id)meta,
            (id)kCGImageDestinationMergeMetadata: clearing ? @NO : @YES
        };
        CFErrorRef err = NULL;
        bool ok = CGImageDestinationCopyImageSource(dst, src, (__bridge CFDictionaryRef)opts, &err);
        if (!ok && err) {
            NSLog(@"[potags_write_image_note] failed: %@", (__bridge NSError *)err);
        }
        if (err) CFRelease(err);
        CFRelease(meta);
        CFRelease(dst);
        CFRelease(src);
        return ok;
    }
}
