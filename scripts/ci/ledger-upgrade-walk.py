#!/usr/bin/env python3
"""Walk a person's steps for trying a new ledger format, in the packaged apps, on made-up ledgers.

The last release and the build under test run one after the other from the same app storage. Every
step is a press in the real window, found by the name VoiceOver reads, so nothing here uses the app's
own test switches. What the ledgers hold is compared through the app's spreadsheet export: every
account, category, tag and entry, with its amounts.

Only for a throwaway CI machine: it makes ledgers in the app's storage and stops the app hard.

usage: ledger-upgrade-walk.py SCENARIO OLD.dmg NEW.dmg
"""

import fcntl
import hashlib
import os
import plistlib
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
import zlib
from pathlib import Path
from xml.etree import ElementTree

APP = "LedgerAtlas"
HOME = Path.home()
CONTAINER = HOME / "Library/Containers/com.praxstack.ledgeratlas/Data"
LEDGERS = CONTAINER / "Library/Application Support/Ledger Atlas/Ledgers"
OUT = Path(os.environ.get("OUT_DIR", "dist/upgrade-walk"))
SAMPLE = "Sample Household"
BACKUP = "ledger-atlas-backup"

# scripts/ci/window-reader.swift, built when the walk starts.
READER = HOME / "upgrade-walk/window-reader"


STARTED = time.monotonic()
LONGEST = 60 * 60  # less than the job's own limit, which would take the log and the pictures along


class Failed(Exception):
    pass


def out_of_time(*_):
    raise Failed(f"not finished after {LONGEST // 60} minutes")


def say(text):
    minutes, seconds = divmod(int(time.monotonic() - STARTED), 60)
    line = f"{minutes:02d}:{seconds:02d} {text}"
    print(f"walk: {line}", flush=True)
    with open(OUT / "log.txt", "a") as log:
        log.write(f"{line}\n")


def say_app_log():
    """Repeats what the app writes to the Mac's log as it comes: why a ledger didn't open, by its
    own name. A Mac with a full disk may keep nothing that could be read later."""
    stream = subprocess.Popen(
        ["log", "stream", "--style", "compact"]
        + ["--predicate", 'subsystem == "com.praxstack.ledgeratlas"'],
        stdout=subprocess.PIPE,
        text=True,
    )

    def repeat():
        for line in stream.stdout:
            if "ledgeratlas:" in line:
                say(f"app log: {line.strip()}")

    threading.Thread(target=repeat, daemon=True).start()


def osascript(*lines):
    command = ["osascript"]
    for line in lines:
        command += ["-e", line]
    try:
        subprocess.run(command, capture_output=True, timeout=60, check=False)
    except subprocess.TimeoutExpired:
        say(f"no answer to: {lines[-2] if len(lines) > 1 else lines[0]}")


def reader(*args):
    """What the app's windows say. Nothing while the app is too busy to answer."""
    try:
        return subprocess.run(
            [str(READER), APP, *args], capture_output=True, text=True, timeout=120, check=False
        ).stdout
    except subprocess.TimeoutExpired:
        say("the app doesn't answer")
        return ""


def texts():
    return reader("list")


def picture(name):
    picture.count = getattr(picture, "count", 0) + 1
    path = OUT / f"{picture.count:02d}-{name}"
    subprocess.run(["screencapture", "-x", f"{path}.png"], check=False)
    path.with_suffix(".txt").write_text(texts())


def wait_for(*wanted, seconds=60, gone=False):
    """Waits until one of the texts is in a window, or until none of them is. Returns the screen."""
    end = time.time() + seconds
    screen = ""
    while time.time() < end:
        screen = texts()
        if screen and any(text in screen for text in wanted) != gone:
            return screen
        time.sleep(0.5)
    raise Failed(f"{'still' if gone else 'never'} on screen after {seconds}s: {wanted}\n{screen}")


def press(label, seconds=30):
    """Presses a button by its name. The caller checks what came of it."""
    label = label.replace("…", "")  # as the reader answers
    end = time.time() + seconds
    while time.time() < end:
        answer = reader("press", label)
        if f"pressed {label}" in answer:
            # -25204 is usual: no answer came before the question it opened was closed.
            say(answer.strip().removesuffix(" 0"))
            time.sleep(1)
            return
        time.sleep(0.5)
    raise Failed(f"no button called {label}\n{texts()}")


def keys(line):
    osascript(
        'tell application "System Events"',
        f'set frontmost of (first process whose name is "{APP}") to true',
        "delay 0.4",
        line,
        "end tell",
    )
    time.sleep(1.5)


def go(screen):
    osascript(
        'tell application "System Events" to tell process "LedgerAtlas"',
        "set frontmost to true",
        f'click menu item "{screen}" of menu "Go" of menu bar 1',
        "end tell",
    )
    time.sleep(1.5)


def choose_file(path):
    """In a macOS open window: Go to Folder, the file's path, then Open."""
    keys('keystroke "g" using {command down, shift down}')
    keys(f'keystroke "{path}"')
    keys("key code 36")
    keys("key code 36")


def save_into(folder, name, seconds=120):
    """In a macOS save window: the folder, then Save. Returns the file once it is complete."""
    keys('keystroke "g" using {command down, shift down}')
    keys(f'keystroke "{folder}"')
    keys("key code 36")
    keys("key code 36")
    path, size = folder / name, -1
    for _ in range(seconds):
        if path.exists() and path.stat().st_size == size > 0:
            return path
        size = path.stat().st_size if path.exists() else -1
        time.sleep(1)
    picture("nothing-saved")
    raise Failed(f"{path} was not saved. The folder holds {[p.name for p in folder.iterdir()]}")


def running():
    return subprocess.run(["pgrep", "-x", APP], capture_output=True, check=False).returncode == 0


def launch(app):
    say(f"open {app}")
    subprocess.run(["open", str(app)], check=True)
    wait_for("AXWindow", seconds=60)


def leave():
    keys('keystroke "q" using {command down}')
    for _ in range(60):
        if not running():
            return
        time.sleep(0.5)
    picture("did-not-quit")
    raise Failed("the app did not quit")


def folder(name):
    path = HOME / "upgrade-walk" / name
    path.mkdir(parents=True, exist_ok=True)
    return path


