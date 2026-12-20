import Foundation

public struct OfflineAssetPartition: Sendable {
    public let online: [AssetSummary]
    public let offline: [AssetSummary]

    public init(online: [AssetSummary], offline: [AssetSummary]) {
        self.online = online
        self.offline = offline
    }
}

public struct OfflineAssetRowItem: Identifiable, Equatable, Sendable {
    public let assetId: String
    public let primaryFilename: String
    public let capturedAt: String?
    public let mediaKind: MediaKind
    public let durationMs: Int?
    public let volumeName: String
    public let thumbnailPath: String?

    public var id: String { assetId }

    public init(
        assetId: String,
        primaryFilename: String,
        capturedAt: String?,
        mediaKind: MediaKind,
        durationMs: Int?,
        volumeName: String,
        thumbnailPath: String?
    ) {
        self.assetId = assetId
        self.primaryFilename = primaryFilename
        self.capturedAt = capturedAt
        self.mediaKind = mediaKind
        self.durationMs = durationMs
        self.volumeName = volumeName
        self.thumbnailPath = thumbnailPath
    }
}

/// Pure helpers that keep offline assets isolated from primary galleries and counts,
/// and resolve human-readable external volume names for compact offline drawers.
public enum OfflineAssetPartitioner {
    public static let fallbackVolumeName = "外置盘"

    public static func shouldIsolateOffline(
        destinationAlbumId: String?,
        filterSourceIsOffline: Bool
    ) -> Bool {
        if destinationAlbumId == "smart-offline" || filterSourceIsOffline {
            return false
        }
        return true
    }

    public static func partition(
        _ assets: [AssetSummary],
        isolateOffline: Bool
    ) -> OfflineAssetPartition {
        guard isolateOffline else {
            return OfflineAssetPartition(online: assets, offline: [])
        }
        var online: [AssetSummary] = []
        var offline: [AssetSummary] = []
        online.reserveCapacity(assets.count)
        for asset in assets {
            if asset.isOnline {
                online.append(asset)
            } else {
                offline.append(asset)
            }
        }
        return OfflineAssetPartition(online: online, offline: offline)
    }

    public static func mediaCounts(for assets: [AssetSummary]) -> (total: Int, photos: Int, videos: Int) {
        var photos = 0
        var videos = 0
        for asset in assets {
            if asset.mediaKind == .video {
                videos += 1
            } else {
                photos += 1
            }
        }
        return (total: assets.count, photos: photos, videos: videos)
    }

    public static func onlineOnlyLibraryCount(
        roots: [WatchRootInfo],
        snapshotAssets: [AssetSummary]
    ) -> Int {
        if !snapshotAssets.isEmpty {
            return snapshotAssets.reduce(0) { $0 + ($1.isOnline ? 1 : 0) }
        }
        return roots.reduce(0) { partial, root in
            partial + (root.isOnline ? root.assetCount : 0)
        }
    }

