"""Lets a COPY of a ledger open without the app's receipt key: the copy's import receipts are signed
again with a new random key. The real key is never needed or read. Prints no value.

usage: testkey.py sign COPY KEYS-FOLDER
"""

import hashlib
import hmac
import os
import secrets
import sqlite3
import sys

what, copy, folder = sys.argv[1:]
assert what == "sign"
db = sqlite3.connect(copy, isolation_level=None)
anchors = "ledger_receipt_trust_anchor"
rows = db.execute(
    f"select a.idempotency_key, a.algorithm, r.reconciliation_hash from {anchors} a"
    " join import_receipt r on r.idempotency_key=a.idempotency_key"
).fetchall()
count = db.execute("select count(*) from import_receipt").fetchone()[0]
if not (rows and len(rows) == count and all(row[1] == "hmac-sha256" for row in rows)):
    sys.exit("the receipts are not as expected")
key = secrets.token_bytes(32)
first = db.execute("select idempotency_key from import_receipt order by rowid limit 1").fetchone()[
    0
]
account = hashlib.sha256(f"ledger-atlas/receipt-key/v3\n{first}".encode()).hexdigest()
file = os.open(os.path.join(folder, account + ".key"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(file, key)
os.close(file)
db.execute("begin immediate")
for name, _, receipt in rows:
    text = f"ledger-atlas/receipt-trust/v2\n{name}\n{receipt}".encode()
    signature = hmac.new(key, text, "sha256").hexdigest()
    done = db.execute(
        f"update {anchors} set signature=? where idempotency_key=?", (signature, name)
    )
    if done.rowcount != 1:
        sys.exit("a signature could not be written")
db.execute("commit")
db.close()
print("receipts", len(rows), "signed with a test key")
