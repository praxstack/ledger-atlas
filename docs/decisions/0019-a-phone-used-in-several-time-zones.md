# 0019: A phone used in several time zones

Status: accepted 2026-12-28 (issue #296).

## Context

A Money Manager backup stores each entry's instant and the day the phone showed, but not the phone's
time zone. The import reads the whole backup in one zone the person chooses, and stops if that would
move an entry to another day. After a trip no single zone fits, so such a backup couldn't be imported.

## Decision

- **If some zone fits every entry, nothing changes.** A zone that doesn't fit stops the import, and the
  message names up to three that do.
- **If none does, the chosen zone counts as home.** An entry it would move keeps its instant and the
  phone's day: it is stored with the UTC offset nearest to home's that lands on that day, in quarter
  hours. No zone is named, because the backup doesn't say which one it was. The import review says how
  many entries that are.
- **A clearly wrong home still stops the import**: one that fits less than half of the entries while
  another zone fits more. The message names the zones that fit the most.
- **A day that no offset from -12 to +14 hours gives stops the import**, as before: that entry's date
  and time contradict each other on the phone.
- **Repeating entries and later updates use home.** The app offers only named zones, so the named zone
  in a ledger is home, and the fixed offsets are the entries from elsewhere.

## Consequence

The offset is worked out from the entry's instant, its day and home, so importing the same backup again
gives the same entries, and an update sees no change. The commit checks each offset against that rule.
An entry made abroad whose day also fits home isn't noticed, and its day is right either way.
