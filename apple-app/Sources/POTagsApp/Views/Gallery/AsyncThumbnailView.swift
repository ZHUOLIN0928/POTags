import SwiftUI
import POTagsCore

/// 零 GeometryReader 高帧率异步缩略图组件：
/// - 支持 `fallbackPixelSize`（0ms 内存占位零白闪）与人脸归一化区域精准居中裁剪（`faceRect`）；
/// - 严格校验 `loadedKey == currentKey` 杜绝视图复用串图；诚实呈现离线与加载失败态。
public struct AsyncThumbnailView: View {
    @Environment(\.colorScheme) private var colorScheme
    let filePath: String?
    let mediaKind: MediaKind
    let isOnline: Bool
    let maxPixelSize: Int
    let fallbackPixelSize: Int?
    let faceRect: FaceNormalizedRect?

    @ViewState private var cgImage: CGImage?
    @ViewState private var loadedKey: String = ""
    @ViewState private var decodeFailed: Bool = false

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
        if let rect = faceRect {
            let qx = Int((rect.x * 1000).rounded())
            let qy = Int((rect.y * 1000).rounded())
            let qw = Int((rect.width * 1000).rounded())
            let qh = Int((rect.height * 1000).rounded())
            return "\(filePath ?? "none")#\(maxPixelSize)#\(isOnline)#f:\(qx),\(qy),\(qw),\(qh)"
        }
        return "\(filePath ?? "none")#\(maxPixelSize)#\(isOnline)#0"
    }

    private var immediateMemoryImage: CGImage? {
        guard let filePath else { return nil }
        if let faceRect {
            return ThumbnailCache.shared.cachedFaceImage(for: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect)
        }
        if let fb = fallbackPixelSize {
            return ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize, fallbackPixelSize: fb)
        }
        return ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize)
    }

    private var finalDisplayedImage: CGImage? {
        if loadedKey == currentKey, let cgImage {
            return cgImage
        }
        return immediateMemoryImage
    }

    public var body: some View {
        ZStack {
            POTagsTheme.surface(for: colorScheme)

            if let img = finalDisplayedImage {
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
            } else if decodeFailed || filePath == nil {
                Image(systemName: mediaKind.systemSymbol)
                    .font(POTagsTheme.iconLarge)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme).opacity(0.6))
            }
        }
        .task(id: currentKey) {
            let key = currentKey
            decodeFailed = false

            guard let filePath else {
                cgImage = nil
                loadedKey = key
                return
            }

            if let faceRect,
               let cachedFace = ThumbnailCache.shared.cachedFaceImage(for: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect) {
                cgImage = cachedFace
                loadedKey = key
                return
            }

            if let exact = ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize) {
                let prepared = Self.prepareAndCacheDisplayImage(exact, filePath: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect)
                cgImage = prepared
                loadedKey = key
                return
            }

            if let fb = fallbackPixelSize,
               let placeholder = ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: fb) {
                cgImage = Self.prepareDisplayImage(placeholder, faceRect: faceRect)
                loadedKey = key
            }

            guard isOnline else {
                loadedKey = key
                return
            }

            let loaded = await ThumbnailCache.shared.thumbnail(
                for: filePath,
                mediaKind: mediaKind,
                maxPixelSize: maxPixelSize,
                priority: .visible
            )
            guard !Task.isCancelled else { return }
            if let loaded {
                cgImage = Self.prepareAndCacheDisplayImage(loaded, filePath: filePath, maxPixelSize: maxPixelSize, faceRect: faceRect)
                decodeFailed = false
            } else if cgImage == nil {
                decodeFailed = true
            }
            loadedKey = key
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
