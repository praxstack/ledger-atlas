# 0015: Deleting an entry closes it, and restoring it adds a revision

Status: accepted 2026-12-26 (issue #236).

## Context

The ledger never erases a revision: deleting an entry adds one that closes it. In v1.0 a closed entry
could not come back, so deleting many at once was too risky to offer.

## Decision

- **Restoring adds an active revision after the closing one.** History then reads: made, deleted,
  restored. The database layout does not change.
- **The ledger check allows it with one rule**: a revision may follow a closed one only if it is itself
  active, and it may not be dated before the one it follows. Two closings in a row are still damage.
- **What belongs together goes together.** Deleting one line of a split deletes the whole purchase.
  Deleting a transfer deletes its fee. A fee alone, or one payment of an installment plan, goes alone.
  Restoring one brings back only the lines, or the fee, deleted in the same step.
- **Many entries are changed in one transaction**: all of them, or none.

## Consequences

- v1.0.2 and earlier refuse a ledger in which an entry was restored, because their check forbids any
  revision after a closed one. The release notes say so.
- Restore is offered wherever a deleted entry is shown, so deleting asks once and not twice.
