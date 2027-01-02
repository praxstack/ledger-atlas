#!/usr/bin/env bash
# Builds and tests Ledger Atlas on a Linux cloud machine, with no Mac involved.
#
#   scripts/cloud-dev.sh           install what is missing, build, run every test that can run here
#   scripts/cloud-dev.sh setup     only install what is missing
#   scripts/cloud-dev.sh test X    build, then run the tests whose names match X
#
# Covered: the ledger, the importers, the phone view and mmctl. The Mac app itself (SwiftUI) only
# has its syntax checked; GitHub's Macs build and test it. How it works: Package.swift's
# "#if os(Linux)" part and scripts/linux. See docs/development/cloud-and-dmg.md.
set -euo pipefail
cd "$(dirname "$0")/.."

# The checksum belongs to the version in .swift-version: change both together.
checked_version=6.3.3
checksum=da8272a5fddccd65b1529ed0e52e04526e2eadd4237d58d6220efeb973c6cd19

# These check things only macOS has. They still run on GitHub's Macs, on every pull request.
mac_only=(
  publicClientCannotConstructEvidence             # starts Apple's compiler through xcrun
  unsafeCanonicalJournalingIsRejectedBeforeWritableOpen # a Mac can't put a WAL file beside /dev/fd/N
  closingAnotherDescriptorKeepsTheWritersLock     # only Apple's SQLite keeps its lock here (#205)
  descriptorBoundWritersReuseSQLiteWriterExclusion # the same lock
  backupNeedsSearchAndWriteButNotReadAccessToTheFolder # Linux can't sync a folder it can't read
  descriptorBoundWriterRecoversAHotRollbackJournal # needs the journal layout of Apple's sqlite3
)

fail() { echo "cloud-dev: $*" >&2; exit 1; }
as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

setup() {
  [ "$(uname -s)" = Linux ] || fail "this is for Linux; on a Mac use ./scripts/verify.sh"
  local package missing=()
  for package in binutils build-essential curl libcurl4-openssl-dev libncurses6 \
    libsqlite3-dev libssl-dev libxml2-dev sqlite3 util-linux zlib1g-dev; do
    dpkg -s "$package" >/dev/null 2>&1 || missing+=("$package")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo "Installing ${missing[*]}"
    as_root apt-get update -qq
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null
  fi

  local version
  version=$(tr -d '[:space:]' < .swift-version)
  swift_home="/opt/swift-$version"
  if [ ! -x "$swift_home/usr/bin/swift" ]; then
    [ "$version" = "$checked_version" ] ||
      fail ".swift-version is $version; put that version and its checksum in scripts/cloud-dev.sh"
    [ "$(. /etc/os-release && echo "$VERSION_ID") $(uname -m)" = "24.04 x86_64" ] ||
      fail "the Swift download is for Ubuntu 24.04 on x86-64"
    echo "Installing Swift $version"
    local name="swift-$version-RELEASE" scratch
    scratch=$(mktemp -d)
    curl -fsSL --retry 3 -o "$scratch/swift.tar.gz" \
      "https://download.swift.org/swift-$version-release/ubuntu2404/$name/$name-ubuntu24.04.tar.gz"
    echo "$checksum  $scratch/swift.tar.gz" | sha256sum --check --quiet ||
      fail "the Swift download doesn't match its checksum"
    # Into place in one step, so an interrupted install never looks finished.
    as_root rm -rf "$swift_home.partial"
    as_root mkdir -p "$swift_home.partial"
    as_root tar -xzf "$scratch/swift.tar.gz" -C "$swift_home.partial" --strip-components 1
    as_root mv "$swift_home.partial" "$swift_home"
    rm -rf "$scratch"
  fi
  export PATH="$swift_home/usr/bin:$PATH"

  # Two tests make a file unreadable, which root can still read, so root's tests run as nobody.
  as=()
  if [ "$(id -u)" = 0 ]; then
    as=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
    "${as[@]}" test -r "$PWD/Package.swift" ||
      fail "the tests run as the user nobody, who can't open $PWD; clone into /home or /opt instead"
  fi
}

# run NAME OPTIONS: one group of tests, in its own process with its own temporary folder. Tests
# inside a group run one at a time, as on GitHub's Macs: some block a thread until another finishes.
run() {
  local folder="$logs/$1" name skips=()
  mkdir "$folder"
  [ ${#as[@]} = 0 ] || chown nobody "$folder"
  for name in "${mac_only[@]}"; do skips+=(--skip "$name"); done
  # Swift Testing's closing line must be there too: a process that stops early isn't a pass.
  if "${as[@]}" env HOME="$folder" TMPDIR="$folder" \
    "$tests" --testing-library swift-testing --no-parallel "${@:2}" "${skips[@]}" > "$logs/$1.log" 2>&1 &&
    grep -qE 'Test run with [0-9]+ tests? .*passed' "$logs/$1.log"; then
    echo "$1: $(grep -oE 'Test run with .*' "$logs/$1.log" | tail -1)"
  else
    echo "$1: FAILED, full log in $logs/$1.log"
    grep -E '✘|[Ff]atal|rash' "$logs/$1.log" | cut -c1-400 | head -40 || tail -20 "$logs/$1.log"
    return 1
  fi
}

run_tests() {
  local name
  for name in "${mac_only[@]}"; do
    grep -rq "func $name(" tests || fail "$name is in the Mac-only list, but no test has that name"
  done
  echo "Checking the Mac app's syntax"
  find Sources/LedgerAtlasMac* Sources/LedgerAtlasWidget -name '*.swift' -print0 | xargs -0 swiftc -frontend -parse

  swift build --build-tests
  tests=$(swift build --show-bin-path)/LedgerAtlasPackageTests.xctest
  logs=$(mktemp -d)
  chmod 755 "$logs"
  local status=0 job jobs=()
  if [ $# -gt 0 ]; then
    run chosen --filter "$1" || status=1
  else
    # Together these are every test: each split is a name and "not that name".
    run core --skip '^MMImportTests\.' & jobs+=($!)
    run import --filter '^MMImportTests\.' --skip LedgerReimportTests/ & jobs+=($!)
    run reimport-1 --filter 'LedgerReimportTests/[a-m]' & jobs+=($!)
    run reimport-2 --filter LedgerReimportTests/ --skip 'LedgerReimportTests/[a-m]' & jobs+=($!)
    for job in "${jobs[@]}"; do wait "$job" || status=1; done
    swift run --skip-build mmctl >/dev/null || status=1
    echo "Left to GitHub's Macs: the Mac app's tests and ${mac_only[*]}"
  fi
  [ $status = 0 ] || exit 1
  rm -rf "$logs"
}

case "${1:-all}" in
  setup) setup; swift --version 2>&1 | head -1 ;;
  test) setup; run_tests "${@:2}" ;;
  all) setup; run_tests ;;
  *) fail "usage: scripts/cloud-dev.sh [setup | test [name]]" ;;
esac
