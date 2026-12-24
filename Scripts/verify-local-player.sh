#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-Build/Products/Release-iphoneos/MediaKit.app}"

echo "== Frameworks in $app =="
find "$app" -maxdepth 3 -name '*.framework' | sort

player_bin="$(find "$app" -type f -path '*LocalPlayerEngine.framework/LocalPlayerEngine' | head -1)"
if [[ -z "$player_bin" || ! -f "$player_bin" ]]; then
    echo "ERROR: LocalPlayerEngine.framework is not embedded in the app bundle" >&2
    exit 1
fi

for required in AetherLibavformat AetherLibavcodec AetherLibavutil; do
    found="$(find "$app" -type f -path "*${required}.framework/${required}" | head -1)"
    if [[ -z "$found" ]]; then
        echo "ERROR: ${required}.framework binary missing from app bundle" >&2
        exit 1
    fi
done

echo "== otool -L on LocalPlayerEngine =="
otool -L "$player_bin"
echo "== otool -L on MediaKit =="
otool -L "$app/MediaKit"
echo "== avformat_open_input symbol bindings in LocalPlayerEngine =="
nm -m "$player_bin" | grep -E 'avformat_open_input|avcodec_open2|swr_init' || true

# Two-level namespace check: AetherEngine's avformat_open_input must bind to AetherLibavformat, never main app.
if nm -m "$player_bin" | grep -E '_avformat_open_input' | grep -qv 'from AetherLibavformat'; then
    echo "ERROR: avformat_open_input in LocalPlayerEngine is not bound to AetherLibavformat" >&2
    nm -m "$player_bin" | grep '_avformat_open_input' >&2 || true
    exit 1
fi
if nm -m "$player_bin" | grep -E '_avcodec_open2' | grep -qv 'from AetherLibavcodec'; then
    echo "ERROR: avcodec_open2 in LocalPlayerEngine is not bound to AetherLibavcodec" >&2
    exit 1
fi
echo "FFmpeg symbol isolation verified OK."
