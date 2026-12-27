#!/usr/bin/env bash
# Checks that LedgerAtlas.xcodeproj and the widget's Info.plist are what project.yml generates,
# so nobody edits one without the other (#197). The XcodeGen release is pinned by version and
# checksum. Needs macOS; XCODEGEN=/path/to/xcodegen uses a local build instead.
set -euo pipefail
version=2.46.0
sha256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
cd "$(dirname "$0")/../.."

xcodegen=${XCODEGEN:-}
if [ -z "$xcodegen" ]; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  curl -fsSL --retry 3 -o "$work/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip"
  echo "$sha256  $work/xcodegen.zip" | shasum -a 256 -c -
  unzip -q "$work/xcodegen.zip" -d "$work"
  xcodegen="$work/xcodegen/bin/xcodegen"
fi

"$xcodegen" generate
git diff --exit-code -- LedgerAtlas.xcodeproj Sources/LedgerAtlasWidget/Info.plist || {
  echo "::error::The Xcode project doesn't match project.yml. Run xcodegen $version and commit the result."
  exit 1
}
echo "the Xcode project matches project.yml"
