# POTags promo-v2 — 3D Keynote engine

Apple-style 54s product launch film for POTags, rendered in Remotion at **1920×1080 @ 60fps** with CSS 3D cameras, spring physics, beat-synced cuts at **126 BPM**, and a synthesized electronic soundtrack.

## Render

```bash
cd promo-v2
./render.sh /path/to/clips_dir /path/to/output.mp4
```

`clips_dir` may contain:

- `v2-01-hero-grid.mp4` … `v2-08-mcp-live.mp4`
- `shot-*.png`
- `hero-photos/*.jpg`

If files are missing, the engine downloads royalty-free Unsplash samples and synthesizes stand-in UI clips.

Outputs:

- Full-bitrate master at the path you pass
- Web encode `<output>-web.mp4` (or `output-web.mp4` when the master is named `output.mp4`) under 18 MB, H.264 High + AAC 192k, `+faststart`

## Soundtrack

```bash
python3 scripts/generate_audio.py --out public/audio/soundtrack.wav
```

## Sample photos

Standalone renders download Unsplash License photographs into `samples/hero-photos/`.
Those files are royalty-free to use; they are not committed to git.

## Studio

```bash
npm install
npx remotion studio src/index.ts
```
