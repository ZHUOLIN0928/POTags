#!/usr/bin/env python3
"""Build studio plates, shot stills, and short placeholder clips for promo-v2."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DOWNLOAD = ROOT / "scripts" / "download_samples.py"

CLIPS = [
    ("v2-01-hero-grid.mp4", [1, 2, 3, 4, 5, 6, 11, 12, 13], "grid"),
    ("v2-02-search-neon.mp4", [1, 2, 3, 11], "neon"),
    ("v2-03-search-mountain.mp4", [4, 5, 6, 16], "mountain"),
    ("v2-04-search-coffee.mp4", [7, 8], "coffee"),
    ("v2-05-search-cat.mp4", [9, 10], "cat"),
    ("v2-06-detail-tags.mp4", [11, 12, 1], "detail"),
    ("v2-07-video-playback.mp4", [15, 12, 14], "video"),
    ("v2-08-mcp-live.mp4", [13, 2, 11], "mcp"),
]

SHOTS = [
    ("shot-grid.png", [1, 2, 3, 4, 5, 6, 11, 12, 13], "grid"),
    ("shot-search.png", [1, 2, 3, 11], "neon"),
    ("shot-detail.png", [11, 12, 1], "detail"),
    ("shot-video.png", [15, 12, 14], "video"),
    ("shot-mcp.png", [13, 2, 11], "mcp"),
]


def run(cmd: list[str]) -> None:
    subprocess.run(cmd, check=True)


def photo_path(hero_dir: Path, index: int) -> Path:
    stem = f"{index:02d}"
    for ext in (".jpg", ".png"):
        candidate = hero_dir / f"{stem}{ext}"
        if candidate.exists() and candidate.stat().st_size > 1000:
            return candidate
    raise FileNotFoundError(f"missing hero photo {stem}")


def ensure_photos(hero_dir: Path) -> None:
    hero_dir.mkdir(parents=True, exist_ok=True)
    missing = [
        i
        for i in range(1, 17)
        if not any((hero_dir / f"{i:02d}{ext}").exists() for ext in (".jpg", ".png"))
    ]
    if missing and DOWNLOAD.exists():
        run([sys.executable, str(DOWNLOAD), "--out", str(hero_dir)])


def ffmpeg_exists() -> bool:
    return shutil.which("ffmpeg") is not None


def make_plate(dest: Path, color: str, label: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    run(
        [
            "ffmpeg",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"color=c={color}:s=1920x1080:d=1",
            "-frames:v",
            "1",
            str(dest),
        ]
    )
    _ = label


def mosaic_filter(count: int, width: int, height: int) -> str:
    cols = 3 if count >= 6 else 2
    rows = (count + cols - 1) // cols
    cell_w = width // cols
    cell_h = height // rows
    parts = []
    for i in range(count):
        parts.append(
            f"[{i}:v]scale={cell_w}:{cell_h}:force_original_aspect_ratio=increase,"
            f"crop={cell_w}:{cell_h},setsar=1[c{i}]"
        )
    layout = []
    for i in range(count):
        x = (i % cols) * cell_w
        y = (i // cols) * cell_h
        layout.append(f"{x}_{y}")
    stacked = "".join(f"[c{i}]" for i in range(count))
    parts.append(
        f"{stacked}xstack=inputs={count}:layout={'|'.join(layout)}:fill=black[mosaic]"
    )
    parts.append(f"[mosaic]scale={width}:{height},setsar=1[out]")
    return ";".join(parts)


def make_still(photos: list[Path], dest: Path, width: int, height: int) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if len(photos) == 1:
        run(
            [
                "ffmpeg",
                "-y",
                "-i",
                str(photos[0]),
                "-vf",
                f"scale={width}:{height}:force_original_aspect_ratio=increase,crop={width}:{height}",
                str(dest),
            ]
        )
        return
    cmd = ["ffmpeg", "-y"]
    for photo in photos:
        cmd.extend(["-i", str(photo)])
    cmd.extend(
        [
            "-filter_complex",
            mosaic_filter(len(photos), width, height),
            "-map",
            "[out]",
            str(dest),
        ]
    )
    run(cmd)


def make_clip(photos: list[Path], dest: Path, seconds: float = 6.0) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    still = dest.with_suffix(".src.png")
    make_still(photos, still, 1920, 1080)
    run(
        [
            "ffmpeg",
            "-y",
            "-loop",
            "1",
            "-i",
            str(still),
            "-vf",
            "scale=1920:1080,zoompan=z='min(zoom+0.0008,1.08)':d=180:s=1920x1080:fps=30,format=yuv420p",
            "-t",
            str(seconds),
            "-r",
            "30",
            "-pix_fmt",
            "yuv420p",
            "-an",
            str(dest),
        ]
    )
    still.unlink(missing_ok=True)


def make_silent_wav(dest: Path, seconds: float = 54.0) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    run(
        [
            "ffmpeg",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "anullsrc=r=48000:cl=stereo",
            "-t",
            str(seconds),
            str(dest),
        ]
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--media", default=str(ROOT / "public" / "media"))
    parser.add_argument("--audio", default=str(ROOT / "public" / "audio" / "soundtrack.wav"))
    args = parser.parse_args()

    if not ffmpeg_exists():
        raise SystemExit("ffmpeg is required to build placeholder media")

    media = Path(args.media)
    hero = media / "hero-photos"
    ensure_photos(hero)

    plates = media / "plates"
    make_plate(plates / "obsidian.png", "0x050507", "obsidian")
    make_plate(plates / "studio.png", "0x121826", "studio")

    for name, indices, _label in SHOTS:
        photos = [photo_path(hero, i) for i in indices]
        make_still(photos, media / name, 1920, 1080)

    for name, indices, _label in CLIPS:
        photos = [photo_path(hero, i) for i in indices]
        make_clip(photos, media / name)

    audio = Path(args.audio)
    if not audio.exists():
        make_silent_wav(audio)

    print(f"placeholder media ready in {media}")


if __name__ == "__main__":
    main()
