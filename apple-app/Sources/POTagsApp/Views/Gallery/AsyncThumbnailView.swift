import SwiftUI
import POTagsCore

/// 零 GeometryReader 高帧率异步缩略图组件：
/// - 支持同步多分辨率内存缓存命中（0ms 首帧占位零白闪）与人脸归一化区域精准居中裁剪（`faceRect`）；
/// - 严格校验 `loadedKey == currentKey` 杜绝视图复用串图；诚实呈现离线与加载失败态。
public struct AsyncThumbnailView: View {
    @Environment(\.colorScheme) private var colorScheme
    let filePath: String?
    let mediaKind: MediaKind
    let isOnline: Bool
    let maxPixelSize: Int
    let fallbackPixelSize: Int?
    let faceRect: FaceNormalizedRect?

    private struct Presentation {
        let key: String
        let filePath: String
        let image: CGImage?
    }

    // Publish the image and its request identity together. A miss (including
    // an offline miss) must never relabel the previous cell's image.
    @ViewState private var presentation: Presentation?

    public init(
        filePath: String?,
        mediaKind: MediaKind,
        isOnline: Bool,
        maxPixelSize: Int = 360,
        fallbackPixelSize: Int? = nil,
        faceRect: FaceNormalizedRect? = nil
    ) {
        self.filePath = filePath
        self.mediaKind = mediaKind
        self.isOnline = isOnline
        self.maxPixelSize = maxPixelSize
        self.fallbackPixelSize = fallbackPixelSize
        self.faceRect = faceRect
    }

    private var currentKey: String {
        let key = "\(filePath ?? "")#\(mediaKind.rawValue)#\(maxPixelSize)#\(fallbackPixelSize ?? 0)#\(isOnline)"
        if let rect = faceRect {
            let qx = Int((rect.x * 1000).rounded())
            let qy = Int((rect.y * 1000).rounded())
            let qw = Int((rect.width * 1000).rounded())
            let qh = Int((rect.height * 1000).rounded())
            return "\(key)#f:\(qx),\(qy),\(qw),\(qh)"
        }
        return key
    }

    private var fallbackSizes: [Int] {
        var sizes: [Int] = []
        if let fb = fallbackPixelSize { sizes.append(fb) }
        if !sizes.contains(360) { sizes.append(360) }
        if !sizes.contains(256) { sizes.append(256) }
        if !sizes.contains(512) { sizes.append(512) }
        return sizes
    }

    private var immediateMemoryImage: CGImage? {
        guard let filePath else { return nil }
        let cache = ThumbnailCache.shared
        if let faceRect {
            if let faceHit = cache.cachedFaceImage(for: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect) {
                return faceHit
            }
            return cache.cachedImageIfPresent(for: filePath, maxPixelSize: maxPixelSize, fallbackPixelSizes: fallbackSizes)
                .map { Self.prepareDisplayImage($0, faceRect: faceRect) }
        }
        return cache.cachedImageIfPresent(for: filePath, maxPixelSize: maxPixelSize, fallbackPixelSizes: fallbackSizes)
    }

    public var body: some View {
        let key = currentKey
        let current = presentation?.key == key ? presentation : nil
        let sameFileFallback = (current == nil && isOnline && faceRect == nil && presentation?.filePath == filePath)
            ? presentation?.image
            : nil
        ZStack {
            POTagsTheme.surface(for: colorScheme)

            if let img = current?.image ?? immediateMemoryImage ?? sameFileFallback {
                Color.clear
                    .overlay {
                        Image(decorative: img, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
            } else if !isOnline {
                Image(systemName: "externaldrive.badge.minus")
                    .font(POTagsTheme.iconLarge)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            } else if current != nil || filePath == nil {
                Image(systemName: mediaKind.systemSymbol)
                    .font(POTagsTheme.iconLarge)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme).opacity(0.6))
            }
        }
        .task(id: key) {
            guard !Task.isCancelled else { return }
            guard let filePath else {
                presentation = nil
                return
            }

            let cache = ThumbnailCache.shared
            if let faceRect, let image = cache.cachedFaceImage(
                for: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect
            ) {
                presentation = Presentation(key: key, filePath: filePath, image: image)
                return
            }
            if let exact = cache.cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize) {
                let image = Self.prepareAndCacheDisplayImage(exact, filePath: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect)
                presentation = Presentation(key: key, filePath: filePath, image: image)
                return
            }

            let fallback = cache.cachedImageIfPresent(
                for: filePath,
                maxPixelSize: maxPixelSize,
                fallbackPixelSizes: fallbackSizes
            )
            let placeholder = fallback.map { Self.prepareDisplayImage($0, faceRect: faceRect) }
                ?? (presentation?.filePath == filePath && isOnline && faceRect == nil ? presentation?.image : nil)
            if let placeholder {
                presentation = Presentation(key: key, filePath: filePath, image: placeholder)
            } else if presentation?.filePath != filePath {
                presentation = nil
            }
            guard isOnline else { return }

            let loaded = await cache.thumbnail(
                for: filePath, mediaKind: mediaKind, maxPixelSize: maxPixelSize, priority: .visible
            )
            guard !Task.isCancelled else { return }
            let image = loaded.map { Self.prepareAndCacheDisplayImage(
                $0, filePath: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect
            ) }
            presentation = Presentation(key: key, filePath: filePath, image: image ?? placeholder)
        }
    }

    private static func prepareAndCacheDisplayImage(
        _ image: CGImage,
        filePath: String,
        maxPixelSize: Int,
        faceRect: FaceNormalizedRect?
    ) -> CGImage {
        guard let faceRect else { return image }
        let cropped = cropAroundFace(image, rect: faceRect) ?? image
        ThumbnailCache.shared.storeFaceImage(cropped, for: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect)
        return cropped
    }

    private static func prepareDisplayImage(_ image: CGImage, faceRect: FaceNormalizedRect?) -> CGImage {
        guard let faceRect else { return image }
        return cropAroundFace(image, rect: faceRect) ?? image
    }

    private static func cropAroundFace(_ image: CGImage, rect: FaceNormalizedRect) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        guard w > 32, h > 32 else { return nil }
        let cx = (rect.x + rect.width * 0.5) * w
        let cy = (rect.y + rect.height * 0.45) * h
        let faceSpan = max(rect.width * w, rect.height * h)
        let side = min(min(w, h), max(faceSpan * 2.1, min(w, h) * 0.42))
        let originX = max(0, min(w - side, cx - side * 0.5))
        let originY = max(0, min(h - side, cy - side * 0.5))
        return image.cropping(to: CGRect(x: originX, y: originY, width: side, height: side).integral)
    }
}
