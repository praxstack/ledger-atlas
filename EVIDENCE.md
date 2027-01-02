# External evidence contract

The writable product repository contains no real Money Manager backup or personal screenshot.

Canonical research root: a checkout of `praxstack/money-manager-reverse-engineering` beside this
repository, or the folder that `LEDGER_ATLAS_EVIDENCE_ROOT` names.

Git holds only that repository's code and notes. The original files below, its
`docs/real-app-screenshots/` and its `research/feature-parity-report.html` are private and in no
repository. Nothing that builds, tests or releases the app needs them: the tests that can use
them skip without them.

The original files may be referenced directly by local, private import and
reconciliation tests. SQLite inputs are opened with `mode=ro&immutable=1`; callers
may hash a file before and after a run to prove it was not modified.

Product tests committed to Git use `fixtures/synthetic/`. A named compatibility
certification may read an explicit external backup without copying personal names,
balances, notes, SMS, photos, or transaction data into Git or test output.

Explicitly supplied reference artifacts, by name (Prax keeps the files):

- `Money Manager_26-08-2026.xlsx`
- `25-12-2024_24-12-2025.xlsx`
- `25-12-2025_24-12-2026.xlsx`
- `25-07-2026_24-08-2026.xlsx`
- `25-08-2026_24-09-2026.xlsx`
- `money_android.sqlite`
- `Money Manager Backup 26 Aug 2026.zip`
