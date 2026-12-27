# 0016: Exchange rates are an option that is off, and never enter the ledger

Status: accepted 2026-12-27 (issue #295).

## Context

Totals add up one currency and say what they leave out. An estimate across currencies needs rates, and
rates need the internet, which the app never used. Prax decided: off by default, with an option to
turn it on and choose how often.

## Decision

- **Off means no connection at all.** The setting offers Off, Only when I ask, Every day, Every week
  and Every month. Turning it off also stops a download under way and forgets the rates.
- **One source: the European Central Bank's daily file.** It is public, free and needs no account or
  key. The whole list is downloaded every time, so the request doesn't reveal which currencies a
  ledger holds. No cookies are kept, redirects are refused, and the request names
  neither the app nor the person's language.
- **Only a whole, plausible file counts.** A file over 64 KB, one that breaks off, or one dated in the
  future or before the rates already here is refused, and the old rates stay.
- **No scheduled download starts while the app is locked.** One that fell due starts after unlocking,
  and one already running when the app locks may finish.
- **Rates never enter the ledger.** They are kept in app settings and used for one line on Overview,
  rounded to a whole unit and shown with the day of the rates. Recorded amounts, balances, reports and
  exports stay as they were entered.
- **No partial total.** If one currency has no rate, the line says which, and shows no figure. A
  currency whose accounts add up to nothing needs no rate.
- **The app gets the sandbox's outgoing-network permission.** macOS can't limit it to one address, so
  `LedgerPrivacyScanTests` holds the code to it: across every module the app links, one file may
  connect, to one address, from one call, and every web address in the code is listed there.
  The widget still can't connect.

## Consequences

- macOS no longer stops the app itself from connecting out. The code check replaces that guarantee.
- The bank publishes about 30 currencies on working days. Others, such as the UAE dirham, have no rate.
