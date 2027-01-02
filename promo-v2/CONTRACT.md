# POTags promo-v2 contract

Shared interfaces so assets, audio, and the Remotion engine can be built in parallel.

## Timing
- 1920×1080, 60 fps, 54.000 s, 3240 frames
- 126 BPM → 28.571 frames/beat
- Beat N starts at `round((N-1) * 3600 / 126)`

| Act | Beats | Frames | Time |
| --- | --- | --- | --- |
| 1 Cold open | 1–12 | 0–342 | 0:00–0:06 |
| 2 Hero reveal | 13–31 | 343–885 | 0:06–0:15 |
| 3 Search montage | 32–58 | 886–1656 | 0:15–0:28 |
| 4 AI + video | 59–82 | 1657–2342 | 0:28–0:39 |
| 5 Architecture + MCP | 83–100 | 2343–2856 | 0:39–0:48 |
| 6 Climax + slate | 101–114 | 2857–3239 | 0:48–0:54 |

Hard cut to black: Beat 109 = frame 3086 = 51.433s

## Clips directory (`render.sh <clips_dir>`)
Required names (engine falls back to generated samples):
- `v2-01-hero-grid.mp4`
- `v2-02-search-neon.mp4`
- `v2-03-search-mountain.mp4`
- `v2-04-search-coffee.mp4`
- `v2-05-search-cat.mp4`
- `v2-06-detail-tags.mp4`
- `v2-07-video-playback.mp4`
- `v2-08-mcp-live.mp4`
- `shot-grid.png`, `shot-search.png`, `shot-detail.png`, `shot-video.png`, `shot-mcp.png`
- `hero-photos/01.jpg` … `hero-photos/12.jpg` (or `.png`)

## Audio
`scripts/generate_audio.py --out public/audio/soundtrack.wav --duration 54 --bpm 126 --sr 48000`
- Stereo 48 kHz WAV
- Master −14 LUFS, brickwall ≤ −1.0 dBTP
- Frame-synced SFX at the cue frames in `src/lib/timing.ts`

## Composition
- Entry: `src/index.ts`
- ID: `POTagsPromoV2`
- Props: `{ mediaBase: string }` resolving files under `public/media/`
