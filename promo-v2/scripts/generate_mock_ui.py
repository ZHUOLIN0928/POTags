#!/usr/bin/env python3
"""Render photorealistic macOS dark-mode POTags window screenshots for promo-v2."""

from __future__ import annotations

import argparse
import json
import math
import os
import subprocess
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageEnhance, ImageFilter, ImageFont, ImageOps

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PHOTOS = ROOT / "samples" / "hero-photos"
DEFAULT_OUT = ROOT / "samples" / "shots"

CANVAS_W = 1920
CANVAS_H = 1200
SCALE = 2

# Window sits with enough margin that a 60px crop to 1920×1080 still shows chrome.
WIN_X, WIN_Y = 48, 72
WIN_W, WIN_H = 1824, 1056
TITLE_H = 52
SIDEBAR_W = 252
RADIUS = 12

SHOTS = [
    "shot-grid.png",
    "shot-search.png",
    "shot-detail.png",
    "shot-video.png",
    "shot-mcp.png",
    "shot-neon.png",
    "shot-mountain.png",
    "shot-coffee.png",
    "shot-cat.png",
]

PHOTO_META = {
    "01.jpg": {"title": "Shibuya Crossing", "place": "Tokyo", "tags": ["#TokyoNight", "#Street", "#Neon"], "theme": "neon"},
    "02.jpg": {"title": "Midtown After Rain", "place": "New York", "tags": ["#CityNight", "#Neon", "#Rain"], "theme": "neon"},
    "03.jpg": {"title": "Oil and Light", "place": "Studio", "tags": ["#Neon", "#Abstract", "#Color"], "theme": "neon"},
    "04.jpg": {"title": "Valley Overlook", "place": "Banff", "tags": ["#Mountain", "#Alpine", "#Trail"], "theme": "mountain"},
    "05.jpg": {"title": "Ridge Line", "place": "Dolomites", "tags": ["#Mountain", "#Ridge", "#Hiking"], "theme": "mountain"},
    "06.jpg": {"title": "Sunlit Peak", "place": "Yosemite", "tags": ["#Mountain", "#GoldenHour", "#Vista"], "theme": "mountain"},
    "07.jpg": {"title": "Three Cups", "place": "Cafe", "tags": ["#Coffee", "#Latte", "#Morning"], "theme": "coffee"},
    "08.jpg": {"title": "Table for Two", "place": "Cafe", "tags": ["#Coffee", "#LatteArt", "#Cafe"], "theme": "coffee"},
    "09.jpg": {"title": "Green Room", "place": "Home", "tags": ["#Cat", "#Portrait", "#Indoor"], "theme": "cat"},
    "10.jpg": {"title": "Stair Watch", "place": "Home", "tags": ["#Cat", "#Tabby", "#WindowLight"], "theme": "cat"},
    "11.jpg": {"title": "Kabukicho Night", "place": "Tokyo", "tags": ["#TokyoNight", "#35mm", "#Neon"], "theme": "neon"},
    "12.jpg": {"title": "Desert Road", "place": "Nevada", "tags": ["#GoldenHour", "#35mm", "#Road"], "theme": "golden"},
    "13.jpg": {"title": "Skyline Dusk", "place": "Chicago", "tags": ["#City", "#Skyline", "#Dusk"], "theme": "city"},
    "14.jpg": {"title": "Forest Light", "place": "Olympic", "tags": ["#Forest", "#Light", "#Trail"], "theme": "forest"},
    "15.jpg": {"title": "Tide Line", "place": "Maui", "tags": ["#Ocean", "#Beach", "#GoldenHour"], "theme": "ocean"},
    "16.jpg": {"title": "Fog Ridge", "place": "Oregon", "tags": ["#Mountain", "#Fog", "#Hills"], "theme": "mountain"},
}

THEME_IDS = {
    "neon": ["01.jpg", "02.jpg", "03.jpg", "11.jpg"],
    "mountain": ["04.jpg", "05.jpg", "06.jpg", "16.jpg"],
    "coffee": ["07.jpg", "08.jpg"],
    "cat": ["09.jpg", "10.jpg"],
}

SIDEBAR_SECTIONS = [
    (
        "Library",
        [
            ("All Photos", "16", True),
            ("Photos", "15", False),
            ("Videos", "1", False),
            ("People", "4", False),
            ("Places", "9", False),
            ("Recents", "16", False),
            ("Favorites", "6", False),
        ],
    ),
    (
        "Categories",
        [
            ("Tokyo Nights", "4", False),
            ("Mountains", "5", False),
            ("Coffee", "2", False),
            ("Cats", "2", False),
        ],
    ),
    (
        "My Albums",
        [
            ("Weekend Walks", "8", False),
            ("Studio Selects", "5", False),
        ],
    ),
    (
        "Utilities",
        [
            ("Duplicates", "0", False),
            ("Background Tasks", "", False),
            ("Settings", "", False),
        ],
    ),
]


def S(v: float) -> int:
    return int(round(v * SCALE))


def rgba(hex_color: str, alpha: int = 255) -> tuple[int, int, int, int]:
    h = hex_color.lstrip("#")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16), alpha)


def load_font(size: float, weight: str = "regular", mono: bool = False) -> ImageFont.FreeTypeFont:
    px = max(8, S(size))
    if mono:
        path = "/System/Library/Fonts/SFNSMono.ttf"
        if os.path.exists(path):
            return ImageFont.truetype(path, px)
        return ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", px, index=0)
    # SFNS is the system UI face; Helvetica Neue gives reliable weight cuts.
    neue = "/System/Library/Fonts/HelveticaNeue.ttc"
    index = {"regular": 0, "bold": 1, "medium": 10, "light": 7}.get(weight, 0)
    if os.path.exists(neue):
        try:
            return ImageFont.truetype(neue, px, index=index)
        except OSError:
            pass
    sf = "/System/Library/Fonts/SFNS.ttf"
    if os.path.exists(sf):
        return ImageFont.truetype(sf, px)
    return ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", px, index=0)


def text_size(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.FreeTypeFont) -> tuple[int, int]:
    box = draw.textbbox((0, 0), text, font=font)
    return box[2] - box[0], box[3] - box[1]


