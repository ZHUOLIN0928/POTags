import Testing
@testable import POTagsCore

@Suite("相似照片与选片建议")
struct DuplicateReviewTests {
    private func photo(_ id: String, keep: Bool, size: Int = 2, library: String = "A") -> AssetSummary {
        AssetSummary(
            assetId: id, originLibraryId: library, mediaKind: .photo,
            primaryFilename: "test.jpg", capturedAt: nil, importedAt: "2026-06-01",
            width: nil, height: nil, durationMs: nil, locationLabel: nil, cameraMake: nil,
            cameraModel: nil, thumbRelPath: nil, isFavorite: false, rating: 0, isOnline: true,
            hashState: .verified, aiProvenanceKind: .unknown,
            signals: [AssetSignal(signalType: "phash", extractorName: "potags_dedup", payloadJson: .object([
                "is_duplicate": .bool(true), "group_id": .string("test"),
                "group_size": .number(Double(size)), "recommended_keep": .bool(keep)
            ]))]
        )
    }

    @Test("缺页、多推荐、无推荐、跨库、收藏、已评级及离线时不自动选中")
    func safeguards() {
        let a = photo("a", keep: true)
        let b = photo("b", keep: false)
        #expect(DuplicateReview.candidates(in: [b, a]) == ["b"])
        #expect(DuplicateReview.candidates(in: [a, photo("b", keep: true)]).isEmpty)
        #expect(DuplicateReview.candidates(in: [b, photo("c", keep: false)]).isEmpty)
        #expect(DuplicateReview.candidates(in: [a, photo("b", keep: false, size: 3)]).isEmpty)
        #expect(DuplicateReview.candidates(in: [a, photo("b", keep: false, library: "B")]).isEmpty)
        var marked = b
        marked.rating = 3
        #expect(DuplicateReview.candidates(in: [a, marked]).isEmpty)
        marked.rating = 0
        marked.isFavorite = true
        #expect(DuplicateReview.candidates(in: [a, marked]).isEmpty)
        marked.isFavorite = false
        marked.isOnline = false
        #expect(DuplicateReview.candidates(in: [a, marked]).isEmpty)
    }

    @Test("历史 exact 必须有主文件校验证据，视觉哈希一致不等于内容完全相同")
    func evidence() {
        #expect(DuplicateReview.kind(of: ["duplicate_kind": .string("exact")]) == "near")
        #expect(DuplicateReview.kind(of: [
            "duplicate_kind": .string("exact"), "match_basis": .string("verified_primary_blake3")
        ]) == "exact")
        let samples = ["b", "a"].map { id in
            LocalMediaQualitySample(
                assetId: id, dhash64: 0x5555555555555555, ahash64: 0x3939393939393939,
                sharpnessScore: 150, exposureScore: 0.8, overallScore: 0.8,
                isBlurry: false, blurReason: "none", pixelArea: 12_000_000
            )
        }
        let signals = LocalQualityDedupService.buildSignals(from: samples)
        for sample in samples {
            let payload = signals[sample.assetId]?.first { $0.signalType == "phash" }?.payloadJson?.objectValue
            #expect(payload?["duplicate_kind"]?.stringValue == "near")
            #expect(payload?["recommended_keep"]?.boolValue == (sample.assetId == "a"))
        }
    }
}
