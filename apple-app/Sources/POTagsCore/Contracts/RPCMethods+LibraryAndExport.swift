import Foundation

// MARK: - 2. library.create

public struct LibraryCreateParams: Codable, Sendable, Equatable {
    public let name: String
    public let dbDir: String
    public let initialRootPaths: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case dbDir = "db_dir"
        case initialRootPaths = "initial_root_paths"
    }

    public init(name: String, dbDir: String, initialRootPaths: [String]) {
        self.name = name
        self.dbDir = dbDir
        self.initialRootPaths = initialRootPaths
    }
}

public struct LibraryCreateResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let watchRootIds: [String]
    public let initialScanJobId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case watchRootIds = "watch_root_ids"
        case initialScanJobId = "initial_scan_job_id"
    }

    public init(libraryId: String, watchRootIds: [String], initialScanJobId: String) {
        self.libraryId = libraryId
        self.watchRootIds = watchRootIds
        self.initialScanJobId = initialScanJobId
    }
}

// MARK: - 3. library.mount_root

public struct LibraryMountRootParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let absPath: String
    public let displayName: String?
    public let autoIngestNew: Bool?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case absPath = "abs_path"
        case displayName = "display_name"
        case autoIngestNew = "auto_ingest_new"
    }

    public init(libraryId: String, absPath: String, displayName: String? = nil, autoIngestNew: Bool? = true) {
        self.libraryId = libraryId
        self.absPath = absPath
        self.displayName = displayName
        self.autoIngestNew = autoIngestNew
    }
}

public struct LibraryMountRootResult: Codable, Sendable, Equatable {
    public let rootId: String
    public let scanJobId: String

    enum CodingKeys: String, CodingKey {
        case rootId = "root_id"
        case scanJobId = "scan_job_id"
    }

    public init(rootId: String, scanJobId: String) {
        self.rootId = rootId
        self.scanJobId = scanJobId
    }
}

// MARK: - 4. library.merge

public struct LibraryMergeParams: Codable, Sendable, Equatable {
    public let targetLibraryId: String
    public let sourceLibraryDbPath: String

    enum CodingKeys: String, CodingKey {
        case targetLibraryId = "target_library_id"
        case sourceLibraryDbPath = "source_library_db_path"
    }

    public init(targetLibraryId: String, sourceLibraryDbPath: String) {
        self.targetLibraryId = targetLibraryId
        self.sourceLibraryDbPath = sourceLibraryDbPath
    }
}

public struct LibraryMergeResult: Codable, Sendable, Equatable {
    public let attachedLibraryId: String
    public let importedAssets: Int
    public let dedupedAssets: Int

    enum CodingKeys: String, CodingKey {
        case attachedLibraryId = "attached_library_id"
        case importedAssets = "imported_assets"
        case dedupedAssets = "deduped_assets"
    }

    public init(attachedLibraryId: String, importedAssets: Int, dedupedAssets: Int) {
        self.attachedLibraryId = attachedLibraryId
        self.importedAssets = importedAssets
        self.dedupedAssets = dedupedAssets
    }
}

// MARK: - 5. library.unmerge

public struct LibraryUnmergeParams: Codable, Sendable, Equatable {
    public let targetLibraryId: String
    public let attachedLibraryId: String
    public let exportDetachedDbPath: String?

    enum CodingKeys: String, CodingKey {
        case targetLibraryId = "target_library_id"
        case attachedLibraryId = "attached_library_id"
        case exportDetachedDbPath = "export_detached_db_path"
    }

    public init(targetLibraryId: String, attachedLibraryId: String, exportDetachedDbPath: String? = nil) {
        self.targetLibraryId = targetLibraryId
        self.attachedLibraryId = attachedLibraryId
        self.exportDetachedDbPath = exportDetachedDbPath
    }
}

public struct LibraryUnmergeResult: Codable, Sendable, Equatable {
    public let detachedAssets: Int
    public let detachedAlbums: Int

    enum CodingKeys: String, CodingKey {
        case detachedAssets = "detached_assets"
        case detachedAlbums = "detached_albums"
    }

    public init(detachedAssets: Int, detachedAlbums: Int) {
        self.detachedAssets = detachedAssets
        self.detachedAlbums = detachedAlbums
    }
}

// MARK: - 6. library.export_index

public struct LibraryExportIndexParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let outputPath: String
    public let includeThumbnails: Bool

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case outputPath = "output_path"
        case includeThumbnails = "include_thumbnails"
    }

    public init(libraryId: String, outputPath: String, includeThumbnails: Bool) {
        self.libraryId = libraryId
        self.outputPath = outputPath
        self.includeThumbnails = includeThumbnails
    }
}

public struct LibraryExportIndexResult: Codable, Sendable, Equatable {
    public let outputPath: String
    public let manifestBlake3: String

    enum CodingKeys: String, CodingKey {
        case outputPath = "output_path"
        case manifestBlake3 = "manifest_blake3"
    }

    public init(outputPath: String, manifestBlake3: String) {
        self.outputPath = outputPath
        self.manifestBlake3 = manifestBlake3
    }
}

// MARK: - 7. library.import_remap

public struct LibraryImportRemapParams: Codable, Sendable, Equatable {
    public let packagePath: String
    public let targetRootPaths: [String]
    public let autoLinkUntracked: Bool

