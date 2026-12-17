#!/usr/bin/env python3
import argparse
import hashlib
import sys
import urllib.request
from pathlib import Path


LANGUAGE_URL = (
    "https://raw.githubusercontent.com/jrsoftware/issrc/"
    "is-6_7_1/Files/Languages/Unofficial/ChineseSimplified.isl"
)
LANGUAGE_SHA256 = "7d544b9bb1d142cfa11f2e5d3cc8abe2e55f8e066c5124e3772675aa236e1278"


def main() -> None:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="准备 Inno Setup 简体中文语言文件")
    parser.add_argument(
        "--output",
        type=Path,
        default=root / "installer" / "ChineseSimplified.isl",
    )
    parser.add_argument("--url", default=LANGUAGE_URL)
    args = parser.parse_args()

    if args.output.is_file():
        current = args.output.read_bytes()
        if hashlib.sha256(current).hexdigest() == LANGUAGE_SHA256:
            print(f"语言文件已存在：{args.output}")
            return

    with urllib.request.urlopen(args.url, timeout=30) as response:
        payload = response.read()
    digest = hashlib.sha256(payload).hexdigest()
    if digest != LANGUAGE_SHA256:
        print(f"语言文件摘要不符：{digest}", file=sys.stderr)
        raise SystemExit(1)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(f"已下载语言文件：{args.output}")


if __name__ == "__main__":
    main()
