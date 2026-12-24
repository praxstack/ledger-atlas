#!/bin/bash
# Render Assets/AppIcon.icon with Apple's own renderer (ictool, inside Xcode's Icon Composer).
#
# Needs macOS with Xcode 26 or newer.
#
#   ./scripts/render-app-icon.sh out/          # every appearance at 1024, 256, 64, 32 and 16 px
#
# A document Icon Composer can't open makes ictool fail, so this is also the check that the
# icon file is valid. docs/brand/BRAND.md says which renders the repository keeps.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?usage: render-app-icon.sh <output-folder>}
ictool="$(dirname "$(xcode-select -p)")/Applications/Icon Composer.app/Contents/Executables/ictool"
[ -x "$ictool" ] || { echo "ictool not found at $ictool; Xcode 26 or newer is needed" >&2; exit 2; }

mkdir -p "$out"
"$ictool" --version || true
for rendition in Default Dark TintedLight TintedDark ClearLight ClearDark; do
  for size in 1024 256 64 32 16; do
    file="$out/$rendition-$size.png"
    "$ictool" "$root/Assets/AppIcon.icon" --export-image --output-file "$file" \
      --platform macOS --rendition "$rendition" --width "$size" --height "$size" --scale 1 >/dev/null
    [ -s "$file" ] || { echo "ictool wrote no $file" >&2; exit 1; }
  done
done
echo "Rendered $(ls "$out" | wc -l | tr -d ' ') images in $out"
