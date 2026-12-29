#!/bin/bash
# What a person's update does: the latest published release imports a made-up Money Manager backup,
# then this build opens the ledger it left, from the same app storage, as its next launch would,
# and opens it once more. The backup has a real one's size, so the times are a person's.
# Only for a throwaway CI machine: the app refuses to import on a Mac that already has ledgers.
#
# Runs under macOS's bash 3.2: no `case` inside $(...), which that version cannot parse.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "upgrade check: only runs on GitHub Actions"; exit 1; }
DMG=$1
OUT=${OUT_DIR:-dist/demo-tour}
mkdir -p "$OUT"
WORK=$(mktemp -d)
PID=
cleanup() {
  [ -n "$PID" ] && kill "$PID" 2>/dev/null || true
  sleep 1
  for mount in "$WORK"/old "$WORK"/new; do
    hdiutil detach "$mount" -force >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

gh release download --repo "$GITHUB_REPOSITORY" --pattern "*.dmg" --dir "$WORK/release"
mkdir "$WORK/old" "$WORK/new"
hdiutil attach "$WORK"/release/*.dmg -nobrowse -readonly -mountpoint "$WORK/old" >/dev/null
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$WORK/new" >/dev/null
version() { defaults read "$WORK/$1/Ledger Atlas.app/Contents/Info" CFBundleShortVersionString; }
echo "upgrade check: from $(version old) to $(version new)"

# The app can only read its own container, so the backup goes in its temporary folder.
CONTAINER_TMP="$HOME/Library/Containers/com.praxstack.ledgeratlas/Data/tmp"
mkdir -p "$CONTAINER_TMP"
EXPECTED=$(python3 scripts/ci/make-synthetic-backup.py "$CONTAINER_TMP/MM(upgrade).mmbak" 7500 | tail -n 1)

# The import check deletes its ledger when it ends, so the release is stopped once the ledger is
# published and open. That leaves the ledger, its key and the remembered place, as quitting does.
OLD_LOG="$OUT/upgrade-old.log"
LEDGER_ATLAS_DEMO_TOUR=1 LEDGER_ATLAS_DEMO_IMPORT="MM(upgrade).mmbak" \
  "$WORK/old/Ledger Atlas.app/Contents/MacOS/LedgerAtlas" >"$OLD_LOG" 2>&1 &
PID=$!
for _ in $(seq 1 6000); do
  if grep -q "import check: approve" "$OLD_LOG"; then break; fi
  kill -0 "$PID" 2>/dev/null || break
  sleep 0.1
done
kill -KILL "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=
rm -f "$CONTAINER_TMP/MM(upgrade).mmbak"
cat "$OLD_LOG"
grep -q "import check: approve imported, $EXPECTED transactions" "$OLD_LOG" \
  || { echo "upgrade check: the released version did not finish its import"; exit 1; }

# The second launch opens what the first one left, so an upgrade must not be needed twice.
open_with_this_build() {
  NEW_LOG="$OUT/upgrade-new-$1.log"
  LEDGER_ATLAS_DEMO_TOUR=1 LEDGER_ATLAS_DEMO_UPGRADE=1 \
    "$WORK/new/Ledger Atlas.app/Contents/MacOS/LedgerAtlas" >"$NEW_LOG" 2>&1 &
  PID=$!
  for _ in $(seq 1 900); do
    kill -0 "$PID" 2>/dev/null || break
    sleep 1
  done
  kill "$PID" 2>/dev/null || true
  PID=
  cat "$NEW_LOG"
  grep -Eq "upgrade check: ($2) failure=none, $EXPECTED transactions" "$NEW_LOG" \
    || { echo "upgrade check: this build could not open the ledger the last release made"; exit 1; }
}
open_with_this_build first "opened|upgraded"
open_with_this_build again "opened"
echo "ledger files after the upgrade check:"
ls -l "$HOME/Library/Containers/com.praxstack.ledgeratlas/Data/Library/Application Support"/*/Ledgers 2>/dev/null \
  | awk '{print $5, $9, $10, $11, $12}' || true
echo "upgrade check: passed"
