import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def test_only_the_guarded_keychain_calls_security_or_names_app_services() -> None:
    boundary = ROOT / "Sources/LedgerStore/LedgerKeychain.swift"
    direct = re.compile(
        r"\bSecItem(?:Add|CopyMatching|Update|Delete)\b"
        r"|com\.praxstack\.ledger-atlas\.receipt-integrity\.v1"
        r"|com\.praxstack\.ledgeratlas\.app-lock\.v1"
    )
    for folder in ("Sources", "tests"):
        for path in (ROOT / folder).rglob("*"):
            if path == boundary or path.suffix not in {".swift", ".m", ".mm", ".c", ".h"}:
                continue
            assert not direct.search(path.read_text()), f"Use LedgerKeychain in {path.name}"