def digest(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def ledger_files():
    return sorted(p.name for p in LEDGERS.iterdir() if p.suffix == ".sqlite")


def workbook(path):
    """Every sheet but About, as rows of texts."""
    main = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
    with zipfile.ZipFile(path) as file:
        shared = []
        if "xl/sharedStrings.xml" in file.namelist():
            for item in ElementTree.fromstring(file.read("xl/sharedStrings.xml")):
                shared.append("".join(t.text or "" for t in item.iter(f"{main}t")))
        titles = [
            s.get("name")
            for s in ElementTree.fromstring(file.read("xl/workbook.xml")).iter(f"{main}sheet")
        ]
        sheets = {}
        for number, title in enumerate(titles, 1):
            rows = []
            for row in ElementTree.fromstring(file.read(f"xl/worksheets/sheet{number}.xml")).iter(
                f"{main}row"
            ):
                cells = []
                for cell in row.iter(f"{main}c"):
                    text = "".join(
                        t.text or "" for t in cell.iter() if t.tag in (f"{main}t", f"{main}v")
                    )
                    if cell.get("t") == "s":
                        text = shared[int(text)]
                    cells.append((cell.get("r"), text))
                rows.append(cells)
            sheets[title] = rows
    sheets.pop("About", None)
    return sheets


def other_way_to_export(name):
    """After a restore that stays on this screen, macOS answers -25202 (no such control) for its
    buttons, so VoiceOver's press does nothing. The mouse has to work, and so has coming back."""
    say("the press did nothing, now with the mouse")
    click("Save 1:1 backup")
    time.sleep(2)
    picture(f"{name}-with-the-mouse")
    check("a click works where the press did nothing", "Continue" in texts())
    press("Cancel")
    go("Overview")
    go("Backup & Restore")
    press("Export spreadsheet")


def export(name):
    """What the open ledger holds, through the app's own spreadsheet export."""
    go("Backup & Restore")
    # Behind the button a large ledger may still be opening.
    press("Export spreadsheet", seconds=300)
    time.sleep(5)
    if "Continue" not in texts():
        other_way_to_export(name)
    wait_for("Continue")
    press("Continue")
    time.sleep(2)
    path = save_into(folder(name), "ledger-atlas.xlsx")
    book = workbook(path)
    entries = len(book["Transactions"]) - 1
    if entries < 1 or len(book["Effects"]) - 1 < entries:
        raise Failed(f"{path} has {entries} entries and {len(book['Effects']) - 1} amounts")
    say(f"{name}: " + ", ".join(f"{len(rows) - 1} {title.lower()}" for title, rows in book.items()))
    return book


def same(what, first, second):
    if first != second:
        for title in sorted(set(first) | set(second)):
            if first.get(title) != second.get(title):
                say(f"differs: {title}")
        raise Failed(f"{what}: not the same")
    say(f"{what}: the same")


def check(what, passed):
    if not passed:
        picture("failed-check")
        raise Failed(what)
    say(f"ok: {what}")


def make_sample(old):
    """The made-up household of the first screen, as a person would try it, in the last release."""
    launch(old)
    wait_for("Try sample data")
    press("Try sample data")
    wait_for("Try sample data", gone=True)
    return LEDGERS / f"{SAMPLE}.sqlite"


def save_backup(name, seconds=60):
    go("Backup & Restore")
    press("Save 1:1 backup")
    wait_for("Continue")
    press("Continue")
    time.sleep(2)
    path = save_into(folder(name), f"{BACKUP}.sqlite", seconds=max(seconds, 120))
    wait_for("Backup saved", seconds=seconds)
    return path


def open_ledger_page():
    """Open Ledger on the page that says no ledger is open."""
    wait_for("Ledger unavailable")
    press("Open Ledger")
    time.sleep(2)


def scenario_copy(old, new):
    """docs/releases/v1.5.0-test.1.md, "Try it on a copy", as written. Then the way back."""
    own = make_sample(old)
    before = export("before")
    picture("old-app-backup-screen")
    backup = save_backup("backup")
    leave()
    own_was, backup_was = digest(own), digest(backup)

    launch(new)
    screen = wait_for("Upgrade Ledger")
    picture("question-at-start")
    check("the first question names the ledger used last", f"“{SAMPLE}” needs an upgrade" in screen)
    press("Not Now")
    wait_for("Ledger unavailable")
    picture("after-not-now")
    check("Not Now leaves the ledger as it was", digest(own) == own_was)

    open_ledger_page()
    choose_file(backup)
    screen = wait_for("Upgrade Ledger")
    picture("question-for-the-copy")
    check("the second question names the backup", f"“{BACKUP}” needs an upgrade" in screen)
    press("Not Now")
    wait_for("Upgrade Ledger", gone=True)
    time.sleep(2)
    check("Not Now removes the app's copy", ledger_files() == [own.name])
    check("the backup file is unchanged", digest(backup) == backup_was)

    open_ledger_page()
    choose_file(backup)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    wait_for("Ledger unavailable", "Upgrading", gone=True, seconds=120)
    same("the upgraded copy", before, export("after"))
    picture("upgraded-copy")
    leave()
    copy = LEDGERS / f"{BACKUP}.sqlite"
    recovery = LEDGERS / f"{BACKUP}.sqlite.v10-recovery"
    check("the upgraded copy and its recovery copy are there", copy.exists() and recovery.exists())
    check("the own ledger is untouched", digest(own) == own_was)
    check("the backup file is still unchanged", digest(backup) == backup_was)

    launch(new)
    time.sleep(5)
    check("no second question", "Upgrade Ledger" not in texts())
    same("the reopened copy", before, export("reopened"))
    leave()
    copy_was = digest(copy)

    launch(old)
    screen = wait_for("Ledger unavailable")
    picture("old-app-refuses-the-copy")
    say(
        "the old app says: "
        + " / ".join(
            line.split("\t")[1] for line in screen.splitlines() if line.startswith("AXStaticText")
        )[:900]
    )
    check("the old app leaves the upgraded copy alone", digest(copy) == copy_was)
    press(f"Open {SAMPLE}")
    wait_for("Ledger unavailable", gone=True)
    same("the own ledger in the old app", before, export("back"))
    picture("back-on-the-own-ledger")
    leave()

    # docs/INSTALL.md: the recovery copy, renamed, opens in the earlier version.
    kept = folder("recovery") / "Kept copy.sqlite"
    shutil.copyfile(recovery, kept)
    launch(old)
    wait_for("Overview")
    keys('keystroke "o" using {command down}')
    choose_file(kept)
    for _ in range(60):
        if "Kept copy.sqlite" in ledger_files():
            break
        time.sleep(0.5)
    time.sleep(3)
    same("the recovery copy in the old app", before, export("recovery-export"))
    picture("recovery-copy-in-the-old-app")
    leave()


def scenario_direct(old, new):
    """The own ledger, last saved by the earlier version and upgraded at the first start."""
    own = make_sample(old)
    before = export("before")
    leave()
    own_was = digest(own)
    launch(new)
    wait_for("Upgrade Ledger")
    picture("question-at-start")
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)
    picture("upgraded")
    same("the upgraded ledger", before, export("after"))
    leave()
    recovery = Path(f"{own}.v10-recovery")
    check("the recovery copy is the ledger as it was", digest(recovery) == own_was)
    launch(new)
    time.sleep(5)
    check("no second question", "Upgrade Ledger" not in texts())
    same("the reopened ledger", before, export("reopened"))
    leave()


def restored(before, name, saying=None):
    """The restored copy is open, without another question, and holds what was backed up."""
    wait_for("Replace open ledger", "Copying", "Opening", "Upgrading", gone=True, seconds=120)
    if saying:
        wait_for(saying)
        picture(name)
    check("no second question", "Upgrade Ledger" not in texts())
    same("the backup", before, export(name))


