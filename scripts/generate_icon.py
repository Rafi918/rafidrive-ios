#!/usr/bin/env python3
"""Generate the stronger RafiDrive icon (same glass identity everywhere).

Glassy pink -> violet -> cyan gradient (no green), soft glows, a glass
vault ring with a chunky upload arrow and a small lock badge. Drawn at
4x and downscaled for clean edges; readable from 1024 down to 180.

Writes:
  RafiDriveUploader/Assets.xcassets/AppIcon.appiconset/icon-1024.png
  ../../rafidrive/static/icon-512.png + icon-180.png  (if that repo sits
  beside this one; skipped silently otherwise)

Requires Pillow: pip install Pillow
"""
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

PINK = (255, 94, 138)
VIOLET = (139, 92, 246)
CYAN = (0, 194, 255)
DEEP = (24, 16, 48)
SS = 4  # supersampling factor


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def gradient(size):
    small = Image.new("RGB", (256, 256))
    px = small.load()
    for y in range(256):
        for x in range(256):
            t = (x + y) / 512
            px[x, y] = lerp(PINK, VIOLET, t * 2) if t < 0.5 \
                else lerp(VIOLET, CYAN, (t - 0.5) * 2)
    return small.resize((size, size), Image.BICUBIC).convert("RGBA")


def glow(img, cx, cy, r, color, alpha):
    layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(layer).ellipse([cx - r, cy - r, cx + r, cy + r],
                                  fill=color + (alpha,))
    img.alpha_composite(layer.filter(ImageFilter.GaussianBlur(r // 2)))


def render(size):
    s = size * SS
    img = gradient(s)
    glow(img, int(s * 0.16), int(s * 0.14), int(s * 0.42), (255, 170, 200), 110)
    glow(img, int(s * 0.88), int(s * 0.86), int(s * 0.46), (120, 230, 255), 100)
    glow(img, int(s * 0.85), int(s * 0.12), int(s * 0.30), VIOLET, 90)
    d = ImageDraw.Draw(img, "RGBA")
    c = s // 2
    # glass vault disc + double ring
    r_out = int(s * 0.335)
    disc = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(disc).ellipse(
        [c - r_out, c - r_out, c + r_out, c + r_out],
        fill=(255, 255, 255, 44), outline=(255, 255, 255, 235),
        width=int(s * 0.038))
    img.alpha_composite(disc)  # RGBA draw replaces alpha; composite blends
    d = ImageDraw.Draw(img, "RGBA")
    r_in = int(s * 0.272)
    d.ellipse([c - r_in, c - r_in, c + r_in, c + r_in],
              outline=(255, 255, 255, 110), width=int(s * 0.012))
    # top-left glass highlight arc
    d.arc([c - r_out, c - r_out, c + r_out, c + r_out], 140, 235,
          fill=(255, 255, 255, 255), width=int(s * 0.052))
    # chunky upload arrow with soft shadow
    aw, ah = int(s * 0.155), int(s * 0.20)   # head half-width / head height
    sw, top, bot = int(s * 0.062), int(s * 0.335), int(s * 0.665)
    arrow = [(c, top), (c - aw, top + ah), (c - sw, top + ah),
             (c - sw, bot), (c + sw, bot), (c + sw, top + ah),
             (c + aw, top + ah)]
    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).polygon(
        [(x, y + int(s * 0.018)) for x, y in arrow], fill=DEEP + (130,))
    img.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(int(s * 0.014))))
    d = ImageDraw.Draw(img, "RGBA")
    d.polygon(arrow, fill=(255, 255, 255, 255))
    # lock badge, bottom-right of the ring
    bx, by, br = int(s * 0.725), int(s * 0.725), int(s * 0.118)
    d.ellipse([bx - br, by - br, bx + br, by + br], fill=DEEP + (255,),
              outline=(255, 255, 255, 240), width=int(s * 0.016))
    lw, lh = int(br * 0.92), int(br * 0.78)
    d.rounded_rectangle([bx - lw // 2, by - lh // 6, bx + lw // 2,
                         by + lh // 2 + int(br * 0.18)], int(br * 0.22),
                        fill=(255, 255, 255, 255))
    d.arc([bx - int(br * 0.34), by - int(br * 0.62),
           bx + int(br * 0.34), by + int(br * 0.10)], 180, 360,
          fill=(255, 255, 255, 255), width=int(s * 0.026))
    d.ellipse([bx - int(br * 0.13), by + int(br * 0.10),
               bx + int(br * 0.13), by + int(br * 0.36)], fill=DEEP + (255,))
    # sparkles
    for x, y, r in [(0.20, 0.78, 0.016), (0.82, 0.30, 0.013), (0.30, 0.18, 0.011)]:
        cx, cy, rr = int(s * x), int(s * y), int(s * r)
        d.polygon([(cx, cy - rr * 3), (cx + rr, cy - rr), (cx + rr * 3, cy),
                   (cx + rr, cy + rr), (cx, cy + rr * 3), (cx - rr, cy + rr),
                   (cx - rr * 3, cy), (cx - rr, cy - rr)],
                  fill=(255, 255, 255, 220))
    return img.convert("RGB").resize((size, size), Image.LANCZOS)


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    ios = root / "RafiDriveUploader/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
    ios.parent.mkdir(parents=True, exist_ok=True)
    render(1024).save(ios, optimize=True)
    print(f"wrote {ios}")
    web = root.parent / "rafidrive" / "static"
    if web.is_dir():
        for size in (512, 180):
            path = web / f"icon-{size}.png"
            render(size).save(path, optimize=True)
            print(f"wrote {path}")


if __name__ == "__main__":
    main()
