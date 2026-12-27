# Money Manager iPhone backup: input contract

What Ledger Atlas reads from a `.mmbak` made by Money Manager on an iPhone, and how each field maps
to the Android contract (`money-manager-v19-schema-contract.md`). Observed on 2026-12-27 on one
backup. The tables and indexes are in `money-manager-ios.schema.sql`. This page holds structure
only: no rows, names, amounts or counts of the backup's owner.

## The file

- A bare SQLite database, not a ZIP. It is a Core Data store: `Z_PRIMARYKEY`, `Z_METADATA`, and one
  `Z…` table for each kind of record.
- `PRAGMA user_version` is 0. Many other databases have version 0 too, so the version says nothing.
  A file is read as an iPhone backup only when it has the seven tables and the columns below.
  Any other version 0 database is an unknown profile and is not imported.
- Profile ID: `realbyte-ios-coredata-family`.
- Money Manager moves its data between the two phones itself. The permanent IDs, days, amounts and
  type codes stay the same.

## How a value is read

The import looks a field up by its Android name and reads it as Android writes it, so the two phones
share every other rule: signs, transfer pairs, balance edits, debit cards, categories and repeats.
The ledger's kept source fields hold the iPhone's own table and column names and its exact bytes.
The translation is `Sources/LedgerAdapterSemantics/MoneyManagerIPhoneLayout.swift`.

| iPhone | Android | What differs |
|---|---|---|
| `ZINOUTCOME.ZAMOUNT` | `INOUTCOME.ZMONEY` | A binary64 number instead of text. See below |
| `ZINOUTCOME.ZAMOUNTSUB`, `ZAMOUNTACCOUNT` | `IN_ZMONEY`, `AMOUNT_ACCOUNT` | Equal to `ZAMOUNT`. If one names another amount, the entry is left out and the balance review says why |
| `ZINOUTCOME.ZMONEY` | none | Empty on every row. Kept, never read as an amount |
| `ZINOUTCOME.ZDATE` | `ZDATE` | Seconds from 2001-01-01 UTC instead of milliseconds from 1970 |
| `ZINOUTCOME.ZTXDATESTR` | `WDATE` | The same local day, `YYYY-MM-DD` |
| `ZINOUTCOME.ZDO_TYPE` | `DO_TYPE` | The same codes: 0, 1, 3, 4, 7, 8 |
| `ZINOUTCOME.ZTXUIDTRANS` | `txUidTrans` | The same pair ID |
| `ZINOUTCOME.ZCATEGORYUID` | `ctgUid` | The same, `-4` included |
| `ZINOUTCOME.ZMEMO` | `ZDATA` | The long description |
| `ZINOUTCOME.ZISDEL` | `IS_DEL` | The iPhone keeps a deleted entry with 1. Android removes it |
| `ZASSET` | `ASSETS` | `ZNICNAME`, `ZGROUPUID`, `ZCARDASSETUID`, `ZCURRENCYUID` |
| `ZASSETGROUP.ZSTATUS` | `ASSETGROUP.TYPE` | The account group's kind |
| `ZCATEGORY`, `ZCURRENCY`, `ZREPEATTRANSACTION` | `ZCATEGORY`, `CURRENCY`, `REPEATTRANSACTION` | Names only |

### Amounts

A binary64 number stands for one shortest decimal: the one with the fewest digits that reads back as
the same number. That is also what the Android app writes as text, so `0.1` is `0.1` on both phones,
and an amount that carries binary noise keeps the same noise. Nothing is rounded to two places.
A number that is not finite, or is 10^15 or more, is not an amount, and neither is one so
small that it needs more than 20 decimal places. Such an entry is left out, and the balance review
says why.

### Times

A part of a millisecond is dropped, never rounded, so an entry cannot move to the next day. The day
is still checked against `ZTXDATESTR` in the time zone the person picked. An entry that came from an
Android phone has lost its milliseconds on the iPhone; an update does not take that for an edit.

### Deleted, hidden and left-out accounts

`ZISDEL` says whether an account is shown (0), deleted (1) or hidden (3), as `ZDATA` does on Android,
and `ZISREFLECT` 1 leaves it out of the totals, as `ZDATA2` does. `ZZDATA` and `ZZDATA2` are what an
Android phone last wrote: the iPhone keeps them and does not update them, so they are kept and not
read. Only `ZISREFLECT` gives the totals the iPhone shows; `ZZDATA2` disagreed on accounts changed
after the move. An account where these are empty is shown and counts.

### Deleted entries

A row with `ZISDEL` 1 is kept with its source and makes no entry. It does not block the import.

## Required

- Tables: `Z_METADATA`, `Z_PRIMARYKEY`, `ZINOUTCOME`, `ZASSET`, `ZASSETGROUP`, `ZCATEGORY`,
  `ZCURRENCY`.
- `ZINOUTCOME`: `ZUID`, `ZASSETUID`, `ZCATEGORYUID`, `ZCURRENCYUID`, `ZDO_TYPE`, `ZAMOUNT`, `ZDATE`,
  `ZTXDATESTR`, `ZTXUIDTRANS`, `ZISDEL`.
- `ZASSET`: `ZUID`, `ZGROUPUID`, `ZCARDASSETUID`. `ZASSETGROUP`: `ZUID`, `ZSTATUS`.
  `ZCATEGORY`: `ZUID`. `ZCURRENCY`: `ZUID`, `ZISO`.

A backup without one of these columns is refused before anything is read from it.

## Not seen yet

- Entries in a second currency, tag links, and transfer fees.
- Photos: the backup holds their paths, not the pictures.
- Budgets are kept with their source and make no Ledger Atlas budget, as with Android.
- No iPhone backup has a certificate (`money-manager-v19-import-certificate.md`).

## What the person is told

Nothing is left out in silence. The balance review, before and after approval, says for each account
which entries the import kept only as source: a transfer from an account to itself, an entry with an
amount of 0 or below (by title and day), or an entry it can't read. It says why an account has no
figure to compare, such as a debit card, for which Money Manager keeps no balance. It names every
live repeat whose schedule Ledger Atlas can't express exactly.
