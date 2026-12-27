#!/usr/bin/env bash
# Runs some of the tests under LLDB and prints every caller of CFRunLoopStop, and
# everyone who queues a block that calls it, to find what ends the test runner's own run of the
# main loop (#151). Build the tests first.
#
#   scripts/ci/trace-run-loop-stops.sh <swift test --filter value>
#
# The Stress workflow runs this when its `trace_run_loop_stops` box is ticked. It opens windows,
# so run it on a CI Mac only.
set -euo pipefail

filter="${1:?usage: $0 <test filter>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# What `swift test` starts for Swift Testing on a Mac, with the same arguments and environment.
swift="$(xcrun --find swift)"
helper="$(dirname "$(dirname "$swift")")/libexec/swift/pm/swiftpm-testing-helper"
bundle="$(cd "$root" && swift build --show-bin-path)/LedgerAtlasPackageTests.xctest/Contents/MacOS/LedgerAtlasPackageTests"
platform="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
for file in "$helper" "$bundle"; do
  [[ -f "$file" ]] || { echo "::error::$file is missing"; exit 1; }
done

# The helper as shipped can't be debugged. A copy signed here can, and it only loads the bundle.
cat > "$work/debug.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>
PLIST
cp "$helper" "$work/testing-helper"
codesign --force --sign - --entitlements "$work/debug.entitlements" "$work/testing-helper"

cat > "$work/commands" <<COMMANDS
command script import "$root/scripts/ci/run_loop_stops.py"
settings set target.env-vars DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/usr/lib"
breakpoint set --name CFRunLoopStop
breakpoint command add --python-function run_loop_stops.called 1
breakpoint set --name CFRunLoopPerformBlock
breakpoint command add --python-function run_loop_stops.block_queued 2
process launch --working-dir "$root" -- --test-bundle-path "$bundle" --no-parallel --filter "$filter" "$bundle" --testing-library swift-testing
process status
run-loop-stops
COMMANDS
xcrun lldb --batch --no-lldbinit --source "$work/commands" "$work/testing-helper"
