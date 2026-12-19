import Testing
import Foundation
@testable import POTagsCore

@Suite("Offline Asset Isolation, Online-Only Counts & Volume Name Resolution")
struct OfflineIsolationTests {
    private func makeAsset(
        id: String,
        filename: String = "IMG_0001.JPG",
        kind: MediaKind = .photo,
        isOnline: Bool = true,
        isFavorite: Bool = false,
        hasOCR: Bool = false,
        aiKind: AIProvenanceKind = .cameraOriginal,
        files: [FileInstance]? = nil
    ) -> AssetSummary {
        var signals: [AssetSignal] = []
        if hasOCR {
            signals.append(AssetSignal(
                signalType: "ocr_text",
                extractorName: "apple_vision_ocr",
                textSummary: "Receipt 2026"
            ))
        }
        return AssetSummary(
            assetId: id,
            originLibraryId: "lib-main",
            mediaKind: kind,
            primaryFilename: filename,
            capturedAt: "2026-10-01T12:00:00Z",
            importedAt: "2026-10-01T12:05:00Z",
            width: 4000,
            height: 3000,
            durationMs: kind == .video ? 12000 : nil,
            locationLabel: nil,
            gpsLatitude: nil,
            gpsLongitude: nil,
            cameraMake: "Apple",
            cameraModel: "iPhone 17 Pro",
            thumbRelPath: "thumbs/\(id).jpg",
            isFavorite: isFavorite,
            rating: 0,
            isOnline: isOnline,
            hashState: .verified,
            aiProvenanceKind: aiKind,
            files: files,
            signals: signals.isEmpty ? nil : signals
        )
    }

