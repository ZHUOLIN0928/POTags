"""Negative controls for the timeline oracle; no FFmpeg or POTags build required."""
import unittest

from run import check_timeline


class TimelineChecks(unittest.TestCase):
    def setUp(self):
        self.tl = dict(
            width=320, height=180, duration_ms=5700, sampled_frames=6, kept_segments=3,
            segments=[dict(segment_idx=i, start_ms=a, keyframe_ms=a, end_ms=b,
                           has_audio_activity=(i != 1))
                      for i, (a, b) in enumerate([(0, 2000), (2000, 4000), (4000, 5700)])],
            has_audio=True, audio_activity_segments=[[1000, 2000], [5500, 5700]],
        )

    def test_half_open_ranges(self):
        check_timeline("cuts.mp4", self.tl)
        self.tl["segments"][1]["has_audio_activity"] = True
        with self.assertRaisesRegex(ValueError, "audio flag"):
            check_timeline("cuts.mp4", self.tl)

    def test_merged_shots(self):
        del self.tl["segments"][1]
        self.tl["kept_segments"] = 2
        self.tl["segments"][0]["end_ms"] = 4000
        with self.assertRaisesRegex(ValueError, "missing shot"):
            check_timeline("cuts.mp4", self.tl)

    def test_missing_tail(self):
        self.tl["audio_activity_segments"].pop()
        self.tl["segments"][-1]["has_audio_activity"] = False
        with self.assertRaisesRegex(ValueError, "two tone"):
            check_timeline("cuts.mp4", self.tl)

    def test_spurious_extra_window(self):
        self.tl["audio_activity_segments"][0][1] = 2500
        self.tl["segments"][1]["has_audio_activity"] = True
        with self.assertRaisesRegex(ValueError, "audio bounds"):
            check_timeline("cuts.mp4", self.tl)

    def test_out_of_bounds(self):
        self.tl["segments"][-1]["end_ms"] = 5750
        with self.assertRaisesRegex(ValueError, "out-of-bounds"):
            check_timeline("cuts.mp4", self.tl)
