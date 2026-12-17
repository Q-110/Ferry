#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "用法: $0 <Ferry-Stable|Ferry-Share> <输出 IPA 路径>" >&2
  exit 64
fi

scheme="$1"
output="$2"
case "$scheme" in
  Ferry-Stable|Ferry-Share) ;;
  *)
    echo "不支持的 scheme: $scheme" >&2
    exit 64
    ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/apple/Ferry.xcodeproj"
archive="$root/build/ios/$scheme.xcarchive"
stage="$root/build/ipa/$scheme"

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

verify_share_entitlements() {
  local target="$1"
  local dumped
  dumped="$(codesign -d --entitlements :- "$target" 2>/dev/null)"
  if ! grep -q 'com.apple.security.application-groups' <<<"$dumped" \
    || ! grep -q 'group.com.ferry.ios' <<<"$dumped"; then
    echo "App Group entitlement 未写入 $target" >&2
    exit 1
  fi
}

if [[ "$scheme" == "Ferry-Stable" && -d "$app_path/PlugIns/FerryShare.appex" ]]; then
  echo "稳定版不应包含 FerryShare.appex" >&2
  exit 1
fi

if [[ "$scheme" == "Ferry-Share" ]]; then
  extension_path="$app_path/PlugIns/FerryShare.appex"
  if [[ ! -d "$extension_path" ]]; then
    echo "归档中未找到 PlugIns/FerryShare.appex" >&2
    exit 1
  fi
  codesign \
    --force \
    --sign - \
    --timestamp=none \
    --entitlements "$root/apple/Config/FerryShare.entitlements" \
    "$extension_path"
  codesign \
    --force \
    --sign - \
    --timestamp=none \
    --entitlements "$root/apple/Config/Ferry-ShareHost.entitlements" \
    "$app_path"
  verify_share_entitlements "$extension_path"
  verify_share_entitlements "$app_path"
fi

mkdir -p "$stage/Payload"
cp -R "$app_path" "$stage/Payload/Ferry.app"
ditto -c -k --sequesterRsrc --keepParent "$stage/Payload" "$output"
echo "已生成 $output"
