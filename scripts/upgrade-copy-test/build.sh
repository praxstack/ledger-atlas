#!/bin/bash
# Builds CopyTest from one commit. No window, no Keychain, no ledger touched.
# usage: build.sh COMMIT OUT-FILE [REPOSITORY]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
commit=$1
out=$2
from=${3:-https://github.com/praxstack/ledger-atlas}
umask 077
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
git clone -q --no-checkout "$from" "$work/src"
cd "$work/src"
git checkout -q "$commit"
mkdir -p Sources/CopyTest
cp "$here/CopyTest.swift" Sources/CopyTest/main.swift
# In this build every Keychain call answers "not allowed" without reaching macOS.
cat > Sources/LedgerStore/NoKeychain.swift <<'K'
import Foundation
import Security
func SecItemAdd(_ a: CFDictionary, _ r: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { errSecMissingEntitlement }
func SecItemCopyMatching(_ q: CFDictionary, _ r: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { errSecMissingEntitlement }
func SecItemUpdate(_ q: CFDictionary, _ a: CFDictionary) -> OSStatus { errSecMissingEntitlement }
func SecItemDelete(_ q: CFDictionary) -> OSStatus { errSecMissingEntitlement }
K
python3 -I - <<'P'
from pathlib import Path

package = Path("Package.swift")
text = package.read_text()
mark = '.executableTarget(name: "mmctl"'
assert text.count(mark) == 1
package.write_text(
    text.replace(
        mark, '.executableTarget(name: "CopyTest", dependencies: ["LedgerCore", "LedgerStore"]),\n    ' + mark
    )
)
# Up to 1.4.0 the folder of the keys is a variable, after that a function.
trust = Path("Sources/LedgerStore/LedgerReceiptTrust.swift")
text = trust.read_text()
function = "package static func keyDirectory() throws -> URL {\n"
if function in text:
    trust.write_text(
        text.replace(
            function,
            function + '    return URL(fileURLWithPath: ProcessInfo.processInfo.environment["COPY_TEST_KEYS"]!)\n  }\n'
            "  package static func keyDirectoryOfTheApp() throws -> URL {\n",
        )
    )
    keys = "func useKeys(_ folder: URL) {}\n"
else:
    keys = (
        "import Foundation\nimport LedgerStore\n"
        "func useKeys(_ folder: URL) { LedgerReceiptTrust.keyDirectory = { folder } }\n"
    )
# The upgrade's scratch copy goes into the test's own folder, which is deleted at the end. macOS gives
# a program the user's temporary folder whatever TMPDIR says.
upgrade = Path("Sources/LedgerStore/LedgerStoreLifecycle+Migration.swift")
if upgrade.exists():  # since 1.5.0; the earlier version only reads here
    text = upgrade.read_text()
    place = "FileManager.default.temporaryDirectory.path"
    assert text.count(place) == 1
    upgrade.write_text(
        text.replace(place, 'ProcessInfo.processInfo.environment["COPY_TEST_SCRATCH"]!')
    )
Path("Sources/CopyTest/Keys.swift").write_text("import Foundation\n" + keys)
P
swift build -c release --product CopyTest > "$work/build.log" 2>&1 || {
  grep error: "$work/build.log" | head
  echo "FAIL build"
  exit 1
}
nm -u .build/release/CopyTest > "$work/symbols"
if grep -qE '_(SecItem|SecKeychain|LAContext)' "$work/symbols"; then
  echo "FAIL this build could reach the Keychain"
  exit 1
fi
mkdir -p "$(dirname "$out")"
cp .build/release/CopyTest "$out"
echo "built from $(git rev-parse HEAD), and it has no way to reach the Keychain"
