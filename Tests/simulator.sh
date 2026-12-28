#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

root="$PWD"
bundle=local.mediakit.ios
prefix="$root/Build/FFmpeg-iphonesimulator"
if [[ ! -f "$prefix/lib/libavformat.a" ]]; then
    bash Scripts/build-ffmpeg.sh iphonesimulator
fi
derived="$root/Build/Simulator"
xcode=(xcodebuild -project MediaKit.xcodeproj -scheme MediaKit -derivedDataPath "$derived"
    -clonedSourcePackagesDirPath "$root/Build/SourcePackages" -skipPackagePluginValidation
    -sdk iphonesimulator "ARCHS=$(uname -m)" 'SUPPORTED_PLATFORMS=iphonesimulator' \
    "FFMPEG_PREFIX=$prefix")
"${xcode[@]}" -configuration Debug -destination 'generic/platform=iOS Simulator' build-for-testing
app="$derived/Build/Products/Debug-iphonesimulator/MediaKit.app"

mkdir -p Build/Previews

resolve_runtime() {
    local family="$1"
    xcrun simctl list -j runtimes available | python3 -c '
import json, re, sys
family = sys.argv[1]
runtimes = [
    item for item in json.load(sys.stdin)["runtimes"]
    if item["isAvailable"] and re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-\d+(?:-\d+)*", item["identifier"])
]
if not runtimes:
    raise SystemExit("No general-purpose iOS simulator runtime is installed.")
older = [item for item in runtimes if item["version"].startswith("18.")] if family == "iPad" else []
print(max(older or runtimes, key=lambda item: tuple(map(int, item["version"].split("."))))["identifier"])
' "$family"
}

resolve_type() {
    local family="$1" runtime="$2"
    xcrun simctl list -j devicetypes | python3 -c '
import json, sys
family, runtime = sys.argv[1:]
preferred = "iPhone 17 Pro Max"
if family == "iPad":
    preferred = "iPad Pro (11-inch) (3rd generation)" if ".iOS-18-" in runtime else "iPad Pro 11-inch (M5)"
types = [item for item in json.load(sys.stdin)["devicetypes"] if item["name"].startswith(family)]
print(next((item for item in types if item["name"] == preferred), types[-1])["identifier"])
' "$family" "$runtime"
}

