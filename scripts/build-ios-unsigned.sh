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

extension_path="$app_path/PlugIns/FerryShare.appex"
if [[ ! -d "$extension_path" ]]; then
  echo "归档中未找到 FerryShare.appex" >&2
  exit 1
fi

host_entitlements="$root/apple/Config/Ferry.entitlements"
extension_entitlements="$root/apple/Config/FerryShare.entitlements"
for entitlement in "$host_entitlements" "$extension_entitlements"; do
  if [[ ! -f "$entitlement" ]]; then
    echo "缺少 entitlements 文件: $entitlement" >&2
    exit 1
  fi
done

verify_share_entitlements() {
  local target="$1"
  local dumped
  dumped="$(codesign -d --entitlements :- "$target" 2>&1)"
  if ! grep -Fq 'com.apple.security.application-groups' <<<"$dumped" \
    || ! grep -Fq 'group.com.ferry.ios' <<<"$dumped"; then
    echo "App Group entitlement 未写入 $target" >&2
    exit 1
  fi
}

codesign \
  --force \
  --sign - \
  --timestamp=none \
  --entitlements "$extension_entitlements" \
  "$extension_path"
codesign \
  --force \
  --sign - \
  --timestamp=none \
  --entitlements "$host_entitlements" \
  "$app_path"
verify_share_entitlements "$extension_path"
verify_share_entitlements "$app_path"

mkdir -p "$stage/Payload"
cp -R "$app_path" "$stage/Payload/Ferry.app"
ditto -c -k --sequesterRsrc --keepParent "$stage/Payload" "$output"
echo "已生成 $output"
