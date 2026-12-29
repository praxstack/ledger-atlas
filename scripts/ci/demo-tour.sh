#!/bin/bash
# Launch the app from a built DMG in demo-tour mode. The app writes a synthetic demo ledger,
# opens it, shows every main screen for 1.5 s, saves a PNG of each, imports a made-up Money
# Manager backup and reopens the result as the next launch would, then quits. This script:
#   - records the whole screen while the tour runs (tour-recording.mp4),
#   - collects the PNGs into dist/demo-tour and checks they are real, distinct screens,
#   - turns the PNGs into a slideshow (walkthrough.mp4).
# Only the synthetic demo ledger is ever shown: the app refuses to tour a Mac that has ledgers.
# Screen recording needs the runner's Screen Recording permission, so it is best effort and
# reported as "screen recording: ..." in the log. The PNG checks are strict.
#
# Runs under macOS's bash 3.2: no `case` inside $(...), which that version cannot parse.
set -euo pipefail
DMG=$1
OUT=${OUT_DIR:-dist/demo-tour}
mkdir -p "$OUT"
MOUNT=$(mktemp -d)
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MOUNT" >/dev/null
PID=
REC=
cleanup() {
  [ -n "$REC" ] && kill -INT "$REC" 2>/dev/null || true
  [ -n "$PID" ] && kill "$PID" 2>/dev/null || true
  sleep 2
  hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
}
trap cleanup EXIT
APP="$MOUNT/Ledger Atlas.app"
LOG="$OUT/tour.log"
RAW=$(mktemp -d)/tour-recording.mov

# ffmpeg (Homebrew, unpinned) makes both videos. Installed first so the install's own time is
# not recorded. Both videos are optional, so a failed install only skips them.
if ! command -v ffmpeg >/dev/null; then brew install ffmpeg >/dev/null 2>&1 || true; fi

# GitHub's Macs run with Reduce Transparency and Reduce Motion on, which turns off the glass, the
# colour behind it and the soft toolbar edge. People see the app without them, so record that.
# Only on a throwaway CI machine, never on a person's Mac. Best effort: the app logs which
# setting it saw ("reduce transparency ...").
if [ "${GITHUB_ACTIONS:-}" = true ]; then
  for setting in reduceTransparency reduceMotion; do
    defaults write com.apple.universalaccess "$setting" -bool false 2>/dev/null \
      || sudo -n defaults write "$HOME/Library/Preferences/com.apple.universalaccess" "$setting" -bool false 2>/dev/null \
      || echo "could not turn off $setting"
  done
fi

# Record the screen for at most 200 s (the tour takes about 120 s). screencapture -v
# stops on a key press on stdin, not on SIGINT, so feed it a newline through a FIFO when the
# tour ends. The video is also trimmed to the tour's length in case that stop is missed.
KEYS=$(mktemp -d)/keys
mkfifo "$KEYS"
screencapture -x -v -V 200 "$RAW" <"$KEYS" >/dev/null 2>"$OUT/recording.log" &
REC=$!
exec 3>"$KEYS"
STARTED=$SECONDS
sleep 1
# #256: on a fresh CI Mac, LEDGER_ATLAS_TRACE_CYCLES=1 records the stack at each
# cycle in tour.log. Use the ad-hoc DMG. The breakpoint is a private OS symbol.
EXE="$APP/Contents/MacOS/LedgerAtlas"
TOUR=("$EXE")
if [ "${LEDGER_ATLAS_TRACE_CYCLES:-}" = 1 ]; then
  TOUR=(xcrun lldb --batch --no-lldbinit
    -o 'settings set target.env-vars LEDGER_ATLAS_DEMO_TOUR=1 AG_PRINT_CYCLES=1'
    -o 'breakpoint set -s AttributeGraph -r "AG::Graph::print_cycle" -G true -C "thread backtrace -c 120"'
    -o run -o 'breakpoint list' "$EXE")
