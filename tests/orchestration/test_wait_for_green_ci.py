"""The release gate (scripts/ci/wait-for-green-ci.sh), run against a stand-in for the gh command."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SHA = "a" * 40
PASSED = {"conclusion": "success", "runner_id": 7}
SKIPPED = {"conclusion": "skipped", "runner_id": None}
# What GitHub reports for a job it dropped after waiting for a free Mac.
DROPPED = {"conclusion": "cancelled", "runner_id": 0}
FAILED = {"conclusion": "failure", "runner_id": 8}
STOPPED = {"conclusion": "cancelled", "runner_id": 9}

FAKE_GH = """#!/usr/bin/env bash
# gh api URL --jq FILTER
case "$2" in
  */jobs*) file=jobs.json ;;
  *) file=runs.json ;;
esac
jq -r "$4" "$FAKE_GH_DIR/$file"
"""

pytestmark = pytest.mark.skipif(shutil.which("jq") is None, reason="needs jq")


def gate(tmp_path: Path, conclusion: str, jobs: list[dict]) -> subprocess.CompletedProcess[str]:
    gh = tmp_path / "gh"
    gh.write_text(FAKE_GH, encoding="utf-8")
    gh.chmod(0o755)
    run = {"id": 1, "event": "push", "status": "completed", "conclusion": conclusion}
    (tmp_path / "runs.json").write_text(json.dumps({"workflow_runs": [run]}), encoding="utf-8")
    (tmp_path / "jobs.json").write_text(json.dumps({"jobs": jobs}), encoding="utf-8")
    env = os.environ | {
        "PATH": f"{tmp_path}{os.pathsep}{os.environ['PATH']}",
        "FAKE_GH_DIR": str(tmp_path),
        "GITHUB_REPOSITORY": "example/app",
    }
    # No minutes to wait: a run that is waited for ends in the time-out, which names itself.
    return subprocess.run(
        [ROOT / "scripts/ci/wait-for-green-ci.sh", SHA, "0"],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )


def test_a_green_run_lets_the_release_out(tmp_path: Path) -> None:
    result = gate(tmp_path, "success", [PASSED])
    assert result.returncode == 0, result.stderr
    assert "passed on" in result.stdout


def test_a_run_that_only_lacked_a_mac_is_waited_for(tmp_path: Path) -> None:
    result = gate(tmp_path, "cancelled", [PASSED, SKIPPED, DROPPED, DROPPED])
    assert result.returncode == 1
    assert "no free Mac for CI run 1" in result.stdout
    assert "did not finish" in result.stdout


@pytest.mark.parametrize("jobs", [[FAILED], [DROPPED, FAILED], [STOPPED], [PASSED]])
def test_any_other_failure_stops_the_release(tmp_path: Path, jobs: list[dict]) -> None:
    result = gate(tmp_path, "failure", jobs)
    assert result.returncode == 1
    assert "CI did not pass" in result.stdout
