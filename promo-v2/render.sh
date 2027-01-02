#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CLIPS_DIR="${1:-}"
OUTPUT="${2:-$ROOT/out/potags-promo-v2.mp4}"

if [[ -z "${CLIPS_DIR}" ]]; then
  echo "Usage: $0 <clips_dir> <output_mp4>"
  echo "clips_dir may be empty-fallback: pass $ROOT/samples/clips after prepare, or any folder with v2-*.mp4 / shot-*.png / hero-photos/"
  CLIPS_DIR="$ROOT/samples/clips"
fi

mkdir -p "$(dirname "$OUTPUT")" "$ROOT/out" "$ROOT/public/media" "$ROOT/public/audio" "$ROOT/keyframes"

python3 "$ROOT/scripts/prepare_media.py" --clips-dir "$CLIPS_DIR" --public-media "$ROOT/public/media"

if [[ ! -f "$ROOT/public/audio/soundtrack.wav" ]]; then
  python3 "$ROOT/scripts/generate_audio.py" --out "$ROOT/public/audio/soundtrack.wav"
fi

cd "$ROOT"
if [[ ! -d node_modules ]]; then
  npm install
fi

MASTER="$OUTPUT"
WEB="${OUTPUT%.mp4}-web.mp4"
if [[ "$(basename "$OUTPUT")" == "output.mp4" ]]; then
  WEB="$(dirname "$OUTPUT")/output-web.mp4"
fi

npx remotion render src/index.ts POTagsPromoV2 "$MASTER" \
  --codec=h264 \
  --crf=16 \
  --audio-codec=aac \
  --audio-bitrate=320k \
  --pixel-format=yuv420p \
  --concurrency=3

ffmpeg -y -hide_banner -loglevel error \
  -i "$MASTER" \
  -c:v libx264 -profile:v high -pix_fmt yuv420p -preset slow -crf 23 \
  -c:a aac -b:a 192k -movflags +faststart \
  "$WEB"

# Keep web encode under ~18MB when possible.
WEB_SIZE=$(wc -c < "$WEB" | tr -d ' ')
if [[ "$WEB_SIZE" -gt 18874368 ]]; then
  ffmpeg -y -hide_banner -loglevel error \
    -i "$MASTER" \
    -c:v libx264 -profile:v high -pix_fmt yuv420p -preset slow -crf 26 \
    -c:a aac -b:a 192k -movflags +faststart \
    "$WEB"
fi

echo "Master: $MASTER"
echo "Web:    $WEB"
ls -lh "$MASTER" "$WEB"
