import Foundation
import ImageIO
import CoreGraphics
import AVFoundation
import UniformTypeIdentifiers
import os

/// 高性能、严格控内存的异步降采样缩略图缓存（M4 16GB 120Hz 滚动优化版）：
/// - 独立并发 `DispatchQueue` 执行 ImageIO 解码，零阻塞 Swift 协作线程池；
/// - 引用计数取消 + 可视提权 + RAW 并发双槽限流与 `SubsampleFactor` 降采样，消除 48MP DNG 内存尖峰；
/// - 原子临时文件落盘 + 待写队列深度上限（≤ 16）+ 2GB 磁盘预算 LRU 回收。
public final class ThumbnailCache: @unchecked Sendable {
    public static let shared = ThumbnailCache()

    private static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw"
    ]
    private static let defaultDiskBudgetBytes: Int64 = 2 * 1024 * 1024 * 1024
    private static let maxPendingDiskWrites: Int = 16

    private final class BoxedCGImage {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let gridMemoryCache = NSCache<NSString, BoxedCGImage>()
    private let detailMemoryCache = NSCache<NSString, BoxedCGImage>()
    private let faceMemoryCache = NSCache<NSString, BoxedCGImage>()
    private let diskCacheDir: URL?
    private let limiter = PriorityDecodeLimiter(maxTotal: 12, maxPrefetch: 4, maxRaw: 2)
    private let inFlight = InFlightRegistry()
    private let decodeQueue = DispatchQueue(label: "potags.thumb.decode", qos: .userInitiated, attributes: .concurrent)
    private let diskWriteQueue = DispatchQueue(label: "potags.thumb.diskwrite", qos: .background)
    private let diskBytesLock = OSAllocatedUnfairLock(initialState: Int64(0))
    private let diskBudgetLock = OSAllocatedUnfairLock(initialState: defaultDiskBudgetBytes)
    private let pendingWritesLock = OSAllocatedUnfairLock(initialState: 0)
    private let prefetchTasksLock = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())
    private struct FileStatCache: Sendable {
        var map: [String: (size: Int, mtime: Int)] = [:]
        var order: [String] = []
    }

    private let fileStatCacheLock = OSAllocatedUnfairLock(initialState: FileStatCache())

    public init(diskCachePath: String? = nil) {
        gridMemoryCache.countLimit = 4000
        gridMemoryCache.totalCostLimit = 512 * 1024 * 1024

        detailMemoryCache.countLimit = 18
        detailMemoryCache.totalCostLimit = 144 * 1024 * 1024

        faceMemoryCache.countLimit = 400
        faceMemoryCache.totalCostLimit = 48 * 1024 * 1024

        let resolvedDir: String?
        if let custom = diskCachePath {
            resolvedDir = custom
        } else if let devDir = ProcessInfo.processInfo.environment["POTAGS_SHARED_DEV_DIR"], !devDir.isEmpty {
            resolvedDir = "\(devDir)/thumb-cache"
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            resolvedDir = caches?.appendingPathComponent("POTags/thumb-cache").path
        }

        if let dir = resolvedDir {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            self.diskCacheDir = url
            let lock = self.diskBytesLock
            diskWriteQueue.async {
                let initial = Self.scanDiskBytes(in: url)
                lock.withLock { $0 = initial }
            }
        } else {
            self.diskCacheDir = nil
        }
    }

    public var cacheDirectoryPath: String {
        diskCacheDir?.path ?? "仅内存缓存"
    }

    public func cachedMemoryImage(for filePath: String, maxPixelSize: Int) -> CGImage? {
        let key = "\(filePath)#\(maxPixelSize)" as NSString
        return cacheFor(maxPixelSize: maxPixelSize).object(forKey: key)?.image
    }

    public func cachedMemoryImage(for filePath: String, maxPixelSize: Int, fallbackPixelSize: Int) -> CGImage? {
        cachedImageIfPresent(for: filePath, maxPixelSize: maxPixelSize, fallbackPixelSizes: [fallbackPixelSize])
    }

    public func cachedImageIfPresent(
        for filePath: String,
        maxPixelSize: Int,
        fallbackPixelSizes: [Int] = [360, 256]
    ) -> CGImage? {
        if let exact = cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize) {
            return exact
        }
        for fallbackSize in fallbackPixelSizes where fallbackSize != maxPixelSize {
            if let hit = cachedMemoryImage(for: filePath, maxPixelSize: fallbackSize) {
                return hit
            }
        }
        return nil
    }

    public func cachedFaceImage(for filePath: String, maxPixelSize: Int, faceRect: FaceNormalizedRect) -> CGImage? {
        let key = Self.faceCacheKey(filePath: filePath, maxPixelSize: maxPixelSize, rect: faceRect)
        return faceMemoryCache.object(forKey: key)?.image
    }

    public func storeFaceImage(_ image: CGImage, for filePath: String, maxPixelSize: Int, faceRect: FaceNormalizedRect) {
        let key = Self.faceCacheKey(filePath: filePath, maxPixelSize: maxPixelSize, rect: faceRect)
        let cost = image.bytesPerRow * image.height
        faceMemoryCache.setObject(BoxedCGImage(image), forKey: key, cost: cost)
    }

    private static func faceCacheKey(filePath: String, maxPixelSize: Int, rect: FaceNormalizedRect) -> NSString {
        let qx = Int((rect.x * 1000).rounded())
        let qy = Int((rect.y * 1000).rounded())
        let qw = Int((rect.width * 1000).rounded())
        let qh = Int((rect.height * 1000).rounded())
        return "\(filePath)#\(maxPixelSize)#f:\(qx),\(qy),\(qw),\(qh)" as NSString
    }

    public func diskCacheUsageMB() -> Int {
        let bytes = diskBytesLock.withLock { $0 }
        return Int(bytes / (1024 * 1024))
    }

    public func setDiskBudget(megabytes: Int) {
        let clampedMB = max(256, min(8192, megabytes))
        let newBudget = Int64(clampedMB) * 1024 * 1024
        diskBudgetLock.withLock { $0 = newBudget }
        guard let dir = diskCacheDir else { return }
        let bytesLock = diskBytesLock
        diskWriteQueue.async {
            let current = bytesLock.withLock { $0 }
            if current > newBudget {
                let afterPrune = Self.pruneDiskCacheLRU(in: dir, targetBytes: newBudget * 3 / 4)
                bytesLock.withLock { $0 = afterPrune }
            }
        }
    }

    public func cancelAllPrefetches() {
        let tasks = prefetchTasksLock.withLock { current -> [Task<Void, Never>] in
            let copy = current
            current.removeAll(keepingCapacity: true)
            return copy
        }
        for t in tasks { t.cancel() }
    }

    public func clearAll() {
        cancelAllPrefetches()
        gridMemoryCache.removeAllObjects()
        detailMemoryCache.removeAllObjects()
        faceMemoryCache.removeAllObjects()
        fileStatCacheLock.withLock {
            $0.map.removeAll()
            $0.order.removeAll()
        }
        diskBytesLock.withLock { $0 = 0 }
        if let dir = diskCacheDir {
            diskWriteQueue.async {
                if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for item in items { try? FileManager.default.removeItem(at: item) }
                }
            }
        }
    }

    public func prefetch(items: [(path: String, mediaKind: MediaKind)], maxPixelSize: Int = 320) {
        let cache = cacheFor(maxPixelSize: maxPixelSize)
        var spawned: [Task<Void, Never>] = []
        var seen: Set<String> = []
        for item in items {
            // Never allocate a task per asset in a bulk prefetch request.
            guard spawned.count < 128, !Task.isCancelled else { break }
            guard seen.insert(item.path).inserted else { continue }
            let key = "\(item.path)#\(maxPixelSize)" as NSString
            if cache.object(forKey: key) != nil { continue }
            let task = Task(priority: .background) { [weak self] in
                _ = await self?.thumbnail(
                    for: item.path,
                    mediaKind: item.mediaKind,
                    maxPixelSize: maxPixelSize,
                    priority: .prefetch
                )
            }
            spawned.append(task)
        }
        guard !spawned.isEmpty else { return }
        let newlySpawned = spawned
        prefetchTasksLock.withLock { existing in
            existing.removeAll(where: { $0.isCancelled })
            existing.append(contentsOf: newlySpawned)
            if existing.count > 200 {
                let overflow = existing.count - 200
                for old in existing.prefix(overflow) { old.cancel() }
                existing.removeFirst(overflow)
            }
        }
    }

    public func thumbnail(
        for filePath: String,
        mediaKind: MediaKind,
        maxPixelSize: Int,
        priority: ThumbnailRequestPriority = .visible
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let keyString = "\(filePath)#\(maxPixelSize)"
        if let cached = cacheFor(maxPixelSize: maxPixelSize).object(forKey: keyString as NSString) {
            return cached.image
        }

        let callerId = UUID()
        let isRaw = Self.isRawFile(path: filePath)
        let joined = await inFlight.join(key: keyString, callerId: callerId, priority: priority) { [weak self] taskId, waiterId in
            Task(priority: priority == .visible ? .userInitiated : .background) { [weak self] () -> CGImage? in
                guard let self else { return nil }
                defer { Task { await self.inFlight.finish(key: keyString, taskId: taskId) } }
                return await self.executeDecode(
                    filePath: filePath,
                    keyString: keyString,
                    mediaKind: mediaKind,
                    maxPixelSize: maxPixelSize,
                    priority: priority,
                    waiterId: waiterId,
                    isRaw: isRaw
                )
            }
        }

        if let promotedWaiterId = joined.promotedWaiterId {
            await limiter.promoteToVisible(waiterId: promotedWaiterId)
        }

        return await withTaskCancellationHandler {
            let image = await joined.task.value
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { await self.inFlight.leave(key: keyString, callerId: callerId) }
        }
    }

    private func executeDecode(
        filePath: String,
        keyString: String,
        mediaKind: MediaKind,
        maxPixelSize: Int,
        priority: ThumbnailRequestPriority,
        waiterId: UUID,
        isRaw: Bool
    ) async -> CGImage? {
        let innerNSKey = keyString as NSString
        if let cached = cacheFor(maxPixelSize: maxPixelSize).object(forKey: innerNSKey) {
            return cached.image
        }

        guard let lease = await limiter.acquire(waiterId: waiterId, priority: priority, isRaw: isRaw) else {
            return nil
        }
        defer {
            Task { await self.limiter.release(lease) }
        }

        if Task.isCancelled { return nil }
        if let cached = cacheFor(maxPixelSize: maxPixelSize).object(forKey: innerNSKey) {
            return cached.image
        }

        let fileURL = URL(fileURLWithPath: filePath)
        let dir = diskCacheDir
        let statLock = fileStatCacheLock

        if mediaKind == .video {
            let (fastHit, diskFile, sourceExists): (CGImage?, URL?, Bool) = await runOnDecodeQueue {
                let dFile = dir.map {
                    let key = Self.cachedDiskKey(for: fileURL, fallback: keyString, maxPixelSize: maxPixelSize, statLock: statLock)
                    return $0.appendingPathComponent("\(Self.stableFilename(for: key)).jpg")
                }
                if maxPixelSize <= 600, let dFile, let fast = Self.decodePreSizedJPEG(url: dFile) {
                    return (fast, dFile, true)
                }
                return (nil, dFile, FileManager.default.fileExists(atPath: fileURL.path))
            }
            guard !Task.isCancelled else { return nil }
            if let fastHit {
                storeInMemory(fastHit, forKey: innerNSKey, maxPixelSize: maxPixelSize)
                return fastHit
            }
            guard sourceExists, !Task.isCancelled else { return nil }
            guard let cgImage = await Self.generateVideoThumbnail(url: fileURL, maxPixelSize: maxPixelSize),
                  !Task.isCancelled else {
                return nil
            }
            storeInMemory(cgImage, forKey: innerNSKey, maxPixelSize: maxPixelSize)
            if maxPixelSize <= 600, let diskFile {
                scheduleBoundedDiskWrite(cgImage, to: diskFile)
            }
            return cgImage
        }

        // Photo/RAW path: perform stat + disk-cache read + ImageIO decode in ONE off-cooperative-pool dispatch
        let decodeResult: (image: CGImage?, fromDiskCache: Bool, diskFile: URL?) = await runOnDecodeQueue {
            let dFile = dir.map {
                let key = Self.cachedDiskKey(for: fileURL, fallback: keyString, maxPixelSize: maxPixelSize, statLock: statLock)
                return $0.appendingPathComponent("\(Self.stableFilename(for: key)).jpg")
            }
            if maxPixelSize <= 600, let dFile, let fast = Self.decodePreSizedJPEG(url: dFile) {
                return (fast, true, dFile)
            }
            let decoded = Self.decodeImageThumbnail(url: fileURL, maxPixelSize: maxPixelSize, isRaw: isRaw)
            return (decoded, false, dFile)
        }

        guard !Task.isCancelled, let cgImage = decodeResult.image else { return nil }
        storeInMemory(cgImage, forKey: innerNSKey, maxPixelSize: maxPixelSize)

        if !decodeResult.fromDiskCache, maxPixelSize <= 600, let diskFile = decodeResult.diskFile {
            scheduleBoundedDiskWrite(cgImage, to: diskFile)
        }
        return cgImage
    }

    private func runOnDecodeQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            decodeQueue.async {
                continuation.resume(returning: autoreleasepool(invoking: work))
            }
        }
    }

    private func scheduleBoundedDiskWrite(_ image: CGImage, to url: URL) {
        let allowed = pendingWritesLock.withLock { count -> Bool in
            guard count < Self.maxPendingDiskWrites else { return false }
            count += 1
            return true
        }
        guard allowed else { return }

        let bytesLock = diskBytesLock
        let budgetLock = diskBudgetLock
        let writesLock = pendingWritesLock
        let dir = diskCacheDir
        diskWriteQueue.async {
            defer { writesLock.withLock { $0 = max(0, $0 - 1) } }
            if let written = Self.writeJPEGThumbnailAtomically(image, to: url), written > 0 {
                let total = bytesLock.withLock { current -> Int64 in
                    current += written
                    return current
                }
                let budget = budgetLock.withLock { $0 }
                if total > budget, let dir {
                    let afterPrune = Self.pruneDiskCacheLRU(in: dir, targetBytes: budget * 3 / 4)
                    bytesLock.withLock { $0 = afterPrune }
                }
            }
        }
    }

    private func cacheFor(maxPixelSize: Int) -> NSCache<NSString, BoxedCGImage> {
        maxPixelSize <= 600 ? gridMemoryCache : detailMemoryCache
    }

    private func storeInMemory(_ image: CGImage, forKey key: NSString, maxPixelSize: Int) {
        let cost = image.bytesPerRow * image.height
        cacheFor(maxPixelSize: maxPixelSize).setObject(BoxedCGImage(image), forKey: key, cost: cost)
    }

    public static func fastLowercasedExtension(of filenameOrPath: String) -> String {
        guard let dotIdx = filenameOrPath.lastIndex(of: ".") else { return "" }
        let afterDot = filenameOrPath.index(after: dotIdx)
        guard afterDot < filenameOrPath.endIndex else { return "" }
        let slice = filenameOrPath[afterDot...]
        if slice.contains("/") { return "" }
        return slice.lowercased()
    }

    private static func isRawFile(path: String) -> Bool {
        rawExtensions.contains(fastLowercasedExtension(of: path))
    }

    private static func cachedDiskKey(
        for url: URL,
        fallback: String,
        maxPixelSize: Int,
        statLock: OSAllocatedUnfairLock<FileStatCache>
    ) -> String {
        let path = url.path
        if let hit = statLock.withLock({ $0.map[path] }) {
            return "\(path)#\(hit.size)#\(hit.mtime)#\(maxPixelSize)"
        }
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return fallback
        }
        let size = values.fileSize ?? 0
        let mtime = Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        statLock.withLock { state in
            if state.map.count >= 20_000 {
                let dropCount = min(4_000, state.order.count)
                for key in state.order.prefix(dropCount) { state.map.removeValue(forKey: key) }
                state.order.removeFirst(dropCount)
            }
            if state.map[path] == nil { state.order.append(path) }
            state.map[path] = (size, mtime)
        }
        return "\(path)#\(size)#\(mtime)#\(maxPixelSize)"
    }

    private static func decodePreSizedJPEG(url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary)
    }

    private static func decodeImageThumbnail(url: URL, maxPixelSize: Int, isRaw: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }

        // For grid thumbnails (<= 512px) or RAW previews, try embedded EXIF/DNG preview first
        if maxPixelSize <= 512 || isRaw {
            let fastOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let fast = CGImageSourceCreateThumbnailAtIndex(source, 0, fastOptions as CFDictionary) {
                let minRatio = isRaw ? 0.45 : 0.50
                if max(fast.width, fast.height) >= Int(Double(maxPixelSize) * minRatio) {
                    return fast
                }
            }
        }

        var thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        // Subsample huge 48MP+ HEIC/RAW images to avoid 2-3GB transient demosaic spikes
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pw = props[kCGImagePropertyPixelWidth] as? Int,
           let ph = props[kCGImagePropertyPixelHeight] as? Int {
            let longest = max(pw, ph)
            if longest >= maxPixelSize * 8 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 8
            } else if longest >= maxPixelSize * 4 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 4
            } else if isRaw && longest >= maxPixelSize * 2 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 2
            }
        } else if isRaw && maxPixelSize <= 600 {
            thumbOptions[kCGImageSourceSubsampleFactor] = 4
        }

        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }

    private static func generateVideoThumbnail(url: URL, maxPixelSize: Int) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 0.2, preferredTimescale: 600)
        return try? await generator.image(at: time).image
    }

    @discardableResult
    private static func writeJPEGThumbnailAtomically(_ image: CGImage, to url: URL) -> Int64? {
        let tmpURL = url.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        guard let dest = CGImageDestinationCreateWithURL(
            tmpURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        let size = (try? tmpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            try FileManager.default.moveItem(at: tmpURL, to: url)
            return Int64(size)
        } catch {
            return nil
        }
    }

    private static func scanDiskBytes(in dir: URL) -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        return items.reduce(Int64(0)) { acc, url in
            acc + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private static func pruneDiskCacheLRU(in dir: URL, targetBytes: Int64) -> Int64 {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else {
            return 0
        }
        var entries: [(URL, Int64, Date)] = urls.compactMap { url in
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let size = Int64(vals.fileSize ?? 0)
            let date = vals.contentAccessDate ?? vals.contentModificationDate ?? .distantPast
            return (url, size, date)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        guard total > targetBytes else { return total }
        entries.sort { $0.2 < $1.2 }
        for (url, size, _) in entries where total > targetBytes {
            if (try? FileManager.default.removeItem(at: url)) != nil {
                total -= size
            }
        }
        return max(0, total)
    }

    private static func stableFilename(for input: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}