    enum CodingKeys: String, CodingKey {
        case packagePath = "package_path"
        case targetRootPaths = "target_root_paths"
        case autoLinkUntracked = "auto_link_untracked"
    }

    public init(packagePath: String, targetRootPaths: [String], autoLinkUntracked: Bool) {
        self.packagePath = packagePath
        self.targetRootPaths = targetRootPaths
        self.autoLinkUntracked = autoLinkUntracked
    }
}

public struct LibraryImportRemapResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let remappedFiles: Int
    public let missingFiles: Int
    public let untrackedDiscoveredPaths: [String]

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case remappedFiles = "remapped_files"
        case missingFiles = "missing_files"
        case untrackedDiscoveredPaths = "untracked_discovered_paths"
    }

    public init(
        libraryId: String,
        remappedFiles: Int,
        missingFiles: Int,
        untrackedDiscoveredPaths: [String]
    ) {
        self.libraryId = libraryId
        self.remappedFiles = remappedFiles
        self.missingFiles = missingFiles
        self.untrackedDiscoveredPaths = untrackedDiscoveredPaths
    }
}

// MARK: - 15. export.create

public struct ExportCreateParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let assetIds: [String]
    public let mode: ExportMode
    public let targetPath: String
    public let passphraseRef: String?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case assetIds = "asset_ids"
        case mode
        case targetPath = "target_path"
        case passphraseRef = "passphrase_ref"
    }

    public init(
        libraryId: String,
        assetIds: [String],
        mode: ExportMode,
        targetPath: String,
        passphraseRef: String? = nil
    ) {
        self.libraryId = libraryId
        self.assetIds = assetIds
        self.mode = mode
        self.targetPath = targetPath
        self.passphraseRef = passphraseRef
    }
}

public struct ExportCreateResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let exportId: String
    public let recoveryKey: String?
    public let archivePath: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case exportId = "export_id"
        case recoveryKey = "recovery_key"
        case archivePath = "archive_path"
    }

    public init(
        jobId: String,
        exportId: String,
        recoveryKey: String? = nil,
        archivePath: String? = nil
    ) {
        self.jobId = jobId
        self.exportId = exportId
        self.recoveryKey = recoveryKey
        self.archivePath = archivePath
    }
}

// MARK: - 16. export.restore_encrypted

public struct ExportRestoreEncryptedParams: Codable, Sendable, Equatable {
    public let archivePath: String
    public let restoreDir: String
    public let passphraseRef: String

    enum CodingKeys: String, CodingKey {
        case archivePath = "archive_path"
        case restoreDir = "restore_dir"
        case passphraseRef = "passphrase_ref"
    }

    public init(archivePath: String, restoreDir: String, passphraseRef: String) {
        self.archivePath = archivePath
        self.restoreDir = restoreDir
        self.passphraseRef = passphraseRef
    }
}

public struct ExportRestoreEncryptedResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let restoredLibraryId: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case restoredLibraryId = "restored_library_id"
    }

    public init(jobId: String, restoredLibraryId: String) {
        self.jobId = jobId
        self.restoredLibraryId = restoredLibraryId
    }
}

// MARK: - Places Points & Push Event Subscription

public struct PlacesPointItem: Codable, Sendable, Identifiable, Hashable {
    public let assetId: String
    public let primaryFilename: String
    public let mediaKind: MediaKind
    public let capturedAt: String?
    public let importedAt: String
    public let locationLabel: String?
    public let gpsLatitude: Double
    public let gpsLongitude: Double
    public let thumbRelPath: String?
    public let isOnline: Bool

    public var id: String { assetId }

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case primaryFilename = "primary_filename"
        case mediaKind = "media_kind"
        case capturedAt = "captured_at"
        case importedAt = "imported_at"
        case locationLabel = "location_label"
        case gpsLatitude = "gps_latitude"
        case gpsLongitude = "gps_longitude"
        case thumbRelPath = "thumb_rel_path"
        case isOnline = "is_online"
    }

    public init(
        assetId: String,
        primaryFilename: String,
        mediaKind: MediaKind,
        capturedAt: String? = nil,
        importedAt: String,
        locationLabel: String? = nil,
        gpsLatitude: Double,
        gpsLongitude: Double,
        thumbRelPath: String? = nil,
        isOnline: Bool
    ) {
        self.assetId = assetId
        self.primaryFilename = primaryFilename
        self.mediaKind = mediaKind
        self.capturedAt = capturedAt
        self.importedAt = importedAt
        self.locationLabel = locationLabel
        self.gpsLatitude = gpsLatitude
        self.gpsLongitude = gpsLongitude
        self.thumbRelPath = thumbRelPath
        self.isOnline = isOnline
    }
}

public struct PlacesPointsParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let limit: Int?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case limit
    }

    public init(libraryId: String, limit: Int? = nil) {
        self.libraryId = libraryId
        self.limit = limit
    }
}

public struct PlacesPointsResult: Codable, Sendable, Equatable {
    public let items: [PlacesPointItem]
    public let totalCount: Int

    enum CodingKeys: String, CodingKey {
        case items
        case totalCount = "total_count"
    }

    public init(items: [PlacesPointItem], totalCount: Int) {
        self.items = items
        self.totalCount = totalCount
    }
}

public struct EventsSubscribeResult: Codable, Sendable, Equatable {
    public let subscribed: Bool

    public init(subscribed: Bool) {
        self.subscribed = subscribed
    }
}
