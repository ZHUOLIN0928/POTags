#!/usr/bin/env python3
"""Resolve promo-v2 media into public/media, generating sample fallbacks if needed."""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = Path(__file__).resolve().parent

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
    "shot-detail.png",
    "shot-video.png",
    "shot-mcp.png",
]
EXTRA_SHOTS = [
    "shot-neon.png",
    "shot-mountain.png",
    "shot-coffee.png",
    "shot-cat.png",
]
REQUIRED_PHOTOS = [f"{i:02d}.jpg" for i in range(1, 13)]
ALL_PHOTOS = [f"{i:02d}.jpg" for i in range(1, 17)]


def run(cmd: list[str], cwd: Path | None = None) -> None:
    print("+", " ".join(cmd))
    subprocess.check_call(cmd, cwd=str(cwd) if cwd else None)


def photo_ok(path: Path) -> bool:
    return path.exists() and path.stat().st_size > 10_000


def shot_ok(path: Path) -> bool:
    return path.exists() and path.stat().st_size > 50_000


def clip_ok(path: Path) -> bool:
    return path.exists() and path.stat().st_size > 50_000


def find_photo(clips_dir: Path, name: str) -> Path | None:
    candidates = [
        clips_dir / "hero-photos" / name,
        clips_dir / name,
        ROOT / "samples" / "hero-photos" / name,
        ROOT / "public" / "media" / "hero-photos" / name,
    ]
    stem = Path(name).stem
    for folder in (clips_dir / "hero-photos", clips_dir, ROOT / "samples" / "hero-photos"):
        candidates.append(folder / f"{stem}.png")
    for path in candidates:
        if photo_ok(path):
            return path
    return None


def find_named(clips_dir: Path, name: str) -> Path | None:
    candidates = [
        clips_dir / name,
        ROOT / "samples" / "clips" / name,
        ROOT / "samples" / "shots" / name,
        ROOT / "public" / "media" / name,
    ]
    for path in candidates:
        if path.exists() and path.stat().st_size > 1000:
            return path
    return None


def ensure_photos(clips_dir: Path, fallbacks: list[str]) -> None:
    missing = [name for name in ALL_PHOTOS if find_photo(clips_dir, name) is None]
    if not missing:
        return
    dest = ROOT / "samples" / "hero-photos"
    dest.mkdir(parents=True, exist_ok=True)
    run([sys.executable, str(SCRIPTS / "download_samples.py"), "--out", str(dest)])
    fallbacks.append("hero-photos")


def ensure_shots(clips_dir: Path, fallbacks: list[str]) -> None:
    needed = REQUIRED_SHOTS + EXTRA_SHOTS
    missing = [name for name in needed if not shot_ok(find_named(clips_dir, name) or Path("/nonexistent"))]
    shots_dir = ROOT / "samples" / "shots"
    if not missing and (shots_dir / "layout.json").exists():
        return
    photos = ROOT / "samples" / "hero-photos"
    ensure_photos(clips_dir, fallbacks)
    run(
        [
            sys.executable,
            str(SCRIPTS / "generate_mock_ui.py"),
            "--photos",
            str(photos),
            "--out",
            str(shots_dir),
        ]
    )
    fallbacks.append("shot-*.png")


def ensure_clips(clips_dir: Path, fallbacks: list[str]) -> None:
    missing = [name for name in REQUIRED_CLIPS if not clip_ok(find_named(clips_dir, name) or Path("/nonexistent"))]
    if not missing:
        return
    ensure_shots(clips_dir, fallbacks)
    env_cmd = ["bash", str(SCRIPTS / "generate_test_clips.sh")]
    run(env_cmd)
    fallbacks.append("v2-0*.mp4")


def copy_file(src: Path, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and dest.stat().st_size == src.stat().st_size and dest.stat().st_mtime >= src.stat().st_mtime:
        return
    shutil.copy2(src, dest)


def main() -> None:
    parser = argparse.ArgumentParser(description="Prepare promo-v2 public/media from a clips directory")
    parser.add_argument("--clips-dir", required=True)
    parser.add_argument("--public-media", default=str(ROOT / "public" / "media"))
    args = parser.parse_args()

    clips_dir = Path(args.clips_dir).expanduser().resolve()
    public_media = Path(args.public_media).expanduser()
    if not public_media.is_absolute():
        public_media = (Path.cwd() / public_media).resolve()
    public_media.mkdir(parents=True, exist_ok=True)
    (public_media / "hero-photos").mkdir(parents=True, exist_ok=True)

    fallbacks: list[str] = []
    files: dict[str, dict] = {}

    ensure_photos(clips_dir, fallbacks)
    ensure_shots(clips_dir, fallbacks)
    ensure_clips(clips_dir, fallbacks)

    # Photos: CONTRACT requires 01–12; copy 13–16 when present.
    for name in ALL_PHOTOS:
        src = find_photo(clips_dir, name)
        required = name in REQUIRED_PHOTOS
        if src is None:
            if required:
                raise SystemExit(f"required photo missing after fallbacks: {name}")
            continue
        dest = public_media / "hero-photos" / src.name.replace(".png", ".jpg") if src.suffix.lower() == ".png" else public_media / "hero-photos" / name
        if src.suffix.lower() == ".png":
            dest = public_media / "hero-photos" / f"{Path(name).stem}.png"
        else:
            dest = public_media / "hero-photos" / name
        copy_file(src, dest)
        files[f"hero-photos/{dest.name}"] = {
            "path": str(dest.resolve()),
            "static": f"media/hero-photos/{dest.name}",
            "source": str(src),
            "fallback": "hero-photos" in fallbacks,
        }

    for name in REQUIRED_SHOTS + EXTRA_SHOTS:
        src = find_named(clips_dir, name)
        if src is None or not shot_ok(src):
            if name in REQUIRED_SHOTS:
                raise SystemExit(f"required shot missing after fallbacks: {name}")
            continue
        dest = public_media / name
        copy_file(src, dest)
        files[name] = {
            "path": str(dest.resolve()),
            "static": f"media/{name}",
            "source": str(src),
            "fallback": "shot-*.png" in fallbacks,
        }

    for name in REQUIRED_CLIPS:
        src = find_named(clips_dir, name)
        if src is None or not clip_ok(src):
            raise SystemExit(f"required clip missing after fallbacks: {name}")
        dest = public_media / name
        copy_file(src, dest)
        files[name] = {
            "path": str(dest.resolve()),
            "static": f"media/{name}",
            "source": str(src),
            "fallback": "v2-0*.mp4" in fallbacks,
        }

    manifest = {
        "mediaBase": str(public_media.resolve()),
        "staticBase": "media",
        "fallbacks": fallbacks,
        "files": files,
    }
    manifest_path = public_media / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"wrote {manifest_path}")
    print(f"resolved {len(files)} files; fallbacks={fallbacks or 'none'}")


if __name__ == "__main__":
    main()
