#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 5 HLSDownload/PlatformShareLink.swift HLSDownload/Resolver.swift HLSDownload/DouyinPublicResolver.swift HLSDownload/XiaohongshuResolver.swift HLSDownload/BilibiliResolver.swift HLSDownload/VideoMuxer.swift Tests/ResolverChecks.swift -o "$scratch/checks"
python3 - "$scratch/tone.wav" <<'PYTHON'
import math, struct, sys, wave
rate = 44100
with wave.open(sys.argv[1], "wb") as file:
    file.setparams((1, 2, rate, 0, "NONE", "not compressed"))
    file.writeframes(b"".join(
        struct.pack("<h", int(4000 * math.sin(2 * math.pi * 440 * i / rate))) for i in range(rate)
    ))
PYTHON
afconvert -f m4af -d aac "$scratch/tone.wav" "$scratch/tone.m4a"
"$scratch/checks" --mux-test HLSDownload/Demo/sample.mp4 "$scratch/tone.m4a"
"$scratch/checks" "$@"
