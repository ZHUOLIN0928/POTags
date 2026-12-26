#!/usr/bin/env python3
"""Download royalty-free Unsplash photos for standalone promo-v2 renders."""

from __future__ import annotations

import argparse
import ssl
import urllib.request
from pathlib import Path

# Unsplash License (https://unsplash.com/license) — free to download and use.
PHOTOS = [
    ("01.jpg", "https://images.unsplash.com/photo-1540959733332-eab4deabeeaf?auto=format&fit=crop&w=1600&q=80", "tokyo neon street"),
    ("02.jpg", "https://images.unsplash.com/photo-1519501025264-65ba15a82390?auto=format&fit=crop&w=1600&q=80", "city night neon"),
    ("03.jpg", "https://images.unsplash.com/photo-1550684848-fac1c5b4e853?auto=format&fit=crop&w=1600&q=80", "neon abstract"),
    ("04.jpg", "https://images.unsplash.com/photo-1464822759023-fed622ff2c3b?auto=format&fit=crop&w=1600&q=80", "alpine mountain"),
    ("05.jpg", "https://images.unsplash.com/photo-1486870591958-9b9d0d1dda99?auto=format&fit=crop&w=1600&q=80", "mountain ridge"),
    ("06.jpg", "https://images.unsplash.com/photo-1469474968028-56623f02e42e?auto=format&fit=crop&w=1600&q=80", "sunlit mountain"),
    ("07.jpg", "https://images.unsplash.com/photo-1495474472287-4d71bcdd2085?auto=format&fit=crop&w=1600&q=80", "coffee cup"),
    ("08.jpg", "https://images.unsplash.com/photo-1509042239860-f550ce710b93?auto=format&fit=crop&w=1600&q=80", "coffee pour"),
    ("09.jpg", "https://images.unsplash.com/photo-1514888286974-6c03e2ca1dba?auto=format&fit=crop&w=1600&q=80", "cat portrait"),
    ("10.jpg", "https://images.unsplash.com/photo-1495360010541-f48722b34f7d?auto=format&fit=crop&w=1600&q=80", "cat closeup"),
    ("11.jpg", "https://images.unsplash.com/photo-1503899036084-c55cdd92da26?auto=format&fit=crop&w=1600&q=80", "tokyo night"),
    ("12.jpg", "https://images.unsplash.com/photo-1500530855697-b586d89ba3ee?auto=format&fit=crop&w=1600&q=80", "golden hour field"),
    ("13.jpg", "https://images.unsplash.com/photo-1477959858617-67f85cf4f1df?auto=format&fit=crop&w=1600&q=80", "city skyline"),
    ("14.jpg", "https://images.unsplash.com/photo-1441974231531-c6227db76b6e?auto=format&fit=crop&w=1600&q=80", "forest light"),
    ("15.jpg", "https://images.unsplash.com/photo-1507525428034-b723cf961d3e?auto=format&fit=crop&w=1600&q=80", "ocean beach"),
    ("16.jpg", "https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05?auto=format&fit=crop&w=1600&q=80", "foggy hills"),
]


def download(url: str, dest: Path) -> None:
    ctx = ssl.create_default_context()
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "POTagsPromoV2/2.0 (royalty-free sample fetch)"},
    )
    with urllib.request.urlopen(req, context=ctx, timeout=60) as resp:
        dest.write_bytes(resp.read())


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--out",
        default=str(Path(__file__).resolve().parents[1] / "samples" / "hero-photos"),
    )
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name, url, label in PHOTOS:
        dest = out / name
        if dest.exists() and dest.stat().st_size > 10_000:
            print(f"keep {name} ({label})")
            continue
        print(f"get  {name} ({label})")
        download(url, dest)
        print(f"  -> {dest.stat().st_size} bytes")


if __name__ == "__main__":
    main()