    public static func extractVolumeName(fromPath path: String?) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let prefix = "/Volumes/"
        guard raw.hasPrefix(prefix) else { return nil }
        let remainder = raw.dropFirst(prefix.count)
        guard !remainder.isEmpty else { return nil }
        let volume = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first
        guard let volume, !volume.isEmpty else { return nil }
        return String(volume)
    }

    public static func buildRootsById(
        watchRoots: [WatchRootInfo],
        daemonRoots: [WatchRootInfo] = []
    ) -> [String: WatchRootInfo] {
        var rootsById: [String: WatchRootInfo] = [:]
        rootsById.reserveCapacity(watchRoots.count + daemonRoots.count)
        for root in daemonRoots {
            rootsById[root.rootId] = root
        }
        for root in watchRoots {
            rootsById[root.rootId] = root
        }
        return rootsById
    }

    public static func resolveVolumeName(
        for asset: AssetSummary,
        watchRoots: [WatchRootInfo],
        daemonRoots: [WatchRootInfo] = []
    ) -> String {
        let rootsById = buildRootsById(watchRoots: watchRoots, daemonRoots: daemonRoots)
        return resolveVolumeName(for: asset, rootsById: rootsById)
    }

    public static func resolveVolumeName(
        for asset: AssetSummary,
        rootsById: [String: WatchRootInfo]
    ) -> String {
        guard let files = asset.files, !files.isEmpty else {
            return fallbackVolumeName
        }
        // Two-pass lookup avoids allocating/sorting a copy of `files` per asset.
        for file in files where file.role == .primary {
            if let name = volumeName(for: file, rootsById: rootsById) {
                return name
            }
        }
        for file in files where file.role != .primary {
            if let name = volumeName(for: file, rootsById: rootsById) {
                return name
            }
        }
        return fallbackVolumeName
    }

    private static func volumeName(
        for file: FileInstance,
        rootsById: [String: WatchRootInfo]
    ) -> String? {
        if let name = extractVolumeName(fromPath: file.absPath) {
            return name
        }
        if let name = extractVolumeName(fromPath: file.rootAbsPath) {
            return name
        }
        if let rootId = file.rootId, let root = rootsById[rootId] {
            if let name = extractVolumeName(fromPath: root.absPath) {
                return name
            }
            let trimmed = root.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    public static func makeRowItem(
        from asset: AssetSummary,
        watchRoots: [WatchRootInfo],
        daemonRoots: [WatchRootInfo],
        previewDirectory: String?
    ) -> OfflineAssetRowItem {
        let rootsById = buildRootsById(watchRoots: watchRoots, daemonRoots: daemonRoots)
        return makeRowItem(from: asset, rootsById: rootsById, previewDirectory: previewDirectory)
    }

    public static func makeRowItem(
        from asset: AssetSummary,
        rootsById: [String: WatchRootInfo],
        previewDirectory: String?
    ) -> OfflineAssetRowItem {
        let thumbPath = previewDirectory.flatMap {
            DaemonLibraryBinding.thumbnailPath(relativePath: asset.thumbRelPath, directory: $0)
        }
        let volumeName = resolveVolumeName(for: asset, rootsById: rootsById)
        return OfflineAssetRowItem(
            assetId: asset.assetId,
            primaryFilename: asset.primaryFilename,
            capturedAt: asset.capturedAt ?? asset.importedAt,
            mediaKind: asset.mediaKind,
            durationMs: asset.durationMs,
            volumeName: volumeName,
            thumbnailPath: thumbPath
        )
    }

    public static func makeRowItems(
        from assets: [AssetSummary],
        watchRoots: [WatchRootInfo],
        daemonRoots: [WatchRootInfo] = [],
        previewDirectory: String?
    ) -> [OfflineAssetRowItem] {
        guard !assets.isEmpty else { return [] }
        let rootsById = buildRootsById(watchRoots: watchRoots, daemonRoots: daemonRoots)
        return assets.map { makeRowItem(from: $0, rootsById: rootsById, previewDirectory: previewDirectory) }
    }

    public static func reconcileSmartAlbumsForOnlineOnly(
        _ albums: [AlbumSummary],
        allAssets: [AssetSummary],
        favoritePeopleCount: Int
    ) -> [AlbumSummary] {
        guard !albums.isEmpty else { return albums }
        var onlineTotal = 0
        var photoOnly = 0
        var videoOnly = 0
        var camera = 0
        var ai = 0
        var ocr = 0
        var qr = 0
        var docsReceipts = 0
        var offline = 0
        var fav = 0
        var dup = 0
        var blurry = 0
        var privacyReview = 0

        for asset in allAssets {
            if !asset.isOnline {
                offline += 1
                continue
            }
            onlineTotal += 1
            if asset.mediaKind == .video { videoOnly += 1 } else { photoOnly += 1 }
            if asset.aiProvenanceKind == .cameraOriginal || asset.aiProvenanceKind == .c2paVerified {
                camera += 1
            } else if asset.aiProvenanceKind == .aiGenerated || asset.aiProvenanceKind == .aiAssisted {
                ai += 1
            }
            if asset.hasOCRText { ocr += 1 }
            if asset.isFavorite { fav += 1 }
            if let signals = asset.signals {
                if signals.contains(where: { $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true }) {
                    dup += 1
                }
                if signals.contains(where: { $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true }) {
                    blurry += 1
                }
                if signals.contains(where: { $0.signalType == "qr_code" && $0.payloadJson?.objectValue?["has_qr_code"]?.boolValue == true }) {
                    qr += 1
                }
                if let privObj = signals.first(where: { $0.extractorName == "potags_privacy_guard" })?.payloadJson?.objectValue {
                    if privObj["is_document_or_receipt"]?.boolValue == true { docsReceipts += 1 }
                    if privObj["suggest_vault"]?.boolValue == true { privacyReview += 1 }
                }
            }
        }

        return albums.map { album in
            var copy = album
            switch album.albumId {
            case "smart-photos": copy.assetCount = photoOnly
            case "smart-videos": copy.assetCount = videoOnly
            case "smart-recent": copy.assetCount = min(onlineTotal, 50)
            case "smart-camera": copy.assetCount = camera
            case "smart-ai-generated": copy.assetCount = ai
            case "smart-has-ocr": copy.assetCount = ocr
            case "smart-qrcodes": copy.assetCount = qr
            case "smart-documents-receipts": copy.assetCount = docsReceipts
            case "smart-offline": copy.assetCount = offline
            case "smart-favorites": copy.assetCount = fav + favoritePeopleCount
            case "smart-duplicates": copy.assetCount = dup
            case "smart-blurry": copy.assetCount = blurry
            case "smart-privacy-review": copy.assetCount = privacyReview
            default: break
            }
            return copy
        }
    }

    public static func reconcileUserAlbumsForOnlineOnly(
        _ albums: [AlbumSummary],
        allAssets: [AssetSummary],
        albumMembers: [String: Set<String>]
    ) -> [AlbumSummary] {
        guard !albums.isEmpty, !albumMembers.isEmpty else { return albums }
        let onlineIds = Set(allAssets.lazy.filter(\.isOnline).map(\.assetId))
        return albums.map { album in
            guard let members = albumMembers[album.albumId] else { return album }
            var copy = album
            copy.assetCount = members.reduce(0) { $0 + (onlineIds.contains($1) ? 1 : 0) }
            return copy
        }
    }
}
