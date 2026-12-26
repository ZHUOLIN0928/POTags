#!/usr/bin/env bash
# Turn mock UI stills into 1920×1080 60fps source plates with motion inside the window.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHOTS_DIR="${SHOTS_DIR:-$ROOT/samples/shots}"
OUT_DIR="${OUT_DIR:-$ROOT/samples/clips}"
PHOTOS_DIR="${PHOTOS_DIR:-$ROOT/samples/hero-photos}"
FORCE="${FORCE:-0}"

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing $1" >&2
    exit 1
  }
}

need ffmpeg
need ffprobe
need python3

mkdir -p "$OUT_DIR" "$SHOTS_DIR"

if [[ ! -f "$SHOTS_DIR/shot-grid.png" || ! -f "$SHOTS_DIR/layout.json" ]]; then
  if [[ ! -f "$PHOTOS_DIR/01.jpg" ]]; then
    python3 "$ROOT/scripts/download_samples.py" --out "$PHOTOS_DIR"
  fi
  python3 "$ROOT/scripts/generate_mock_ui.py" --photos "$PHOTOS_DIR" --out "$SHOTS_DIR"
fi

python3 - "$SHOTS_DIR" "$OUT_DIR" "$FORCE" <<'PY'
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

shots_dir = Path(sys.argv[1])
out_dir = Path(sys.argv[2])
force = sys.argv[3] == "1"
layout = json.loads((shots_dir / "layout.json").read_text())
plates = shots_dir / "plates"

CLIPS = [
    ("v2-01-hero-grid.mp4", "shot-grid.png", 8.0, "scroll"),
    ("v2-02-search-neon.mp4", "shot-neon.png", 7.0, "scroll"),
    ("v2-03-search-mountain.mp4", "shot-mountain.png", 7.0, "scroll"),
    ("v2-04-search-coffee.mp4", "shot-coffee.png", 7.0, "scroll"),
    ("v2-05-search-cat.mp4", "shot-cat.png", 7.0, "scroll"),
    ("v2-06-detail-tags.mp4", "shot-detail.png", 8.0, "kenburns"),
    ("v2-07-video-playback.mp4", "shot-video.png", 8.0, "kenburns"),
    ("v2-08-mcp-live.mp4", "shot-mcp.png", 8.0, "mcp"),
]


def run(cmd):
    subprocess.check_call(cmd)


def clip_ok(path: Path) -> bool:
    if not path.exists() or path.stat().st_size < 50_000:
        return False
    probe = subprocess.check_output(
        [
            "ffprobe", "-v", "error", "-select_streams", "v:0",
            "-show_entries", "stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration",
            "-of", "json", str(path),
        ],
        text=True,
    )
    info = json.loads(probe)["streams"][0]
    if int(info["width"]) != 1920 or int(info["height"]) != 1080:
        return False
    rate = info.get("avg_frame_rate") or info.get("r_frame_rate") or "0/1"
    num, den = rate.split("/")
    fps = float(num) / float(den) if float(den) else 0
    return abs(fps - 60) < 1.0


def encode_scroll(shot: Path, plate: Path, search: Path, dest: Path, duration: float, grid):
    gx, gy, gw, gh = [int(round(v)) for v in grid]
    crop_y = 60
    # After cropping 60px from the 1200-tall still, overlay coords shift up.
    oy = gy - crop_y
    # Keep overlay inside 1080.
    vis_h = min(gh, 1080 - oy)
    # Slow downward scroll of the taller plate, chrome stays still.
    # plate is taller than vis_h. Search orb/field is restored on top.
    filt = (
        f"[0:v]crop=1920:1080:0:{crop_y},setsar=1,fps=60[base];"
        f"[1:v]scale={gw}:-2,setsar=1,fps=60,"
        f"crop={gw}:{vis_h}:0:'min(ih-{vis_h}\\,max(0\\,(ih-{vis_h})*t/{duration:.3f}))'[scroll];"
        f"[2:v]format=rgba,fps=60[search];"
        f"[base][scroll]overlay={gx}:{oy}:shortest=1[tmp];"
        f"[tmp][search]overlay=0:0:shortest=1,scale=out_range=tv,format=yuv420p[v]"
    )
    run([
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(shot),
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(plate),
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(search),
        "-filter_complex", filt,
        "-map", "[v]",
        "-c:v", "libx264", "-preset", "medium", "-crf", "18",
        "-r", "60", "-pix_fmt", "yuv420p", "-color_range", "tv", "-movflags", "+faststart",
        str(dest),
    ])


