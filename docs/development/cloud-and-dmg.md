# Cloud development and DMG builds

Ledger Atlas can be developed without a Mac at hand. Code changes happen anywhere
(Claude Code on the web, Codespaces, any laptop); GitHub Actions macOS runners do the
Swift build, the tests, and the DMG.

```
  edit (cloud session / any machine)
        │  git push / pull request
        ▼
  CI ─────────────── checks  (Linux)  ruff, pytest, JSON parse
   │                 core    (Linux)  scripts/cloud-dev.sh: build, core tests, mmctl
   │                 swift   (macOS)  swift build, swift test, mmctl
   ▼
  Mac app (DMG) ──── xcodebuild Release → sign → DMG → launch smoke test
        │
        ▼
  Artifact on the run (main, manual runs, PRs labelled build-dmg)
  GitHub Release      (tags v*)
        │
        ▼
  download → open DMG → drag Ledger Atlas to Applications
```

## What runs where

| Workflow | Trigger | Runner | What it proves |
|---|---|---|---|
| `CI` / Python checks | every PR, push to main | ubuntu | orchestration tooling and JSON files are green |
| `CI` / Core build + test | PRs touching Swift/scripts | ubuntu | the cloud machine's own build and tests (below) still work |
| `CI` / Swift build + test | PRs touching Swift/Xcode/scripts, push to main | macos-26 | `swift build`, `swift test`, `mmctl` |
| `Keychain probe` | weekly, manual | macos-26 | what the Keychain allows an ad-hoc signed build (informational) |
| `Mac app (DMG)` | push to main, `v*` tags, manual, PRs labelled `build-dmg` | macos-26 | the Xcode app builds, signs, packages, and launches |

## Working on a cloud machine

GitHub holds everything needed: a fresh checkout on any Ubuntu 24.04 machine is a complete
workplace. No file, tool or key has to come from a Mac.

```sh
./scripts/cloud-dev.sh             # installs Swift if missing, builds, runs the core tests
./scripts/cloud-dev.sh test Tidy   # only the tests whose names match
uv sync --frozen && .venv/bin/ruff check scripts .codex/hooks tests/orchestration && .venv/bin/python -m pytest tests/orchestration
```

| | Cloud machine (Linux) | GitHub's Macs |
|---|---|---|
| Ledger, importers, phone view, `mmctl` | build and tests, in a few minutes | build and tests |
| Mac app and widget | syntax only | build, UI tests, screenshots |
| DMG, upgrade walks, releases | starts them | makes them |

The product's sources are the same on both. On Linux, the end of `Package.swift` leaves the Mac
app out and adds `scripts/linux`: small stand-ins for the parts of Darwin, CryptoKit and Security
that the sources use. There is no Keychain there: the tests and a debug `mmctl` keep their keys in
memory until they end. A few tests check things only macOS has; `scripts/cloud-dev.sh` lists each with its
reason, and GitHub's Macs run them. A green run on Linux is quick feedback, not a replacement for
the macOS jobs, which decide.

After `scripts/cloud-dev.sh setup`, plain `swift build` works too, with
`/opt/swift-<version>/usr/bin` on the `PATH`.

## Getting a DMG onto your Mac

1. Open the repository's **Actions** tab and pick the latest green **Mac app (DMG)** run
   (or click **Run workflow** to build any branch).
2. Download the `LedgerAtlas-<version>-<mode>` artifact and unzip it.
3. Open the DMG and drag **Ledger Atlas** to **Applications**.
4. Ad-hoc builds are not notarized. The first launch is blocked; open
   **System Settings › Privacy & Security** and click **Open Anyway** (once per build).
   Alternatively: `xattr -dr com.apple.quarantine "/Applications/Ledger Atlas.app"`.

### Checks after installing a new DMG