def scenario_files_exfat(backup, before):
    """The same backup on an exFAT disk, where macOS shows other file permissions."""
    image = folder("exfat") / "walk.dmg"
    disk = Path("/Volumes/WALKDISK")
    subprocess.run(
        ["hdiutil", "create", "-size", "200m", "-fs", "ExFAT", "-volname", disk.name, str(image)],
        check=True,
    )
    subprocess.run(["hdiutil", "attach", str(image)], check=True)
    try:
        on_disk = disk / "Disk backup.sqlite"
        shutil.copyfile(backup, on_disk)
        mode, was = on_disk.stat().st_mode & 0o777, digest(on_disk)
        say(f"permissions on the exFAT disk: {mode:o}")
        go("Backup & Restore")
        press("Restore backup")
        time.sleep(2)
        choose_file(on_disk)
        wait_for("Replace open ledger")
        picture("restoring-from-an-exfat-disk")
        press("Replace open ledger")
        restored(before, "restored-from-exfat", saying="Backup restored as a new ledger")
        check("its copy is there", "Disk backup restored.sqlite" in ledger_files())
        check("the file on the disk is unchanged", digest(on_disk) == was)
    finally:
        subprocess.run(["hdiutil", "detach", str(disk), "-force"], check=False)
    go("Backup & Restore")


def scenario_files(old, new):
    """A 1:1 backup and a portable package from the earlier version, brought into the new one."""
    make_sample(old)
    before = export("before")
    backup = save_backup("backup")
    press("Export portable package")
    wait_for("Continue")
    press("Continue")
    time.sleep(2)
    package = save_into(folder("package"), "ledger-atlas.ledgerpackage")
    backup_was = digest(backup)
    leave()
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)

    go("Backup & Restore")
    press("Restore backup")
    time.sleep(2)
    choose_file(backup)
    screen = wait_for("saved by a different version", "Replace open ledger")
    picture("restoring-an-older-backup")
    if "Replace open ledger" in screen:
        check("the one question says a copy is upgraded", "A copy of it is upgraded" in screen)
        press("Replace open ledger")
        restored(before, "restored", saying="Backup restored as a new ledger")
        check("the restored copy has its own name", f"{BACKUP} restored.sqlite" in ledger_files())
        check("the backup file is unchanged", digest(backup) == backup_was)
        scenario_files_exfat(backup, before)
    else:
        # v1.5.0-test.1 can't restore an older backup (#346), but says what can.
        check("Restore points to Open Ledger", "Choose Open Ledger and pick it" in screen)
        press("Open another ledger")
        time.sleep(2)
        choose_file(backup)
        screen = wait_for("needs an upgrade")
        picture("question-for-the-backup")
        check("the question names the backup", f"“{BACKUP}” needs an upgrade" in screen)
        press("Upgrade Ledger")
        restored(before, "restored")
        check("the backup file is unchanged", digest(backup) == backup_was)

    press("Import portable package")
    time.sleep(2)
    choose_file(package)
    wait_for("Replace open ledger")
    press("Replace open ledger")
    # The app opens the imported ledger on Overview. Its message about it isn't shown there.
    wait_for("Portable package imported as a new ledger", "Net worth", seconds=120)
    time.sleep(2)
    check("the package became a ledger of its own", f"{package.stem}.sqlite" in ledger_files())
    same("the imported package", before, export("package-export"))
    picture("imported-package")
    leave()


def scenario_restore(old, new):
    """Whether VoiceOver's press reaches the Backup & Restore buttons straight after a restore
    (#356), in both versions. Says what it found; only a button that is dead to the mouse fails."""
    make_sample(old)
    for app, version in ((None, "old version"), (new, "test build")):
        if app:
            launch(app)
            wait_for("Upgrade Ledger")
            press("Upgrade Ledger")
            wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)
        backup = save_backup(version)
        press("Restore backup")
        time.sleep(2)
        choose_file(backup)
        wait_for("Replace open ledger")
        press("Replace open ledger")
        wait_for("Replace open ledger", "Copying", "Opening", gone=True, seconds=120)
        wait_for("Backup restored")
        time.sleep(3)
        press("Save 1:1 backup")
        time.sleep(5)
        works = "Continue" in texts()
        say(f"{version}: a press straight after a restore {'works' if works else 'does nothing'}")
        picture(version.replace(" ", "-"))
        if not works:
            click("Save 1:1 backup")
            time.sleep(2)
            check(f"{version}: the mouse works", "Continue" in texts())
        press("Cancel")
        leave()


def scenario_lock(old, new):
    """An app lock set in the earlier version still opens in the new one, which then upgrades."""
    code = "walk-" + os.urandom(4).hex()  # made up for this run, never printed
    make_sample(old)
    before = export("before")
    go_settings()
    press("Set passcode")
    time.sleep(1)
    keys(f'keystroke "{code}"')
    keys("key code 48")
    keys(f'keystroke "{code}"')
    keys("key code 36")
    wait_for("App lock is on")
    leave()

    launch(new)
    screen = wait_for("Ledger Atlas is locked")
    check("nothing is asked while locked", "Upgrade Ledger" not in screen)
    picture("locked")
    keys(f'keystroke "{code}"')
    keys("key code 36")
    wait_for("Upgrade Ledger")
    picture("question-after-unlocking")
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)
    same("the ledger behind the lock", before, export("after"))
    leave()


