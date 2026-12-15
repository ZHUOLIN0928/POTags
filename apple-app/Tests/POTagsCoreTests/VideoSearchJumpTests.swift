import Foundation
import Testing
@testable import POTagsCore

struct VideoSearchJumpTests {
    private func asset(extra: String = "") throws -> AssetSummary {
        let payload = """
        {
          "asset_id":"v1", "origin_library_id":"test", "media_kind":"video",
          "primary_filename":"river.mov", "imported_at":"2026-12-01T12:00:00Z",
          "is_favorite":false, "rating":0, "is_online":true,
          "hash_state":"verified", "ai_provenance_kind":"camera_original",
          "matched_segment":{"start_ms":1200, "end_ms":2800, "source":"asr_transcript"}
          \(extra)
        }
        """
        return try JSONDecoder().decode(AssetSummary.self, from: Data(payload.utf8))
    }

    @Test("A jump survives player creation, is consumed once, and never revives after cancellation")
    func pendingSeek() {
        let first = VideoSeekCommand(nonce: 1, assetId: "v1", targetSeconds: 4.81)
        var pending = first
        let wrong = pending.consume(observed: first, for: "v2", allowAutoPlay: true)
        #expect(wrong == nil)
        let jump = pending.consume(observed: first, for: "v1", allowAutoPlay: true)
        #expect(jump == first)
        let replay = pending.consume(observed: first, for: "v1", allowAutoPlay: true)
        #expect(replay == nil)
        pending = VideoSeekCommand(nonce: pending.nonce + 1, assetId: "v1", targetSeconds: 4.81)
        let late = pending.consume(observed: first, for: "v1", allowAutoPlay: true)
        #expect(late == nil)
        let second = pending
        pending.cancel()
        let stale = pending.consume(observed: second, for: "v1", allowAutoPlay: true)
        #expect(stale == nil)
        #expect(pending.nonce == 2)
    }

    @Test("Protected video jumps never initiate playback")
    func protectedSeek() {
        let command = VideoSeekCommand(nonce: 1, assetId: "v1", targetSeconds: 4.81)
        var pending = command
        let jump = pending.consume(observed: command, for: "v1", allowAutoPlay: false)
        #expect(jump?.targetSeconds == 4.81)
        #expect(jump?.autoPlay == false)
        #expect(pending.assetId.isEmpty)
    }

    @Test("Legacy search results still provide one transcript jump")
    func legacy() throws {
        let clip = try asset()
        #expect(clip.matchedSegments == nil)
        #expect(clip.videoSearchJumps.map(\.jumpMs) == [1200])
    }

    @Test("Search jumps do not require timeline detail and skip unusable positions")
    func searchResultBeforeDetail() throws {
        let clip = try asset(extra: """
          ,"duration_ms":25000,"matched_segments":[
            {"start_ms":-200,"end_ms":400,"source":"asr_transcript"},
            {"start_ms":700,"end_ms":700,"source":"asr_transcript"},
            {"start_ms":24000,"end_ms":26000,"seek_ms":25000,"source":"video_ocr_object"},
            {"start_ms":4200,"end_ms":5100,"seek_ms":4800,"source":"video_ocr_object"}
          ]
        """)
        #expect(clip.signals == nil)
        #expect(clip.videoSearchJumps.map(\.jumpMs) == [4800])
    }

    @Test("Video inspector prefers keyframes; duplicates and invalid ranges are discarded")
    func seekTimes() throws {
        let clip = try asset(extra: """
          ,"matched_segments":[
            {"start_ms":1200,"end_ms":2800,"seek_ms":1200,"source":"asr_transcript"},
            {"start_ms":9000,"end_ms":21000,"seek_ms":18750,"source":"video_ocr_object"},
            {"start_ms":18000,"end_ms":20000,"seek_ms":18750,"source":"video_ocr_object"},
            {"start_ms":21500,"end_ms":22000,"seek_ms":35000,"source":"video_ocr_object"},
            {"start_ms":23500,"end_ms":22000,"source":"video_semantic"}
          ]
        """)
        #expect(clip.videoSearchJumps.map(\.jumpMs) == [1200, 18750, 21500])
        let visual = try #require(clip.videoSearchJumps.first { $0.jumpMs == 18750 })
        #expect(visual.startMs == 9000)
        #expect(visual.source == "video_ocr_object")
    }
}