def cover_crop(im: Image.Image, tw: int, th: int, focus: tuple[float, float] = (0.5, 0.42)) -> Image.Image:
    im = ImageOps.exif_transpose(im).convert("RGB")
    src_w, src_h = im.size
    scale = max(tw / src_w, th / src_h)
    nw, nh = max(tw, int(math.ceil(src_w * scale))), max(th, int(math.ceil(src_h * scale)))
    im = im.resize((nw, nh), Image.Resampling.LANCZOS)
    cx = int(nw * focus[0])
    cy = int(nh * focus[1])
    left = min(max(0, cx - tw // 2), nw - tw)
    top = min(max(0, cy - th // 2), nh - th)
    return im.crop((left, top, left + tw, top + th))


def rounded_mask(size: tuple[int, int], radius: int) -> Image.Image:
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, size[0] - 1, size[1] - 1), radius=radius, fill=255)
    return mask


def paste_rounded(base: Image.Image, im: Image.Image, xy: tuple[int, int], radius: int) -> None:
    mask = rounded_mask(im.size, radius)
    if base.mode != "RGBA":
        base.paste(im.convert(base.mode), xy, mask)
        return
    layer = Image.new("RGBA", base.size, (0, 0, 0, 0))
    src = im.convert("RGBA")
    layer.paste(src, xy, mask)
    base.alpha_composite(layer)


def paste_masked(canvas: Image.Image, layer: Image.Image, mask: Image.Image) -> None:
    tmp = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    tmp.paste(layer.convert("RGBA"), (0, 0), mask)
    canvas.alpha_composite(tmp)


def window_mask(size: tuple[int, int], box: tuple[int, int, int, int], radius: int) -> Image.Image:
    mask = Image.new("L", size, 0)
    ImageDraw.Draw(mask).rounded_rectangle(box, radius=radius, fill=255)
    return mask


def draw_round_rect(
    draw: ImageDraw.ImageDraw,
    box: tuple[int, int, int, int],
    radius: int,
    fill=None,
    outline=None,
    width: int = 1,
) -> None:
    draw.rounded_rectangle(box, radius=radius, fill=fill, outline=outline, width=width)


class Fonts:
    def __init__(self) -> None:
        self.title = load_font(13, "medium")
        self.sidebar_header = load_font(11, "bold")
        self.sidebar_item = load_font(13, "regular")
        self.sidebar_item_sel = load_font(13, "medium")
        self.sidebar_count = load_font(12, "regular")
        self.header = load_font(22, "bold")
        self.subhead = load_font(12, "regular")
        self.body = load_font(13, "regular")
        self.body_med = load_font(13, "medium")
        self.caption = load_font(11, "regular")
        self.micro = load_font(10, "medium")
        self.pill = load_font(12, "medium")
        self.search = load_font(14, "regular")
        self.mono = load_font(12, "regular", mono=True)
        self.mono_sm = load_font(11, "regular", mono=True)
        self.mono_lg = load_font(13, "regular", mono=True)
        self.inspector_title = load_font(16, "bold")
        self.player = load_font(12, "medium")


class PhotoLibrary:
    def __init__(self, photos_dir: Path) -> None:
        self.photos_dir = photos_dir
        self.images: dict[str, Image.Image] = {}
        missing = []
        for name in PHOTO_META:
            path = photos_dir / name
            if not path.exists() or path.stat().st_size < 10_000:
                missing.append(name)
                continue
            self.images[name] = Image.open(path).convert("RGB")
        if missing:
            downloader = Path(__file__).resolve().parent / "download_samples.py"
            subprocess.check_call(
                [sys.executable, str(downloader), "--out", str(photos_dir)]
            )
            missing = []
            for name in PHOTO_META:
                path = photos_dir / name
                if not path.exists() or path.stat().st_size < 10_000:
                    missing.append(name)
                    continue
                self.images[name] = Image.open(path).convert("RGB")
        if missing:
            raise SystemExit(
                f"Missing sample photos in {photos_dir}: {', '.join(missing)}. "
                "Run python3 scripts/download_samples.py first."
            )

    def get(self, name: str) -> Image.Image:
        return self.images[name]


def make_desktop(lib: PhotoLibrary) -> Image.Image:
    w, h = S(CANVAS_W), S(CANVAS_H)
    wall = cover_crop(lib.get("11.jpg"), w, h, focus=(0.5, 0.35))
    wall = ImageEnhance.Brightness(wall).enhance(0.22)
    wall = ImageEnhance.Color(wall).enhance(0.55)
    wall = wall.filter(ImageFilter.GaussianBlur(radius=S(28)))
    overlay = Image.new("RGB", (w, h), (8, 8, 12))
    desktop = Image.blend(wall, overlay, 0.55)
    # Soft vignette
    vignette = Image.new("L", (w, h), 0)
    vd = ImageDraw.Draw(vignette)
    vd.ellipse((-S(200), -S(160), w + S(200), h + S(220)), fill=255)
    vignette = vignette.filter(ImageFilter.GaussianBlur(radius=S(80)))
    dark = Image.new("RGB", (w, h), (4, 4, 6))
    desktop = Image.composite(desktop, dark, vignette)
    return desktop.convert("RGBA")


def window_shadow(canvas: Image.Image, box: tuple[int, int, int, int], radius: int) -> None:
    x0, y0, x1, y1 = box
    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    sd = ImageDraw.Draw(shadow)
    sd.rounded_rectangle((x0, y0 + S(18), x1, y1 + S(22)), radius=radius, fill=(0, 0, 0, 150))
    shadow = shadow.filter(ImageFilter.GaussianBlur(radius=S(28)))
    canvas.alpha_composite(shadow)
    contact = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    cd = ImageDraw.Draw(contact)
    cd.rounded_rectangle((x0, y0 + S(4), x1, y1 + S(8)), radius=radius, fill=(0, 0, 0, 90))
    contact = contact.filter(ImageFilter.GaussianBlur(radius=S(8)))
    canvas.alpha_composite(contact)


def draw_traffic_lights(draw: ImageDraw.ImageDraw, x: int, y: int) -> None:
    colors = [(255, 95, 87), (254, 188, 46), (40, 200, 64)]
    r = S(6)
    gap = S(20)
    for i, color in enumerate(colors):
        cx = x + i * gap
        draw.ellipse((cx - r, y - r, cx + r, y + r), fill=color + (255,))
        # tiny inner highlight
        hr = S(2)
        draw.ellipse((cx - hr, y - r + S(1), cx + hr, y - r + S(1) + hr * 2), fill=(255, 255, 255, 70))


def draw_icon_dot(draw: ImageDraw.ImageDraw, x: int, y: int, kind: str, selected: bool) -> None:
    color = (10, 132, 255, 255) if selected else (174, 174, 178, 255)
    w = max(2, S(1.4))
    if kind in ("All Photos", "Photos", "Recents", "Favorites", "Weekend Walks", "Studio Selects"):
        draw.rounded_rectangle((x, y + S(1), x + S(14), y + S(13)), radius=S(2), outline=color, width=w)
        draw.ellipse((x + S(3), y + S(3), x + S(6), y + S(6)), fill=color)
        draw.polygon(
            [(x + S(2), y + S(12)), (x + S(6), y + S(7)), (x + S(9), y + S(10)), (x + S(12), y + S(6)), (x + S(13), y + S(12))],
            fill=color,
        )
    elif kind == "Videos":
        draw.rounded_rectangle((x, y + S(2), x + S(14), y + S(12)), radius=S(2), outline=color, width=w)
        draw.polygon([(x + S(5), y + S(4)), (x + S(5), y + S(10)), (x + S(11), y + S(7))], fill=color)
    elif kind == "People":
        draw.ellipse((x + S(4), y + S(1), x + S(10), y + S(7)), outline=color, width=w)
        draw.arc((x + S(1), y + S(8), x + S(13), y + S(16)), 200, 340, fill=color, width=w)
    elif kind == "Places":
        draw.ellipse((x + S(3), y, x + S(11), y + S(8)), outline=color, width=w)
        draw.polygon([(x + S(7), y + S(14)), (x + S(4), y + S(7)), (x + S(10), y + S(7))], fill=color)
        draw.ellipse((x + S(5.5), y + S(2.5), x + S(8.5), y + S(5.5)), fill=color)
    elif kind == "Settings":
        draw.ellipse((x + S(2), y + S(2), x + S(12), y + S(12)), outline=color, width=w)
        draw.ellipse((x + S(5), y + S(5), x + S(9), y + S(9)), outline=color, width=w)
    elif kind == "Background Tasks":
        draw.arc((x + S(1), y + S(1), x + S(13), y + S(13)), 40, 320, fill=color, width=w)
        draw.line((x + S(7), y + S(7), x + S(7), y + S(3)), fill=color, width=w)
        draw.line((x + S(7), y + S(7), x + S(10), y + S(8)), fill=color, width=w)
    else:
        draw.rounded_rectangle((x + S(1), y + S(2), x + S(13), y + S(12)), radius=S(2), outline=color, width=w)
        draw.line((x + S(4), y + S(6), x + S(10), y + S(6)), fill=color, width=w)
        draw.line((x + S(4), y + S(9), x + S(9), y + S(9)), fill=color, width=w)


def draw_sidebar(
    img: Image.Image,
    fonts: Fonts,
    origin: tuple[int, int],
    height: int,
    selected: str = "All Photos",
    category: str | None = None,
) -> None:
    draw = ImageDraw.Draw(img)
    x, y = origin
    w = S(SIDEBAR_W)
    draw.rectangle((x, y, x + w, y + height), fill=rgba("#161618"))
    draw.line((x + w, y, x + w, y + height), fill=rgba("#2c2c2e"), width=S(1))

    cursor = y + S(14)
    for section, items in SIDEBAR_SECTIONS:
        draw.text((x + S(18), cursor), section.upper(), font=fonts.sidebar_header, fill=rgba("#8e8e93"))
        cursor += S(22)
        for label, count, _default in items:
            is_sel = label == selected or (category is not None and label == category)
            row_h = S(28)
            if is_sel:
                draw_round_rect(
                    draw,
                    (x + S(10), cursor - S(4), x + w - S(10), cursor - S(4) + row_h),
                    S(7),
                    fill=rgba("#0A84FF", 46),
                )
            draw_icon_dot(draw, x + S(20), cursor, label, is_sel)
            font = fonts.sidebar_item_sel if is_sel else fonts.sidebar_item
            fill = rgba("#F5F5F7") if is_sel else rgba("#E5E5EA")
            draw.text((x + S(42), cursor - S(1)), label, font=font, fill=fill)
            if count:
                cw, _ = text_size(draw, count, fonts.sidebar_count)
                draw.text((x + w - S(20) - cw, cursor), count, font=fonts.sidebar_count, fill=rgba("#8e8e93"))
            cursor += S(28)
        cursor += S(12)

    # Library status footer
    footer_y = y + height - S(36)
    draw.line((x + S(16), footer_y, x + w - S(16), footer_y), fill=rgba("#2c2c2e"), width=S(1))
    draw.ellipse((x + S(18), footer_y + S(14), x + S(26), footer_y + S(22)), fill=rgba("#30D158"))
    draw.text((x + S(32), footer_y + S(11)), "Local library · indexed", font=fonts.caption, fill=rgba("#8e8e93"))


def draw_titlebar(img: Image.Image, fonts: Fonts, box: tuple[int, int, int, int], title: str = "POTags") -> None:
    draw = ImageDraw.Draw(img)
    x0, y0, x1, _y1 = box
    draw.rectangle((x0, y0, x1, y0 + S(TITLE_H)), fill=rgba("#2A2A2C"))
    draw.line((x0, y0 + S(TITLE_H), x1, y0 + S(TITLE_H)), fill=rgba("#3A3A3C"), width=S(1))
    draw_traffic_lights(draw, x0 + S(20), y0 + S(TITLE_H) // 2)
    tw, th = text_size(draw, title, fonts.title)
    draw.text(((x0 + x1 - tw) // 2, y0 + (S(TITLE_H) - th) // 2 - S(1)), title, font=fonts.title, fill=rgba("#F5F5F7"))
    # trailing toolbar buttons
    gx = x1 - S(78)
    gy = y0 + S(TITLE_H) // 2
    for i in range(2):
        bx0 = gx + i * S(30)
        draw.rounded_rectangle((bx0, gy - S(11), bx0 + S(22), gy + S(11)), radius=S(6), fill=rgba("#3A3A3C"))
        if i == 0:
            for r in range(2):
                for c in range(2):
                    draw.rounded_rectangle(
                        (bx0 + S(5) + c * S(7), gy - S(6) + r * S(7), bx0 + S(10) + c * S(7), gy - S(1) + r * S(7)),
                        radius=S(1),
                        fill=rgba("#D1D1D6"),
                    )
        else:
            for r in range(3):
                yy = gy - S(5) + r * S(5)
                draw.line((bx0 + S(6), yy, bx0 + S(16), yy), fill=rgba("#D1D1D6"), width=S(1.4))


def draw_search_orb(
    img: Image.Image,
    fonts: Fonts,
    content_box: tuple[int, int, int, int],
    query: str | None = None,
    placeholder: str = "Search scenes, text, or people",
) -> None:
    draw = ImageDraw.Draw(img)
    _x0, _y0, x1, y1 = content_box
    expanded = query is not None
    if expanded:
        label = query if query else placeholder
        tw, th = text_size(draw, label, fonts.search)
        orb_w = max(S(280), tw + S(78))
        orb_h = S(44)
        ox1 = x1 - S(22)
        oy1 = y1 - S(22)
        ox0 = ox1 - orb_w
        oy0 = oy1 - orb_h
        # scope chips
        chips = [("All", True), ("Scenes", False), ("Text", False), ("People", False)]
        chip_y = oy0 - S(36)
        chip_x = ox1
        for name, on in reversed(chips):
            cw, ch = text_size(draw, name, fonts.caption)
            pad_x = S(10)
            bw = cw + pad_x * 2
            chip_x -= bw
            fill = rgba("#0A84FF", 210) if on else rgba("#2C2C2E", 230)
            draw_round_rect(draw, (chip_x, chip_y, chip_x + bw, chip_y + S(26)), S(13), fill=fill)
            draw.text((chip_x + pad_x, chip_y + S(6)), name, font=fonts.caption, fill=rgba("#FFFFFF") if on else rgba("#D1D1D6"))
            chip_x -= S(6)
        # glass capsule
        glass = Image.new("RGBA", img.size, (0, 0, 0, 0))
        gd = ImageDraw.Draw(glass)
        gd.rounded_rectangle((ox0, oy0, ox1, oy1), radius=orb_h // 2, fill=(28, 28, 32, 220))
        gd.rounded_rectangle((ox0, oy0, ox1, oy1), radius=orb_h // 2, outline=(255, 255, 255, 40), width=S(1))
        img.alpha_composite(glass)
        draw = ImageDraw.Draw(img)
        # magnifier
        mx, my = ox0 + S(22), (oy0 + oy1) // 2
        draw.ellipse((mx - S(7), my - S(7), mx + S(5), my + S(5)), outline=rgba("#F5F5F7"), width=S(1.6))
        draw.line((mx + S(4), my + S(4), mx + S(9), my + S(9)), fill=rgba("#F5F5F7"), width=S(1.6))
        color = rgba("#F5F5F7") if query else rgba("#8E8E93")
        draw.text((ox0 + S(40), oy0 + (orb_h - th) // 2 - S(1)), label, font=fonts.search, fill=color)
        # caret
        if query:
            caret_x = ox0 + S(40) + tw + S(2)
            draw.line((caret_x, oy0 + S(12), caret_x, oy1 - S(12)), fill=rgba("#0A84FF"), width=S(1.5))
        # close
        cx, cy = ox1 - S(22), (oy0 + oy1) // 2
        draw.line((cx - S(5), cy - S(5), cx + S(5), cy + S(5)), fill=rgba("#D1D1D6"), width=S(1.5))
        draw.line((cx + S(5), cy - S(5), cx - S(5), cy + S(5)), fill=rgba("#D1D1D6"), width=S(1.5))
    else:
        d = S(48)
        ox1 = x1 - S(22)
        oy1 = y1 - S(22)
        ox0 = ox1 - d
        oy0 = oy1 - d
        glass = Image.new("RGBA", img.size, (0, 0, 0, 0))
        gd = ImageDraw.Draw(glass)
        gd.ellipse((ox0, oy0, ox1, oy1), fill=(28, 28, 32, 225))
        gd.ellipse((ox0, oy0, ox1, oy1), outline=(255, 255, 255, 42), width=S(1))
        img.alpha_composite(glass)
        draw = ImageDraw.Draw(img)
        mx, my = (ox0 + ox1) // 2 - S(1), (oy0 + oy1) // 2 - S(1)
        draw.ellipse((mx - S(8), my - S(8), mx + S(6), my + S(6)), outline=rgba("#F5F5F7"), width=S(1.8))
        draw.line((mx + S(5), my + S(5), mx + S(11), my + S(11)), fill=rgba("#F5F5F7"), width=S(1.8))


def paste_thumb(canvas: Image.Image, lib: PhotoLibrary, name: str, box: tuple[int, int, int, int], radius: int, focus=(0.5, 0.42)) -> None:
    x0, y0, x1, y1 = box
    thumb = cover_crop(lib.get(name), x1 - x0, y1 - y0, focus=focus)
    paste_rounded(canvas, thumb, (x0, y0), radius)


def draw_grid(
    canvas: Image.Image,
    lib: PhotoLibrary,
    fonts: Fonts,
    content_box: tuple[int, int, int, int],
    photo_ids: list[str],
    title: str,
    subtitle: str,
    columns: int = 5,
    selected: str | None = None,
) -> tuple[int, int, int, int]:
    draw = ImageDraw.Draw(canvas)
    x0, y0, x1, y1 = content_box
    draw.rectangle((x0, y0, x1, y1), fill=rgba("#1C1C1E"))
    draw.text((x0 + S(22), y0 + S(16)), title, font=fonts.header, fill=rgba("#F5F5F7"))
    draw.text((x0 + S(22), y0 + S(44)), subtitle, font=fonts.subhead, fill=rgba("#8E8E93"))

    pad = S(18)
    gap = S(4)
    top = y0 + S(72)
    grid_x0 = x0 + pad
    grid_x1 = x1 - pad
    avail_w = grid_x1 - grid_x0
    cell = (avail_w - gap * (columns - 1)) // columns
    radius = S(6)

    focuses = [(0.50, 0.40), (0.42, 0.48), (0.58, 0.36), (0.50, 0.55), (0.35, 0.45), (0.65, 0.50)]
    cells = list(photo_ids)

    for i, name in enumerate(cells):
        col = i % columns
        row = i // columns
        cx0 = grid_x0 + col * (cell + gap)
        cy0 = top + row * (cell + gap)
        cx1 = cx0 + cell
        cy1 = cy0 + cell
        if cy0 >= y1:
            break
        paste_thumb(canvas, lib, name, (cx0, cy0, cx1, min(cy1, y1)), radius, focus=focuses[i % len(focuses)])
        if selected and name == selected and i < len(photo_ids):
            overlay = ImageDraw.Draw(canvas)
            overlay.rounded_rectangle((cx0, cy0, cx1, cy1), radius=radius, outline=rgba("#0A84FF"), width=S(3))

    return (grid_x0, top, grid_x1, y1)


def make_scroll_plate(
    lib: PhotoLibrary,
    photo_ids: list[str],
    width: int,
    height: int,
    columns: int,
) -> Image.Image:
    plate = Image.new("RGB", (width, height), (28, 28, 30))
    gap = S(4)
    cell = (width - gap * (columns - 1)) // columns
    focuses = [(0.50, 0.40), (0.42, 0.48), (0.58, 0.36), (0.50, 0.55), (0.35, 0.45), (0.65, 0.50)]
    ids: list[str] = []
    rows = math.ceil(height / (cell + gap)) + 1
    while len(ids) < columns * rows:
        ids.extend(photo_ids)
    for i, name in enumerate(ids[: columns * rows]):
        col = i % columns
        row = i // columns
        x0 = col * (cell + gap)
        y0 = row * (cell + gap)
        thumb = cover_crop(lib.get(name), cell, cell, focus=focuses[i % len(focuses)])
        paste_rounded(plate, thumb, (x0, y0), S(6))
    return plate


def draw_window_chrome(
    canvas: Image.Image,
    fonts: Fonts,
    box: tuple[int, int, int, int],
    title: str = "POTags",
) -> Image.Image:
    window_shadow(canvas, box, S(RADIUS))
    underlay = canvas.copy()
    x0, y0, x1, y1 = box
    body = Image.new("RGBA", (x1 - x0, y1 - y0), rgba("#1C1C1E"))
    paste_rounded(canvas, body, (x0, y0), S(RADIUS))
    title_layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    draw_titlebar(title_layer, fonts, box, title=title)
    paste_masked(canvas, title_layer, window_mask(canvas.size, box, S(RADIUS)))
    return underlay


def close_window(
    canvas: Image.Image,
    underlay: Image.Image,
    fonts: Fonts,
    box: tuple[int, int, int, int],
    title: str = "POTags",
) -> None:
    title_layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    draw_titlebar(title_layer, fonts, box, title=title)
    mask = window_mask(canvas.size, box, S(RADIUS))
    paste_masked(canvas, title_layer, mask)
    inv = ImageOps.invert(mask)
    canvas.paste(underlay, (0, 0), inv)
    ImageDraw.Draw(canvas).rounded_rectangle(box, radius=S(RADIUS), outline=rgba("#FFFFFF", 28), width=S(1))


def render_library_shot(
    lib: PhotoLibrary,
    fonts: Fonts,
    photo_ids: list[str],
    title: str,
    subtitle: str,
    *,
    query: str | None = None,
    selected_sidebar: str = "All Photos",
    category: str | None = None,
    columns: int = 5,
    selected_photo: str | None = None,
) -> tuple[Image.Image, dict]:
    canvas = make_desktop(lib)
    box = (S(WIN_X), S(WIN_Y), S(WIN_X + WIN_W), S(WIN_Y + WIN_H))
    underlay = draw_window_chrome(canvas, fonts, box)
    x0, y0, x1, y1 = box
    interior = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(interior)
    draw.rectangle((x0, y0 + S(TITLE_H), x1, y1), fill=rgba("#1C1C1E"))
    paste_masked(canvas, interior, window_mask(canvas.size, box, S(RADIUS)))

    draw_sidebar(canvas, fonts, (x0, y0 + S(TITLE_H)), y1 - (y0 + S(TITLE_H)), selected=selected_sidebar, category=category)
    content_box = (x0 + S(SIDEBAR_W), y0 + S(TITLE_H), x1, y1)
    grid_box = draw_grid(
        canvas,
        lib,
        fonts,
        content_box,
        photo_ids,
        title,
        subtitle,
        columns=columns,
        selected=selected_photo,
    )
    draw_search_orb(canvas, fonts, content_box, query=query)
    close_window(canvas, underlay, fonts, box)
    layout = {
        "canvas": [CANVAS_W, CANVAS_H],
        "crop_y": 60,
        "window": [WIN_X, WIN_Y, WIN_W, WIN_H],
        "content": [
            (content_box[0] / SCALE),
            (content_box[1] / SCALE),
            (content_box[2] - content_box[0]) / SCALE,
            (content_box[3] - content_box[1]) / SCALE,
        ],
        "grid": [
            grid_box[0] / SCALE,
            grid_box[1] / SCALE,
            (grid_box[2] - grid_box[0]) / SCALE,
            (grid_box[3] - grid_box[1]) / SCALE,
        ],
        "motion": "scroll",
        "columns": columns,
        "photo_ids": photo_ids,
        "search": "expanded" if query else "collapsed",
        "query": query,
    }
    return canvas, layout


def save_search_overlay(
    fonts: Fonts,
    layout: dict,
    query: str | None,
    dest: Path,
) -> None:
    """Transparent 1920×1080 plate of the floating search chrome for clip compositing."""
    overlay = Image.new("RGBA", (S(CANVAS_W), S(CANVAS_H)), (0, 0, 0, 0))
    cx, cy, cw, ch = layout["content"]
    content_box = (S(cx), S(cy), S(cx + cw), S(cy + ch))
    draw_search_orb(overlay, fonts, content_box, query=query)
    overlay = overlay.resize((CANVAS_W, CANVAS_H), Image.Resampling.LANCZOS)
    crop_y = int(layout.get("crop_y", 60))
    overlay.crop((0, crop_y, CANVAS_W, crop_y + 1080)).save(dest, "PNG")


def render_detail(lib: PhotoLibrary, fonts: Fonts) -> tuple[Image.Image, dict]:
    canvas = make_desktop(lib)
    box = (S(WIN_X), S(WIN_Y), S(WIN_X + WIN_W), S(WIN_Y + WIN_H))
    underlay = draw_window_chrome(canvas, fonts, box)
    x0, y0, x1, y1 = box
    interior = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(interior).rectangle((x0, y0 + S(TITLE_H), x1, y1), fill=rgba("#111113"))
    paste_masked(canvas, interior, window_mask(canvas.size, box, S(RADIUS)))
    draw_sidebar(canvas, fonts, (x0, y0 + S(TITLE_H)), y1 - (y0 + S(TITLE_H)), selected="All Photos")

    inspector_w = S(320)
    stage = (x0 + S(SIDEBAR_W), y0 + S(TITLE_H), x1 - inspector_w, y1)
    draw = ImageDraw.Draw(canvas)
    draw.rectangle(stage, fill=rgba("#0E0E10"))

    # filmstrip
    strip_h = S(72)
    photo_area = (stage[0] + S(28), stage[1] + S(28), stage[2] - S(28), stage[3] - strip_h - S(28))
    hero = cover_crop(lib.get("11.jpg"), photo_area[2] - photo_area[0], photo_area[3] - photo_area[1], focus=(0.5, 0.38))
    paste_rounded(canvas, hero, (photo_area[0], photo_area[1]), S(10))

    thumbs = ["01.jpg", "11.jpg", "02.jpg", "03.jpg", "13.jpg", "12.jpg"]
    tx = stage[0] + S(28)
    ty = stage[3] - strip_h - S(8)
    for i, name in enumerate(thumbs):
        tw = S(64)
        paste_thumb(canvas, lib, name, (tx, ty, tx + tw, ty + tw), S(6))
        if name == "11.jpg":
            ImageDraw.Draw(canvas).rounded_rectangle((tx, ty, tx + tw, ty + tw), radius=S(6), outline=rgba("#0A84FF"), width=S(2))
        tx += tw + S(8)

    # inspector
    ix0 = x1 - inspector_w
    draw.rectangle((ix0, y0 + S(TITLE_H), x1, y1), fill=rgba("#1C1C1E"))
    draw.line((ix0, y0 + S(TITLE_H), ix0, y1), fill=rgba("#2C2C2E"), width=S(1))
    pad = ix0 + S(20)
    cy = y0 + S(TITLE_H) + S(22)
    draw.text((pad, cy), "Kabukicho Night", font=fonts.inspector_title, fill=rgba("#F5F5F7"))
    cy += S(26)
    draw.text((pad, cy), "Tokyo  ·  12 Oct 2026  ·  21:14", font=fonts.caption, fill=rgba("#8E8E93"))
    cy += S(28)
    draw.text((pad, cy), "TAGS", font=fonts.sidebar_header, fill=rgba("#8E8E93"))
    cy += S(22)
    pills = ["#TokyoNight", "#35mm", "#GoldenHour", "#Neon", "#Street"]
    px = pad
    for pill in pills:
        tw, th = text_size(draw, pill, fonts.pill)
        bw, bh = tw + S(18), S(26)
        if px + bw > x1 - S(16):
            px = pad
            cy += bh + S(8)
        fill = rgba("#0A84FF", 48) if pill in ("#TokyoNight", "#35mm", "#GoldenHour") else rgba("#2C2C2E")
        outline = rgba("#0A84FF", 160) if pill in ("#TokyoNight", "#35mm", "#GoldenHour") else rgba("#3A3A3C")
        draw_round_rect(draw, (px, cy, px + bw, cy + bh), S(13), fill=fill, outline=outline, width=S(1))
        draw.text((px + S(9), cy + S(6)), pill, font=fonts.pill, fill=rgba("#F5F5F7"))
        px += bw + S(8)
    cy += S(44)
    draw.text((pad, cy), "CAMERA", font=fonts.sidebar_header, fill=rgba("#8E8E93"))
    cy += S(22)
    rows = [
        ("Body", "Sony A7 IV"),
        ("Lens", "FE 35mm F1.8"),
        ("Exposure", "1/80s   f/1.8   ISO 1600"),
        ("Size", "7008 × 4672"),
        ("File", "IMG_4412.HEIC"),
    ]
    for k, v in rows:
        draw.text((pad, cy), k, font=fonts.caption, fill=rgba("#8E8E93"))
        draw.text((pad + S(88), cy), v, font=fonts.body, fill=rgba("#F5F5F7"))
        cy += S(22)
    cy += S(16)
    draw.text((pad, cy), "NOTE", font=fonts.sidebar_header, fill=rgba("#8E8E93"))
    cy += S(22)
    note = "Rain on the crossing. Keep the 35mm\nframe for the night set."
    draw.multiline_text((pad, cy), note, font=fonts.body, fill=rgba("#D1D1D6"), spacing=S(4))
    close_window(canvas, underlay, fonts, box)

    layout = {
        "canvas": [CANVAS_W, CANVAS_H],
        "crop_y": 60,
        "window": [WIN_X, WIN_Y, WIN_W, WIN_H],
        "photo": [
            photo_area[0] / SCALE,
            photo_area[1] / SCALE,
            (photo_area[2] - photo_area[0]) / SCALE,
            (photo_area[3] - photo_area[1]) / SCALE,
        ],
        "motion": "kenburns",
        "hero": "11.jpg",
    }
    return canvas, layout


def render_video(lib: PhotoLibrary, fonts: Fonts) -> tuple[Image.Image, dict]:
    canvas = make_desktop(lib)
    box = (S(WIN_X), S(WIN_Y), S(WIN_X + WIN_W), S(WIN_Y + WIN_H))
    underlay = draw_window_chrome(canvas, fonts, box, title="POTags")
    x0, y0, x1, y1 = box
    interior = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(interior).rectangle((x0, y0 + S(TITLE_H), x1, y1), fill=rgba("#0A0A0C"))
    paste_masked(canvas, interior, window_mask(canvas.size, box, S(RADIUS)))
    draw_sidebar(canvas, fonts, (x0, y0 + S(TITLE_H)), y1 - (y0 + S(TITLE_H)), selected="Videos")

    stage = (x0 + S(SIDEBAR_W), y0 + S(TITLE_H), x1, y1)
    draw = ImageDraw.Draw(canvas)
    draw.rectangle(stage, fill=rgba("#050507"))

    # cinematic still letterboxed in player
    player = (stage[0] + S(36), stage[1] + S(28), stage[2] - S(36), stage[3] - S(118))
    still = cover_crop(lib.get("01.jpg"), player[2] - player[0], player[3] - player[1], focus=(0.5, 0.42))
    still = ImageEnhance.Contrast(still).enhance(1.08)
    paste_rounded(canvas, still, (player[0], player[1]), S(10))

    # top HUD
    hud = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    hd = ImageDraw.Draw(hud)
    hd.rounded_rectangle((player[0] + S(16), player[1] + S(16), player[0] + S(210), player[1] + S(44)), radius=S(8), fill=(0, 0, 0, 140))
    canvas.alpha_composite(hud)
    draw = ImageDraw.Draw(canvas)
    draw.text((player[0] + S(28), player[1] + S(23)), "Shibuya Crossing  ·  4K", font=fonts.player, fill=rgba("#F5F5F7"))

    # play badge
    cx = (player[0] + player[2]) // 2
    cy = (player[1] + player[3]) // 2
    badge = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    bd = ImageDraw.Draw(badge)
    bd.ellipse((cx - S(34), cy - S(34), cx + S(34), cy + S(34)), fill=(0, 0, 0, 120))
    canvas.alpha_composite(badge)
    draw = ImageDraw.Draw(canvas)
    draw.polygon([(cx - S(10), cy - S(16)), (cx - S(10), cy + S(16)), (cx + S(18), cy)], fill=rgba("#FFFFFF"))

    # transport bar
    bar_y0 = stage[3] - S(96)
    bar = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    bd = ImageDraw.Draw(bar)
    bd.rounded_rectangle((stage[0] + S(36), bar_y0, stage[2] - S(36), bar_y0 + S(72)), radius=S(16), fill=(22, 22, 26, 230))
    canvas.alpha_composite(bar)
    draw = ImageDraw.Draw(canvas)
    # play triangle small
    px, py = stage[0] + S(64), bar_y0 + S(28)
    draw.polygon([(px, py - S(8)), (px, py + S(8)), (px + S(14), py)], fill=rgba("#F5F5F7"))
    draw.text((stage[0] + S(92), bar_y0 + S(20)), "00:14", font=fonts.player, fill=rgba("#F5F5F7"))
    draw.text((stage[2] - S(92), bar_y0 + S(20)), "00:42", font=fonts.player, fill=rgba("#8E8E93"))
    # scrubber
    sx0 = stage[0] + S(148)
    sx1 = stage[2] - S(112)
    sy = bar_y0 + S(28)
    draw.rounded_rectangle((sx0, sy - S(3), sx1, sy + S(3)), radius=S(3), fill=rgba("#3A3A3C"))
    prog = sx0 + int((sx1 - sx0) * 0.34)
    draw.rounded_rectangle((sx0, sy - S(3), prog, sy + S(3)), radius=S(3), fill=rgba("#0A84FF"))
    draw.ellipse((prog - S(7), sy - S(7), prog + S(7), sy + S(7)), fill=rgba("#FFFFFF"))
    draw.text((stage[0] + S(64), bar_y0 + S(46)), "Tokyo night walk  ·  H.265  ·  60 fps", font=fonts.caption, fill=rgba("#8E8E93"))
    close_window(canvas, underlay, fonts, box)

    layout = {
        "canvas": [CANVAS_W, CANVAS_H],
        "crop_y": 60,
        "window": [WIN_X, WIN_Y, WIN_W, WIN_H],
        "photo": [
            player[0] / SCALE,
            player[1] / SCALE,
            (player[2] - player[0]) / SCALE,
            (player[3] - player[1]) / SCALE,
        ],
        "motion": "kenburns",
        "hero": "01.jpg",
    }
    return canvas, layout


def render_mcp(lib: PhotoLibrary, fonts: Fonts) -> tuple[Image.Image, dict]:
    canvas = make_desktop(lib)
    # Left POTags window
    left = (S(36), S(78), S(36 + 1120), S(78 + 1044))
    underlay = draw_window_chrome(canvas, fonts, left, title="POTags")
    x0, y0, x1, y1 = left
    interior = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ImageDraw.Draw(interior).rectangle((x0, y0 + S(TITLE_H), x1, y1), fill=rgba("#1C1C1E"))
    paste_masked(canvas, interior, window_mask(canvas.size, left, S(RADIUS)))
    # compact sidebar
    draw = ImageDraw.Draw(canvas)
    sb_w = S(200)
    draw.rectangle((x0, y0 + S(TITLE_H), x0 + sb_w, y1), fill=rgba("#161618"))
    draw.line((x0 + sb_w, y0 + S(TITLE_H), x0 + sb_w, y1), fill=rgba("#2C2C2E"), width=S(1))
    cy = y0 + S(TITLE_H) + S(16)
    draw.text((x0 + S(16), cy), "LIBRARY", font=fonts.sidebar_header, fill=rgba("#8E8E93"))
    cy += S(22)
    for label, sel in (("All Photos", True), ("Videos", False), ("People", False), ("Places", False)):
        if sel:
            draw_round_rect(draw, (x0 + S(8), cy - S(4), x0 + sb_w - S(8), cy + S(24)), S(7), fill=rgba("#0A84FF", 46))
        draw.text((x0 + S(18), cy), label, font=fonts.sidebar_item_sel if sel else fonts.sidebar_item, fill=rgba("#F5F5F7") if sel else rgba("#E5E5EA"))
        cy += S(28)
    content = (x0 + sb_w, y0 + S(TITLE_H), x1, y1)
    draw_grid(
        canvas,
        lib,
        fonts,
        content,
        ["01.jpg", "11.jpg", "02.jpg", "04.jpg", "07.jpg", "09.jpg", "12.jpg", "15.jpg", "05.jpg", "13.jpg"],
        "All Photos",
        "16 photos  ·  MCP session live",
        columns=4,
    )
    draw_search_orb(canvas, fonts, content, query=None)
    close_window(canvas, underlay, fonts, left, title="POTags")

    # Right terminal window
    right = (S(1172), S(78), S(1884), S(78 + 1044))
    window_shadow(canvas, right, S(RADIUS))
    term_underlay = canvas.copy()
    term = Image.new("RGBA", (right[2] - right[0], right[3] - right[1]), rgba("#0D1117"))
    paste_rounded(canvas, term, (right[0], right[1]), S(RADIUS))
    title_layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    td = ImageDraw.Draw(title_layer)
    td.rectangle((right[0], right[1], right[2], right[1] + S(TITLE_H)), fill=rgba("#161B22"))
    draw_traffic_lights(td, right[0] + S(20), right[1] + S(TITLE_H) // 2)
    title = "potags-mcp — zsh"
    tw, th = text_size(td, title, fonts.title)
    td.text(((right[0] + right[2] - tw) // 2, right[1] + (S(TITLE_H) - th) // 2 - S(1)), title, font=fonts.title, fill=rgba("#C9D1D9"))
    paste_masked(canvas, title_layer, window_mask(canvas.size, right, S(RADIUS)))

    lines = [
        ("$ ", "#8B949E", "potags-mcp --stdio", "#79C0FF"),
        ("", "#8B949E", "POTags MCP server ready  ·  stdio", "#3FB950"),
        ("", "#8B949E", "privacy: vault hidden  ·  path_redaction=on", "#8B949E"),
        ("", "#8B949E", "", "#8B949E"),
        ("", "#8B949E", "tools/list", "#D2A8FF"),
        ("", "#8B949E", "  potags_search_photos", "#79C0FF"),
        ("", "#8B949E", "    query, date_from, date_to, limit", "#8B949E"),
        ("", "#8B949E", "  potags_get_asset_signals", "#79C0FF"),
        ("", "#8B949E", "    asset_id  → EXIF, OCR, C2PA, quality", "#8B949E"),
        ("", "#8B949E", "  potags_list_albums", "#79C0FF"),
        ("", "#8B949E", "    include_smart=true", "#8B949E"),
        ("", "#8B949E", "", "#8B949E"),
        ("→ ", "#3FB950", 'potags_search_photos  query="tokyo night"', "#F0F6FC"),
        ("", "#8B949E", "{", "#8B949E"),
        ("", "#8B949E", '  "matches": 4,', "#79C0FF"),
        ("", "#8B949E", '  "assets": [', "#79C0FF"),
        ("", "#8B949E", '    {"id":"a_4412","title":"Kabukicho Night",', "#C9D1D9"),
        ("", "#8B949E", '     "tags":["TokyoNight","35mm","Neon"]},', "#C9D1D9"),
        ("", "#8B949E", '    {"id":"a_2201","title":"Shibuya Crossing"}', "#C9D1D9"),
        ("", "#8B949E", "  ]", "#79C0FF"),
        ("", "#8B949E", "}", "#8B949E"),
        ("", "#8B949E", "", "#8B949E"),
        ("→ ", "#3FB950", "potags_get_asset_signals  a_4412", "#F0F6FC"),
        ("", "#8B949E", "  camera  Sony A7 IV   lens  35mm f/1.8", "#C9D1D9"),
        ("", "#8B949E", "  ocr     HOTEL GRACERY  ·  12.10", "#C9D1D9"),
        ("", "#8B949E", "  c2pa    camera_original", "#3FB950"),
        ("", "#8B949E", "", "#8B949E"),
        ("$ ", "#8B949E", "█", "#79C0FF"),
    ]
    draw = ImageDraw.Draw(canvas)
    ly = right[1] + S(TITLE_H) + S(18)
    lx = right[0] + S(18)
    log_top = ly
    for prefix, pc, text, tc in lines:
        if prefix:
            draw.text((lx, ly), prefix, font=fonts.mono, fill=rgba(pc))
            pw, _ = text_size(draw, prefix, fonts.mono)
            draw.text((lx + pw, ly), text, font=fonts.mono, fill=rgba(tc))
        else:
            draw.text((lx, ly), text, font=fonts.mono, fill=rgba(tc))
        ly += S(22)

    inv = ImageOps.invert(window_mask(canvas.size, right, S(RADIUS)))
    canvas.paste(term_underlay, (0, 0), inv)
    ImageDraw.Draw(canvas).rounded_rectangle(right, radius=S(RADIUS), outline=rgba("#FFFFFF", 24), width=S(1))

    layout = {
        "canvas": [CANVAS_W, CANVAS_H],
        "crop_y": 60,
        "window": [WIN_X, WIN_Y, WIN_W, WIN_H],
        "terminal": [
            (right[0] / SCALE),
            (right[1] + TITLE_H) / SCALE,
            (right[2] - right[0]) / SCALE,
            (right[3] - right[1] - TITLE_H) / SCALE,
        ],
        "log_top": log_top / SCALE,
        "motion": "mcp",
    }
    return canvas, layout


def finalize(img: Image.Image) -> Image.Image:
    out = img.convert("RGB").resize((CANVAS_W, CANVAS_H), Image.Resampling.LANCZOS)
    return out


def shots_ready(out_dir: Path) -> bool:
    for name in SHOTS:
        path = out_dir / name
        if not path.exists() or path.stat().st_size < 50_000:
            return False
    layout = out_dir / "layout.json"
    plates = out_dir / "plates"
    needed_plates = [
        "shot-grid-scroll.png",
        "shot-grid-search.png",
        "shot-search-scroll.png",
        "shot-search-search.png",
        "shot-neon-scroll.png",
        "shot-neon-search.png",
        "shot-mountain-scroll.png",
        "shot-mountain-search.png",
        "shot-coffee-scroll.png",
        "shot-coffee-search.png",
        "shot-cat-scroll.png",
        "shot-cat-search.png",
        "detail-hero.jpg",
        "video-hero.jpg",
    ]
    return layout.exists() and plates.exists() and all((plates / name).exists() for name in needed_plates)


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate POTags mock UI screenshots")
    parser.add_argument("--photos", default=str(DEFAULT_PHOTOS))
    parser.add_argument("--out", default=str(DEFAULT_OUT))
    parser.add_argument("--force", action="store_true")
    args = parser.parse_args()

    photos_dir = Path(args.photos)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    plates_dir = out_dir / "plates"
    plates_dir.mkdir(parents=True, exist_ok=True)

    if shots_ready(out_dir) and not args.force:
        print(f"keep shots in {out_dir}")
        return

    lib = PhotoLibrary(photos_dir)
    fonts = Fonts()
    layouts: dict[str, dict] = {}

    jobs = []

    img, layout = render_library_shot(
        lib,
        fonts,
        list(PHOTO_META.keys()),
        "All Photos",
        "16 photos  ·  15 photos  ·  1 video",
        query=None,
        columns=4,
    )
    jobs.append(("shot-grid.png", img, layout, list(PHOTO_META.keys()), 4))

    img, layout = render_library_shot(
        lib,
        fonts,
        list(PHOTO_META.keys()),
        "All Photos",
        "Search scenes, text, or people",
        query="tokyo night rain",
        columns=4,
    )
    jobs.append(("shot-search.png", img, layout, list(PHOTO_META.keys()), 4))

    theme_jobs = [
        ("shot-neon.png", "neon", "Tokyo Nights", "neon lights", "4 results for neon  ·  scenes"),
        ("shot-mountain.png", "mountain", "Mountains", "mountain ridge", "4 results for mountain  ·  scenes"),
        ("shot-coffee.png", "coffee", "Coffee", "coffee latte", "2 results for coffee  ·  scenes"),
        ("shot-cat.png", "cat", "Cats", "cat portrait", "2 results for cat  ·  scenes"),
    ]
    for filename, theme, category, query, subtitle in theme_jobs:
        ids = THEME_IDS[theme]
        cols = 2 if len(ids) <= 2 else 2
        img, layout = render_library_shot(
            lib,
            fonts,
            ids,
            category,
            subtitle,
            query=query,
            selected_sidebar="All Photos",
            category=category,
            columns=cols,
        )
        jobs.append((filename, img, layout, ids, cols))

    for filename, img, layout, ids, cols in jobs:
        finalize(img).save(out_dir / filename, "PNG", optimize=True)
        layouts[filename] = layout
        # scroll plate at 1x content grid size, extra tall
        grid = layout["grid"]
        plate_w = int(grid[2])
        plate_h = int(grid[3] * 2.4)
        # render plate at SCALE then downscale for sharper thumbs
        plate = make_scroll_plate(lib, ids, S(plate_w), S(plate_h), cols)
        plate.resize((plate_w, plate_h), Image.Resampling.LANCZOS).save(plates_dir / filename.replace(".png", "-scroll.png"), "PNG")
        query = layout.get("query")
        save_search_overlay(
            fonts,
            layout,
            query,
            plates_dir / filename.replace(".png", "-search.png"),
        )
        print(f"wrote {filename}  {(out_dir / filename).stat().st_size} bytes")

    detail, dlayout = render_detail(lib, fonts)
    finalize(detail).save(out_dir / "shot-detail.png", "PNG", optimize=True)
    layouts["shot-detail.png"] = dlayout
    print(f"wrote shot-detail.png  {(out_dir / 'shot-detail.png').stat().st_size} bytes")

    video, vlayout = render_video(lib, fonts)
    finalize(video).save(out_dir / "shot-video.png", "PNG", optimize=True)
    layouts["shot-video.png"] = vlayout
    print(f"wrote shot-video.png  {(out_dir / 'shot-video.png').stat().st_size} bytes")

    mcp, mlayout = render_mcp(lib, fonts)
    finalize(mcp).save(out_dir / "shot-mcp.png", "PNG", optimize=True)
    layouts["shot-mcp.png"] = mlayout
    print(f"wrote shot-mcp.png  {(out_dir / 'shot-mcp.png').stat().st_size} bytes")

    # ken burns source stills
    cover_crop(lib.get("11.jpg"), 1600, 1200, focus=(0.5, 0.38)).save(plates_dir / "detail-hero.jpg", quality=92)
    cover_crop(lib.get("01.jpg"), 1920, 1080, focus=(0.5, 0.42)).save(plates_dir / "video-hero.jpg", quality=92)

    (out_dir / "layout.json").write_text(json.dumps(layouts, indent=2) + "\n")
    print(f"layout -> {out_dir / 'layout.json'}")


if __name__ == "__main__":
    main()
