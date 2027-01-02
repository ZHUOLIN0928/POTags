#!/usr/bin/env python3
"""Generate Apple-like POTags macOS window stills from royalty-free photos."""

from __future__ import annotations

import argparse
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

W, H = 1920, 1200
SIDEBAR = 248
TITLE_H = 52
BG = (18, 18, 22, 255)
SIDEBAR_BG = (28, 28, 34, 255)
CARD = (36, 36, 44, 255)
TEXT = (245, 245, 247, 255)
MUTED = (168, 168, 178, 255)
ACCENT = (47, 107, 255, 255)


def font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    candidates = [
        "/System/Library/Fonts/SFNS.ttf",
        "/System/Library/Fonts/Supplemental/Arial Bold.ttf" if bold else "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/Library/Fonts/Arial.ttf",
    ]
    for path in candidates:
        try:
            return ImageFont.truetype(path, size=size)
        except OSError:
            continue
    return ImageFont.load_default()


def cover(im: Image.Image, tw: int, th: int) -> Image.Image:
    im = im.convert("RGB")
    scale = max(tw / im.width, th / im.height)
    nw, nh = int(im.width * scale), int(im.height * scale)
    im = im.resize((nw, nh), Image.Resampling.LANCZOS)
    left = (nw - tw) // 2
    top = (nh - th) // 2
    return im.crop((left, top, left + tw, top + th))


def rounded_paste(base: Image.Image, photo: Image.Image, box: tuple[int, int, int, int], radius: int = 10) -> None:
    x0, y0, x1, y1 = box
    tile = cover(photo, x1 - x0, y1 - y0).convert("RGBA")
    mask = Image.new("L", tile.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, tile.size[0] - 1, tile.size[1] - 1), radius=radius, fill=255)
    base.paste(tile, (x0, y0), mask)


def traffic_lights(draw: ImageDraw.ImageDraw, x: int, y: int) -> None:
    for i, color in enumerate(((255, 95, 87), (254, 188, 46), (40, 200, 64))):
        cx = x + i * 20
        draw.ellipse((cx, y, cx + 12, y + 12), fill=color)


