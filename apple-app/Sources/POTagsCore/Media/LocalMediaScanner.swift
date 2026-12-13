// POTAGS-GATE-ALLOW-LINES: 700 | reason: 媒体分组、EXIF、Live Photo 与来源探测共享扫描上下文
import Foundation
import ImageIO
import AVFoundation
import CryptoKit

/// 严格 100% 只读的本地媒体扫描器：
/// - 严禁对扫描目录执行任何写入、重命名、删除或移动操作；
/// - 严格白名单过滤扩展名，自动忽略 `.dmg` / `.pdf` / `.cube` 等非媒体文件；
/// - 使用 `CGImageSourceCopyPropertiesAtIndex` 仅读文件头元数据（绝不全分辨率解码像素）；
/// - 自动归组同名 `HEIC/JPG + MOV` 为 `live_photo`，解析 `.pvt` 包，检测 PNG/EXIF 中的 AI 生成线索。
public struct LocalMediaScanner: Sendable {
    public struct ScannedAsset: Sendable {
        public let summary: AssetSummary
        public let primaryAbsPath: String
        public let liveVideoAbsPath: String?
        public let rootId: String
    }

    private static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "webp", "dng", "tif", "tiff", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2"
    ]
    private static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2"]
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    public init() {}

    public func scanDirectoryReadOnly(
        rootURL: URL,
        rootId: String,
        libraryId: String,
        maxItems: Int = 200_000,
        onProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil
    ) async -> [ScannedAsset] {
        await Task.detached(priority: .userInitiated) {
            Self.scanSync(rootURL: rootURL, rootId: rootId, libraryId: libraryId, maxItems: maxItems, onProgress: onProgress)
        }.value
    }

    private static func scanSync(
        rootURL: URL,
        rootId: String,
        libraryId: String,
        maxItems: Int,
        onProgress: (@Sendable (Int, Int, Int, Int) -> Void)?
    ) -> [ScannedAsset] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else { return [] }

        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ]

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            errorHandler: nil
        ) else {
            return []
        }

        // Group candidate files by (parentDirectory, stemLowercase) for Live Photo / RAW pairing
        struct Candidate {
            let url: URL
            let relPath: String
            let ext: String
            let size: Int64
            let modDate: Date?
            let isPVT: Bool
        }

        var groupedByStem: [String: [Candidate]] = [:]
        var pvtBundles: [Candidate] = []
        let basePath = rootURL.standardizedFileURL.path

        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()

            // Handle .pvt Live Photo package without descending into it
            if ext == "pvt" {
                enumerator.skipDescendants()
                let rel = relativePath(of: url, basePath: basePath)
                let size = directoryOrFileSize(url: url, fm: fm)
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                pvtBundles.append(Candidate(url: url, relPath: rel, ext: ext, size: size, modDate: vals?.contentModificationDate, isPVT: true))
                continue
            }

            let isPhoto = photoExtensions.contains(ext)
            let isVideo = videoExtensions.contains(ext)
            let isXMP = (ext == "xmp")
            guard isPhoto || isVideo || isXMP else { continue }

            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else {
                continue
            }

            let rel = relativePath(of: url, basePath: basePath)
            let stemKey = url.deletingPathExtension().standardizedFileURL.path.lowercased()
            groupedByStem[stemKey, default: []].append(
                Candidate(
                    url: url,
                    relPath: rel,
                    ext: ext,
                    size: Int64(vals.fileSize ?? 0),
                    modDate: vals.contentModificationDate,
                    isPVT: false
                )
            )
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let nowString = isoFormatter.string(from: Date())

        var results: [ScannedAsset] = []
        let totalWork = min(maxItems, groupedByStem.count + pvtBundles.count)
        results.reserveCapacity(totalWork)
        var processedWork = 0
        var photoCount = 0
        var videoCount = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()
        let reportProgress: (Bool) -> Void = { force in
            let now = CFAbsoluteTimeGetCurrent()
            if force || processedWork == totalWork || (now - lastReportTime >= 3.0) {
                lastReportTime = now
                onProgress?(processedWork, max(totalWork, 1), photoCount, videoCount)
            }
        }
        reportProgress(true)

        for pvt in pvtBundles {
            if results.count >= maxItems { break }
            if let asset = buildPVTAsset(pvtURL: pvt.url, relPath: pvt.relPath, rootId: rootId, libraryId: libraryId, importedAt: nowString, modDate: pvt.modDate, isoFormatter: isoFormatter) {
                results.append(asset)
                photoCount += 1
            }
            processedWork += 1
            reportProgress(false)
        }

        let sortedKeys = groupedByStem.keys.sorted()
        for key in sortedKeys {
            if results.count >= maxItems { break }
            guard let group = groupedByStem[key], !group.isEmpty else { continue }
            defer {
                processedWork += 1
                reportProgress(false)
            }

            let photos = group.filter { photoExtensions.contains($0.ext) }
            let videos = group.filter { videoExtensions.contains($0.ext) }
            let xmps = group.filter { $0.ext == "xmp" }

            if let primaryPhoto = photos.first(where: { !rawExtensions.contains($0.ext) }) ?? photos.first {
                let isLivePhoto = !videos.isEmpty && (videos.first?.size ?? 0) < 25_000_000
                let mediaKind: MediaKind = isLivePhoto ? .livePhoto : .photo

                var instances: [FileInstance] = []
                let (primaryQuickHash, primaryHead) = readHeadTailAndHash(url: primaryPhoto.url, fileSize: primaryPhoto.size)
                let assetId = "temp:qh_\(primaryQuickHash)"

                instances.append(FileInstance(
                    fileId: "file-\(primaryQuickHash.prefix(10))-0",
                    relPath: primaryPhoto.relPath,
                    role: .primary,
                    mimeType: mimeType(for: primaryPhoto.ext),
                    byteSize: primaryPhoto.size,
                    hashState: .pending
                ))

                for (idx, otherPhoto) in photos.enumerated() where otherPhoto.url != primaryPhoto.url {
                    let role: FileRole = rawExtensions.contains(otherPhoto.ext) ? .raw : .primary
                    instances.append(FileInstance(
                        fileId: "file-\(primaryQuickHash.prefix(10))-p\(idx + 1)",
                        relPath: otherPhoto.relPath,
                        role: role,
                        mimeType: mimeType(for: otherPhoto.ext),
                        byteSize: otherPhoto.size,
                        hashState: .pending
                    ))
                }

                if isLivePhoto, let liveVid = videos.first {
                    instances.append(FileInstance(
                        fileId: "file-\(primaryQuickHash.prefix(10))-lv",
                        relPath: liveVid.relPath,
                        role: .liveVideo,
                        mimeType: mimeType(for: liveVid.ext),
                        byteSize: liveVid.size,
                        hashState: .pending
                    ))
                }

                for (idx, xmp) in xmps.enumerated() {
                    instances.append(FileInstance(
                        fileId: "file-\(primaryQuickHash.prefix(10))-xmp\(idx)",
                        relPath: xmp.relPath,
                        role: .xmpSidecar,
                        mimeType: "application/rdf+xml",
                        byteSize: xmp.size,
                        hashState: .pending
                    ))
                }

                let meta = extractImageMetadata(url: primaryPhoto.url, ext: primaryPhoto.ext, fallbackDate: primaryPhoto.modDate, isoFormatter: isoFormatter, headerSlice: primaryHead)
                let summary = AssetSummary(
                    assetId: assetId,
                    originLibraryId: libraryId,
                    mediaKind: mediaKind,
                    primaryFilename: primaryPhoto.url.lastPathComponent,
                    capturedAt: meta.capturedAt,
                    importedAt: nowString,
                    width: meta.width,
                    height: meta.height,
                    durationMs: isLivePhoto ? 2500 : nil,
                    locationLabel: meta.locationLabel,
                    gpsLatitude: meta.gpsLatitude,
                    gpsLongitude: meta.gpsLongitude,
                    cameraMake: meta.cameraMake,
                    cameraModel: meta.cameraModel,
                    thumbRelPath: nil,
                    isFavorite: false,
                    rating: 0,
                    isOnline: true,
                    hashState: .pending,
                    aiProvenanceKind: meta.aiProvenance,
                    files: instances,
                    signals: meta.signals
                )
                results.append(ScannedAsset(summary: summary, primaryAbsPath: primaryPhoto.url.path, liveVideoAbsPath: isLivePhoto ? videos.first?.url.path : nil, rootId: rootId))
                photoCount += 1
                if !isLivePhoto {
                    for vid in videos {
                        if results.count >= maxItems { break }
                        results.append(buildVideoAsset(url: vid.url, relPath: vid.relPath, ext: vid.ext, size: vid.size, modDate: vid.modDate, rootId: rootId, libraryId: libraryId, importedAt: nowString, isoFormatter: isoFormatter))
                        videoCount += 1
                    }
                }
            } else {
                for vid in videos {
                    if results.count >= maxItems { break }
                    results.append(buildVideoAsset(url: vid.url, relPath: vid.relPath, ext: vid.ext, size: vid.size, modDate: vid.modDate, rootId: rootId, libraryId: libraryId, importedAt: nowString, isoFormatter: isoFormatter))
                    videoCount += 1
                }
            }
        }

        // Sort newest captured first
        results.sort { lhs, rhs in
            (lhs.summary.capturedAt ?? lhs.summary.importedAt) > (rhs.summary.capturedAt ?? rhs.summary.importedAt)
        }
        return results
    }

    private static func buildPVTAsset(
        pvtURL: URL,
        relPath: String,
        rootId: String,
        libraryId: String,
        importedAt: String,
        modDate: Date?,
        isoFormatter: ISO8601DateFormatter
    ) -> ScannedAsset? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: pvtURL, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        let imgFile = children.first { photoExtensions.contains($0.pathExtension.lowercased()) }
        let vidFile = children.first { videoExtensions.contains($0.pathExtension.lowercased()) }
        guard let primaryImg = imgFile else { return nil }

        let imgSize = Int64((try? primaryImg.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let (qh, pvtHead) = readHeadTailAndHash(url: primaryImg, fileSize: imgSize)
        var instances: [FileInstance] = [
            FileInstance(
                fileId: "file-\(qh.prefix(10))-0",
                relPath: "\(relPath)/\(primaryImg.lastPathComponent)",
                role: .primary,
                mimeType: mimeType(for: primaryImg.pathExtension.lowercased()),
                byteSize: imgSize,
                hashState: .pending
            )
        ]
        if let vid = vidFile {
            let vidSize = Int64((try? vid.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            instances.append(FileInstance(
                fileId: "file-\(qh.prefix(10))-lv",
                relPath: "\(relPath)/\(vid.lastPathComponent)",
                role: .liveVideo,
                mimeType: mimeType(for: vid.pathExtension.lowercased()),
                byteSize: vidSize,
                hashState: .pending
            ))
        }

        let meta = extractImageMetadata(url: primaryImg, ext: primaryImg.pathExtension.lowercased(), fallbackDate: modDate, isoFormatter: isoFormatter, headerSlice: pvtHead)
        let summary = AssetSummary(
            assetId: "temp:qh_\(qh)",
            originLibraryId: libraryId,
            mediaKind: .livePhoto,
            primaryFilename: pvtURL.lastPathComponent,
            capturedAt: meta.capturedAt,
            importedAt: importedAt,
            width: meta.width,
            height: meta.height,
            durationMs: 2600,
            locationLabel: meta.locationLabel,
            gpsLatitude: meta.gpsLatitude,
            gpsLongitude: meta.gpsLongitude,
            cameraMake: meta.cameraMake,
            cameraModel: meta.cameraModel,
            thumbRelPath: nil,
            isFavorite: false,
            rating: 0,
            isOnline: true,
            hashState: .pending,
            aiProvenanceKind: meta.aiProvenance,
            files: instances,
            signals: meta.signals
        )
        return ScannedAsset(
            summary: summary,
            primaryAbsPath: primaryImg.path,
            liveVideoAbsPath: vidFile?.path,
            rootId: rootId
        )
    }

    private static func buildVideoAsset(
        url: URL,
        relPath: String,
        ext: String,
        size: Int64,
        modDate: Date?,
        rootId: String,
        libraryId: String,
        importedAt: String,
        isoFormatter: ISO8601DateFormatter
    ) -> ScannedAsset {
        let qh = computeQuickHash(url: url, fileSize: size)
        let captured = modDate.map { isoFormatter.string(from: $0) }
        let file = FileInstance(
            fileId: "file-\(qh.prefix(10))-v0",
            relPath: relPath,
            role: .primary,
            mimeType: mimeType(for: ext),
            byteSize: size,
            hashState: .pending
        )
        let cameraHint: (String?, String?) = {
            let upper = url.lastPathComponent.uppercased()
            if upper.hasPrefix("DJI_") { return ("DJI", "DJI Camera") }
            if upper.hasPrefix("IMG_") { return ("Apple", "iPhone") }
            return (nil, nil)
        }()
        let provenance: AIProvenanceKind = (cameraHint.0 != nil || cameraHint.1 != nil) ? .cameraOriginal : .unknown
        let videoGeo = extractVideoGPS(url: url)
        let videoLocation = videoGeo.flatMap { LocationGeoService.offlinePlaceName(latitude: $0.latitude, longitude: $0.longitude) }
        let summary = AssetSummary(
            assetId: "temp:qh_\(qh)",
            originLibraryId: libraryId,
            mediaKind: .video,
            primaryFilename: url.lastPathComponent,
            capturedAt: captured,
            importedAt: importedAt,
            width: 1920,
            height: 1080,
            durationMs: nil,
            locationLabel: videoLocation,
            gpsLatitude: videoGeo?.latitude,
            gpsLongitude: videoGeo?.longitude,
            cameraMake: cameraHint.0,
            cameraModel: cameraHint.1,
            thumbRelPath: nil,
            isFavorite: false,
            rating: 0,
            isOnline: true,
            hashState: .pending,
            aiProvenanceKind: provenance,
            files: [file],
            signals: []
        )
        return ScannedAsset(summary: summary, primaryAbsPath: url.path, liveVideoAbsPath: nil, rootId: rootId)
    }

    private struct ImageMeta {
        let width: Int?
        let height: Int?
        let capturedAt: String?
        let cameraMake: String?
        let cameraModel: String?
        let locationLabel: String?
        let gpsLatitude: Double?
        let gpsLongitude: Double?
        let aiProvenance: AIProvenanceKind
        let signals: [AssetSignal]
    }

    private static func extractVideoGPS(url: URL) -> GeoCoordinate? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        for item in asset.commonMetadata where item.commonKey == .commonKeyLocation {
            if let str = item.stringValue, let coord = LocationGeoService.parseISO6709(str) {
                return coord
            }
        }
        return nil
    }

    private static func extractImageMetadata(
        url: URL,
        ext: String,
        fallbackDate: Date?,
        isoFormatter: ISO8601DateFormatter,
        headerSlice: Data
    ) -> ImageMeta {
        var width: Int?
        var height: Int?
        var capturedAt: String?
        var make: String?
        var model: String?
        var software: String?
        var locationLabel: String?
        var gpsLat: Double?
        var gpsLon: Double?

        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            width = props[kCGImagePropertyPixelWidth] as? Int
            height = props[kCGImagePropertyPixelHeight] as? Int

            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                software = (tiff[kCGImagePropertyTIFFSoftware] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let rawDate = (exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (exif[kCGImagePropertyExifDateTimeDigitized] as? String) {
                let offsetKey = exif[kCGImagePropertyExifDateTimeOriginal] == nil
                    ? "OffsetTimeDigitized" : "OffsetTimeOriginal"
                if let offset = exif[offsetKey as CFString] as? String, offset != "-00:00",
                   let instant = CatalogTime.exifDate(rawDate, offset: offset) {
                    capturedAt = isoFormatter.string(from: instant)
                } else {
                    capturedAt = parseExifDate(rawDate, isoFormatter: isoFormatter)
                }
            }

            if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
               let rawLat = gps[kCGImagePropertyGPSLatitude] as? Double,
               let rawLon = gps[kCGImagePropertyGPSLongitude] as? Double {
                let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String) ?? "N"
                let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String) ?? "E"
                let signedLat = latRef.uppercased() == "S" ? -abs(rawLat) : abs(rawLat)
                let signedLon = lonRef.uppercased() == "W" ? -abs(rawLon) : abs(rawLon)
                let coord = GeoCoordinate(latitude: signedLat, longitude: signedLon)
                if coord.isValid {
                    gpsLat = coord.latitude
                    gpsLon = coord.longitude
                    locationLabel = LocationGeoService.offlinePlaceName(latitude: coord.latitude, longitude: coord.longitude)
                        ?? String(format: "%.3f°%@, %.3f°%@", abs(signedLat), latRef, abs(signedLon), lonRef)
                }
            }
        }

        if capturedAt == nil, let fallbackDate {
            capturedAt = isoFormatter.string(from: fallbackDate)
        }

        let (provenance, signals) = AIProvenanceProbe.detect(
            filename: url.lastPathComponent,
            ext: ext,
            make: make,
            model: model,
            software: software,
            headerSlice: headerSlice
        )

        return ImageMeta(
            width: width,
            height: height,
            capturedAt: capturedAt,
            cameraMake: make,
            cameraModel: model,
            locationLabel: locationLabel,
            gpsLatitude: gpsLat,
            gpsLongitude: gpsLon,
            aiProvenance: provenance,
            signals: signals
        )
    }

    private static func readHeadTailAndHash(url: URL, fileSize: Int64) -> (hash: String, headSlice: Data) {
        let (head, tail) = readHeadAndTail(url: url, fileSize: fileSize)
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }
        if !head.isEmpty { hasher.update(data: head.prefix(8192)) }
        if !tail.isEmpty { hasher.update(data: tail) }
        let digest = hasher.finalize()
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return (hex, head)
    }

    private static func readHeadAndTail(url: URL, fileSize: Int64) -> (Data, Data) {
        var headSlice = Data()
        var tailSlice = Data()
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 96 * 1024) {
                headSlice = head
            }
            if fileSize > 112 * 1024 {
                try? handle.seek(toOffset: UInt64(fileSize - 16 * 1024))
                if let tail = try? handle.read(upToCount: 16 * 1024) {
                    tailSlice = tail
                }
            }
        }
        return (headSlice, tailSlice)
    }

    private static func parseExifDate(_ raw: String, isoFormatter: ISO8601DateFormatter) -> String? {
        let key = "potags.exif.dateformatter"
        let df: DateFormatter
        if let cached = Thread.current.threadDictionary[key] as? DateFormatter {
            df = cached
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: "en_US_POSIX")
            created.dateFormat = "yyyy:MM:dd HH:mm:ss"
            Thread.current.threadDictionary[key] = created
            df = created
        }
        if let date = df.date(from: raw) {
            return isoFormatter.string(from: date)
        }
        return nil
    }

    private static func computeQuickHash(url: URL, fileSize: Int64) -> String {
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 8192) {
                hasher.update(data: head)
            }
            if fileSize > 16384 {
                try? handle.seek(toOffset: UInt64(fileSize - 8192))
                if let tail = try? handle.read(upToCount: 8192) {
                    hasher.update(data: tail)
                }
            }
        }
        let digest = hasher.finalize()
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func relativePath(of url: URL, basePath: String) -> String {
        let full = url.standardizedFileURL.path
        if full.hasPrefix(basePath) {
            let trimmed = String(full.dropFirst(basePath.count))
            return trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        }
        return url.lastPathComponent
    }

    private static func directoryOrFileSize(url: URL, fm: FileManager) -> Int64 {
        guard let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        return children.reduce(0) { partial, child in
            partial + Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "heic", "heif": return "image/heic"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "dng": return "image/x-adobe-dng"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "tif", "tiff": return "image/tiff"
        default: return "application/octet-stream"
        }
    }
}
