#!/usr/bin/env bash
# The table measures access. The separate LedgerStore checks must pass.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
# The sandbox can read the executable's directory. No picked file may live under it.
mkdir "$work/bin" "$work/chosen" "$work/folder" "$work/backup"

cat > "$work/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.praxstack.ledgeratlas.sandbox-probe</string>
  <key>CFBundleName</key><string>sandbox-probe</string>
</dict></plist>
PLIST
cat > "$work/probe.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.files.user-selected.read-write</key><true/>
</dict></plist>
PLIST

# Build once. The SwiftPM executable issues grants. Its sandboxed copy consumes them.
export LEDGER_ATLAS_SANDBOX_PROBE=1
swift build --product SandboxProbe \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/Info.plist"
helper="$(swift build --show-bin-path)/SandboxProbe"
probe="$work/bin/probe"
cp "$helper" "$probe"
codesign -s - -f -i com.praxstack.ledgeratlas.sandbox-probe \
  --entitlements "$work/probe.entitlements" "$probe"

chosen="$work/chosen/ledger.sqlite"
{ "$helper" issue "$chosen"; "$helper" issue "$work/folder"; } |
  "$probe" table "$chosen" "$work/folder" | tee "$work/result.md"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo "### Sandbox file-access probe"; cat "$work/result.md"; } >> "$GITHUB_STEP_SUMMARY"
fi

# Only the unsandboxed parent can inspect the directory, including hidden files.
backup="$work/backup/ledger.sqlite"
"$helper" issue "$backup" | "$probe" save "$backup"
test "$(ls -A "$work/backup")" = ledger.sqlite
cp "$backup" "$work/original"

occupied="$work/backup/occupied.sqlite"
printf 'keep this file' > "$work/sentinel"
cp "$work/sentinel" "$occupied"
"$helper" issue "$occupied" | "$probe" existing "$occupied"
cmp "$work/sentinel" "$occupied"

# Issue for the absent leaf, then put a link there so the issuer cannot resolve the target.
mv "$occupied" "$work/target"
token=$("$helper" issue "$occupied")
ln -s "$work/target" "$occupied"
printf '%s\n' "$token" | "$probe" symlink "$occupied"
test "$(readlink "$occupied")" = "$work/target"
cmp "$work/sentinel" "$work/target"
unlink "$occupied"

"$helper" issue "$backup" | "$probe" restore "$backup"
cmp "$work/original" "$backup"
test "$(ls -A "$work/backup")" = ledger.sqlite