# Runs one simulator family (device create/boot, fixtures, UI tests, attachment export, cleanup).
# Invoked in the background once per family so iPhone and iPad run concurrently; the shared
# build-for-testing product is read-only from here on.
run_family() {
    local family="$1" xctestrun="$2" runtime type device recording_pid="" result test_pid disk_verified=0
    runtime="$(resolve_runtime "$family")"
    type="$(resolve_type "$family" "$runtime")"
    printf 'UI test destination [%s]: %s %s\n' "$family" "$family" "$runtime"
    device="$(xcrun simctl create "MediaKit $family" "$type" "$runtime")"
    xcrun simctl boot "$device"
    xcrun simctl bootstatus "$device" -b
    xcrun simctl install "$device" "$app"
    local container movies sample original
    container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
    movies="$container/Documents/MP4"
    mkdir -p "$movies/Archive"
    sample=HLSDownload/Demo/sample.mp4
    for index in $(seq 1 30); do
        cp "$sample" "$movies/Sample $index.mp4"
    done
    original=Demo/range/segments.mp4
    cp "$original" "$movies/Archive/Interview A.mp4"
    cp "$fix/ep02.zh-CN.srt" "$movies/Archive/Interview A.zh-CN.srt"
    cp "$sample" "$movies/Interview B.mp4"
    cp "$sample" "$movies/Interview A.mp4"

    local fix="$root/Tests/Fixtures" anime_dir="$container/Documents/番剧" deep_dir
    deep_dir="$anime_dir/第二季"
    mkdir -p "$anime_dir" "$deep_dir"
    cp "$fix/root-mkv.mkv" "$container/Documents/根目录视频.mkv"
    cp "$fix/ep01.mkv" "$anime_dir/anime-ep01.mkv"
    cp "$fix/ep01.zh-CN.ass" "$anime_dir/anime-ep01.zh-CN.ass"
    cp "$fix/ep01.ja.ass" "$anime_dir/anime-ep01.ja.ass"
    cp "$fix/ep02.mkv" "$anime_dir/anime-ep02.mkv"
    cp "$fix/ep02.zh-CN.srt" "$anime_dir/anime-ep02.zh-CN.srt"
    cp "$fix/ep03.mkv" "$deep_dir/特别篇03.mkv"
    touch -t 202401010000 "$container/Documents/根目录视频.mkv" "$anime_dir"/anime-ep01.* "$anime_dir"/anime-ep02.* "$deep_dir/特别篇03.mkv"

    result="$root/Build/$family.xcresult"
    rm -rf "$result"
    if [[ "$family" = iPhone && "${CAPTURE_TAB_GESTURE:-false}" = true ]]; then
        xcrun simctl io "$device" recordVideo --codec=h264 --force "$root/Build/iPhone-tab-check.mov" &
        recording_pid=$!
    fi
    local -a test_cmd
    if [[ -n "$xctestrun" ]]; then
        test_cmd=(xcodebuild test-without-building -xctestrun "$xctestrun" -destination "id=$device"
            -parallel-testing-enabled NO -resultBundlePath "$result")
    else
        test_cmd=("${xcode[@]}" -destination "id=$device" -parallel-testing-enabled NO
            -resultBundlePath "$result" test-without-building)
    fi
    "${test_cmd[@]}" &
    test_pid=$!
    # Xcode can replace or remove the tested app's data container during test cleanup.
    while kill -0 "$test_pid" 2>/dev/null; do
        if verify_movies "$device"; then
            disk_verified=1
            break
        fi
        sleep 2
    done
    local failed=0
    if wait "$test_pid"; then
        if [[ "$disk_verified" = 1 ]] || verify_movies "$device"; then
            printf 'Verified both moved files and the original same-name file on %s.\n' "$family"
        else
            printf 'Could not verify moved files in the active %s simulator container.\n' "$family" >&2
            failed=1
        fi
    else
        failed=1
    fi
    if [[ -n "$recording_pid" ]]; then
        kill -INT "$recording_pid" 2>/dev/null || true
        wait "$recording_pid" || true
    fi
    xcrun xcresulttool export attachments --path "$result" --output-path "$root/Build/Previews/$family" || true
    xcrun simctl shutdown "$device" || true
    xcrun simctl delete "$device" || true
    return "$failed"
}

verify_movies() {
    local device="$1" container movies
    container="$(xcrun simctl get_app_container "$device" "$bundle" data 2>/dev/null)" || return 1
    movies="$container/Documents/MP4"
    [[ ! -e "$movies/Interview A.mp4" && ! -e "$movies/Interview B.mp4" ]] &&
        cmp -s "$original" "$movies/Archive/Interview A.mp4" &&
        cmp -s "$sample" "$movies/Archive/Interview A (2).mp4" &&
        cmp -s "$sample" "$movies/Archive/Interview B.mp4"
}

xctestrun="$(find "$derived/Build/Products" -name '*.xctestrun' -type f 2>/dev/null | head -n 1 || true)"
if [[ -n "$xctestrun" ]]; then
    printf 'Using prebuilt xctestrun: %s\n' "$xctestrun"
fi

# Run both families concurrently: each has its own simulator, app container and result bundle.
set +e
run_family iPhone "$xctestrun" &
pid_iphone=$!
run_family iPad "$xctestrun" &
pid_ipad=$!
wait "$pid_iphone"; status_iphone=$?
wait "$pid_ipad"; status_ipad=$?
set -e
printf 'Simulator test results: iPhone=%s iPad=%s\n' "$status_iphone" "$status_ipad"
test "$status_iphone" = 0 && test "$status_ipad" = 0