def encode_kenburns(shot: Path, hero: Path, dest: Path, duration: float, photo):
    px, py, pw, ph = [int(round(v)) for v in photo]
    crop_y = 60
    oy = py - crop_y
    vis_h = min(ph, 1080 - max(oy, 0))
    oy = max(oy, 0)
    # Ken Burns inside the photo rect only.
    frames = int(round(duration * 60))
    filt = (
        f"[0:v]crop=1920:1080:0:{crop_y},setsar=1,fps=60[base];"
        f"[1:v]scale=3840:-2,zoompan=z='min(1.08,1+0.08*on/{frames})':"
        f"x='iw/2-(iw/zoom/2)+20*on/{frames}':"
        f"y='ih/2-(ih/zoom/2)-12*on/{frames}':"
        f"d={frames}:s={pw}x{vis_h}:fps=60,setsar=1[kb];"
        f"[base][kb]overlay={px}:{oy}:shortest=1,scale=out_range=tv,format=yuv420p[v]"
    )
    run([
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(shot),
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(hero),
        "-filter_complex", filt,
        "-map", "[v]",
        "-c:v", "libx264", "-preset", "medium", "-crf", "18",
        "-r", "60", "-pix_fmt", "yuv420p", "-color_range", "tv", "-movflags", "+faststart",
        str(dest),
    ])


def encode_mcp(shot: Path, dest: Path, duration: float):
    crop_y = 60
    # Subtle vertical drift of the whole plate is wrong; keep chrome still and
    # nudge only a 1px-scale ken burns on the terminal half via crop+overlay.
    # Simpler: slow 8px content pan of the right pane.
    tx, ty, tw, th = 1172, 78 + 52, 712, 1044 - 52
    oy = ty - crop_y
    vis_h = min(th, 1080 - oy)
    filt = (
        f"[0:v]crop=1920:1080:0:{crop_y},setsar=1,fps=60,split[base][src];"
        f"[src]crop={tw}:{vis_h}:{tx}:{oy},"
        f"crop={tw}:{vis_h - 12}:0:'min(12\\,12*t/{duration:.3f})',"
        f"pad={tw}:{vis_h}:0:0:color=0x0D1117[term];"
        f"[base][term]overlay={tx}:{oy}:shortest=1,scale=out_range=tv,format=yuv420p[v]"
    )
    run([
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
        "-loop", "1", "-t", f"{duration:.3f}", "-i", str(shot),
        "-filter_complex", filt,
        "-map", "[v]",
        "-c:v", "libx264", "-preset", "medium", "-crf", "18",
        "-r", "60", "-pix_fmt", "yuv420p", "-color_range", "tv", "-movflags", "+faststart",
        str(dest),
    ])


for clip_name, shot_name, duration, motion in CLIPS:
    dest = out_dir / clip_name
    shot = shots_dir / shot_name
    if not shot.exists():
        raise SystemExit(f"missing {shot}")
    if clip_ok(dest) and not force:
        print(f"keep {clip_name}")
        continue
    print(f"encode {clip_name} from {shot_name} ({motion}, {duration:.0f}s)")
    meta = layout[shot_name]
    if motion == "scroll":
        plate = plates / shot_name.replace(".png", "-scroll.png")
        search = plates / shot_name.replace(".png", "-search.png")
        if not plate.exists():
            raise SystemExit(f"missing plate {plate}")
        if not search.exists():
            raise SystemExit(f"missing search overlay {search}")
        encode_scroll(shot, plate, search, dest, duration, meta["grid"])
    elif motion == "kenburns":
        hero_name = "detail-hero.jpg" if "detail" in shot_name else "video-hero.jpg"
        hero = plates / hero_name
        encode_kenburns(shot, hero, dest, duration, meta["photo"])
    else:
        encode_mcp(shot, dest, duration)
    print(f"  -> {dest.stat().st_size} bytes")

# Copy stills next to clips for the engine.
for shot in sorted(shots_dir.glob("shot-*.png")):
    target = out_dir / shot.name
    if force or not target.exists() or target.stat().st_size != shot.stat().st_size:
        shutil.copy2(shot, target)
        print(f"copy {shot.name}")
    else:
        print(f"keep {shot.name}")
PY
