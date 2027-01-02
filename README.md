# Ledger Atlas

Ledger Atlas is a local-first personal-finance app for macOS. It imports
Money Manager (Realbyte) backups from an Android phone or an iPhone losslessly into a canonical
ledger: every row is mapped, kept with its source, or blocks the import. Data stays on your
Mac, inside the app's sandbox.

**Installing the Mac app:** see [docs/INSTALL.md](docs/INSTALL.md) (download, first launch,
where your ledgers live, backups and updates).

## Development

```sh
./scripts/bootstrap.sh
./scripts/verify.sh --full
swift run mmctl
```

`swift test` uses an in-memory Keychain for receipt keys and the app lock.
File storage tests use temporary folders. Leave `LEDGER_ATLAS_TEST_KEYCHAIN`
unset on a personal Mac. Only the two Keychain integration tests and the
[CI probe](.github/workflows/keychain-probe.yml) need it.
See the [runbook](docs/orchestration/RUNBOOK.md#verify) for optimized tests.

`mmctl` offers redacted `inspect`, `coverage`, `stage`, `reconcile` and
`certify` commands. See
[docs/compatibility/money-manager-v19-import-certificate.md](docs/compatibility/money-manager-v19-import-certificate.md)
for what a certificate proves.

The Next.js web demo that used to live in `app/` and `lib/` was removed (#199).
Its last version is commit `0ea0ba4` on `main`.

## Cloud development and DMG builds

CI runs the Python checks on every pull request, and the Swift checks on
pull requests that touch Swift, Xcode, or scripts. The `Mac app (DMG)` workflow
builds an installable DMG on GitHub's macOS runners. On a Linux cloud machine,
`./scripts/cloud-dev.sh` builds and tests everything but the Mac app itself. See
[docs/development/cloud-and-dmg.md](docs/development/cloud-and-dmg.md).

## Agent skills

Agent skills are installed locally under `.agents/skills/` by `./scripts/install-skills.sh` (sources pinned in `skills-lock.json`) and are not committed, because many carry their own third-party licences (#185). Spec Kit workflows live in `.cursor/skills/`. See [docs/agent-skills-setup.md](docs/agent-skills-setup.md) for the pipeline and install/update instructions.

## Cloud Agent environment

Repository-managed environment configuration lives in `.cursor/environment.json`. The install script at `.cursor/scripts/install.sh` sets up the Python tooling and installs the agent skills after checkout.

Native development also follows `AGENTS.md`, `CONTEXT.md`, `SPEC.md`, and
`docs/orchestration/RUNBOOK.md`. Real financial evidence stays in the separate
read-only research repository described by `EVIDENCE.md`.

## License

GPL-3.0-only. See [LICENSE](LICENSE). Anyone who distributes a modified version must also release its source under GPL-3.0. The app icon is the Icon Composer document
`Assets/AppIcon.icon`; `Assets/Brand` holds the mark and flat versions. Brand guidelines: `docs/brand/BRAND.md`.

---

Made with ♥️ by Prax · [GitHub](https://github.com/praxstack) · [X](https://x.com/0xPraxLannister) · [LinkedIn](https://www.linkedin.com/in/prakharshekhar/) · [Website](https://prax-portfolio-one.vercel.app/) · [Report a problem](https://github.com/praxstack/ledger-atlas/issues/new)
