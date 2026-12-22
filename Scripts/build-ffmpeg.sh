#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
version=8.1.3
checksum=7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3
sdk="${1:-iphoneos}"
case "$sdk" in
    iphoneos) architecture=arm64; flags="-arch arm64 -miphoneos-version-min=18.0" ;;
    iphonesimulator) architecture="$(uname -m)"; flags="-arch $architecture -mios-simulator-version-min=18.0" ;;
    macosx) architecture="$(uname -m)"; flags="-arch $architecture" ;;
    *) printf 'Unsupported SDK: %s\n' "$sdk" >&2; exit 2 ;;
esac
case "$architecture" in arm64) architecture=aarch64 ;; esac
xcrun --sdk "$sdk" --show-sdk-path >/dev/null
build="$root/Build"
archive="$build/ffmpeg-$version.tar.xz"
destination="$build/FFmpeg-$sdk"
mkdir -p "$build"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 3 --output "$archive.part" "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 --check --status
scratch="$(mktemp -d /tmp/hls-ffmpeg.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
tar -xf "$archive" -C "$scratch"
source="$scratch/ffmpeg-$version"
prefix="$scratch/install"
mkdir "$scratch/obj"
cd "$scratch/obj"
options=()
if [[ "$sdk" != macosx ]]; then options+=(--enable-cross-compile); fi
"$source/configure" \
    --prefix="$prefix" --cc="xcrun --sdk $sdk clang" --arch="$architecture" --target-os=darwin \
    --extra-cflags="$flags" --extra-ldflags="$flags" "${options[@]}" \
    --disable-autodetect --disable-programs --disable-doc --disable-debug \
    --disable-avdevice --disable-avfilter --disable-swscale --disable-swresample \
    --disable-network --disable-everything --enable-pic --disable-asm \
    --enable-demuxer=hls,mpegts,mov,aac,mp3,ac3,eac3 \
    --enable-muxer=mp4 --enable-protocol=file \
    --enable-parser=h264,hevc,aac,aac_latm,ac3,mpegaudio \
    --enable-decoder=h264,hevc,aac,aac_latm,ac3,eac3,mp3 \
    --enable-bsf=aac_adtstoasc
make -j "$(sysctl -n hw.logicalcpu)"
make install
cp "$source/COPYING.LGPLv2.1" "$prefix/FFmpeg-LICENSE.txt"
mkdir -p "$destination"
ditto "$prefix" "$destination"
