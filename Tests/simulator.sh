#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

root="$PWD"
bundle=local.mediakit.ios
bash Scripts/build-ffmpeg.sh iphonesimulator
xcodebuild -project MediaKit.xcodeproj -target MediaKit -configuration Debug \
    -sdk iphonesimulator "ARCHS=$(uname -m)" 'SUPPORTED_PLATFORMS=iphonesimulator' \
    "FFMPEG_PREFIX=$root/Build/FFmpeg-iphonesimulator" \
    "SYMROOT=$root/Build/Simulator" "OBJROOT=$root/Build/SimulatorObjects" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
app="$root/Build/Simulator/Debug-iphonesimulator/MediaKit.app"

mkdir -p Build/Previews
runtime="$(xcrun simctl list -j runtimes available | python3 -c '
import json, sys
runtimes = [item for item in json.load(sys.stdin)["runtimes"] if item["isAvailable"] and item["name"].startswith("iOS ")]
print(max(runtimes, key=lambda item: tuple(map(int, item["version"].split("."))))["identifier"])
')"

device=
cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" || true
        xcrun simctl delete "$device" || true
    fi
}
trap cleanup EXIT

for family in iPhone iPad; do
    type="$(xcrun simctl list -j devicetypes | python3 -c '
import json, sys
family = sys.argv[1]
preferred = {"iPhone": "iPhone 17 Pro Max", "iPad": "iPad Pro 11-inch (M5)"}[family]
types = [item for item in json.load(sys.stdin)["devicetypes"] if item["name"].startswith(family)]
print(next((item for item in types if item["name"] == preferred), types[-1])["identifier"])
' "$family")"
    device="$(xcrun simctl create "MediaKit $family" "$type" "$runtime")"
    xcrun simctl boot "$device"
    xcrun simctl bootstatus "$device" -b
    xcrun simctl status_bar "$device" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState unplugged --batteryLevel 100
    xcrun simctl install "$device" "$app"
    container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
    mkdir -p "$container/Documents/MP4/示例文件夹"
    cp HLSDownload/Demo/sample.mp4 "$container/Documents/MP4/示例视频.mp4"
    xcrun simctl launch "$device" "$bundle"
    sleep 3
    xcrun simctl io "$device" screenshot "Build/Previews/$family.png"
    xcrun simctl terminate "$device" "$bundle"
    cleanup
    device=
done
