#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHOTS="${1:-$ROOT/samples/shots}"
OUT="${2:-$ROOT/samples/clips}"
mkdir -p "$OUT"

encode_still() {
  local src="$1"
  local dest="$2"
  local seconds="${3:-8}"
  ffmpeg -y -hide_banner -loglevel error \
    -loop 1 -i "$src" \
    -vf "scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080,zoompan=z='min(zoom+0.00035,1.06)':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)+on*0.12':d=$((seconds * 60)):s=1920x1080:fps=60,format=yuv420p" \
    -t "$seconds" -r 60 -c:v libx264 -pix_fmt yuv420p -crf 18 -preset veryfast -an \
    "$dest"
}

encode_still "$SHOTS/shot-grid.png" "$OUT/v2-01-hero-grid.mp4" 10
encode_still "$SHOTS/shot-neon.png" "$OUT/v2-02-search-neon.mp4" 8
encode_still "$SHOTS/shot-mountain.png" "$OUT/v2-03-search-mountain.mp4" 8
encode_still "$SHOTS/shot-coffee.png" "$OUT/v2-04-search-coffee.mp4" 7
encode_still "$SHOTS/shot-cat.png" "$OUT/v2-05-search-cat.mp4" 7
encode_still "$SHOTS/shot-detail.png" "$OUT/v2-06-detail-tags.mp4" 8
encode_still "$SHOTS/shot-video.png" "$OUT/v2-07-video-playback.mp4" 8
encode_still "$SHOTS/shot-mcp.png" "$OUT/v2-08-mcp-live.mp4" 8

cp "$SHOTS"/shot-*.png "$OUT/"
mkdir -p "$OUT/hero-photos"
cp "$ROOT/samples/hero-photos/"*.jpg "$OUT/hero-photos/" 2>/dev/null || true

echo "Clips written to $OUT"
ls -lh "$OUT"