- **CSV export (#170).** Open a ledger, narrow the Daily view (pick one account or type a
  search), then **File › Export › CSV of This View…**. Open the file in Numbers or Excel: it has
  the same rows in the same order as the screen, amounts are plain numbers (no grouping,
  minus for money out), and a memo that starts with `=` shows as text.
- **Upcoming (#171).** Open **Recurrence**: beside the rules, Upcoming lists the next 30
  days by day, with any rule date before today that has no entry under "Overdue" in red and a
  total at the bottom. Turn on the daily reminder in Settings, wait for it (or set the hour to
  the next one) and click it: the entry form opens with Upcoming beside it, also on a day with
  nothing due.
- **Bulk edit (#168, touches data: use a copy of a ledger).** On Transactions, Begin editing,
  then ⌘-click three entries: the bar above the list says "3 selected". Choose **Set category ›**
  a category; the sheet says how many entries change and that Edit › Undo takes it
  back. Confirm, check the three rows, then **Undo**: each row has its old
  category back. Select a transfer with an expense and set a category: it is refused with
  nothing changed.

For a release, follow `docs/RELEASING.md`: a `v*` tag publishes a GitHub Release with the DMG and
its SHA-256.

The same script works on a Mac: `./scripts/package-dmg.sh` writes `dist/LedgerAtlas-<version>.dmg`.

## Signing modes

**Ad-hoc (default, no secrets).** The app and widget are signed with `codesign -s -`
and their entitlements. Good for personal installs and testing. Not accepted by
Gatekeeper without the manual approval above. The sandbox is active, so the
entitlements (including the LA-005 bookmark and loopback-server ones) are exercised.

**Developer ID + notarization (when secrets exist).** Add these repository secrets
(Settings › Secrets and variables › Actions). The workflow switches mode automatically.

| Secret | Value |
|---|---|
| `MACOS_CERTIFICATE_P12` | base64 of the exported *Developer ID Application* certificate + key (`base64 -i cert.p12 \| pbcopy`) |
| `MACOS_CERTIFICATE_PASSWORD` | password chosen when exporting the .p12 |
| `MACOS_SIGN_IDENTITY` | e.g. `Developer ID Application: Your Name (57GGJTRSFG)` |
| `APPLE_NOTARY_KEY_P8` | base64 of an App Store Connect API key (.p8) with Developer access |
| `APPLE_NOTARY_KEY_ID` | that key's ID |
| `APPLE_NOTARY_ISSUER_ID` | the issuer ID shown on the App Store Connect keys page |
| `MACOS_APP_PROFILE` / `MACOS_WIDGET_PROFILE` | optional: base64 Developer ID provisioning profiles, needed if the `group.` app-group entitlement must be honoured without a prompt |

The signed path has not run yet; expect the first signed run to need small fixes.

## Choosing the Xcode version

`.xcode-version` pins the Xcode that CI and the DMG build use, and `.swift-version` names the
Swift compiler inside it, which `scripts/cloud-dev.sh` installs too (with its checksum). When GitHub drops that Xcode from its `macos-26` image, the "Select
Xcode" step fails and lists the versions it has: change both files, and the version and checksum in that
script, in one pull request. To try
another version without a commit, set the repository **variable** `XCODE_VERSION` (e.g. `26.1`).

`LedgerAtlas.xcodeproj` is generated from `project.yml`. After changing `project.yml`, or adding
a file to the app or widget target, run `xcodegen generate` (2.46.0) and commit the result; CI
runs `scripts/ci/check-xcode-project.sh` and fails when they differ.

## Cost note

The repository is public, so GitHub-hosted runners (including macOS) are free and
unlimited. Ad-hoc signing needs no Apple Developer account. The whole pipeline costs
nothing. **It is free only while the repository is public.** On a private repository macOS
minutes count several times over against the plan's monthly allowance, and each push to `main`
uses about 30 of them, so the allowance would be gone within hours of normal work. Newer pushes
to a pull request still cancel its older runs, and PR DMG builds still need the `build-dmg`
label, to keep feedback fast.
