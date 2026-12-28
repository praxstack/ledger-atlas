# Ledger Atlas durable context

Updated: 2026-12-27, for v1.1.0
Status: the Mac app ships as GitHub releases, signed ad hoc and not notarized. v1.0.0, the first
full release, came out on 2026-12-25; test builds and candidates are pre-releases.

This file says what exists and which rules hold. Release notes in `docs/releases/` say what
changed, GitHub Issues say what is open, and `docs/history/` keeps superseded status files.

## Canonical vocabulary

- **Entry**: one immutable economic event in the canonical ledger, with versioned corrections rather than destructive replacement.
- **Account**: a canonical container whose balances derive from entries.
- **Transfer**: one canonical economic movement with linked source and destination effects.
- **Sidecar**: lossless opaque preservation of a source field/entity not yet modeled canonically.
- **LossReport**: deterministic accounting of every source entity as mapped, sidecar-preserved, intentionally excluded, or blocking.
- **Source profile**: a named platform/app-version/container/schema combination in the compatibility corpus.
- **Import certificate**: the result of `mmctl certify` for one exact backup. It names the bytes, profile, adapter, locale, oracle and level (L0 to L5).

Vendor terms such as `INOUTCOME`, `DO_TYPE`, `PERIOD_TYPE`, and `.mmbak` appear only inside Money Manager adapters and evidence documents.

## Architecture in force

1. Versioned source adapters classify immutable inputs.
2. Staging plus loss/reconciliation either commits atomically or leaves canonical state unchanged.
3. One independent SQLite ledger is the only writable financial truth.
4. Search, metrics, charts, exports and the phone pages are rebuildable projections or packages.
5. Future clients sync canonical operations/entities, never vendor database rows.

The app is native Swift 6.2 for macOS 15 or later (ADR 0012).

| Module | Owns |
| --- | --- |
| `CSQLite` | SQLite binding and the descriptor-bound VFS used for native writes (ADR 0010) |
| `LedgerCore` | Exact money and time, the ledger model, canonical schema, reports, packages |
| `LedgerAdapterSemantics` | Replay proof for admitted Money Manager profiles |
| `LedgerStore` | Opening, upgrading and writing ledgers, receipt keys, health checks |
| `MMImport` | Classification, staging, reconciliation, commit and certification |
| `LedgerWeb` | Phone and iPad pages and HTTP rules. Foundation only, no networking |
| `LedgerAtlasMacUI`, `LedgerAtlasMac` | The Mac app |
| `mmctl` | Redacted command line: `inspect` (alias `classify`), `coverage`, `stage`, `reconcile`, `certify`, `export` |

## Facts that change designs

- **Canonical schema is v13.** v11 added the category tree and account organization, v12
  tags, templates, memos and paired imported transfers, and v13 receipt images. v10 and later
  ledgers upgrade on disk, with a recovery image. The exception is a v10 ledger with imported
  Money Manager history: it is refused, and the backup must be imported again. Released
  fingerprints are frozen. v1.0.2 and earlier refuse a v13 ledger in which a deleted entry was restored
  (ADR 0015).
- **A split entry stays as the split's first line, and a merged category stays closed inside the one it
  went into** (ADR 0018). Updates from the phone rely on both.
- **Portable packages are format v4** and at most 64 MiB. A large imported ledger does not fit,
  and receipts are not included (#120), so the app offers a 1:1 backup for those. Both kinds of
  backup are plaintext, and the app warns about it.
- **Ledgers live in the app's container.** The sandbox blocks SQLite's journal next to a picked
  file, so opening a ledger from elsewhere copies it in (#97). See `docs/INSTALL.md`.
- **Builds are signed ad hoc, not notarized.** There is no paid Apple Developer account. As a
  result the widget cannot read the shared App Group, and people approve each version once in
  System Settings. The release notes also list Shortcuts as off in these builds; the App Intents
  are compiled in and hand over in the app's memory, without the App Group (#201), but no one has
  run them on a Mac yet.
- **Secrets are private files by default.** The passcode verifier and receipt keys sit in the
  container; the Mac's Keychain is optional (#154, #156). A recovery key moves receipt trust to
  another Mac (#217).
- **The phone and iPad view is read-only** (ADR 0013). It binds to loopback or the Mac's private
  home-network address, opens only with a pairing link, uses plain HTTP, and never edits a
  ledger. There is no iOS app; `IOSFacingLedgerClient` is a contract only.
- **Questions in Search are answered by the ledger, not a model** (#252). Plain rules read the
  question and Insights' rules do the sum. Apple's on-device model may only reword a question the
  rules can't read, on macOS 26. It gets the question as typed and up to 60 category and tag
  names, never entries or balances.
- **An imported ledger is large.** A 2.5 MB backup becomes about 900 MB (#125).

## Money Manager compatibility

- **Import works in the app and is one way.** Ledger Atlas never writes Money Manager files:
  `mmctl export --format mm-v19` always refuses. `mmctl` cannot write a user's ledger either;
  `certify` writes only scratch ledgers in an empty directory the caller names.
- **One profile is certified.** `realbyte-android-sqlite-v19-observed` reached L3 on one real
  backup, with 11 of 11 checks passing (#54). L4, L5 and other backups are not claimed.
- **iPhone backups are read through the Android names** (ADR 0017). The iPhone app writes a Core Data
  store with SQLite version 0. One translation turns its columns, binary amounts and dates into
  Android's, and the kept source holds the iPhone's own. A ledger can be updated from either phone.
- **Four family profiles are inferred.** Android, iOS and Mac v19 backups and the iPhone's Core Data
  backups that match a family shape can be imported, but no family has a certificate.
- **Balance edits are resolved.** `DO_TYPE` 7 and 8 with category `-4` map to adjustments
  (ADR 0007). With any other category they stay preserved and flagged.
- **Budgets are not imported.** Money Manager budget rows are preserved with their source, but no
  Ledger Atlas budget is made from them. Period 6 is very likely monthly (ADR 0008).
- **Still uncertain:** attachment packaging and round trips through the original app are
  unproven. The owner session that would settle more is #53.

`docs/compatibility/money-manager-v19-schema-contract.md` holds the input contract,
`docs/compatibility/money-manager-ios-schema-contract.md` the iPhone's, and
`docs/compatibility/money-manager-v19-import-certificate.md` says what a certificate proves.
Real backups, exports and screenshots stay in the private research repository that `EVIDENCE.md`
describes, never here.

## How a change ships

- **CI** (`.github/workflows/ci.yml`) runs the Python checks on every pull request, and the Swift
  build, tests, UI captures and probes when Swift, Xcode or script files change.
- **Mac app (DMG)** (`.github/workflows/mac-app.yml`) builds, launches and tours the app from its
  DMG. It publishes a release only when CI passed on the same commit.
- `docs/RELEASING.md` is the release checklist.
- CI builds with the Xcode in `.xcode-version` (26.6, Swift 6.3.3); the package needs Swift
  6.2 tools. A newer local compiler can accept code that CI rejects.

## Release-one contract

`docs/specifications/ledger-atlas-mac-completion-v2.md` is the accepted v1.0 contract: 33 user
stories and 23 tickets, GitHub Issues #37 to #59. `prd.json` mirrors their status. Two are open:
#53 (owner session with the original app) and #59 (build and smoke-test the delivery DMG). The
contract asks for Developer ID signing and notarization; v1.0 ships ad hoc signed instead, by the
no-paid-account decision.

Encrypted backups, sync, cloud services and browser editing are outside release one.