    @Test("shouldIsolateOffline isolates everywhere except smart-offline and explicit offline filter")
    func isolationPolicy() {
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: nil, filterSourceIsOffline: false) == true)
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: "smart-photos", filterSourceIsOffline: false) == true)
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: "smart-favorites", filterSourceIsOffline: false) == true)
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: "user-album-1", filterSourceIsOffline: false) == true)
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: "smart-offline", filterSourceIsOffline: false) == false)
        #expect(OfflineAssetPartitioner.shouldIsolateOffline(destinationAlbumId: nil, filterSourceIsOffline: true) == false)
    }

    @Test("partition splits online and offline while preserving relative order")
    func partitionPreservesOrder() {
        let input = [
            makeAsset(id: "a1", isOnline: true),
            makeAsset(id: "a2", isOnline: false),
            makeAsset(id: "a3", kind: .video, isOnline: true),
            makeAsset(id: "a4", isOnline: false),
            makeAsset(id: "a5", isOnline: true)
        ]

        let isolated = OfflineAssetPartitioner.partition(input, isolateOffline: true)
        #expect(isolated.online.map(\.assetId) == ["a1", "a3", "a5"])
        #expect(isolated.offline.map(\.assetId) == ["a2", "a4"])

        let counts = OfflineAssetPartitioner.mediaCounts(for: isolated.online)
        #expect(counts.total == 3)
        #expect(counts.photos == 2)
        #expect(counts.videos == 1)

        let explicitOfflineView = OfflineAssetPartitioner.partition(input, isolateOffline: false)
        #expect(explicitOfflineView.online.map(\.assetId) == ["a1", "a2", "a3", "a4", "a5"])
        #expect(explicitOfflineView.offline.isEmpty)
    }

    @Test("onlineOnlyLibraryCount ignores offline roots and offline snapshot assets")
    func onlineOnlyLibraryCount() {
        let roots = [
            WatchRootInfo(rootId: "r-online", originLibraryId: "lib", displayName: "Internal", absPath: "/Users/test/Photos", isOnline: true, assetCount: 120),
            WatchRootInfo(rootId: "r-offline", originLibraryId: "lib", displayName: "Seagate", absPath: "/Volumes/Seagate/Archive", isOnline: false, assetCount: 450)
        ]

        // When no snapshot is loaded yet (RPC initial load), only online roots contribute.
        #expect(OfflineAssetPartitioner.onlineOnlyLibraryCount(roots: roots, snapshotAssets: []) == 120)

        // When full snapshot exists, exact online asset count wins.
        let snapshot = [
            makeAsset(id: "1", isOnline: true),
            makeAsset(id: "2", isOnline: false),
            makeAsset(id: "3", isOnline: true),
            makeAsset(id: "4", isOnline: false),
            makeAsset(id: "5", isOnline: false)
        ]
        #expect(OfflineAssetPartitioner.onlineOnlyLibraryCount(roots: roots, snapshotAssets: snapshot) == 2)
    }

    @Test("extractVolumeName and resolveVolumeName handle /Volumes paths, root lookup, and fallback")
    func volumeNameResolution() {
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Volumes/Seagate/Photos/2026/IMG_001.JPG") == "Seagate")
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Volumes/My Passport/Trips/a.heic") == "My Passport")
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Volumes/ZHUOLIN") == "ZHUOLIN")
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Volumes/ZHUOLIN/") == "ZHUOLIN")
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Volumes/") == nil)
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: "/Users/alice/Pictures/a.jpg") == nil)
        #expect(OfflineAssetPartitioner.extractVolumeName(fromPath: nil) == nil)

        let watchRoots = [
            WatchRootInfo(rootId: "root-seagate", originLibraryId: "lib", displayName: "Trips", absPath: "/Volumes/Seagate/Trips", isOnline: false, assetCount: 10),
            WatchRootInfo(rootId: "root-local", originLibraryId: "lib", displayName: "桌面相册", absPath: "/Users/alice/Desktop/Albums", isOnline: false, assetCount: 3)
        ]
        let daemonRoots = [
            WatchRootInfo(rootId: "root-daemon", originLibraryId: "lib", displayName: "Archive", absPath: "/Volumes/ZHUOLIN/Archive", isOnline: false, assetCount: 25)
        ]

        let fromAbsPath = makeAsset(
            id: "v1",
            isOnline: false,
            files: [FileInstance(fileId: "f1", relPath: "IMG.JPG", role: .primary, mimeType: "image/jpeg", byteSize: 100, hashState: .verified, absPath: "/Volumes/WD_BLACK/DCIM/IMG.JPG")]
        )
        #expect(OfflineAssetPartitioner.resolveVolumeName(for: fromAbsPath, watchRoots: watchRoots, daemonRoots: daemonRoots) == "WD_BLACK")

        let fromRootId = makeAsset(
            id: "v2",
            isOnline: false,
            files: [FileInstance(fileId: "f2", relPath: "IMG.JPG", role: .primary, mimeType: "image/jpeg", byteSize: 100, hashState: .verified, rootId: "root-seagate")]
        )
        #expect(OfflineAssetPartitioner.resolveVolumeName(for: fromRootId, watchRoots: watchRoots, daemonRoots: daemonRoots) == "Seagate")

        let fromDaemonRootId = makeAsset(
            id: "v3",
            isOnline: false,
            files: [FileInstance(fileId: "f3", relPath: "IMG.JPG", role: .primary, mimeType: "image/jpeg", byteSize: 100, hashState: .verified, rootId: "root-daemon")]
        )
        #expect(OfflineAssetPartitioner.resolveVolumeName(for: fromDaemonRootId, watchRoots: watchRoots, daemonRoots: daemonRoots) == "ZHUOLIN")

        let fromLocalDisplayName = makeAsset(
            id: "v4",
            isOnline: false,
            files: [FileInstance(fileId: "f4", relPath: "IMG.JPG", role: .primary, mimeType: "image/jpeg", byteSize: 100, hashState: .verified, rootId: "root-local")]
        )
        #expect(OfflineAssetPartitioner.resolveVolumeName(for: fromLocalDisplayName, watchRoots: watchRoots, daemonRoots: daemonRoots) == "桌面相册")

        let fallback = makeAsset(id: "v5", isOnline: false, files: nil)
        #expect(OfflineAssetPartitioner.resolveVolumeName(for: fallback, watchRoots: watchRoots, daemonRoots: daemonRoots) == "外置盘")
    }

    @Test("reconcileSmartAlbumsForOnlineOnly and reconcileUserAlbumsForOnlineOnly exclude offline items")
    func albumCountsExcludeOffline() {
        let assets = [
            makeAsset(id: "p1", kind: .photo, isOnline: true, isFavorite: true, hasOCR: true),
            makeAsset(id: "p2", kind: .photo, isOnline: false, isFavorite: true, hasOCR: true),
            makeAsset(id: "v1", kind: .video, isOnline: true, isFavorite: false),
            makeAsset(id: "v2", kind: .video, isOnline: false, isFavorite: true)
        ]

        let smart = [
            AlbumSummary(albumId: "smart-photos", title: "照片", albumKind: .smartCategory, systemSymbol: "photo", assetCount: 99),
            AlbumSummary(albumId: "smart-videos", title: "视频", albumKind: .smartCategory, systemSymbol: "video", assetCount: 99),
            AlbumSummary(albumId: "smart-recent", title: "最近导入", albumKind: .smartCategory, systemSymbol: "clock", assetCount: 99),
            AlbumSummary(albumId: "smart-has-ocr", title: "含文字", albumKind: .smartCategory, systemSymbol: "text.viewfinder", assetCount: 99),
            AlbumSummary(albumId: "smart-favorites", title: "个人收藏", albumKind: .smartCategory, systemSymbol: "heart", assetCount: 99),
            AlbumSummary(albumId: "smart-offline", title: "离线项目", albumKind: .smartCategory, systemSymbol: "externaldrive.badge.minus", assetCount: 0)
        ]

        let reconciledSmart = OfflineAssetPartitioner.reconcileSmartAlbumsForOnlineOnly(
            smart,
            allAssets: assets,
            favoritePeopleCount: 2
        )
        let byId = Dictionary(uniqueKeysWithValues: reconciledSmart.map { ($0.albumId, $0.assetCount) })
        #expect(byId["smart-photos"] == 1)
        #expect(byId["smart-videos"] == 1)
        #expect(byId["smart-recent"] == 2)
        #expect(byId["smart-has-ocr"] == 1)
        #expect(byId["smart-favorites"] == 3) // 1 online favorite photo + 2 favorite people
        #expect(byId["smart-offline"] == 2)   // dedicated offline album counts offline items

        let user = [
            AlbumSummary(albumId: "u1", title: "Travel", albumKind: .userManual, systemSymbol: "photo.stack", assetCount: 4)
        ]
        let reconciledUser = OfflineAssetPartitioner.reconcileUserAlbumsForOnlineOnly(
            user,
            allAssets: assets,
            albumMembers: ["u1": ["p1", "p2", "v1", "v2"]]
        )
        #expect(reconciledUser.first?.assetCount == 2)
    }

    @Test("LocalInteractiveBackend albumsList excludes offline items from primary and user album counts")
    func backendAlbumsListExcludesOffline() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures()
        let before = try await backend.albumsList(AlbumsListParams(libraryId: "lib-0001-main"))
        let beforeOffline = before.smartAlbums.first(where: { $0.albumId == "smart-offline" })?.assetCount ?? 0
        #expect(beforeOffline > 0)

        let allAssets = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 100)).items
        let onlineTotal = allAssets.filter(\.isOnline).count
        let onlinePhotos = allAssets.filter { $0.isOnline && $0.mediaKind != .video }.count
        let onlineVideos = allAssets.filter { $0.isOnline && $0.mediaKind == .video }.count

        #expect(before.smartAlbums.first(where: { $0.albumId == "smart-photos" })?.assetCount == onlinePhotos)
        #expect(before.smartAlbums.first(where: { $0.albumId == "smart-videos" })?.assetCount == onlineVideos)
        #expect(before.smartAlbums.first(where: { $0.albumId == "smart-recent" })?.assetCount == min(onlineTotal, 50))

        // Add both an online and an offline asset to a user album and verify online-only count.
        if let onlineId = allAssets.first(where: \.isOnline)?.assetId,
           let offlineId = allAssets.first(where: { !$0.isOnline })?.assetId {
            let album = await backend.createUserAlbum(title: "Mixed")
            await backend.addAssets([onlineId, offlineId], toAlbum: album.albumId)
            let after = try await backend.albumsList(AlbumsListParams(libraryId: "lib-0001-main"))
            #expect(after.userAlbums.first(where: { $0.albumId == album.albumId })?.assetCount == 1)
        }
    }
}
