import Foundation
import CoreGraphics
import Testing
@testable import POTagsCore

private func resolveFixturesDir() -> URL {
    let thisFile = URL(fileURLWithPath: #filePath)
    return thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("contracts/fixtures", isDirectory: true)
}

@Suite("Interaction & State Machine Regression Tests")
struct InteractionRegressionTests {
    @Test("Golden fixtures populate people cluster and person rename syncs asset signals")
    func peopleFlowAndRenameConsistency() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)

        let peopleBefore = await backend.listPeople()
        #expect(!peopleBefore.isEmpty)
        let firstPerson = peopleBefore[0]
        let assetsBefore = await backend.assetsForPerson(personId: firstPerson.personId)
        #expect(!assetsBefore.isEmpty)

        // Rename person and confirm both cluster AND asset person_tag signal stay synchronized
        await backend.renamePerson(personId: firstPerson.personId, newName: "林灏灏")
        let peopleAfter = await backend.listPeople()
        #expect(peopleAfter.first(where: { $0.personId == firstPerson.personId })?.name == "林灏灏")

        let detail = try await backend.assetsDetail(AssetsDetailParams(assetId: assetsBefore[0].assetId))
        let signalNames = detail.signals
            .filter { $0.signalType == "person_tag" }
            .flatMap { $0.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        #expect(signalNames.contains("林灏灏"))
    }

    @Test("User album create with assets, rename, remove assets, and delete lifecycle")
    func userAlbumFullLifecycle() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id

        let list = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 10))
        let sampleIds = list.items.prefix(2).map(\.assetId)
        #expect(sampleIds.count == 2)

        let album = await backend.createUserAlbum(title: "测试精选")
        await backend.addAssets(sampleIds, toAlbum: album.albumId)

        let inAlbum = try await backend.assetsList(AssetsListParams(libraryId: libId, albumId: album.albumId, limit: 50))
        #expect(inAlbum.totalCount == 2)

        await backend.renameUserAlbum(albumId: album.albumId, newTitle: "已改名精选")
        let albumsAfterRename = try await backend.albumsList(AlbumsListParams(libraryId: libId))
        #expect(albumsAfterRename.userAlbums.contains(where: { $0.albumId == album.albumId && $0.title == "已改名精选" }))

        await backend.removeAssets([sampleIds[0]], fromAlbum: album.albumId)
        let inAlbumAfterRemove = try await backend.assetsList(AssetsListParams(libraryId: libId, albumId: album.albumId, limit: 50))
        #expect(inAlbumAfterRemove.totalCount == 1)

        await backend.deleteUserAlbum(albumId: album.albumId)
        let albumsAfterDelete = try await backend.albumsList(AlbumsListParams(libraryId: libId))
        #expect(!albumsAfterDelete.userAlbums.contains(where: { $0.albumId == album.albumId }))
    }

    @Test("Background jobs respect paused policy and advance when active")
    func backgroundJobsPolicyAndTickProgression() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id

        _ = try await backend.jobsSetPolicy(JobsSetPolicyParams(libraryId: libId, policy: .paused))
        let pausedBefore = try await backend.jobsStatus(JobsStatusParams(libraryId: libId))
        await backend.tickBackgroundJobs()
        let pausedAfter = try await backend.jobsStatus(JobsStatusParams(libraryId: libId))
        #expect(pausedAfter.overallProgress == pausedBefore.overallProgress)

        _ = try await backend.jobsSetPolicy(JobsSetPolicyParams(libraryId: libId, policy: .immediate))
        await backend.tickBackgroundJobs()
        let activeAfter = try await backend.jobsStatus(JobsStatusParams(libraryId: libId))
        #expect(activeAfter.overallProgress > pausedAfter.overallProgress)
    }

    @Test("Watch root removal cleanly prunes indexed assets without touching disk")
    func watchRootRemovalPrunesIndex() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id

        let beforeCount = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 50)).totalCount
        #expect(beforeCount == 4)

        await backend.removeWatchRoot(rootId: "root-ext-archive")
        let afterCount = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 50)).totalCount
        #expect(afterCount == 3)
    }

    @Test("ThumbnailCache handles cancellation and nonexistent paths safely")
    func thumbnailCacheCancellationSafety() async {
        let cache = ThumbnailCache(diskCachePath: nil)
        let task = Task {
            await cache.thumbnail(
                for: "/nonexistent/potags-test-image.heic",
                mediaKind: .photo,
                maxPixelSize: 320,
                priority: .visible
            )
        }
        task.cancel()
        let img = await task.value
        #expect(img == nil)
    }

    @Test("Person favorite toggle updates smart-favorites count and search matches person names")
    func personFavoriteAndSearch() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id

        let peopleBefore = await backend.listPeople()
        #expect(!peopleBefore.isEmpty)
        let target = peopleBefore[0]

        let albumsBefore = try await backend.albumsList(AlbumsListParams(libraryId: libId))
        let favBefore = albumsBefore.smartAlbums.first(where: { $0.albumId == "smart-favorites" })?.assetCount ?? 0

        let nowFav = await backend.togglePersonFavorite(personId: target.personId)
        #expect(nowFav == true)

        let albumsAfter = try await backend.albumsList(AlbumsListParams(libraryId: libId))
        let favAfter = albumsAfter.smartAlbums.first(where: { $0.albumId == "smart-favorites" })?.assetCount ?? 0
        #expect(favAfter == favBefore + 1)

        let nowUnfav = await backend.togglePersonFavorite(personId: target.personId)
        #expect(nowUnfav == false)
    }

    @Test("tickBackgroundJobs returns newly completed jobs for completion toast dispatch")
    func tickReturnsCompletedJobs() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id
        _ = try await backend.jobsSetPolicy(JobsSetPolicyParams(libraryId: libId, policy: .immediate))

        var completedTitles: [String] = []
        for _ in 0..<40 {
            let done = await backend.tickBackgroundJobs()
            completedTitles.append(contentsOf: done.map(\.title))
        }
        #expect(!completedTitles.isEmpty)
    }

    @Test("removeAssetFromPerson unassigns a single asset and smart-duplicates/smart-blurry albums filter backend signals")
    func personUnassignAndNewSmartAlbums() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id

        let people = await backend.listPeople()
        #expect(!people.isEmpty)
        let person = people[0]
        if let firstAssetId = person.assetIds.first {
            let removed = await backend.removeAssetFromPerson(assetId: firstAssetId, personId: person.personId)
            #expect(removed == true)
            let updatedAssets = await backend.assetsForPerson(personId: person.personId)
            #expect(!updatedAssets.contains(where: { $0.assetId == firstAssetId }))
        }

        let allAssets = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 10)).items
        #expect(allAssets.count >= 2)
        let dupAssetId = allAssets[0].assetId
        let blurryAssetId = allAssets[1].assetId

        _ = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: dupAssetId,
                signalType: "phash",
                extractorName: "potags_dedup",
                extractorVersion: "1",
                confidence: 0.96,
                textSummary: "重复组 #dup-1",
                payloadJson: .object(["is_duplicate": .bool(true), "group_id": .string("dup-1"), "recommended_keep": .bool(true)])
            )
        )
        _ = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: blurryAssetId,
                signalType: "quality_score",
                extractorName: "potags_quality",
                extractorVersion: "1",
                confidence: 0.25,
                textSummary: "画面模糊",
                payloadJson: .object(["is_blurry": .bool(true), "sharpness_score": .number(18.5)])
            )
        )

        let albums = try await backend.albumsList(AlbumsListParams(libraryId: libId))
        let dupAlbum = albums.smartAlbums.first(where: { $0.albumId == "smart-duplicates" })
        let blurryAlbum = albums.smartAlbums.first(where: { $0.albumId == "smart-blurry" })
        #expect(dupAlbum?.assetCount == 1)
        #expect(blurryAlbum?.assetCount == 1)

        let dupItems = try await backend.assetsList(AssetsListParams(libraryId: libId, albumId: "smart-duplicates", limit: 20)).items
        let blurryItems = try await backend.assetsList(AssetsListParams(libraryId: libId, albumId: "smart-blurry", limit: 20)).items
        #expect(dupItems.map(\.assetId) == [dupAssetId])
        #expect(blurryItems.map(\.assetId) == [blurryAssetId])
    }

    @Test("buildInitialLocalJobs exposes all background stages including quality_dedup, semantic_embed, and video_timeline")
    func initialLocalJobsIncludeNewBackendStages() async {
        let backend = LocalInteractiveBackend()
        let jobs = await backend.buildInitialLocalJobs(
            totalCount: 12,
            photoCount: 10,
            videoCount: 2,
            blakeProcessed: 4,
            aiProcessed: 6,
            firstPendingName: "IMG_0001.HEIC",
            policy: .idleOnly,
            nowISO: "2026-12-13T14:30:00Z"
        )
        let types = Set(jobs.map(\.jobType))
        #expect(types.contains("quick_scan"))
        #expect(types.contains("blake3_hash"))
        #expect(types.contains("ai_provenance"))
        #expect(types.contains("ocr_extract"))
        #expect(types.contains("face_cluster"))
        #expect(types.contains("quality_dedup"))
        #expect(types.contains("semantic_embed"))
        #expect(types.contains("video_timeline"))

        let semJob = jobs.first(where: { $0.jobType == "semantic_embed" })
        #expect(semJob?.status == .queued)
        #expect(semJob?.currentItemLabel != "未启用扩展组件")
    }

    @Test("LocalAnalysisCacheStore persists OCR, empty-OCR, quality/phash, and empty-face markers across restarts")
    func localAnalysisCacheStoreRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let writer = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        let block = VisionTextBlock(id: "b1", text: "杭州西湖", confidence: 0.96, normalizedRect: FaceNormalizedRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1))
        let ocrRes = VisionOCRResult(lines: ["杭州西湖"], blocks: [block], averageConfidence: 0.96)
        await writer.setOCREntry(CachedOCREntry(result: ocrRes), for: "/p/a.jpg|100|1000")
        await writer.setOCREntry(.empty, for: "/p/b.jpg|200|1000")

        let qSample = LocalMediaQualitySample(
            assetId: "old-id",
            dhash64: 0x1234_5678_9abc_def0,
            ahash64: 0x0fed_cba9_8765_4321,
            sharpnessScore: 88.5,
            exposureScore: 0.82,
            overallScore: 0.79,
            isBlurry: false,
            blurReason: "none",
            pixelArea: 12_000_000
        )
        await writer.setQualitySample(qSample, for: "/p/a.jpg|100|1000")
        await writer.setFaceSamples([], for: "/p/b.jpg|200|1000")
        await writer.flush()

        // Reload with a brand-new instance (simulating full app restart)
        let reader = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        let restoredOCR = await reader.ocrEntry(for: "/p/a.jpg|100|1000")
        #expect(restoredOCR?.hasText == true)
        #expect(restoredOCR?.fullText == "杭州西湖")
        #expect(restoredOCR?.blocks.count == 1)

        let restoredEmptyOCR = await reader.ocrEntry(for: "/p/b.jpg|200|1000")
        #expect(restoredEmptyOCR?.hasText == false)

        let restoredQ = await reader.qualitySample(for: "/p/a.jpg|100|1000", remappedAssetId: "new-id")
        #expect(restoredQ?.assetId == "new-id")
        #expect(restoredQ?.dhash64 == qSample.dhash64)
        #expect(restoredQ?.sharpnessScore == 88.5)

        let restoredEmptyFaces = await reader.faceSamples(for: "/p/b.jpg|200|1000", remappedAssetId: "new-b")
        #expect(restoredEmptyFaces?.isEmpty == true)
        let uncachedFaces = await reader.faceSamples(for: "/p/c.jpg|300|1000", remappedAssetId: "new-c")
        #expect(uncachedFaces == nil)
    }

    @Test("PriorityDecodeLimiter keeps activePrefetch slot counts exact when a prefetch waiter is promoted to visible")
    func decodeLimiterPromotionAccounting() async {
        let limiter = PriorityDecodeLimiter(maxTotal: 1, maxPrefetch: 1, maxRaw: 1)
        let blockerId = UUID()
        let promotedId = UUID()

        let blockerLease = await limiter.acquire(waiterId: blockerId, priority: .visible, isRaw: false)
        #expect(blockerLease != nil)

        let promotedTask = Task {
            await limiter.acquire(waiterId: promotedId, priority: .prefetch, isRaw: false)
        }
        try? await Task.sleep(for: .milliseconds(25))

        await limiter.promoteToVisible(waiterId: promotedId)
        if let blockerLease {
            await limiter.release(blockerLease)
        }

        let promotedLease = await promotedTask.value
        #expect(promotedLease != nil)
        #expect(promotedLease?.wasPrefetch == false)
        if let promotedLease {
            await limiter.release(promotedLease)
        }

        let counts = await limiter.activeCountsForTesting()
        #expect(counts.total == 0)
        #expect(counts.prefetch == 0)
        #expect(counts.raw == 0)
    }

    @Test("ThumbnailCache fastLowercasedExtension and face crop memory cache work accurately")
    func thumbnailFastExtensionAndFaceCache() throws {
        #expect(ThumbnailCache.fastLowercasedExtension(of: "/a/b/IMG_1024.DNG") == "dng")
        #expect(ThumbnailCache.fastLowercasedExtension(of: "/a/folder.with.dots/noext") == "")
        #expect(ThumbnailCache.fastLowercasedExtension(of: "photo.HEIC") == "heic")

        let cache = ThumbnailCache(diskCachePath: nil)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let img = ctx.makeImage() else {
            Issue.record("Failed to create test CGImage")
            return
        }

        let rect = FaceNormalizedRect(x: 0.25, y: 0.20, width: 0.30, height: 0.35)
        #expect(cache.cachedFaceImage(for: "/test/a.jpg", maxPixelSize: 360, faceRect: rect) == nil)
        cache.storeFaceImage(img, for: "/test/a.jpg", maxPixelSize: 360, faceRect: rect)
        let hit = cache.cachedFaceImage(for: "/test/a.jpg", maxPixelSize: 360, faceRect: rect)
        #expect(hit?.width == 8)
    }

    @Test("LocalAnalysisCacheStore batch restore and LocalInteractiveBackend batch OCR search corpus invalidation")
    func batchCacheRestoreAndSearchCorpusInvalidation() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("batch-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        let block = VisionTextBlock(id: "b2", text: "西湖十景门票", confidence: 0.95, normalizedRect: FaceNormalizedRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2))
        await store.setOCREntry(CachedOCREntry(result: VisionOCRResult(lines: ["西湖十景门票"], blocks: [block], averageConfidence: 0.95)), for: "k1")
        await store.setOCREntry(.empty, for: "k2")
        await store.flush()

        let reader = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        let batchOCR = await reader.batchOCREntries(for: ["k1", "k2", "k3"])
        #expect(batchOCR.count == 2)
        #expect(batchOCR["k1"]?.fullText == "西湖十景门票")
        #expect(batchOCR["k2"]?.hasText == false)

        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id
        let assets = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 10)).items
        let targetId = try #require(assets.last?.assetId)

        // Prime search corpus cache first
        let before = try await backend.searchQuery(SearchQueryParams(libraryId: libId, query: "西湖十景门票", limit: 10))
        #expect(before.totalMatched == 0)

        // Batch-apply cached OCR signal and verify search corpus cache is invalidated immediately
        let applied = await backend.applyBatchOCRSignals([
            (assetId: targetId, lines: ["西湖十景门票"], confidence: 0.95, fullText: "西湖十景门票")
        ])
        #expect(applied[targetId]?.signalType == "ocr_text")

        let after = try await backend.searchQuery(SearchQueryParams(libraryId: libId, query: "西湖十景门票", limit: 10))
        #expect(after.totalMatched == 1)
        #expect(after.items.first?.assetId == targetId)
    }

    @Test("user_tags supports add, set_note, reject auto-tag stripping, searchability, and disk cache persistence")
    func userTagsAndNotesLifecycle() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id
        let assets = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 10)).items
        let targetId = try #require(assets.first?.assetId)

        // Seed an auto-tag signal first
        _ = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: targetId,
                signalType: "exif_extended",
                extractorName: "potags_auto_tags",
                extractorVersion: "1",
                confidence: 0.14,
                textSummary: "海边日落 摩托车",
                payloadJson: .object([
                    "tags": .array([
                        .object(["tag": .string("海边日落"), "category": .string("scene"), "score": .number(0.14), "source": .string("siglip2_zeroshot")]),
                        .object(["tag": .string("摩托车"), "category": .string("object"), "score": .number(0.11), "source": .string("siglip2_zeroshot")])
                    ])
                ])
            )
        )

        // 1. Add user tag + note
        let addRes = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: targetId,
                signalType: "exif_extended",
                extractorName: "user_tags",
                extractorVersion: "1",
                payloadJson: .object(["action": .string("add"), "tags": .array([.string("我的公路车")]), "note": .string("周末江边夜骑")])
            )
        )
        #expect(addRes.userTags?.objectValue?["action"]?.stringValue == "add")

        let hitByTag = try await backend.searchQuery(SearchQueryParams(libraryId: libId, query: "我的公路车", limit: 10))
        #expect(hitByTag.items.contains(where: { $0.assetId == targetId }))
        let hitByNote = try await backend.searchQuery(SearchQueryParams(libraryId: libId, query: "江边夜骑", limit: 10))
        #expect(hitByNote.items.contains(where: { $0.assetId == targetId }))

        // 2. Reject wrong auto-tag -> strips it from potags_auto_tags immediately
        _ = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: targetId,
                signalType: "exif_extended",
                extractorName: "user_tags",
                extractorVersion: "1",
                payloadJson: .object(["action": .string("reject"), "tags": .array([.string("摩托车")])])
            )
        )
        let detail = try await backend.assetsDetail(AssetsDetailParams(assetId: targetId))
        let autoTagNames = detail.signals
            .first(where: { $0.extractorName == "potags_auto_tags" })?
            .payloadJson?.objectValue?["tags"]?.arrayValue?
            .compactMap { $0.objectValue?["tag"]?.stringValue } ?? []
        #expect(autoTagNames == ["海边日落"])

        // 3. Persist & reload CachedUserTagRecord across restarts
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("usertags-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let writer = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        await writer.setUserTagRecord(CachedUserTagRecord(tags: ["我的公路车"], rejectedTags: ["摩托车"], note: "周末江边夜骑"), for: "fk-1")
        await writer.flush()

        let reader = LocalAnalysisCacheStore(directoryPath: tempDir.path)
        let restored = await reader.batchUserTagRecords(for: [(assetId: targetId, fileKey: "fk-1")])
        #expect(restored[targetId]?.tags == ["我的公路车"])
        #expect(restored[targetId]?.rejectedTags == ["摩托车"])
        #expect(restored[targetId]?.note == "周末江边夜骑")
    }

    @Test("Package C Vault RPC codecs and LocalInteractiveBackend vault isolation lifecycle")
    func vaultRPCModelsAndLocalVaultIsolation() async throws {
        // Verify JSON-RPC wire framing for vault.status
        let reqFrame = try JSONRPCCodec.encodeNDJSONRequest(
            id: "v-1",
            methodName: VaultRPCMethodName.status.rawValue,
            params: VaultStatusParams(libraryId: "lib-test")
        )
        let reqText = String(decoding: reqFrame, as: UTF8.self)
        #expect(reqText.contains("\"method\":\"vault.status\""))
        #expect(reqText.contains("\"library_id\":\"lib-test\""))

        let replyJSON = """
        {"jsonrpc":"2.0","id":"v-1","result":{"library_id":"lib-test","configured":true,"locked":true,"touch_id_supported":true,"biometry_type":"touch_id","touch_id_enabled":true,"auto_lock_secs":600,"vaulted_asset_count":2}}
        """
        let decodedStatus = try JSONRPCCodec.decodeNDJSONResponse(Data(replyJSON.utf8), as: VaultStatusResult.self)
        #expect(decodedStatus.configured == true)
        #expect(decodedStatus.locked == true)
        #expect(decodedStatus.touchIdEnabled == true)
        #expect(decodedStatus.vaultedAssetCount == 2)

        // Verify local vault setup -> move_in (isolated from main list & search) -> lock -> wrong pass -> unlock -> move_out
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id
        let initial = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 20)).items
        let target = try #require(initial.first)

        let setupRes = try await backend.localVaultSetup(passphrase: "secret-pass", enableTouchId: true, autoLockSecs: 300)
        #expect(setupRes.configured == true && setupRes.locked == false)

        let moveIn = try await backend.localVaultMoveIn(assetIds: [target.assetId])
        #expect(moveIn.movedIn == 1)

        // Asset must disappear from main list and search immediately
        let afterMoveIn = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 20)).items
        #expect(!afterMoveIn.contains(where: { $0.assetId == target.assetId }))
        let searchHit = try await backend.searchQuery(SearchQueryParams(libraryId: libId, query: target.primaryFilename, limit: 20)).items
        #expect(!searchHit.contains(where: { $0.assetId == target.assetId }))

        let vaultItems = try await backend.localVaultList().items
        #expect(vaultItems.contains(where: { $0.assetId == target.assetId }))

        let lockRes = await backend.localVaultLock()
        #expect(lockRes.locked == true && lockRes.wasUnlocked == true)

        do {
            _ = try await backend.localVaultList()
            Issue.record("Expected VAULT_LOCKED when listing locked vault")
        } catch let err as POTagsBackendError {
            if case .rpc(let code, _, _) = err {
                #expect(code == .vaultLocked)
            }
        }

        do {
            _ = try await backend.localVaultUnlock(passphrase: "wrong-pass")
            Issue.record("Expected CRYPTO_AUTH_FAILED on wrong passphrase")
        } catch let err as POTagsBackendError {
            if case .rpc(let code, _, _) = err {
                #expect(code == .cryptoAuthFailed)
            }
        }

        let unlockRes = try await backend.localVaultUnlock(passphrase: "secret-pass")
        #expect(unlockRes.locked == false)

        let changeRes = try await backend.localVaultChangePassphrase(oldPassphrase: "secret-pass", newPassphrase: "new-pass-2026")
        #expect(changeRes.updated == true)

        let moveOut = try await backend.localVaultMoveOut(assetIds: [target.assetId])
        #expect(moveOut.movedOut == 1)
        let afterRestore = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 20)).items
        #expect(afterRestore.contains(where: { $0.assetId == target.assetId }))
    }

    @Test("potags_privacy_guard populates smart-documents-receipts and smart-privacy-review, and mark_safe clears review")
    func privacyGuardSmartAlbumsAndMarkSafe() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveFixturesDir().path)
        let libId = await backend.currentLibraryMetadata().id
        let assets = try await backend.assetsList(AssetsListParams(libraryId: libId, limit: 10)).items
        let targetId = try #require(assets.first?.assetId)

        let privSignal = AssetSignal(
            signalId: "signal-\(targetId)-privacy-guard",
            signalType: "exif_extended",
            extractorName: "potags_privacy_guard",
            extractorVersion: "1",
            confidence: 0.92,
            textSummary: "身份证 证件卡证",
            payloadJson: .object([
                "nsfw_level": .string("suggestive"),
                "nsfw_score": .number(0.092),
                "nsfw_margin": .number(0.02),
                "document_types": .array([.string("身份证"), .string("证件卡证")]),
                "is_document_or_receipt": .bool(true),
                "has_sensitive_id": .bool(true),
                "suggest_vault": .bool(true),
                "user_reviewed_safe": .bool(false),
                "reasons": .array([.string("检测到敏感证件：身份证")])
            ])
        )
        await backend.applyPrivacyGuardSignals([targetId: privSignal])

        let albumsBefore = try await backend.albumsList(AlbumsListParams(libraryId: libId)).smartAlbums
        #expect(albumsBefore.first(where: { $0.albumId == "smart-documents-receipts" })?.assetCount == 1)
        #expect(albumsBefore.first(where: { $0.albumId == "smart-privacy-review" })?.assetCount == 1)

        // Mark safe -> leaves smart-privacy-review while preserving smart-documents-receipts
        _ = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: targetId,
                signalType: "exif_extended",
                extractorName: "potags_privacy_guard",
                extractorVersion: "1",
                payloadJson: .object(["action": .string("mark_safe")])
            )
        )

        let albumsAfter = try await backend.albumsList(AlbumsListParams(libraryId: libId)).smartAlbums
        #expect(albumsAfter.first(where: { $0.albumId == "smart-documents-receipts" })?.assetCount == 1)
        #expect(albumsAfter.first(where: { $0.albumId == "smart-privacy-review" })?.assetCount == 0)
    }

    @Test("DaemonModelsStatus and JobsPerformanceConfigParams encode and decode model dir and pack switches")
    func daemonModelStatusContractRoundTrip() throws {
        let pingJSON = """
        {
          "engine_version": "potagsd/2.1.0",
          "contract_version": "1.0.0",
          "uptime_sec": 3,
          "db_path": "/Volumes/ZHUOLIN/AppData/POTags/potags.sqlite",
          "models_status": {
            "model_dir": "/Volumes/ZHUOLIN/AppData/POTags/models",
            "packs": {
              "siglip2": { "installed": false, "enabled": true, "available": false, "loaded": false }
            }
          }
        }
        """.data(using: .utf8)!
        let ping = try JSONDecoder().decode(SystemPingResult.self, from: pingJSON)
        #expect(ping.modelsStatus?.modelDir == "/Volumes/ZHUOLIN/AppData/POTags/models")
        #expect(ping.modelsStatus?.status(forKey: "siglip2")?.installed == false)

        let cfg = JobsPerformanceConfigParams(
            maxMemoryMb: 4096,
            workerConcurrency: 4,
            idleThresholdSecs: 30,
            idleRequireAcPower: false,
            idleMaxCpuPct: 55,
            modelTtlSecs: 120,
            modelDir: "/Volumes/ZHUOLIN/AppData/POTags/models",
            enableYolox: true,
            enableFaces: true,
            enableSiglip2: false,
            enableNsfw: true
        )
        let data = try JSONEncoder().encode(cfg)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["model_dir"] as? String == "/Volumes/ZHUOLIN/AppData/POTags/models")
        #expect(obj?["enable_siglip2"] as? Bool == false)
    }
}
