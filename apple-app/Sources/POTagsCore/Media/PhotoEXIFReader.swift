import Foundation
import ImageIO

public struct PhotoEXIFDetail: Equatable, Sendable {
    public let camera: String?
    public let lens: String?
    public let aperture: String?
    public let shutter: String?
    public let iso: String?
    public let focalLength: String?
    public let colorProfile: String?
    public let formatLabel: String?

    public var hasCameraSpecs: Bool {
        aperture != nil || shutter != nil || iso != nil || focalLength != nil || lens != nil
    }
}

/// 按需读取单张原图的完整 EXIF 摄影参数（镜头、光圈、快门、ISO、焦距、色彩空间）
/// 内置有界内存缓存，重复检视同一照片 0ms 瞬出且零重复磁盘 I/O。
public enum PhotoEXIFReader {
    private final class BoxedEXIF: @unchecked Sendable {
        let detail: PhotoEXIFDetail?
        init(_ detail: PhotoEXIFDetail?) { self.detail = detail }
    }

    private final class EXIFMemoryCache: @unchecked Sendable {
        let storage: NSCache<NSString, BoxedEXIF> = {
            let c = NSCache<NSString, BoxedEXIF>()
            c.countLimit = 512
            return c
        }()
    }

    private static let cache = EXIFMemoryCache()

    public static func clearCache() {
        cache.storage.removeAllObjects()
    }

    public static func read(filePath: String) async -> PhotoEXIFDetail? {
        let key = filePath as NSString
        if let hit = cache.storage.object(forKey: key) {
            return hit.detail
        }

        let result = await Task.detached(priority: .userInitiated) { () -> PhotoEXIFDetail? in
            let url = URL(fileURLWithPath: filePath)
            let ext = ThumbnailCache.fastLowercasedExtension(of: filePath).uppercased()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return PhotoEXIFDetail(
                    camera: nil, lens: nil, aperture: nil, shutter: nil,
                    iso: nil, focalLength: nil, colorProfile: nil,
                    formatLabel: ext.isEmpty ? nil : ext
                )
            }

            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]

            let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let camera: String? = {
                if let m = model, !m.isEmpty {
                    if let mk = make, !mk.isEmpty, !m.localizedCaseInsensitiveContains(mk) {
                        return "\(mk) \(m)"
                    }
                    return m
                }
                return make
            }()

            let lens = (exif?[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let aperture: String? = (exif?[kCGImagePropertyExifFNumber] as? Double).map {
                String(format: "ƒ/%.1f", $0)
            }

            let shutter: String? = (exif?[kCGImagePropertyExifExposureTime] as? Double).map { t in
                if t >= 1.0 {
                    return String(format: "%.1fs", t)
                } else if t > 0 {
                    let denom = Int((1.0 / t).rounded())
                    return "1/\(max(1, denom))s"
                }
                return "\(t)s"
            }

            let iso: String? = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first.map { "ISO \($0)" }

            let focalLength: String? = {
                if let eq35 = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, eq35 > 0 {
                    return "\(Int(eq35.rounded())) mm"
                }
                if let fl = exif?[kCGImagePropertyExifFocalLength] as? Double, fl > 0 {
                    return "\(Int(fl.rounded())) mm"
                }
                return nil
            }()

            let colorProfile = (props[kCGImagePropertyProfileName] as? String)
                ?? (props[kCGImagePropertyColorModel] as? String)

            return PhotoEXIFDetail(
                camera: camera,
                lens: lens,
                aperture: aperture,
                shutter: shutter,
                iso: iso,
                focalLength: focalLength,
                colorProfile: colorProfile,
                formatLabel: ext.isEmpty ? nil : ext
            )
        }.value

        cache.storage.setObject(BoxedEXIF(result), forKey: key)
        return result
    }
}
