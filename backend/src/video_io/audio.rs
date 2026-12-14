//! Resolve the audio part of the timeline before the visual batch starts.
use super::VideoProbe;
use crate::speech_asr::{self, VideoTranscript};
use anyhow::Result;
use std::path::Path;

pub(crate) fn analyze_audio(
    path: &Path,
    probe: &VideoProbe,
    decode: impl FnOnce(&Path, usize) -> Result<Vec<(u64, u64)>>,
) -> (Vec<(u64, u64)>, VideoTranscript) {
    if !probe.has_audio {
        return (
            Vec::new(),
            speech_asr::empty_transcript("no_audio_track", "zh-CN"),
        );
    }
    let Ok(mut ranges) = decode(path, 128) else {
        return (
            Vec::new(),
            speech_asr::empty_transcript("audio_decode_error", "zh-CN"),
        );
    };
    // AAC padding can run beyond the presentation duration.
    if probe.duration_ms > 0 {
        ranges.retain_mut(|(start, end)| {
            *end = (*end).min(probe.duration_ms);
            *start < *end
        });
    }
    let transcript =
        speech_asr::transcribe_video_offline(path, probe.duration_ms, !ranges.is_empty());
    (ranges, transcript)
}

pub(crate) fn has_audio_overlap(ranges: &[(u64, u64)], start_ms: u64, end_ms: u64) -> bool {
    ranges.iter().any(|&(a, b)| a.max(start_ms) < b.min(end_ms))
}

#[cfg(test)]
mod audio_tests {
    use super::*;

    #[test]
    fn audio_probe_distinguishes_absent_silent_and_failed_before_speech() {
        let path = Path::new("synthetic.mov");
        let mut probe = VideoProbe {
            duration_ms: 5700,
            width: 64,
            height: 64,
            fps: 10.0,
            has_audio: false,
        };
        let (_, absent) = analyze_audio(path, &probe, |_, _| {
            panic!("absent track must skip decoding")
        });
        assert_eq!(absent.status, "no_audio_track");
        probe.has_audio = true;
        let (_, failed) = analyze_audio(path, &probe, |_, _| anyhow::bail!("broken track"));
        assert_eq!(failed.status, "audio_decode_error");
        let (ranges, silent) = analyze_audio(path, &probe, |_, _| Ok(vec![(5700, 5730)]));
        assert!(ranges.is_empty());
        assert_eq!(silent.status, "no_audio_activity");
        probe.duration_ms = 900_001;
        let (ranges, long) = analyze_audio(path, &probe, |_, _| Ok(vec![(900_000, 900_500)]));
        assert_eq!(ranges, [(900_000, 900_001)]);
        assert_eq!(long.status, "skipped_too_long");
    }

    #[test]
    fn audio_overlap_is_half_open() {
        let ranges = [(1000, 2000), (5500, 5700)];
        assert!(!has_audio_overlap(&ranges, 0, 1000));
        assert!(!has_audio_overlap(&ranges, 2000, 5500));
        assert!(!has_audio_overlap(&ranges, 1200, 1200));
        assert!(has_audio_overlap(&ranges, 1999, 2100));
        assert!(has_audio_overlap(&ranges, 5500, 5700));
    }
}
