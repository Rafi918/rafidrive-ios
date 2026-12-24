#!/usr/bin/env python3
"""Generate the 1024x1024 App Store / home-screen icon.

Diagonal gradient (deep palm green -> fired clay) with a white
upload arrow inside a ring. Requires Pillow: pip install Pillow
"""
from pathlib import Path

from PIL import Image, ImageDraw

SIZE = 1024
GREEN = (255, 94, 138)
CLAY = (0, 194, 255)
OUT = (Path(__file__).resolve().parent.parent
       / "RafiDriveUploader/Assets.xcassets/AppIcon.appiconset/icon-1024.png")


def main() -> None:
    img = Image.new("RGB", (SIZE, SIZE))
    pixels = img.load()
    for y in range(SIZE):
        for x in range(SIZE):
            t = (x + y) / (2 * SIZE)
            pixels[x, y] = tuple(
                int(GREEN[i] + (CLAY[i] - GREEN[i]) * t) for i in range(3))

    draw = ImageDraw.Draw(img, "RGBA")
    margin = 190
    draw.ellipse([margin, margin, SIZE - margin, SIZE - margin],
                 outline=(255, 255, 255, 235), width=42)
    cx = SIZE // 2
    # Arrow head + stem
    draw.polygon([(cx, 330), (cx - 150, 520), (cx - 62, 520),
                  (cx - 62, 700), (cx + 62, 700), (cx + 62, 520),
                  (cx + 150, 520)], fill=(255, 255, 255, 255))

    OUT.parent.mkdir(parents=True, exist_ok=True)
    img.save(OUT)
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
