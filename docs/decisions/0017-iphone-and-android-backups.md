# 0017: iPhone backups are read through the Android names

Status: accepted 2026-12-27.

## Context

Money Manager runs on both phones and moves its data between them, but the two apps store it
differently. The iPhone app writes a Core Data store: other table and column names, amounts as binary
numbers, dates counted from 2001. Ledger Atlas knew only the Android layout and refused every iPhone
backup. Allowing the file without a translation would have read wrong amounts and dates.

The importer, the check of a finished ledger, the update from a newer backup and the balance receipt
all read source fields. A second importer would have meant a second copy of each rule.

## Decision

- **One set of rules.** Every reader looks a field up by its Android name and reads its value through
  one translation, chosen by the backup's profile. Android backups pass through unchanged.
- **The kept source is the iPhone's own.** Table names, column names and bytes are stored as the backup
  has them, so the import can always be checked against the file.
- **Amounts are the shortest decimal that is the same binary number**, not a rounding to two places.
- **An update may come from the other phone.** Entries, accounts and categories match by Money
  Manager's permanent IDs, as in ADR 0014. Two things differ after changing phones:
  - a lost part of a second is not an edit;
  - an entry saved earlier on the new phone than in the last backup doesn't make the backup an old
    one. If its contents differ, it waits in To Review.
  - an entry the new phone's backup lacks was deleted there, or that phone never had it. The review
    says how many there are and asks before the update removes them.
- **The same entries are never added twice.** Importing a backup straight into a ledger that already
  holds its entries from the other phone is refused.

## Consequences

- Android imports give the same ledgers as before, with the same IDs.
- A ledger made from an iPhone backup can't be opened by v1.1.0 or earlier. The release notes say so.
- Money Manager on another platform needs a translation table and tests, not another importer.
- The iPhone layout is known from one backup. A backup that lacks a needed column is refused with the
  reason.