def make_large(old, rows=7500):
    """A ledger the size of a real one, from a made-up phone. Returns it and what it holds."""
    source = folder("phone") / "MM(walk).mmbak"
    made = subprocess.run(
        ["python3", "scripts/ci/make-synthetic-backup.py", str(source), str(rows)],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.split()[-1]
    # The made-up phone is in India. In another zone the app rightly refuses the backup.
    subprocess.run(["sudo", "-n", "systemsetup", "-settimezone", "Asia/Calcutta"], check=True)
    launch(old)
    press("Choose Money Manager backup to import")
    time.sleep(2)
    choose_file(source)
    screen = wait_for("Approve import", "nothing was imported", seconds=1500)
    check("the backup was read", "Approve import" in screen)
    picture("import-review")
    press("Approve import")
    wait_for("Approve import", gone=True, seconds=1500)
    end = time.time() + 1500
    while not ledger_files() and time.time() < end:
        time.sleep(1)
    time.sleep(5)
    before = export("before")
    check(f"all {made} entries were imported", len(before["Transactions"]) - 1 == int(made))
    leave()
    return LEDGERS / ledger_files()[0], before


def file_sizes(folder):
    """What lies in the folder now. The app may remove a file while this looks."""
    sizes = {}
    for name in sorted(os.listdir(folder)):
        try:
            sizes[name] = os.stat(folder / name).st_size
        except FileNotFoundError:
            continue
    return sizes


def scenario_space(old, new):
    """A large ledger and too little free space for its upgrade. Then there is enough again."""
    make_own_disk()
    own, before = make_large(old)
    own_was, size = digest(own), own.stat().st_size
    move_to_own_disk()
    check("the ledger came along", digest(own) == own_was)
    # The upgrade asks for four times the ledger's size. With less it is refused at once. Then it
    # starts with room to spare, and the disk fills up part way: while the upgraded copy is
    # written, and once the recovery copy is there, so that one has to go again.
    upgraded_copy = (
        "the upgraded copy is being written",
        lambda: any(
            p.stat().st_size > 1 << 20
            for p in (CONTAINER / "tmp").glob("ledger-atlas-migration-*/migration.sqlite")
        ),
    )
    recovery_copy = "the recovery copy is there", Path(f"{own}.v10-recovery").exists
    tries = [(30, None), (60, upgraded_copy), (60, recovery_copy)]
    for number, (tenths, moment) in enumerate(tries, start=1):
        screen = refusal_with_little_space(new, size * tenths // 10, moment, size * 15 // 100)
        picture(f"too-little-space-{number}")
        check("it names the missing space", "enough free space" in screen)
        check("the ledger is as it was", digest(own) == own_was)
        left = {name: size for name, size in file_sizes(LEDGERS).items() if size > 1 << 20}
        check(f"no other copy is left behind ({left})", list(left) == [own.name])
        scratch = [p.name for p in (CONTAINER / "tmp").glob("ledger-atlas-migration-*")]
        check(f"nor in the temporary folder ({scratch})", not scratch)
        leave()
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    wait_for("Net worth", seconds=900)
    same("the ledger, upgraded with enough space", before, export("after"))
    leave()


def refusal_with_little_space(new, leaving, moment, later):
    """What the app says when it can't upgrade. With a moment, only `later` bytes are left from
    then on."""
    launch(new)
    wait_for("Upgrade Ledger")
    fillers = [fill_disk(leaving)]
    try:
        # Not waited for: the press may return only when the question closes.
        pressing = subprocess.Popen(
            [str(READER), APP, "press", "Upgrade Ledger"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        end, looked = time.time() + 25 * 60, time.time()
        if moment:
            name, reached = moment
            while not reached():
                if time.time() > end:
                    raise Failed(f"not seen: {name}\n{texts()}")
                time.sleep(0.02)
            say(name)
            fillers.append(fill_disk(later))
        while "Ledger unavailable" not in (screen := texts()):
            say(
                f"{shutil.disk_usage(CONTAINER).free} bytes free; "
                + ", ".join(f"{name[-24:]} {size}" for name, size in file_sizes(LEDGERS).items())
                + f"; temporary: {scratch_sizes()}"
            )
            if time.time() > looked + 60:
                looked = time.time()
                what_it_does()
            if "Net worth" in screen or time.time() > end:
                raise Failed(f"the app did not refuse\n{screen}")
            time.sleep(5)
        pressing.kill()
        say(f"refused with {shutil.disk_usage(CONTAINER).free} bytes free")
    finally:
        for filler in fillers:
            shutil.rmtree(filler)
    said = [line.split("\t")[1] for line in screen.splitlines() if line.startswith("AXStaticText")]
    say("with too little space the app says: " + " / ".join(said)[:700])
    return screen


def scratch_sizes():
    """Every file in the app's temporary folder, with its size and the space it really takes."""
    sizes = []
    for file in (CONTAINER / "tmp").rglob("*"):
        try:
            about = file.stat()
        except FileNotFoundError:
            continue
        if file.is_file():
            sizes.append(f"{file.name} {about.st_size} ({about.st_blocks * 512})")
    return ", ".join(sizes)


def what_it_does():
    """Starts two records of the app that don't hold up the walk: its stacks, and its file calls
    for a few seconds. On a full disk both tools can take minutes."""
    number = len(list(OUT.glob("state-*.txt"))) + 1
    with open(OUT / f"state-{number:02d}.txt", "w") as file:
        subprocess.run(["ps", "-M", "-x", "-o", "pid,state,time,command"], stdout=file, check=False)
    for name, command in {
        "stacks": ["sample", APP, "3"],
        "files": ["fs_usage", "-w", "-t", "4", "-f", "filesys", APP],
    }.items():
        with open(OUT / f"{name}-{number:02d}.txt", "w") as file:
            subprocess.Popen(["sudo", "-n", *command], stdout=file, stderr=subprocess.STDOUT)
    say(f"record {number} of what the app is doing was started")


def time_writes(what):
    """How fast this disk takes a plain file in SQLite's small pieces, without the app."""
    file = CONTAINER / "speed"
    page, pages = os.urandom(4096), 0
    started, slowest = time.monotonic(), 0.0
    with open(file, "wb", buffering=0) as out:
        try:
            while pages < 50_000 and time.monotonic() - started < 120:
                before = time.monotonic()
                out.write(page)
                slowest = max(slowest, time.monotonic() - before)
                pages += 1
        except OSError as error:
            say(f"{what}: {error}")
        written = time.monotonic() - started
        try:
            os.fsync(out.fileno())
        except OSError as error:
            say(f"{what}, when synced: {error}")
    synced = time.monotonic() - started
    file.unlink()
    say(
        f"{what}: {pages * 4096} bytes in {written:.1f} s, the slowest piece {slowest:.2f} s, "
        f"synced after {synced:.1f} s"
    )


def journal_watch():
    """Notes every rollback journal beside an upgraded copy, until the answer's event is set."""
    seen, stop = set(), threading.Event()

    def look():
        while not stop.wait(0.02):
            seen.update(
                (CONTAINER / "tmp").glob("ledger-atlas-migration-*/migration.sqlite-journal")
            )

    threading.Thread(target=look, daemon=True).start()
    return seen, stop


def scenario_crawl(old, new):
    """Not a check but a measurement: why the app needs minutes to say that the disk filled up part
    way (run 53253060921). Then the app is quit in the middle of that, and the ledger opened again."""
    make_own_disk()
    own, before = make_large(old)
    own_was, size = digest(own), own.stat().st_size
    move_to_own_disk()
    time_writes("a roomy disk")
    filler = fill_disk(size * 15 // 100)
    time_writes("a nearly full disk")
    shutil.rmtree(filler)

    def copies():
        found = (CONTAINER / "tmp").glob("ledger-atlas-migration-*/migration.sqlite")
        return {p for p in found if p.stat().st_size > 1 << 20}

    asked = False
    journals, stop = journal_watch()
    for quits in (False, True):
        launch(new)
        wait_for("Upgrade Ledger")
        fillers, older = [fill_disk(size * 6)], copies()
        pressing = subprocess.Popen([str(READER), APP, "press", "Upgrade Ledger"])
        end = time.time() + 300
        while not copies() - older:
            if time.time() > end:
                raise Failed(f"no upgraded copy was started\n{texts()}")
            time.sleep(0.02)
        say("the upgraded copy is being written")
        fillers.append(fill_disk(size * 15 // 100))
        started = looked = time.time()
        what_it_does()
        while running() and time.time() < started + (5 if quits else 20 * 60):
            say(f"{shutil.disk_usage(CONTAINER).free} bytes free; {scratch_sizes()}")
            if time.time() > looked + 90:
                looked = time.time()
                what_it_does()
            if "Ledger unavailable" in texts():
                say(f"refused {time.time() - started:.0f} s after the disk was full")
                break
            time.sleep(5)
        picture("quitting" if quits else "end-of-the-wait")
        pressing.kill()
        keys('keystroke "q" using {command down}')
        # Builds with #360 ask first when an upgrade is under way. Earlier ones only wait.
        end, question = time.time() + 60, False
        while running() and time.time() < end:
            if not question and "Stop and Quit" in texts():
                question = True
                picture("stop-and-quit")
                press("Stop and Quit")
            time.sleep(0.5)
        say(f"the app {'is still running after' if running() else 'quit within'} a minute")
        if question:
            asked = True
            check("Stop and Quit ends the app", not running())
            left = [p.name for p in (CONTAINER / "tmp").glob("ledger-atlas-migration-*")]
            check(f"no half-made copy is left: {left}", not left)
        subprocess.run(["pkill", "-KILL", "-x", APP], check=False)
        for filler in fillers:
            shutil.rmtree(filler)
        check("the ledger is as it was", digest(own) == own_was)
        say(", ".join(f"{name} {size}" for name, size in file_sizes(LEDGERS).items()))
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    started = time.time()
    while "Net worth" not in texts() and time.time() < started + 900:
        say(f"{shutil.disk_usage(CONTAINER).free} bytes free; {scratch_sizes()}")
        time.sleep(5)
    say(f"with enough space the upgrade took {time.time() - started:.0f} s")
    stop.set()
    say(f"the quit question was {'' if asked else 'not '}shown; {len(journals)} journals were seen")
    if asked:
        check("no upgraded copy had a rollback journal", not journals)
    same("the ledger, after being quit half way", before, export("after"))
    leave()


def scenario_larger(old, new):
    """A ledger of about 1.5 GB: how long its upgrade takes, and that every entry stays."""
    own, before = make_large(old, rows=13_000)
    say(f"the ledger has {own.stat().st_size} bytes")
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    started = time.time()
    wait_for("Net worth", seconds=1500)
    say(f"the upgrade took {time.time() - started:.0f} s")
    picture("upgraded")
    same("the larger ledger, upgraded", before, export("after"))
    leave()
    launch(new)
    started = time.time()
    check("no second question", "Upgrade Ledger" not in wait_for("Net worth", seconds=600))
    say(f"opening it again took {time.time() - started:.0f} s")
    leave()


def scenario_copytest(old, new):
    """Rehearses scripts/upgrade-copy-test on a made-up ledger: the test that a real ledger gets on
    its own Mac, without the app."""
    own, _ = make_large(old)
    tools = Path("scripts/upgrade-copy-test")
    programs = []
    for commit in (os.environ["OLD_COMMIT"], os.environ["NEW_COMMIT"]):
        programs.append(HOME / f"upgrade-walk/copytest-{commit[:8]}")
        subprocess.run(["bash", tools / "build.sh", commit, programs[-1]], check=True)
    for more in ([], ["--spoil"]):
        done = subprocess.run(
            ["/usr/bin/python3", "-I", tools / "run.py", own, *programs]
            + [HOME / "upgrade-walk/copytest", *more],
            capture_output=True,
            text=True,
            check=False,
        )
        say(done.stdout + done.stderr)
        if more:
            found = "DIFFERENT entries" in done.stdout and "['effects']" in done.stdout
            check("a changed amount is found", found and done.returncode == 1)
        else:
            check("the test of a copy says all is the same", done.returncode == 0)


REFUSED = ("could not be opened", "was not opened")  # the second since v1.5.1


def marks(path, when):
    """What macOS keeps about a file besides its bytes: id, size, both times to the nanosecond,
    links, mode and the names of its extended attributes."""
    numbers = subprocess.run(
        ["stat", "-f", "%i %z %Fm %Fc %l %Sp", path], capture_output=True, text=True, check=True
    ).stdout.strip()
    names = subprocess.run(["xattr", path], capture_output=True, text=True, check=False).stdout
    say(f"{when}: {numbers} {names.split()}")
    return numbers, names


def wait_for_open(ledger, seconds=900):
    """Until the app holds this ledger and no other. 1.2.2 says so on no screen."""
    end = time.time() + seconds
    held = set()
    while time.time() < end:
        files = subprocess.run(
            ["lsof", "-c", APP, "-Fn"], capture_output=True, text=True, check=False
        ).stdout.splitlines()
        held = {Path(f[1:]).name for f in files if f.startswith("n") and f.endswith(".sqlite")}
        if held == {ledger.name}:
            return
        time.sleep(1)
    raise Failed(f"{ledger.name} is not open. The app holds {held}")


def first_open(app, ledger, version, *ready):
    """Opens the ledger with another build for the first time and says what that did to the file.
    A refused open is tried once more, as a person would, and fails the walk at its end."""
    subprocess.run(["xattr", "-l", app], check=False)
    was = marks(ledger, f"before {version}")
    launch(app)
    started = time.time()
    screen = wait_for(*ready, *REFUSED, seconds=900)
    say(f"{version} answered after {time.time() - started:.0f} s")
    picture(f"first-open-{version}")
    now = marks(ledger, f"after the first open in {version}")
    say(f"the file was {'left as it was' if was == now else 'touched'}")
    if not any(text in screen for text in REFUSED):
        if "Upgrade Ledger" not in ready:
            wait_for_open(ledger)
        return True
    say(f"REFUSED by {version}, the reason is in the app log above. Trying once more")
    press(f"Open {ledger.stem}")
    wait_for(*ready, seconds=900)
    marks(ledger, f"after the second open in {version}")
    return False


def scenario_older(old, new, rows=300):
    """A ledger made by a restore in 1.2.2, opened by 1.4.0 after the update, then upgraded."""
    between = app_from(next(Path("dist/between").glob("*.dmg")), "release between")
    subprocess.run(["sw_vers"], check=False)
    subprocess.run(["csrutil", "status"], check=False)
    _, before = make_large(old, rows=rows)
    launch(old)
    wait_for("Net worth", seconds=900)
    backup = save_backup("backup", seconds=900)
    press("Restore backup")
    time.sleep(2)
    choose_file(backup)
    wait_for("Replace open ledger", seconds=900)
    press("Replace open ledger")
    ledger = LEDGERS / f"{BACKUP} restored.sqlite"
    wait_for_open(ledger)
    same("the restored ledger", before, export("restored"))
    leave()

    opened = first_open(between, ledger, "1.4.0", "Net worth")
    same("the ledger in 1.4.0", before, export("in-1.4.0"))
    leave()

    asked = first_open(new, ledger, "1.5.0", "Upgrade Ledger")
    press("Upgrade Ledger")
    started = time.time()
    screen = wait_for("Net worth", *REFUSED, seconds=1500)
    say(f"the upgrade took {time.time() - started:.0f} s")
    picture("upgraded")
    marks(ledger, "after the upgrade")
    check("the upgrade was not refused", not any(text in screen for text in REFUSED))
    same("the upgraded ledger", before, export("upgraded"))
    leave()
    check("1.4.0 opens the ledger at the first try", opened)
    check("1.5.0 opens the ledger at the first try", asked)


def scenario_older_large(old, new):
    """The same with a ledger of about 1.5 GB."""
    scenario_older(old, new, rows=13_000)


def scenario_stops(old, new):
    """A large ledger, and the app stopped hard at three moments of its upgrade."""
    own, before = make_large(old)
    own_was = digest(own)
    recovery, state = Path(f"{own}.v10-recovery"), Path(f"{own}.upgrade-state")
    moments = {
        "while the upgraded copy is written": lambda: any(
            p.stat().st_size > 1 << 20
            for p in (CONTAINER / "tmp").glob("ledger-atlas-migration-*/migration.sqlite")
        ),
        "once the recovery copy appears": recovery.exists,
        "just before the swap": state.exists,
    }
    halfway = 0
    for moment, reached in moments.items():
        launch(new)
        if "Upgrade Ledger" not in wait_for("Upgrade Ledger", "Net worth", seconds=300):
            say("an earlier stop came after the swap, so nothing is left to upgrade")
            leave()
            break
        halfway += stop_when(moment, reached, own, own_was)
    check(f"{halfway} stops came in the middle of an upgrade", halfway > 0)
    if recovery.exists():
        kept = folder("recovery") / "Kept copy.sqlite"
        shutil.copyfile(recovery, kept)
        # Any copy that has its final name must be whole.
        check("the recovery copy is the ledger as it was", digest(kept) == own_was)
    launch(new)
    if "Upgrade Ledger" in wait_for("Upgrade Ledger", "Net worth", seconds=300):
        press("Upgrade Ledger")
        wait_for("Net worth", seconds=900)
    picture("finished-after-the-stops")
    same("the ledger after the stops", before, export("after"))
    leave()


def stop_when(moment, reached, own, own_was):
    """Presses Upgrade Ledger and kills the app at that moment. True when that was halfway: the app
    was still running, work had begun, and the ledger is still the old one."""
    if reached():
        say(f"{moment}: already so from an earlier stop, so not tried")
        press("Not Now")
        leave()
        return False
    # Not waited for: the press may return only when the question closes.
    pressing = subprocess.Popen(
        [str(READER), APP, "press", "Upgrade Ledger"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    end, inode = time.time() + 300, own.stat().st_ino
    begun = False
    while time.time() < end and own.stat().st_ino == inode:
        begun = reached()
        if begun:
            break
        time.sleep(0.02)
    was_running = running()
    subprocess.run(["pkill", "-KILL", "-x", APP], check=False)
    pressing.kill()
    time.sleep(1)
    halfway = begun and was_running and digest(own) == own_was
    say(
        f"stopped {moment}: {'halfway' if halfway else 'not halfway'}; "
        f"{shutil.disk_usage(HOME).free} bytes free; "
        + ", ".join(f"{p.name} {p.stat().st_size}" for p in sorted(LEDGERS.iterdir()))
    )
    return halfway


STORAGE = 10 << 30  # about twelve times the large ledger


def as_root(*command):
    done = subprocess.run(["sudo", "-n", *command], capture_output=True, text=True, check=False)
    if done.returncode:
        raise Failed(f"{' '.join(map(str, command))}\n{done.stdout}\n{done.stderr}")
    return done.stdout


def mount_storage(place):
    as_root("diskutil", "mount", "nobrowse", "-mountPoint", place, "Storage")


def make_own_disk():
    """A volume with a size limit, for the app's storage. That one can be filled: with its main
    disk full, GitHub's Mac refuses writes it has room for, and goes away with the log (runs
    53238749409 and 53245922187). It is a volume of the Mac's own disk and not a disk image, where
    each scattered read took 5 ms and the upgrade that takes three minutes wasn't done after 15
    (run 53257968139)."""
    say(f"the Mac has {shutil.disk_usage(HOME).free} bytes free")
    about = as_root("diskutil", "info", "-plist", "/System/Volumes/Data")
    disk = plistlib.loads(about.encode())["APFSContainerReference"]
    new = ["diskutil", "apfs", "addVolume", disk, "APFS", "Storage", "-nomount"]
    as_root(*new, "-quota", f"{STORAGE}b")
    place = folder("storage")
    mount_storage(place)
    as_root("diskutil", "enableOwnership", place)
    free = shutil.disk_usage(place).free
    check(f"the volume's limit counts ({free} bytes free)", free < STORAGE)


def move_to_own_disk():
    """Moves the app's storage there, and the volume to where the storage was."""
    place = folder("storage")
    as_root("ditto", CONTAINER, place)
    as_root("diskutil", "unmount", place)
    CONTAINER.rename(HOME / "upgrade-walk/storage-before")
    CONTAINER.mkdir(mode=0o700)
    mount_storage(CONTAINER)
    as_root("chown", f"{os.getuid()}:{os.getgid()}", CONTAINER)
    as_root("chmod", "700", CONTAINER)
    check("the app's storage is on a volume of its own", os.path.ismount(CONTAINER))
    say(f"it has {shutil.disk_usage(CONTAINER).free} bytes free")


def fill_disk(leaving):
    """Takes the small disk's free space but `leaving` bytes, without writing them (F_PREALLOCATE). The
    space macOS calls free isn't always there in one piece, so it asks for less when refused."""
    filler = Path(tempfile.mkdtemp(prefix="filler-", dir=CONTAINER))
    try:
        take = 16 << 30
        for number in range(400):
            free = shutil.disk_usage(CONTAINER).free
            take = min(take, free - leaving)
            if take < 32 << 20:
                break
            with open(filler / str(number), "wb") as file:
                # fstore_t: F_ALLOCATEALL, F_PEOFPOSMODE, offset, length, bytes allocated.
                store = struct.pack("@Iiqqq", 4, 3, 0, take, 0)
                try:
                    fcntl.fcntl(file.fileno(), 42, store)
                    file.truncate(take)
                except OSError:
                    take //= 2
            time.sleep(0.3)  # until macOS counts it
        say(f"free space is now {shutil.disk_usage(CONTAINER).free} bytes")
    except BaseException:
        shutil.rmtree(filler)  # the caller doesn't know it yet
        raise
    return filler


def go_settings():
    keys('keystroke "," using {command down}')


def use(*args):
    """One control of the window, through the reader. The caller checks what came of it."""
    wanted = {"focus": "focused ", "choose": "chose ", "click": "clicked "}[args[0]]
    answer = ""
    for _ in range(20):
        answer = reader(*args)
        if answer.startswith(wanted):
            say(answer.strip())
            time.sleep(1)
            return
        time.sleep(0.5)
    raise Failed(f"could not {' '.join(args)}: {answer or 'nothing by that name'}\n{texts()}")


def fill(field, text):
    """Types into a field as a person does, over what is in it."""
    use("focus", field)
    keys('keystroke "a" using {command down}')
    keys(f'keystroke "{text}"')


def choose(name, item):
    use("choose", name, item)


def click(text):
    use("click", text)


def menu(title, item):
    osascript(
        'tell application "System Events" to tell process "LedgerAtlas"',
        "set frontmost to true",
        f'click menu item "{item}" of menu "{title}" of menu bar 1',
        "end tell",
    )
    time.sleep(1.5)


def edit_mode(subject):
    """The ledger is read-only until Edit is pressed. The button is gone once it was."""
    buttons = [line.split("\t", 1)[-1] for line in texts().splitlines() if "AXButton" in line]
    offered = {name for line in buttons for name in line.split(" | ")}
    for name in (f"Edit {subject}", "Edit"):
        if name in offered:
            press(name)
            return


def upgrade(new):
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)


def records(book, sheet):
    """The rows of a sheet by column name. An empty cell isn't in the file."""

    def column(place):
        return place.rstrip("0123456789")

    names = {column(place): text for place, text in book[sheet][0]}
    return [{names[column(place)]: text for place, text in row} for row in book[sheet][1:]]


def entry(book, note):
    """The open entry with that note in an export, or None."""
    for row in records(book, "Transactions"):
        if row.get("note") == note and row.get("lifecycle") == "active":
            return row
    return None


def category_id(book, name):
    return next(row["id"] for row in records(book, "Categories") if row["name"] == name)


# What the made-up household gets in the earlier version, besides what it starts with.
PHOTO_ROW = "PNG image"
FIGURES = ("Overview", "Accounts", "Budgets", "Transfers", "Receipts", "Transactions")
LINKED = "a receipt linked to its entry"


def figures():
    """Every amount and receipt on the screens that show them: balances, net worth, budgets, splits."""
    found = {}
    for screen in FIGURES:
        go(screen)
        time.sleep(2)
        picture(f"figures-{screen.lower()}")
        found[screen] = {
            part.strip()
            for line in texts().splitlines()
            for part in line.split("\t", 1)[-1].split(" | ")
            if re.search(r"[₹$]\s?[\d,]+", part)
        }
        # Versions name the entry in their own words, so only that there is a link is kept.
        if screen == "Receipts" and "Linked to " in texts():
            found[screen].add(LINKED)
        say(f"{screen}: {len(found[screen])} texts with an amount")
    return found


def same_figures(what, before, after):
    """Every amount that was there still is. A newer screen may say more."""
    lost = {name: sorted(before[name] - after[name]) for name in before}
    for name, texts_lost in lost.items():
        for text in texts_lost:
            say(f"{what}: {name} no longer says {text}")
    check(f"{what}: every figure is still there", not any(lost.values()))


def photo(path):
    """A small made-up picture, 32 by 32 points of one colour."""

    def chunk(kind, body):
        return (
            struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
        )

    rows = b"".join(b"\0" + bytes((40, 120, 110)) * 32 for _ in range(32))
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", 32, 32, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows))
        + chunk(b"IEND", b"")
    )
    return path


def add_receipt(path):
    go("Receipts")
    edit_mode("receipts")
    press("Add receipt")
    time.sleep(2)
    choose_file(path)
    wait_for("Receipt added to the ledger")


def add_entry(amount, note, category):
    press("New income or expense")
    wait_for("New transaction")
    fill("Amount", amount)
    choose("Category", category)
    fill("Note (optional)", note)
    press("Save")
    wait_for("Saved. Enter the next one.")
    press("Done")
    wait_for("New transaction", gone=True)


def scenario_details(old, new):
    """An expense with a receipt and a refund, a split, a transfer and a budget, all made in the
    earlier version. Then the recovery copy is deleted."""
    make_sample(old)
    go("Transactions")
    press("Edit")
    wait_for("New split purchase")
    picture("editing")
    add_entry("1234.50", "Walk purchase", "Transport")
    click("Walk purchase")
    wait_for("for the selected transaction | 1234.50")
    picture("the-entry")
    choose("Actions for the selected transaction", "Refund")
    wait_for("Save Refund")
    fill("Amount", "200")
    fill("Note (optional)", "Walk refund")
    picture("refund-form")
    press("Save Refund")
    wait_for("Save Refund", gone=True)
    wait_for("+₹200.00")

    press("New split purchase")
    wait_for("Save split purchase")
    choose("Account", "Everyday Bank (INR)")
    fill("Total (optional)", "900")
    fill("Purchase note (optional)", "Walk split")
    choose("Category of line 1", "Food › Groceries")
    fill("Amount of line 1", "600")
    choose("Category of line 2", "Transport")
    fill("Amount of line 2", "300")
    picture("split-form")
    press("Save split purchase")
    wait_for("Save split purchase", gone=True)

    go("Transfers")
    edit_mode("transfers")
    press("New transfer")
    wait_for("Transfer amount sent")
    choose("From account", "Everyday Bank (INR)")
    choose("To account", "Cash (INR)")
    fill("Transfer amount sent", "750")
    picture("transfer-form")
    press("Save")
    wait_for("Transfer amount sent", gone=True)

    go("Budgets")
    edit_mode("budgets")
    press("New budget")
    wait_for("Roll unused amount forward")
    choose("Category", "Transport")
    fill("Name (optional)", "Walk budget")
    fill("Limit", "4000")
    picture("budget-form")
    press("Create")
    wait_for("Walk budget")

    add_receipt(photo(folder("photo") / "receipt.png"))
    # The entries here go by their kind and amount only.
    fill("Search transactions to link", "234.50")
    time.sleep(2)
    picture("linking-the-receipt")
    offered = [
        part for line in texts().splitlines() for part in line.split("\t", 1)[-1].split(" | ")
    ]
    button = next((part for part in offered if re.match(r"Link to .*1,?234\.50", part)), None)
    check("the purchase can be linked", button is not None)
    press(button)
    press("Save link")
    wait_for("Receipt linked")

    before = export("before")
    for note in ("Walk purchase", "Walk refund"):
        check(f"{note} is recorded", entry(before, note) is not None)
    shown = figures()
    check("the split is on screen", any("Walk split" in text for text in shown["Transactions"]))
    check("the budget is on screen", any("Walk budget" in text for text in shown["Budgets"]))
    check("the receipt is linked", LINKED in shown["Receipts"])
    leave()

    upgrade(new)
    same("the upgraded ledger", before, export("after"))
    same_figures("after the upgrade", shown, figures())
    go("Transactions")
    click("Walk split")
    if "Show Inspector" in texts():  # Closed in a narrow window.
        press("Show Inspector")
    wait_for("2 parts")
    picture("the-split-after-the-upgrade")
    leave()

    launch(new)
    time.sleep(5)
    go("Backup & Restore")
    press("Delete recovery copy")
    wait_for("Move to Trash")
    picture("deleting-the-recovery-copy")
    press("Move to Trash")
    wait_for("The recovery copy is in the Trash")
    check("the recovery copy is gone", not list(LEDGERS.glob("*.v10-recovery")))
    leave()
    launch(new)
    time.sleep(5)
    check("no second question", "Upgrade Ledger" not in texts())
    same("the ledger without its recovery copy", before, export("without-recovery-copy"))
    same_figures("without the recovery copy", shown, figures())
    leave()


def phone_ledger(old, phone):
    """A ledger imported in the earlier version. Returns it and the phone's newer backup."""
    earlier, newer = (folder("phone") / f"{name}.mmbak" for name in ("earlier", "newer"))
    subprocess.run(
        ["python3", "scripts/ci/make-phone-backups.py", phone, str(earlier), str(newer)], check=True
    )
    subprocess.run(["sudo", "-n", "systemsetup", "-settimezone", "Asia/Calcutta"], check=True)
    launch(old)
    press("Choose Money Manager backup to import")
    time.sleep(2)
    choose_file(earlier)
    screen = wait_for("Approve import", "nothing was imported", seconds=300)
    check("the backup was read", "Approve import" in screen)
    press("Approve import")
    wait_for("Continue to Overview", seconds=300)
    picture("imported")
    press("Continue to Overview")
    wait_for("Net worth", seconds=120)
    time.sleep(3)
    return LEDGERS / ledger_files()[0], newer


def scenario_phone(old, new, phone):
    """A category merge of the earlier version, taken back after the upgrade. Then an update from
    the phone, where one of the merged entries was deleted, a backup, its restore, a receipt."""
    own, newer = phone_ledger(old, phone)
    go("Categories")
    edit_mode("categories")
    choose("Actions for Old snacks", "Merge into")
    wait_for("Merge category")
    choose("Into", "Snacks")
    picture("merging")
    press("Merge category")
    wait_for("Merge category", gone=True)
    add_receipt(photo(folder("photo") / "receipt.png"))
    before = export("before")
    snacks = category_id(before, "Snacks")
    check(
        "the merge moved its three entries",
        all(entry(before, f"merged {n}")["category_id"] == snacks for n in (1, 2, 3)),
    )
    leave()

    upgrade(new)
    same("the upgraded ledger", before, export("after"))
    go("Categories")
    edit_mode("categories")
    press("Open subcategories of Snacks")
    picture("merged-categories")
    choose("Actions for Old snacks", "Restore category")
    time.sleep(2)
    picture("merge-taken-back")
    old_snacks = category_id(before, "Old snacks")

    menu("File", "Import Money Manager Backup…")
    time.sleep(2)
    choose_file(newer)
    wait_for("Update This Ledger")
    press("Update This Ledger")
    wait_for("Update ledger", "was not updated", seconds=300)
    picture("update-review")
    press("Update ledger")
    wait_for("Update ledger", "Updating your ledger", gone=True, seconds=300)
    time.sleep(3)
    picture("updated")
    updated = export("updated")
    later = entry(updated, "later in old snacks")
    check("a later entry stays in the restored category", later["category_id"] == old_snacks)
    check("the other new entry is there", entry(updated, "later elsewhere") is not None)
    check("the entry deleted on the phone is gone", entry(updated, "to be deleted") is None)
    check("the merged entry deleted on the phone is kept", entry(updated, "merged 1") is not None)
    changed = entry(updated, "to be changed")["id"]
    amounts = [r["amount"] for r in records(updated, "Effects") if r["transaction_id"] == changed]
    check(f"the amount changed on the phone came over ({amounts})", amounts == ["77.25"])
    go("To Review")
    screen = texts()
    picture("to-review")
    check("the app asks about the kept entry", "merged 1" in screen)

    backup = save_backup("backup")
    backup_was = digest(backup)
    press("Restore backup")
    time.sleep(2)
    choose_file(backup)
    wait_for("Replace open ledger")
    press("Replace open ledger")
    restored(updated, "restored", saying="Backup restored as a new ledger")
    check("the backup file is unchanged", digest(backup) == backup_was)

    go("Receipts")
    edit_mode("receipts")
    click(PHOTO_ROW)
    press("Remove receipt")
    wait_for("Remove this receipt?", "The file is erased from this ledger")
    picture("removing-the-receipt")
    press("Remove receipt")
    wait_for("Receipt removed and its file erased")
    same("the ledger without the receipt", updated, export("without-receipt"))
    leave()
    launch(new)
    time.sleep(5)
    same("the reopened ledger", updated, export("reopened"))
    leave()
    check("the upgraded ledger is still there", own.exists())


def scenario_android(old, new):
    scenario_phone(old, new, "android")


def scenario_iphone(old, new):
    scenario_phone(old, new, "iphone")


def answer_keychain(password, *done):
    """macOS asks once for each key before another build may read it. Answers it as a person would:
    the password, then Return. Ends when the app shows one of the texts."""
    asked = 0
    end = time.time() + 300
    while time.time() < end:
        if any(text in texts() for text in done):
            return asked
        question = reader("prompt")
        if question.startswith("asked"):
            asked += 1
            say(question.strip())
            picture(f"macos-asks-{asked}")
            osascript(
                'tell application "System Events"',
                f'keystroke "{password}"',
                "delay 0.5",
                "key code 36",
                "end tell",
            )
        time.sleep(3)
    picture("keychain-not-answered")
    raise Failed(f"macOS asked {asked} times and the app did not go on")


def scenario_keychain(old, new):
    """The passcode and the receipt keys in the Mac's keychain, saved there by the earlier version.
    The keychain is a throwaway one with a password made for this run."""
    code = "walk-" + os.urandom(4).hex()
    password = "walk" + os.urandom(6).hex()
    keychain = "upgrade-walk.keychain-db"
    for command in (
        ["create-keychain", "-p", password, keychain],
        ["set-keychain-settings", keychain],
        ["list-keychains", "-d", "user", "-s", keychain],
        ["default-keychain", "-d", "user", "-s", keychain],
        ["unlock-keychain", "-p", password, keychain],
    ):
        subprocess.run(["security", *command], check=True, stdout=subprocess.DEVNULL)
    phone_ledger(old, "android")
    before = export("before")
    go_settings()
    choose("Keep passcode and receipt keys in", "This Mac's Keychain")
    wait_for("Use Keychain")
    press("Use Keychain")
    wait_for("are now in this Mac's Keychain")
    press("Set passcode")
    time.sleep(1)
    keys(f'keystroke "{code}"')
    keys("key code 48")
    keys(f'keystroke "{code}"')
    keys("key code 36")
    wait_for("App lock is on")
    picture("keys-in-the-keychain")
    leave()
    items = subprocess.run(
        ["security", "dump-keychain", keychain], capture_output=True, text=True, check=True
    ).stdout.count("com.praxstack")
    check(f"the throwaway keychain holds the app's keys ({items})", items > 0)

    say(f"open {new}")
    subprocess.run(["open", str(new)], check=True)
    asked = answer_keychain(password, "Ledger Atlas is locked")
    keys(f'keystroke "{code}"')
    keys("key code 36")
    asked += answer_keychain(password, "Upgrade Ledger")
    say(f"macOS asked {asked} times")
    press("Upgrade Ledger")
    answer_keychain(password, "Net worth")
    picture("upgraded")
    same("the ledger whose key is in the keychain", before, export("after"))
    leave()


SCENARIOS = {
    "android": scenario_android,
    "copy": scenario_copy,
    "copytest": scenario_copytest,
    "older": scenario_older,
    "older-large": scenario_older_large,
    "crawl": scenario_crawl,
    "details": scenario_details,
    "direct": scenario_direct,
    "files": scenario_files,
    "iphone": scenario_iphone,
    "keychain": scenario_keychain,
    "restore": scenario_restore,
    "larger": scenario_larger,
    "lock": scenario_lock,
    "space": scenario_space,
    "stops": scenario_stops,
}


def app_from(dmg, name):
    """The app out of its disk image, in a folder of its own."""
    mount = subprocess.run(
        ["mktemp", "-d"], capture_output=True, text=True, check=True
    ).stdout.strip()
    subprocess.run(
        ["hdiutil", "attach", dmg, "-nobrowse", "-readonly", "-mountpoint", mount],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    app = folder(name) / "Ledger Atlas.app"
    subprocess.run(["ditto", f"{mount}/Ledger Atlas.app", str(app)], check=True)
    subprocess.run(["hdiutil", "detach", mount, "-force"], check=False, stdout=subprocess.DEVNULL)
    version = subprocess.run(
        ["defaults", "read", f"{app}/Contents/Info", "CFBundleShortVersionString"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    say(f"{name}: {version}")
    return app


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        sys.exit("ledger-upgrade-walk: only runs on GitHub Actions")
    name, old, new = sys.argv[1:4]
    OUT.mkdir(parents=True, exist_ok=True)
    READER.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["swiftc", "-O", "scripts/ci/window-reader.swift", "-o", READER], check=True)
    signal.signal(signal.SIGALRM, out_of_time)
    signal.alarm(LONGEST)
    say_app_log()
    try:
        SCENARIOS[name](app_from(old, "old version"), app_from(new, "test build"))
    except Failed as problem:
        picture("stopped-here")
        (OUT / "names.txt").write_text(reader("names"))
        say(f"FAILED: {problem}")
        sys.exit(1)
    finally:
        subprocess.run(["pkill", "-x", APP], check=False)
        if LEDGERS.exists():
            for file, size in file_sizes(LEDGERS).items():
                say(f"{size:>10} {file}")
    say(f"{name}: passed")


if __name__ == "__main__":
    main()
