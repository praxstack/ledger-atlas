# 0018: Splitting an entry keeps it, and a merged category remembers where it went

Status: accepted 2026-12-27.

## Context

Money Manager gives each payment one category. After an import, one payment for several things sits in
one category, and years of use leave several categories for the same thing. Until now the app could only
record a new split purchase, and could only close a category.

Both changes have to survive the next phone backup (ADR 0014), which still knows the payment as one
entry and still uses the old category.

## Decision

- **The entry that is split stays, as the first line.** The other lines are added beside it in the same
  database transaction, and together they are exactly what was paid. Account, date, note and tags stay.
  Deleting the entry and recording a new split instead would lose what the phone changes later without
  asking.
- **A split's date is the Mac's.** The phone knows only the first line, so a date changed on the phone
  waits in To Review and does not move one line away from the others. An amount changed there waits too.
- **Undoing a split marks the entry as whole.** Links are never removed, so the entry itself says, with
  the field `split.undone`, that it no longer belongs to one. It can be edited and split again. The lines
  that were added stay deleted and can't be restored, also once the entry is split again, because their
  money is back in the entry.
- **Merging files everything under the other category and closes the first inside it**: entries, also
  those on closed accounts, and repeats, templates, budgets and installment plans, in one transaction.
  It is refused between income and spending, while open subcategories are left, and when both
  categories have a budget.
- **That place is the memory of the merge.** On an update, a closed category counts as merged when
  nothing uses it any more, and either its entries went to the category it is in or the phone has it
  somewhere else. What the phone adds to it goes to the category it was merged into, also through several
  merges. A category that was only closed opens again when the phone uses it, as before.

## Consequences

- The database layout does not change.
- Undo takes back changes to entries only, so it does not offer to take a merge back. The merge form
  says so before confirming.
- v1.1.1 and earlier open such a ledger, but show an entry whose split was undone as a line of a split
  they can't read, and an update there opens a merged category again.