fi
LEDGER_ATLAS_DEMO_TOUR=1 "${TOUR[@]}" >"$LOG" 2>&1 &
PID=$!
# Photograph the real screen each time the app says it shows another one. The app's own captures
# leave out the glass sidebar and anything under a soft scroll edge.
SHOTS=$(mktemp -d)
LAST=
ASKED=
# An ordinary folder, outside the app's own container: the app may write there only through the
# save window.
SAVE_FOLDER=$(mktemp -d "$HOME/ledger-backup-check.XXXXXX")
press() {
  osascript -e 'tell application "System Events"' \
    -e 'set frontmost of (first process whose name is "LedgerAtlas") to true' \
    -e 'delay 0.5' -e "$1" -e 'end tell' >>"$OUT/save-window.log" 2>&1 || true
  sleep 2
}
for _ in $(seq 1 900); do
  kill -0 "$PID" 2>/dev/null || break
  NOW=$(sed -n 's/^\[demo-tour\] showing //p' "$LOG" 2>/dev/null | tail -1 | tr -d '\r')
  if [ -n "$NOW" ] && [ "$NOW" != "$LAST" ]; then
    LAST=$NOW
    sleep 1.2
    screencapture -x "$SHOTS/$NOW" 2>>"$OUT/recording.log" || true
  fi
  # The backup check needs a person's part: Continue in the warning, then a folder and Save in the save window.
  if [ -z "$ASKED" ] && grep -q "backup check: asking" "$LOG" 2>/dev/null; then
    ASKED=1
    sleep 2
    press 'key code 36'
    sleep 2
    # Go to Folder, the folder, then Return to close it: the save window now shows that folder.
    press 'keystroke "g" using {command down, shift down}'
    press "keystroke \"$SAVE_FOLDER\""
    press 'key code 36'
    screencapture -x "$SHOTS/36-save-window.png" 2>>"$OUT/recording.log" || true
    press 'key code 36'
    sleep 1
    screencapture -x "$SHOTS/37-backup-saved.png" 2>>"$OUT/recording.log" || true
  fi
  sleep 0.2
done
# Still running when the time is up means it hangs: say where before stopping it.
if kill -0 "$PID" 2>/dev/null; then
  sample "$PID" 3 -file "$OUT/hang.txt" >/dev/null 2>&1 || true
  sed -n '1,120p' "$OUT/hang.txt" 2>/dev/null || true
fi
kill "$PID" 2>/dev/null || true
PID=
sleep 1
TOUR_SECONDS=$((SECONDS - STARTED + 2))
# If screencapture already quit, the write fails; don't let SIGPIPE end the script.
trap '' PIPE
echo >&3 2>/dev/null || true
exec 3>&-
# Give it time to write the file, then stop it the hard way.
for _ in $(seq 1 15); do
  kill -0 "$REC" 2>/dev/null || break
  sleep 1
done
kill -INT "$REC" 2>/dev/null || true
wait "$REC" 2>/dev/null || true
REC=
cat "$LOG"
if [ "${LEDGER_ATLAS_TRACE_CYCLES:-}" = 1 ] && ! grep -q 'frame #0: .*AG::Graph::print_cycle' "$LOG"; then
  echo "No cycle stack captured. Check breakpoint locations and whether the tour reproduced #256."
  exit 1
fi

SRC=$(sed -n 's/^\[demo-tour\] output //p' "$LOG" | head -1 | tr -d '\r')
[ -n "$SRC" ] && [ -d "$SRC" ] || { echo "demo tour wrote no output"; exit 1; }
compgen -G "$SRC/*.png" >/dev/null || { echo "demo tour saved no screens"; exit 1; }
cp "$SRC"/*.png "$OUT"/
# The app's own captures stay beside the real-screen photographs, which take their names.
mkdir -p "$OUT/app-captures"
cp "$SRC"/*.png "$OUT/app-captures"/
for f in "$SHOTS"/*.png; do [ -s "$f" ] && cp "$f" "$OUT"/; done
[ -f "$SRC/tour.txt" ] && cp "$SRC/tour.txt" "$OUT"/
# The screens are 01-…png onwards; 00-welcome.png is the first launch, before a ledger opens.
screens() { ls "$OUT"/[0-9][0-9]-*.png 2>/dev/null | grep -v '/00-' || true; }
count=$(screens | wc -l | tr -d ' ')
echo "demo tour: $count screens"
grep -q "ledger opened" "$LOG" || { echo "demo ledger did not open"; exit 1; }
# Nothing may lie outside the window: rows then hide under the toolbar, and the title bar's own
# plate ends up in the wrong place. It fails the job at the end, after the videos are made.
FAULT=
grep "layout " "$LOG" | grep -v ": ok" || true
if grep -qE "layout .*: no window|toolbar: no window" "$LOG" || ! grep -q "toolbar at " "$LOG"; then FAULT="the layout check found no window"; fi
if grep -q "layout .*overflow" "$LOG"; then FAULT="a screen is taller than its window"; fi
if grep -q "layout .*band" "$LOG"; then FAULT="the title bar's plate hangs over a screen"; fi
if grep -q "toolbar at .*: hidden" "$LOG"; then FAULT="a toolbar button is in the overflow menu"; fi
if grep -q "menu bar entry: not open" "$LOG"; then FAULT="the menu bar item did not open its form"; fi
# The backup check: the file the save window named must be there, whole, and be what the app says
# it saved. Releases before v1.2.1 don't log this check.
if grep -q "backup check: asking" "$LOG"; then
  SAID=$(sed -n 's/.*backup check: Backup saved. SHA-256: \([0-9a-f]*\).*/\1/p' "$LOG" | tail -1)
  BACKUP="$SAVE_FOLDER/ledger-atlas-backup.sqlite"
  if [ -z "$SAID" ] || [ ! -f "$BACKUP" ]; then
    cat "$OUT/save-window.log" 2>/dev/null || true
    ls -lA "$SAVE_FOLDER" || true   # a file under another name is a fault too
    echo "backup check: the save window did not save $BACKUP"; exit 1
  fi
  [ "$(shasum -a 256 "$BACKUP" | cut -d' ' -f1)" = "$SAID" ] || { echo "backup check: the file is not what the app said it saved"; exit 1; }
  [ "$(sqlite3 "file:$BACKUP?mode=ro&immutable=1" 'pragma integrity_check')" = ok ] || { echo "backup check: the backup is damaged"; exit 1; }
  echo "backup check: saved through the save window, checksum matches"
  rm -rf "$SAVE_FOLDER"
