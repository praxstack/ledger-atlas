# 0014: A newer phone backup updates the ledger in a new file

Status: accepted 2026-12-26 (issue #174).

## Context

The phone stays the quickest place to record spending, and the Mac is where the ledger is corrected,
tagged and budgeted. v1.0 could import a Money Manager backup only once: a second backup made a
second ledger, without the Mac's work.

An imported ledger is proved by its import record. Every imported entry points at the backup fields
it came from, and the record is signed. Adding rows of a second backup to that ledger in place would
mix two records and break the proof.

## Decision

- **The new backup is imported into a new ledger, and the Mac's work is carried onto it.** The new
  file keeps the lossless record of the newest backup alone.
- **The carrying is a three-way comparison**: the last backup, the ledger, and the new backup, matched
  by Money Manager's own permanent IDs.
  - Changed on the Mac only: the Mac's version stays.
  - Changed on the phone only: the phone's version is taken.
  - Changed on both: the Mac's version stays, and the entry waits in To Review.
  - Deleted on the Mac: it stays deleted. Deleted on the phone: it goes here too, unless the Mac
    edited it, and then it waits in To Review.
- **Nothing is replaced before the person says so.** The result is built in a hidden file, checked in
  full, and shown: what is new, changed and deleted, and every balance beside Money Manager's. Approving
  publishes it under the ledger's name. Leaving the review removes it.
- **The ledger from before is kept** beside the new one, named with the date ("Home before 26 Dec 2026"),
  and listed under Backup, where it can be opened or moved to the Trash.
- **A first import works the same way.** What the review shows is the finished ledger, not a forecast.

- **An account is deleted, hidden or left out of totals here because it is on the phone** (added for
  v1.1.1). A choice made on the Mac since the last backup wins, as for every field. Version 1.1.0 and
  earlier never wrote the phone's marks, so the update sets them on such a ledger. The same backup again is enough.
  The balance receipt beside the ledger says whether its import wrote the marks. Without a receipt,
  a ledger where at most half of the marked accounts carry theirs is taken as an older one.
- **Income, spending and budgets count every account,** as Money Manager does. Only balances and net
  worth leave out the accounts above.

## Consequences

- An update takes as long as an import, about two minutes for a full-size backup, plus the comparison.
- Each update leaves an earlier ledger of about the same size until the person removes it (#125).
- A category made on both sides under the same name stays two categories.
- A backup that shares no entry with the ledger, or holds older versions of its entries, is refused
  with the reason.
