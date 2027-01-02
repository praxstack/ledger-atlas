# Ledger Atlas

Local-first personal-finance app for macOS (Swift, SwiftUI) that imports Money Manager backups losslessly. See `README.md` for development setup and `docs/INSTALL.md` for the app.

Cloud (Linux) sessions: `./scripts/cloud-dev.sh` installs Swift, builds, and runs the core tests; the Mac app itself builds on GitHub's Macs. Nothing may depend on a personal Mac. See `docs/development/cloud-and-dmg.md`.

## Agent skills

### Issue tracker

GitHub Issues on `github.com/praxstack/ledger-atlas` (via `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five-role vocabulary (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout (`CONTEXT.md` at repo root, ADRs in `docs/decisions/`). See `docs/agents/domain.md`.

### Praxstack skills-and-personas

45 custom skills from [praxstack/skills-and-personas](https://github.com/praxstack/skills-and-personas). Install/refresh: `./scripts/install-praxstack-skills.sh`. See `docs/agents/praxstack-personas.md` and `docs/agents/high-end-operator.md`.

### Cloud environment skills

Cloud sessions get their skills and CLIs from `scripts/cloud-skill-setup.sh` (paste into the environment's Setup script). Report: `~/.claude/skill-setup/report.md`. See `docs/agents/cloud-skill-setup.md` and the `cloud-env-setup` skill.

### Skill routing

| When | Invoke |
| --- | --- |
| New product idea | `/office-hours` |
| Cross-functional delivery | `/constellation-team` |
| Spec / ticket | `/spec` or `/speckit-specify` |
| Implementation plan (no code) | `/writing-plans` |
| Pre-landing review | `/review` |
| Security audit | `/cso` |
| Create PR | `/ship` |
| Architecture depth | `/kingmode` |
| Teaching | `/techtutor` or `/teach-pro-max` |

Full routing: `.cursor/rules/praxstack-skills.mdc`
