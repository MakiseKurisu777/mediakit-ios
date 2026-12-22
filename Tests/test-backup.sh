#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cp HLSDownload/BackupArchive.swift Tests/BackupChecks.swift "$scratch"
cat > "$scratch/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "MediaKitBackupChecks",
    platforms: [.macOS(.v13)],
    dependencies: [.package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21")],
    targets: [.executableTarget(name: "BackupChecks", dependencies: ["ZIPFoundation"], path: ".")]
)
SWIFT
swift run --package-path "$scratch" BackupChecks
