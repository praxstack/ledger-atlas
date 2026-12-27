#!/bin/bash
# Pick the Xcode a CI job uses. Package.swift needs swift-tools 6.2, so Xcode 26 or newer.
# .xcode-version pins it, so every commit, and every release, says which compiler built it
# (#197). XCODE_VERSION=26.1 tries another version without a commit.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
want=${XCODE_VERSION:-$(tr -d '[:space:]' < "$root/.xcode-version")}
app="/Applications/Xcode_${want}.app"
[ -d "$app" ] || {
  echo "::error::Xcode $want is not on this Mac ($app). Set .xcode-version to one that is:"
  ls -d /Applications/Xcode*.app || true
  exit 1
}
sudo xcode-select -s "$app/Contents/Developer"
xcodebuild -version
swift --version
