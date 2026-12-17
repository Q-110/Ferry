#!/usr/bin/env python3
import argparse
import json
import sys
from pathlib import Path

from PIL import Image


def parse_args():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="生成 Ferry 的 iOS 与 Windows 图标")
    parser.add_argument("--source", type=Path, default=root / "icon" / "icon.png")
    parser.add_argument(
        "--ios-output",
        type=Path,
        default=root / "apple" / "Ferry" / "Assets.xcassets" / "AppIcon.appiconset",
    )
    parser.add_argument(
        "--extension-output",
        type=Path,
        default=None,
    )
    parser.add_argument(
        "--ico-output",
        type=Path,
        default=root / "build" / "generated-icons" / "Ferry.ico",
    )
    return parser.parse_args()


def load_square_transparent(source: Path) -> Image.Image:
    image = Image.open(source).convert("RGBA")
    width, height = image.size
    if width != height:
        side = min(width, height)
        left = (width - side) // 2
        top = (height - side) // 2
        image = image.crop((left, top, left + side, top + side))
    return image


def load_ios_full_bleed_rgb(source: Path) -> Image.Image:
    image = load_square_transparent(source)
    bounds = image.getchannel("A").point(lambda value: 255 if value > 200 else 0).getbbox()
    if not bounds:
        return image.convert("RGB")
    cropped = image.crop(bounds)
    inset = round(min(cropped.size) * 0.078)
    inner = cropped.crop(
        (
            inset,
            inset,
            cropped.width - inset,
            cropped.height - inset,
        )
    )
    return inner.convert("RGB").resize((1024, 1024), Image.Resampling.LANCZOS)


def write_ios_icons(image: Image.Image, output: Path) -> None:
    output.mkdir(parents=True, exist_ok=True)
    for old_icon in output.glob("*.png"):
        old_icon.unlink()
    filename = "AppIcon-1024.png"
    image.resize((1024, 1024), Image.Resampling.LANCZOS).save(
        output / filename,
        format="PNG",
        optimize=True,
    )
    contents = {
        "images": [
            {
                "filename": filename,
                "idiom": "universal",
                "platform": "ios",
                "size": "1024x1024",
            }
        ],
        "info": {"author": "xcode", "version": 1},
    }
    (output / "Contents.json").write_text(
        json.dumps(contents, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


def write_windows_icon(image: Image.Image, output: Path) -> None:
    output.parent.mkdir(parents=True, exist_ok=True)
    image.save(
        output,
        format="ICO",
        sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)],
    )


def main() -> None:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    args = parse_args()
    windows_image = load_square_transparent(args.source)
    ios_image = load_ios_full_bleed_rgb(args.source)
    write_ios_icons(ios_image, args.ios_output)
    if args.extension_output:
        write_ios_icons(ios_image, args.extension_output)
    write_windows_icon(windows_image, args.ico_output)
    print(f"已生成图标：{args.ios_output}")
    print(f"已生成 Windows 图标：{args.ico_output}")


if __name__ == "__main__":
    main()
