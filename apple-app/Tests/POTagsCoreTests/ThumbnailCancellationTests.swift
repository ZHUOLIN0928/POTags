import Foundation
import CoreGraphics
import ImageIO
import Testing
@testable import POTagsCore

struct ThumbnailCancellationTests {
    @Test("A cancelled visible request cannot publish even a warm cache hit")
    func cancelledWarmLookup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("synthetic.png")
        let context = try #require(CGContext(
            data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))

        let cache = ThumbnailCache(diskCachePath: root.appendingPathComponent("cache").path)
        // >600 px skips background disk writes, so cleanup is deterministic.
        let loaded = await cache.thumbnail(for: file.path, mediaKind: .photo, maxPixelSize: 720)
        try #require(loaded != nil)
        try #require(cache.cachedMemoryImage(for: file.path, maxPixelSize: 720) != nil)
        let discarded = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.thumbnail(for: file.path, mediaKind: .photo, maxPixelSize: 720) == nil
        }.value
        #expect(discarded)
        #expect(cache.cachedMemoryImage(for: file.path, maxPixelSize: 720) != nil)
    }
}
