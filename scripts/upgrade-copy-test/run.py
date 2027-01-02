#!/usr/bin/env python3
"""Upgrade a copy of a ledger and compare everything it shows before and after.

The ledger itself is only read. Nothing here opens the app, a window or the Keychain, and it says only
"same" or "different", counts, sizes and times: no name, no note, no amount.

usage: run.py LEDGER OLD-PROGRAM NEW-PROGRAM WORK-FOLDER     (programs made by build.sh; a new folder)
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def digest(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def stop(text):
    sys.exit(f"STOPPED: {text}")


def main():
    source, old, new, work = (Path(a).resolve() for a in sys.argv[1:5])
    os.umask(0o077)
    if any(Path(f"{source}{end}").exists() for end in ("-journal", "-wal", "-shm")):
        if Path(f"{source}-wal").exists() or Path(f"{source}-journal").stat().st_size:
            stop("the ledger is in use, or its last save wasn't finished")
    was, size = digest(source), source.stat().st_size
    free = shutil.disk_usage(work.parent).free
    print(f"the ledger has {size} bytes, and {free} bytes are free")
    if free < size * 7 + (1 << 30):
        stop("too little free space for this test")
    work.mkdir(mode=0o700)
    for name in ("keys", "tmp", "home"):
        (work / name).mkdir()
    # The programs see a home folder of their own, so nothing of the real app can be found or changed.
    surroundings = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(work / "home"),
        "CFFIXED_USER_HOME": str(work / "home"),
        "TMPDIR": f"{work / 'tmp'}/",
        "COPY_TEST_KEYS": str(work / "keys"),
    }

    def run(program, what, ledger, out):
        done = subprocess.run(
            [program, what, ledger, work / out], env=surroundings, capture_output=True, text=True
        )
        print(f"{what} with the {'old' if program == old else 'new'} version:")
        print("  " + done.stdout.strip().replace("\n", "\n  "))
        if done.returncode:
            stop(f"{what} failed ({done.returncode}) {done.stderr.strip()[-300:]}")
        return json.loads((work / out).read_text())

    copy = work / "copy.sqlite"
    shutil.copyfile(source, copy)
    if digest(copy) != was:
        stop("the copy differs from the ledger")
    signed = subprocess.run(
        [sys.executable, "-I", HERE / "testkey.py", "sign", copy, work / "keys"],
        capture_output=True,
        text=True,
    )
    print(signed.stdout.strip())
    if signed.returncode:
        stop(signed.stderr.strip())
    before_bytes = digest(copy)
    bad = 0

    def check(what, passed):
        nonlocal bad
        bad += not passed
        print(f"{'same     ' if passed else 'DIFFERENT'} {what}")

    def compare(title, one, two):
        print(title)
        for part in one:
            if isinstance(one[part], list):
                ordered = [
                    sorted(json.dumps(i, sort_keys=True) for i in x[part]) for x in (one, two)
                ]
                check(f"{part} ({len(one[part])})", ordered[0] == ordered[1])
                if ordered[0] != ordered[1] and isinstance(one[part][0], dict):
                    other = {i["id"]: i for i in two[part]}
                    fields = {
                        k for i in one[part] for k in i if other.get(i["id"], {}).get(k) != i[k]
                    }
                    print(f"          in these fields: {sorted(fields)}, then {len(two[part])}")
            else:
                count = one[part]["count"] if isinstance(one[part], dict) else one[part]
                check(f"{part} ({count})", one[part] == two[part])
        for what, rows in (
            ("balance of every account", "accounts"),
            ("day of every entry", "entries"),
        ):
            key = "balance" if rows == "accounts" else "day"
            check(
                what, {i["id"]: i[key] for i in one[rows]} == {i["id"]: i[key] for i in two[rows]}
            )
        check("spending and income of every month", months(one) == months(two))

    before = run(old, "dump", copy, "before.json")
    check("the copy, after the old version read it", digest(copy) == before_bytes)
    after = run(new, "upgrade", copy, "after.json")
    compare("before the upgrade and after it", before, after)
    compare("after it and opened again", after, run(new, "upgrade", copy, "again.json"))
    recovery = Path(f"{copy}.v10-recovery")
    check("the copy kept from before the upgrade, byte for byte", digest(recovery) == before_bytes)
    back = work / "back.sqlite"
    shutil.copyfile(recovery, back)
    compare("that kept copy in the old version", before, run(old, "dump", back, "back.json"))
    check("the ledger itself", digest(source) == was and source.stat().st_size == size)
    print(f"the upgraded copy has {copy.stat().st_size} bytes")
    print("ALL THE SAME" if not bad else f"{bad} DIFFERENT")
    sys.exit(bad > 0)


def months(ledger):
    """Every amount of each month, as it is written in the ledger."""
    found = {}
    for entry in ledger["entries"]:
        if entry["active"] and entry["kind"] in ("income", "expense"):
            key = entry["kind"] + entry["day"][:7]
            found.setdefault(key, []).append(tuple(entry["effects"][0][2:]))
    return {key: sorted(amounts) for key, amounts in found.items()}


if __name__ == "__main__":
    main()
