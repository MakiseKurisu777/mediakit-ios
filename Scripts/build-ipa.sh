#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
build="$root/Build"
prefix="$build/FFmpeg-iphoneos"
if [[ ! -f "$prefix/lib/libavformat.a" || ! -f "$prefix/FFmpeg-LICENSE.txt" ]]; then
    bash Scripts/build-ffmpeg.sh iphoneos
fi
xcodebuild -project HLSDownload.xcodeproj -target HLSDownload -configuration Release \
    -sdk iphoneos ARCHS=arm64 ONLY_ACTIVE_ARCH=NO SYMROOT="$build/Products" OBJROOT="$build/Objects" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
app="$build/Products/Release-iphoneos/HLSDownload.app"
test -x "$app/HLSDownload"
test "$(lipo -archs "$app/HLSDownload")" = arm64
pkg="$(mktemp -d "$build/ipa.XXXXXX")"
trap 'rm -rf "$pkg"' EXIT
mkdir "$pkg/Payload"
ditto "$app" "$pkg/Payload/HLSDownload.app"
ditto -c -k --keepParent "$pkg/Payload" "$pkg/HLSDownload-unsigned.ipa"
unzip -tq "$pkg/HLSDownload-unsigned.ipa"
mv -f "$pkg/HLSDownload-unsigned.ipa" "$build/HLSDownload-unsigned.ipa"
printf '\n%s\n' "$build/HLSDownload-unsigned.ipa"
