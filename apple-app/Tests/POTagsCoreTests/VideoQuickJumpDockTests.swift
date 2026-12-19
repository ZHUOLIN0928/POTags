import Foundation
import Testing
@testable import POTagsCore

struct VideoQuickJumpDockTests {
    private func makeVideo(matchedSegmentsJSON: String) throws -> AssetSummary {
        let payload = """
        {
          "asset_id":"dock-v1", "origin_library_id":"test", "media_kind":"video",
          "primary_filename":"trip.mov", "imported_at":"2026-12-01T12:00:00Z",
          "is_favorite":false, "rating":0, "is_online":true,
          "hash_state":"verified", "ai_provenance_kind":"camera_original",
          "duration_ms":60000,
          "matched_segments": \(matchedSegmentsJSON)
        }
        """
        return try JSONDecoder().decode(AssetSummary.self, from: Data(payload.utf8))
    }

    @Test("Quick jump dock receives up to 5 valid deduplicated hits with snippets preserved")
    func hitCapAndSnippets() throws {
        let clip = try makeVideo(matchedSegmentsJSON: """
        [
          {"start_ms":1000, "end_ms":3000, "seek_ms":1500, "source":"asr_transcript", "snippet":"海边日落"},
          {"start_ms":5000, "end_ms":8000, "seek_ms":6200, "source":"video_ocr_object", "snippet":"青岛站"},
          {"start_ms":10000, "end_ms":12000, "source":"video_semantic", "snippet":"篝火"},
          {"start_ms":5500, "end_ms":8000, "seek_ms":6200, "source":"video_ocr_object", "snippet":"重复定位点"},
          {"start_ms":20000, "end_ms":22000, "source":"asr_transcript", "snippet":"第四个有效点"},
          {"start_ms":30000, "end_ms":33000, "source":"asr_transcript", "snippet":"第五个有效点"},
          {"start_ms":40000, "end_ms":44000, "source":"asr_transcript", "snippet":"第六个应被截断"}
        ]
        """)
        let jumps = clip.videoSearchJumps
        #expect(jumps.count == 5)
        #expect(jumps.map(\.jumpMs) == [1500, 6200, 10000, 20000, 30000])
        #expect(jumps[0].snippet == "海边日落")
        #expect(jumps[1].source == "video_ocr_object")
        #expect(jumps[2].source == "video_semantic")
    }

    @Test("Non-video assets never emit quick jump hits")
    func nonVideoProducesNoHits() throws {
        let payload = """
        {
          "asset_id":"photo-1", "origin_library_id":"test", "media_kind":"photo",
          "primary_filename":"still.jpg", "imported_at":"2026-12-01T12:00:00Z",
          "is_favorite":false, "rating":0, "is_online":true,
          "hash_state":"verified", "ai_provenance_kind":"camera_original",
          "matched_segments":[{"start_ms":0, "end_ms":2000, "source":"asr_transcript"}]
        }
        """
        let photo = try JSONDecoder().decode(AssetSummary.self, from: Data(payload.utf8))
        #expect(photo.videoSearchJumps.isEmpty)
    }

    @Test("Out-of-range seekMs falls back to valid startMs when within duration")
    func seekMsFallback() {
        let hit = VideoSearchMatchedSegment(
            startMs: 5000,
            endMs: 9000,
            source: "video_ocr_object",
            snippet: "咖啡馆",
            seekMs: 12000
        )
        #expect(hit.jumpMs == 5000)
        #expect(hit.isValidJump(durationMs: 30000) == true)
        #expect(hit.isValidJump(durationMs: 4000) == false)
    }
}
