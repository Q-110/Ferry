#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "用法: $0 <输出 IPA 路径>" >&2
  exit 64
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/apple/Ferry.xcodeproj"
scheme="Ferry"
output="$1"
archive="$root/build/ios/Ferry.xcarchive"
stage="$root/build/ipa/Ferry"

rm -rf "$archive" "$stage"
mkdir -p "$(dirname "$output")"

xcodebuild \
  -project "$project" \
  -scheme "$scheme" \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -archivePath "$archive" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  archive

app_path="$(find "$archive/Products/Applications" -maxdepth 1 -name 'Ferry.app' -type d -print -quit)"
if [[ -z "$app_path" ]]; then
  echo "归档中未找到 Ferry.app" >&2
  exit 1
fi

if [[ -d "$app_path/PlugIns/FerryShare.appex" ]]; then
  echo "Ferry 不应包含分享扩展" >&2
  exit 1
fi

mkdir -p "$stage/Payload"
cp -R "$app_path" "$stage/Payload/Ferry.app"
ditto -c -k --sequesterRsrc --keepParent "$stage/Payload" "$output"
echo "已生成 $output"