fi
# The import check: a made-up Money Manager backup, imported and reopened by the shipped app.
grep -q "import check: backup recognised true" "$LOG" || { echo "import check: Open Ledger did not recognise the backup"; exit 1; }
grep -q "import check: approve imported, 1 transactions" "$LOG" || { echo "import check: the import did not finish"; exit 1; }
grep -q "import check: reopen opened failure=none" "$LOG" || { echo "import check: the imported ledger did not reopen"; exit 1; }
# Releases before the update screens (#174) don't log this check.
! grep -q "import check: update" "$LOG" || grep -q "import check: update imported, 3 transactions, same name true" "$LOG" || { echo "import check: the newer backup did not update the ledger"; exit 1; }
grep -Eq 'import check: deleted ([1-9]) of \1 imported' "$LOG" || { echo "import check: an imported entry could not be deleted"; exit 1; }

# Second launch: a full-size made-up backup (7,500 entries, like a real phone's), imported and
# reopened by the shipped app. The app can only read its own container, so the backup goes in
# the container's temporary folder, which the first launch created.
FULL_LOG="$OUT/full-import.log"
CONTAINER_TMP="$HOME/Library/Containers/com.praxstack.ledgeratlas/Data/tmp"
mkdir -p "$CONTAINER_TMP"
EXPECTED=$(python3 scripts/ci/make-synthetic-backup.py "$CONTAINER_TMP/MM(full-size).mmbak" 7500 | tail -n 1)
LEDGER_ATLAS_DEMO_TOUR=1 LEDGER_ATLAS_DEMO_IMPORT="MM(full-size).mmbak" \
  "$APP/Contents/MacOS/LedgerAtlas" >"$FULL_LOG" 2>&1 &
PID=$!
# Photograph the import while it runs: v1.1.0 called every backup refused while reading it, and
# no picture showed that screen.
READING=
for _ in $(seq 1 900); do
  kill -0 "$PID" 2>/dev/null || break
  if [ -z "$READING" ] && grep -q "showing 91-import-reading.png" "$FULL_LOG"; then
    READING=1
    sleep 5
    screencapture -x "$OUT/91-import-reading.png" 2>>"$OUT/recording.log" || true
  fi
  sleep 1
