# Security

## Report a problem

Please don't put the details of a security problem in a public issue. On this repository, open
**Security › Report a vulnerability**. If that button isn't there, open an issue that says only
that you found a security problem, and wait for a reply before sharing more.

Never attach a ledger, a Money Manager backup, a recovery key or a screenshot with real figures.
Made-up data is enough.

## Which versions get fixes

Only the [newest release](https://github.com/praxstack/ledger-atlas/releases). Fixes come out as a
new version; the app does not update itself.

## Known and accepted

- The app is signed ad hoc and not notarized. Check a download with its `.sha256` file
  (`docs/INSTALL.md`).
- The app lock hides the open ledger. Ledger files and backups on disk are not encrypted.
- The phone and iPad view uses plain HTTP on the home network, is read-only and is off until you
  start it (`docs/decisions/0013-phone-and-ipad-view.md`).
- The app goes online only to download exchange rates, and only once you turn that on in Settings
  (`docs/decisions/0016-exchange-rates-off-by-default.md`).
