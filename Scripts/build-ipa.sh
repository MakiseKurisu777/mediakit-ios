#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
build="$root/Build"
prefix="$build/FFmpeg-iphoneos"
if [[ ! -f "$prefix/lib/libavformat.a" || ! -f "$prefix/FFmpeg-LICENSE.txt" ]]; then
    bash Scripts/build-ffmpeg.sh iphoneos
fi
xcodebuild -project MediaKit.xcodeproj -scheme MediaKit -configuration Release \
    -clonedSourcePackagesDirPath "$build/SourcePackages" -skipPackagePluginValidation \
    -destination 'generic/platform=iOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO SYMROOT="$build/Products" OBJROOT="$build/Objects" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build 2>&1 | tee "$build/xcodebuild-release.log"
app="$build/Products/Release-iphoneos/MediaKit.app"
test -x "$app/MediaKit"
test "$(lipo -archs "$app/MediaKit")" = arm64
pkg="$(mktemp -d "$build/ipa.XXXXXX")"
trap 'rm -rf "$pkg"' EXIT
mkdir "$pkg/Payload"
ditto "$app" "$pkg/Payload/MediaKit.app"
ditto -c -k --keepParent "$pkg/Payload" "$pkg/MediaKit-unsigned.ipa"
unzip -tq "$pkg/MediaKit-unsigned.ipa"
mv -f "$pkg/MediaKit-unsigned.ipa" "$build/MediaKit-unsigned.ipa"
printf '\n%s\n' "$build/MediaKit-unsigned.ipa"