done
kill "$PID" 2>/dev/null || true
PID=
rm -f "$CONTAINER_TMP/MM(full-size).mmbak"
cat "$FULL_LOG"
if grep -q "refused: this Mac already has ledgers" "$FULL_LOG"; then echo "full-size import: the first launch left ledger files behind"; exit 1; fi
grep -q "import check: backup recognised true" "$FULL_LOG" || { echo "full-size import: backup not recognised"; exit 1; }
grep -q "import check: approve imported, $EXPECTED transactions" "$FULL_LOG" || { echo "full-size import: the import did not finish with $EXPECTED transactions"; exit 1; }
grep -q "import check: reopen opened failure=none" "$FULL_LOG" || { echo "full-size import: the imported ledger did not reopen"; exit 1; }
# One ordinary entry and one transfer, as the backup brought them.
grep -q "import check: deleted 2 of 2 imported" "$FULL_LOG" || { echo "full-size import: an imported entry could not be deleted"; exit 1; }
# Loose time limits, so a large slowdown fails CI. The times are seconds since the check began
# (on Linux: about 95 s to import and 130 s to reopen).
elapsed() { grep -o "import check: $1 .* after [0-9.]*s" "$FULL_LOG" | sed -E 's/.* after ([0-9]+)\..*/\1/'; }
for step_limit in "approve:600" "reopen:840"; do
  step=${step_limit%%:*}; limit=${step_limit##*:}
  took=$(elapsed "$step")
  [ -n "$took" ] && [ "$took" -le "$limit" ] || { echo "full-size import: $step took ${took:-?} s (limit $limit s)"; exit 1; }
done
# #123: once checked, a ledger that didn't change opens in seconds. The limit is the ticket's
# 10 s and as much again for a busy shared Mac.
again=$(grep -o "import check: unchanged opened in [0-9]*" "$FULL_LOG" | tail -n 1 | grep -o "[0-9]*$" || true)
[ -n "$again" ] && [ "$again" -le 20 ] || { echo "full-size import: an unchanged ledger took ${again:-?} s to open (limit 20 s)"; exit 1; }
[ "$count" -ge 10 ] || { echo "too few screens captured"; exit 1; }
# A blank or single-colour window compresses to a few KB; a real screen is far larger.
blank=0
# Word splitting is fine: screen names come from AppDestination raw values, which have no spaces.
for f in $(screens); do
  size=$(stat -f%z "$f")
  if [ "$size" -lt 25000 ]; then echo "looks blank: $(basename "$f") ($size bytes)"; blank=$((blank + 1)); fi
done
[ "$blank" -eq 0 ] || { echo "$blank screens look blank"; exit 1; }
# Every screen should look different; identical frames mean navigation did not happen.
distinct=$(for f in $(screens); do shasum -a 256 "$f" | cut -d' ' -f1; done | sort -u | wc -l | tr -d ' ')
echo "demo tour: $distinct distinct screens"
[ "$distinct" -ge 10 ] || { echo "too few distinct screens"; exit 1; }

finish() {
  if [ -n "$FAULT" ]; then echo "$FAULT (see the layout lines in tour.log)"; exit 1; fi
  exit 0
}
command -v ffmpeg >/dev/null || { echo "ffmpeg unavailable: no videos"; finish; }

# The screen recording. A recording without permission shows only the desktop, so count how
# often the picture changes: the tour moves through 18 screens, so a real recording changes
# many times, while a desktop-only one barely changes.
if [ -s "$RAW" ]; then
  if ffmpeg -y -loglevel error -i "$RAW" -t "$TOUR_SECONDS" \
    -vf "scale=1280:-2:flags=lanczos,fps=15,format=yuv420p" -c:v libx264 -crf 26 \
    -movflags +faststart -an "$OUT/tour-recording.mp4"; then
    seconds=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$OUT/tour-recording.mp4" | cut -d. -f1 || true)
    changes=$(ffmpeg -i "$OUT/tour-recording.mp4" -vf "select='gt(scene,0.02)',showinfo" \
      -f null - 2>&1 | grep -c "pts_time" || true)
    echo "screen recording: ${seconds}s, $changes scene changes"
    if [ "$changes" -lt 8 ]; then
      echo "screen recording: the screen barely changes; Screen Recording permission is probably missing"
      mv "$OUT/tour-recording.mp4" "$OUT/tour-recording-unverified.mp4"
    fi
  else
    echo "screen recording: could not convert"
  fi
else
  echo "screen recording: unavailable ($(tr '\n' ' ' <"$OUT/recording.log"))"
fi

# A slideshow walkthrough: each app screen for two seconds.
FRAMES=$(mktemp -d)
for f in $(screens); do cp "$f" "$FRAMES/"; done
ffmpeg -y -loglevel error -framerate 0.5 -pattern_type glob -i "$FRAMES/*.png" \
  -vf "scale=1280:-2:flags=lanczos,format=yuv420p" -r 30 -c:v libx264 -movflags +faststart \
  "$OUT/walkthrough.mp4" && echo "video: $OUT/walkthrough.mp4" || echo "walkthrough video: ffmpeg failed"
finish