def chrome(title: str) -> Image.Image:
    img = Image.new("RGBA", (W, H), BG)
    draw = ImageDraw.Draw(img)
    draw.rectangle((0, 0, W, TITLE_H), fill=(24, 24, 30, 255))
    traffic_lights(draw, 18, 20)
    draw.text((W // 2, 16), title, font=font(18, True), fill=TEXT, anchor="mt")
    draw.rectangle((0, TITLE_H, SIDEBAR, H), fill=SIDEBAR_BG)
    items = ["Library", "Memories", "Places", "People", "Videos", "Vault"]
    y = TITLE_H + 28
    for i, item in enumerate(items):
        if i == 0:
            draw.rounded_rectangle((16, y - 8, SIDEBAR - 16, y + 28), radius=8, fill=(47, 107, 255, 48))
            draw.text((32, y), item, font=font(16, True), fill=TEXT)
        else:
            draw.text((32, y), item, font=font(16), fill=MUTED)
        y += 42
    draw.text((24, H - 48), "On-device · 100,284 items", font=font(13), fill=MUTED)
    return img


def search_orb(img: Image.Image, query: str | None = None) -> None:
    overlay = Image.new("RGBA", img.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    if query:
        d.rounded_rectangle((W - 520, H - 92, W - 36, H - 36), radius=28, fill=(32, 32, 40, 220))
        d.text((W - 492, H - 78), query, font=font(20), fill=TEXT)
    else:
        d.ellipse((W - 108, H - 108, W - 40, H - 40), fill=(32, 32, 40, 230))
        d.ellipse((W - 90, H - 90, W - 58, H - 58), outline=TEXT, width=3)
        d.line((W - 62, H - 62, W - 50, H - 50), fill=TEXT, width=3)
    img.alpha_composite(overlay)


def load_photos(folder: Path) -> list[Image.Image]:
    files = sorted([*folder.glob("*.jpg"), *folder.glob("*.png")])
    if not files:
        raise SystemExit(f"No photos in {folder}")
    return [Image.open(p) for p in files]


def grid(img: Image.Image, photos: list[Image.Image], indices: list[int], cols: int = 4) -> None:
    gap = 10
    left = SIDEBAR + 18
    top = TITLE_H + 18
    right = W - 18
    bottom = H - 18
    cell_w = (right - left - gap * (cols - 1)) // cols
    cell_h = int(cell_w * 0.72)
    for n, idx in enumerate(indices):
        r, c = divmod(n, cols)
        x0 = left + c * (cell_w + gap)
        y0 = top + r * (cell_h + gap)
        if y0 + cell_h > bottom:
            break
        rounded_paste(img, photos[idx % len(photos)], (x0, y0, x0 + cell_w, y0 + cell_h), 12)


def make_grid(photos: list[Image.Image], title: str, query: str | None, indices: list[int]) -> Image.Image:
    img = chrome(title)
    grid(img, photos, indices)
    search_orb(img, query)
    return img.convert("RGB")


def make_detail(photos: list[Image.Image]) -> Image.Image:
    img = chrome("POTags — Detail")
    hero = photos[10 % len(photos)]
    rounded_paste(img, hero, (SIDEBAR + 28, TITLE_H + 28, W - 420, H - 36), 16)
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((W - 392, TITLE_H + 28, W - 28, H - 36), radius=16, fill=CARD)
    d.text((W - 364, TITLE_H + 52), "On-device tags", font=font(18, True), fill=TEXT)
    tags = ["#TokyoNight", "#35mm", "#GoldenHour", "#OnDeviceONNX", "0ms Cloud Upload"]
    y = TITLE_H + 100
    for tag in tags:
        d.rounded_rectangle((W - 364, y, W - 56, y + 40), radius=20, fill=(47, 107, 255, 40))
        d.text((W - 344, y + 8), tag, font=font(16), fill=TEXT)
        y += 54
    d.text((W - 364, y + 12), "SigLIP2 · local index", font=font(14), fill=MUTED)
    return img.convert("RGB")


def make_video(photos: list[Image.Image]) -> Image.Image:
    img = chrome("POTags — Video")
    rounded_paste(img, photos[14 % len(photos)], (SIDEBAR + 28, TITLE_H + 28, W - 28, H - 140), 16)
    d = ImageDraw.Draw(img)
    cx, cy = (SIDEBAR + W) // 2, (TITLE_H + H - 140) // 2
    d.ellipse((cx - 42, cy - 42, cx + 42, cy + 42), fill=(0, 0, 0, 140))
    d.polygon([(cx - 12, cy - 20), (cx - 12, cy + 20), (cx + 22, cy)], fill=TEXT)
    d.rounded_rectangle((SIDEBAR + 28, H - 112, W - 28, H - 36), radius=12, fill=CARD)
    d.rounded_rectangle((SIDEBAR + 48, H - 78, W - 48, H - 66), radius=6, fill=(70, 70, 80))
    d.rounded_rectangle((SIDEBAR + 48, H - 78, SIDEBAR + 520, H - 66), radius=6, fill=ACCENT)
    d.text((SIDEBAR + 48, H - 104), "00:12  /  00:48   4K · local playback", font=font(14), fill=MUTED)
    return img.convert("RGB")


def make_mcp(photos: list[Image.Image]) -> Image.Image:
    img = chrome("POTags + MCP")
    grid(img, photos, list(range(8)), cols=3)
    d = ImageDraw.Draw(img)
    d.rounded_rectangle((W - 620, TITLE_H + 24, W - 24, H - 24), radius=16, fill=(10, 12, 16, 255))
    d.text((W - 592, TITLE_H + 44), "potags-mcp-server  ·  stdio", font=font(16, True), fill=(94, 234, 212))
    lines = [
        "> tools/list",
        "search_memories",
        "get_asset",
        "list_tags",
        "semantic_query  \"neon street\"",
        "→ 128 hits  ·  11 ms  ·  local",
        "vault isolated  ·  paths redacted",
    ]
    y = TITLE_H + 88
    mono = font(15)
    for line in lines:
        d.text((W - 592, y), line, font=mono, fill=TEXT if not line.startswith("→") else (94, 234, 212))
        y += 36
    return img.convert("RGB")


def main() -> None:
    parser = argparse.ArgumentParser()
    root = Path(__file__).resolve().parents[1]
    parser.add_argument("--photos", default=str(root / "samples" / "hero-photos"))
    parser.add_argument("--out", default=str(root / "samples" / "shots"))
    args = parser.parse_args()
    photos = load_photos(Path(args.photos))
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    plates = {
        "shot-grid.png": make_grid(photos, "POTags", None, list(range(16))),
        "shot-search.png": make_grid(photos, "POTags", "neon", [0, 1, 2, 10, 12, 0, 1, 2]),
        "shot-neon.png": make_grid(photos, "POTags", "neon", [0, 1, 2, 10, 12, 0, 1, 2, 10, 12, 0, 1]),
        "shot-mountain.png": make_grid(photos, "POTags", "mountain", [3, 4, 5, 14, 15, 3, 4, 5, 14, 15, 3, 4]),
        "shot-coffee.png": make_grid(photos, "POTags", "coffee", [6, 7, 6, 7, 6, 7, 6, 7]),
        "shot-cat.png": make_grid(photos, "POTags", "cat", [8, 9, 8, 9, 8, 9, 8, 9]),
        "shot-detail.png": make_detail(photos),
        "shot-video.png": make_video(photos),
        "shot-mcp.png": make_mcp(photos),
    }
    for name, im in plates.items():
        dest = out / name
        im.save(dest, "PNG", optimize=True)
        print(f"wrote {dest} {im.size}")


if __name__ == "__main__":
    main()
