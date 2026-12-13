#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreImage/CoreImage.h>

static NSURL *fileURL(const char *path) {
    return [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
}

size_t potags_xmp(const char *path, void *buffer, size_t capacity) {
    @autoreleasepool {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL(path), NULL);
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
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL(path), NULL);
        if (!src) return false;
        NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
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
        NSDictionary *srcOpts = @{(id)kCGImageSourceShouldCache:@NO};
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL(path), (__bridge CFDictionaryRef)srcOpts);
        if (!src) return false;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, (__bridge CFDictionaryRef)srcOpts));
        CFRelease(src);
        if (!props) return false;
        NSNumber *w = props[(id)kCGImagePropertyPixelWidth];
        NSNumber *h = props[(id)kCGImagePropertyPixelHeight];
        if (!w || !h || w.unsignedIntValue == 0 || h.unsignedIntValue == 0) return false;
        size[0] = w.unsignedIntValue;
        size[1] = h.unsignedIntValue;
        return true;
    }
}

bool potags_crop(const char *path, void *buffer, uint32_t *size, const uint32_t *rect) {
    @autoreleasepool {
        CIImage *image = [CIImage imageWithContentsOfURL:fileURL(path)
            options:@{kCIImageApplyOrientationProperty:@YES}];
        if (!image) return false;
        size[0] = image.extent.size.width;
        size[1] = image.extent.size.height;
        if (!rect) return true;
        CGRect bounds = CGRectMake(rect[0], size[1]-rect[1]-rect[3], rect[2], rect[3]);
        static CIContext *context;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}]; });
        CGImageRef crop = [context createCGImage:image fromRect:bounds];
        if (!crop) return false;
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(buffer,rect[2],rect[3],8,rect[2]*4,rgb,(CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(rgb);
        if (ctx) {
            CGContextDrawImage(ctx,CGRectMake(0,0,rect[2],rect[3]),crop);
            CGContextRelease(ctx);
        }
        CGImageRelease(crop);
        return ctx != NULL;
    }
}
