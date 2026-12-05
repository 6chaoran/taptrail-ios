#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$(uname -s)" != Darwin ]] || ! command -v xcodebuild >/dev/null; then
    echo "需要安装 Xcode 的 macOS 才能编译 iPhone IPA。" >&2
    exit 1
fi

output_directory="${1:-$root/dist}"
mkdir -p "$output_directory"
output_directory="$(cd "$output_directory" && pwd)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/taptrail.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

xcodebuild -project "$root/TapTrail.xcodeproj" -scheme TapTrail -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$stage/Build" \
    CODE_SIGNING_ALLOWED=NO build

mkdir "$stage/Payload"
ditto "$stage/Build/Build/Products/Release-iphoneos/TapTrail.app" "$stage/Payload/TapTrail.app"
ditto -c -k --keepParent "$stage/Payload" "$stage/TapTrail.ipa"
unzip -tq "$stage/TapTrail.ipa"
cp "$stage/TapTrail.ipa" "$output_directory/TapTrail.ipa"
printf 'IPA: %s\n' "$output_directory/TapTrail.ipa"
