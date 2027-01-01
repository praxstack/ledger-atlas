from __future__ import annotations

import importlib.util
from pathlib import Path

HOOK = Path(__file__).resolve().parents[2] / ".codex/hooks/quality.py"
SPEC = importlib.util.spec_from_file_location("quality_hook", HOOK)
assert SPEC and SPEC.loader
QUALITY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(QUALITY)


def test_quality_hook_protects_evidence_but_allows_normal_commits(monkeypatch) -> None:
    evidence = "/private/evidence"
    monkeypatch.setenv("LEDGER_ATLAS_EVIDENCE_ROOT", evidence)

    assert QUALITY.policy_reason("git commit -m product") is None
    assert (
        QUALITY.policy_reason(f"sqlite3 'file:{evidence}/money.sqlite?mode=ro&immutable=1' .schema")
        is None
    )
    assert QUALITY.policy_reason(f"rm {evidence}/money.sqlite") is not None
    assert QUALITY.policy_reason("rm '/Users/prax/Downloads/money_android.sqlite'") is not None
    assert QUALITY.policy_reason("git reset --hard HEAD~1") is not None


def test_quality_hook_protects_evidence_wherever_it_is(monkeypatch) -> None:
    monkeypatch.delenv("LEDGER_ATLAS_EVIDENCE_ROOT", raising=False)
    research = "money-manager-reverse-engineering"

    roots = ("/Users/prax/Developer/", "/home/user/", "../", "~/", "")
    for root in (f"{parent}{research}" for parent in roots):
        assert QUALITY.policy_reason(f"rm {root}/reference/a.zip") is not None
        assert QUALITY.policy_reason(f"sqlite3 {root}/a.sqlite .schema") is not None
        assert QUALITY.policy_reason(f"sqlite3 'file:{root}/a.sqlite?mode=rw' .schema") is not None
        assert QUALITY.policy_reason(f"cat {root}/README.md") is None
    assert QUALITY.policy_reason("rm '/mnt/data/Money Manager_26-08-2026.xlsx'") is not None
    for command in (
        f"rm '/home/user/Cloud Work/{research}/reference/a.zip'",
        f"cp -t/Users/prax/Developer/{research}/x y",
        f"rsync a host:/Users/prax/Developer/{research}/a",
        f"rm -rf {research}",
        f"rm $HOME/Developer/{research}/a",
    ):
        assert QUALITY.policy_reason(command) is not None
    assert QUALITY.policy_reason(f"gh api repos/praxstack/{research} > repo.json") is None
    url = f"https://github.com/praxstack/{research}"
    assert QUALITY.policy_reason(f"curl {url} > page.html") is None
