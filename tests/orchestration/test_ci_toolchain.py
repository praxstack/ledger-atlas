from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]


def test_every_checkout_pins_its_xcode_and_swift() -> None:
    xcode = (ROOT / ".xcode-version").read_text(encoding="utf-8").strip()
    swift = (ROOT / ".swift-version").read_text(encoding="utf-8").strip()
    assert re.fullmatch(r"\d+\.\d+(\.\d+)?", xcode)
    assert re.fullmatch(r"\d+\.\d+(\.\d+)?", swift)


@pytest.mark.skipif(sys.platform == "darwin", reason="would switch this Mac's Xcode")
def test_a_missing_pinned_xcode_fails_instead_of_picking_another() -> None:
    env = {key: value for key, value in os.environ.items() if key != "XCODE_VERSION"}
    result = subprocess.run(
        [ROOT / "scripts/ci/select-xcode.sh"],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )
    pinned = (ROOT / ".xcode-version").read_text(encoding="utf-8").strip()
    assert result.returncode == 1
    assert f"/Applications/Xcode_{pinned}.app" in result.stdout


def test_the_app_and_widget_use_the_packages_swift_language_mode() -> None:
    tools = (ROOT / "Package.swift").read_text(encoding="utf-8").splitlines()[0]
    major = re.search(r"swift-tools-version: (\d+)", tools).group(1)
    project = (ROOT / "LedgerAtlas.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
    assert set(re.findall(r"SWIFT_VERSION = ([\d.]+);", project)) == {f"{major}.0"}


def test_main_and_release_runs_are_never_cancelled() -> None:
    for name in ("ci.yml", "mac-app.yml"):
        text = (ROOT / ".github/workflows" / name).read_text(encoding="utf-8")
        cancel = re.findall(r"cancel-in-progress: (.+)", text)
        assert cancel == ["${{ github.event_name == 'pull_request' }}"], name
