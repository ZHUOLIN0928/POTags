#!/usr/bin/env python3
"""Resolve drop-in clips or generate royalty-free fallbacks into public/media."""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

REQUIRED_CLIPS = [
    "v2-01-hero-grid.mp4",
    "v2-02-search-neon.mp4",
    "v2-03-search-mountain.mp4",
    "v2-04-search-coffee.mp4",
    "v2-05-search-cat.mp4",
    "v2-06-detail-tags.mp4",
    "v2-07-video-playback.mp4",
    "v2-08-mcp-live.mp4",
]
REQUIRED_SHOTS = [
    "shot-grid.png",
    "shot-search.png",
    "shot-neon.png",
    "shot-mountain.png",
    "shot-coffee.png",
    "shot-cat.png",
    "shot-detail.png",
    "shot-video.png",
    "shot-mcp.png",
]


def copy_if_exists(src: Path, dest: Path) -> bool:
    if src.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dest)
        return True
    return False


def main() -> None:
    parser = argparse.ArgumentParser()
    root = Path(__file__).resolve().parents[1]
    parser.add_argument("--clips-dir", default="")
    parser.add_argument("--public-media", default=str(root / "public" / "media"))
    args = parser.parse_args()

    clips_dir = Path(args.clips_dir).expanduser().resolve() if args.clips_dir else None
    media = Path(args.public_media)
    media.mkdir(parents=True, exist_ok=True)
    (media / "hero-photos").mkdir(parents=True, exist_ok=True)

    fallbacks: list[str] = []
    resolved: dict[str, str] = {}

    def find(name: str) -> Path | None:
        candidates = []
        if clips_dir:
            candidates += [clips_dir / name, clips_dir / "hero-photos" / Path(name).name]
        candidates += [
            root / "samples" / "clips" / name,
            root / "samples" / "shots" / name,
            root / "samples" / name,
            root / "samples" / "hero-photos" / Path(name).name,
        ]
        for c in candidates:
            if c.exists():
                return c
        return None

    photos_src = None
    if clips_dir and (clips_dir / "hero-photos").exists():
        photos_src = clips_dir / "hero-photos"
    elif (root / "samples" / "hero-photos").exists():
        photos_src = root / "samples" / "hero-photos"

    photo_files = []
    if photos_src:
        photo_files = sorted([*photos_src.glob("*.jpg"), *photos_src.glob("*.png"), *photos_src.glob("*.jpeg")])
    if len(photo_files) < 12:
        subprocess.check_call([sys.executable, str(root / "scripts" / "download_samples.py")])
        photos_src = root / "samples" / "hero-photos"
        photo_files = sorted(photos_src.glob("*.jpg"))
        fallbacks.append("hero-photos")

    for i, src in enumerate(photo_files, start=1):
        dest = media / "hero-photos" / f"{i:02d}{src.suffix.lower()}"
        shutil.copy2(src, dest)
        resolved[f"hero-photos/{dest.name}"] = str(dest)

    missing_shots = [s for s in REQUIRED_SHOTS if find(s) is None]
    missing_clips = [c for c in REQUIRED_CLIPS if find(c) is None]
    if missing_shots or missing_clips:
        subprocess.check_call([sys.executable, str(root / "scripts" / "generate_mock_ui.py")])
        subprocess.check_call(["bash", str(root / "scripts" / "generate_test_clips.sh")])
        fallbacks.extend(missing_shots + missing_clips)

    for name in REQUIRED_SHOTS + REQUIRED_CLIPS:
        src = find(name)
        if src is None:
            raise SystemExit(f"Unable to resolve {name}")
        dest = media / name
        shutil.copy2(src, dest)
        resolved[name] = str(dest)

    manifest = {"resolved": resolved, "fallbacks": fallbacks}
    (media / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
