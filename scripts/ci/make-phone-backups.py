#!/usr/bin/env python3
"""Write two made-up Money Manager backups of one phone: an earlier one and a newer one.

For the android and iphone walks of scripts/ci/ledger-upgrade-walk.py. Between the two backups the
phone added two entries, changed one amount and deleted two entries: one that nothing else touched,
and one of the category "Old snacks", which the walk merges into "Snacks" before the update.

usage: make-phone-backups.py android|iphone EARLIER NEWER
"""

import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ENTRIES = 60

# Three entries in "Old snacks", a category of its own beside "Snacks".
EARLIER = """
UPDATE ZCATEGORY SET pUid = '0', STATUS = 0, NAME = 'Old snacks' WHERE uid = 'ex-13';
UPDATE ZCATEGORY SET pUid = '0', STATUS = 0, NAME = 'Snacks' WHERE uid = 'ex-14';
UPDATE INOUTCOME SET ZCONTENT = 'plain ' || AID;
UPDATE INOUTCOME SET ctgUid = 'ex-15' WHERE ctgUid = 'ex-13';
CREATE TEMP TABLE picked AS SELECT uid, row_number() OVER (ORDER BY AID) AS n
  FROM INOUTCOME WHERE DO_TYPE = '1' LIMIT 5;
UPDATE INOUTCOME SET ctgUid = 'ex-13', ZCONTENT = 'merged ' || (SELECT n FROM picked p WHERE p.uid = INOUTCOME.uid)
  WHERE uid IN (SELECT uid FROM picked WHERE n <= 3);
UPDATE INOUTCOME SET ZCONTENT = 'to be changed' WHERE uid = (SELECT uid FROM picked WHERE n = 4);
UPDATE INOUTCOME SET ZCONTENT = 'to be deleted' WHERE uid = (SELECT uid FROM picked WHERE n = 5);
"""

# The new entries come after every other one, as on a real phone.
NEWER = "".join(
    f"""
INSERT INTO INOUTCOME (uid, assetUid, ctgUid, DO_TYPE, ZCONTENT, ZMONEY, IN_ZMONEY, AMOUNT_ACCOUNT,
    ZDATE, WDATE, ZDATA, CARDDIVIDMONTH, currencyUid, UTIME, IS_DEL)
  SELECT '{uid}', 'acct-1', '{category}', '1', '{note}', '{amount}', '{amount}', {amount},
    CAST(latest AS TEXT), date(latest / 1000 + 19800, 'unixepoch'), '', '0', 'cur-inr', latest, 0
  FROM (SELECT max(CAST(ZDATE AS INTEGER)) + 86400000 AS latest FROM INOUTCOME);
"""
    for uid, category, note, amount in (
        ("tx-later-1", "ex-13", "later in old snacks", "11.50"),
        ("tx-later-2", "ex-1", "later elsewhere", "12.50"),
    )
)
NEWER += """
UPDATE INOUTCOME SET ZMONEY = '77.25', IN_ZMONEY = '77.25', AMOUNT_ACCOUNT = 77.25
  WHERE ZCONTENT = 'to be changed';
DELETE FROM INOUTCOME WHERE ZCONTENT IN ('to be deleted', 'merged 1');
"""


def change(path: Path, sql: str) -> None:
    db = sqlite3.connect(path)
    db.executescript(sql)
    db.close()


def as_iphone(android: Path, out: Path) -> None:
    """The same entries in the iPhone's tables, moved by the SQL that the Swift tests use."""
    support = ROOT / "tests/MMImportTests/Support/SyntheticIPhoneBackup.swift"
    move = re.search(r'let move = """\n(.*?)\n\s*"""', support.read_text(), re.DOTALL).group(1)
    ddl = (ROOT / "docs/compatibility/money-manager-ios.schema.sql").read_text()
    change(out, f"{ddl}\nATTACH '{android}' AS android;\n{move}\n")


def main() -> None:
    phone, earlier, newer = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    with tempfile.TemporaryDirectory() as folder:
        for out, changes in ((earlier, EARLIER), (newer, EARLIER + NEWER)):
            android = Path(folder) / out.name
            subprocess.run(
                [
                    sys.executable,
                    ROOT / "scripts/ci/make-synthetic-backup.py",
                    android,
                    str(ENTRIES),
                ],
                check=True,
                stdout=subprocess.DEVNULL,
            )
            change(android, changes)
            out.unlink(missing_ok=True)
            if phone == "iphone":
                as_iphone(android, out)
            else:
                shutil.copyfile(android, out)


if __name__ == "__main__":
    main()
