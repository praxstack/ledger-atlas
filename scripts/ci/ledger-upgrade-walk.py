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
import shutil
import struct
import subprocess
import sys
import time
import zipfile
from pathlib import Path
from xml.etree import ElementTree

APP = "LedgerAtlas"
HOME = Path.home()
CONTAINER = HOME / "Library/Containers/com.praxstack.ledgeratlas/Data"
LEDGERS = CONTAINER / "Library/Application Support/Ledger Atlas/Ledgers"
OUT = Path(os.environ.get("OUT_DIR", "dist/upgrade-walk"))
SAMPLE = "Sample Household"
BACKUP = "ledger-atlas-backup"

# Lists or presses what is in the app's windows. Properties are read for all children of an element
# at once, because each read is a message to the app.
TREE_JS = r"""
function run(argv) {
  const mode = argv[0], wanted = argv[1] || "";
  const app = Application("System Events").processes.byName("LedgerAtlas");
  const found = [];
  const many = (kids, name) => { try { return kids[name]() } catch (e) { return [] } };
  function walk(parent, depth) {
    if (depth > 40) return false;
    const kids = parent.uiElements;
    const roles = many(kids, "role");
    if (!roles.length) return false;
    const names = many(kids, "name"), labels = many(kids, "description"), values = many(kids, "value");
    for (let i = 0; i < roles.length; i++) {
      const texts = [names[i], labels[i], values[i]].filter(t => typeof t === "string" && t.length);
      if (mode === "press" && ["AXButton", "AXTextField"].includes(roles[i])
          && texts.some(t => t.replace("…", "").trim() === wanted)) {
        if (roles[i] === "AXButton") kids[i].actions.byName("AXPress").perform();
        else kids[i].focused = true;
        found.push("pressed " + wanted);
        return true;
      }
      if (texts.length) found.push(roles[i] + "\t" + texts.join(" | ").replace(/\n/g, " "));
      if (!["AXStaticText", "AXButton", "AXImage", "AXMenuButton"].includes(roles[i])
          && walk(kids[i], depth + 1)) return true;
    }
    return false;
  }
  const windows = app.windows;
  for (let i = 0; i < windows.length; i++) {
    found.push("AXWindow\t" + (windows[i].name() || "") + " " + (windows[i].subrole() || ""));
    if (walk(windows[i], 0)) break;
  }
  return found.join("\n");
}
"""


class Failed(Exception):
    pass


def say(text):
    print(f"walk: {text}", flush=True)


def osascript(*lines, js=None, args=(), seconds=60):
    command = ["osascript"]
    if js:
        command += ["-l", "JavaScript", "-e", js, *args]
    else:
        for line in lines:
            command += ["-e", line]
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=seconds, check=False)
    except subprocess.TimeoutExpired:
        return None
    if done.returncode:
        return None
    return done.stdout.strip()


def texts():
    return osascript(js=TREE_JS, args=["list"]) or ""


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
    """Presses a button by its name. A press that opens a question may not return until it closes, so
    the caller checks what came of it."""
    end = time.time() + seconds
    while time.time() < end:
        answer = osascript(js=TREE_JS, args=["press", label], seconds=20)
        if answer is None or f"pressed {label}" in answer:
            say(f"pressed {label}" + (" (no answer yet)" if answer is None else ""))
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


def save_into(folder, name):
    """In a macOS save window: the folder, then Save. Returns the file once it is complete."""
    keys('keystroke "g" using {command down, shift down}')
    keys(f'keystroke "{folder}"')
    keys("key code 36")
    keys("key code 36")
    path, size = folder / name, -1
    for _ in range(120):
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
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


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


def export(name):
    """What the open ledger holds, through the app's own spreadsheet export."""
    go("Backup & Restore")
    press("Export spreadsheet")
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


def save_backup(name):
    go("Backup & Restore")
    press("Save 1:1 backup")
    wait_for("Continue")
    press("Continue")
    time.sleep(2)
    path = save_into(folder(name), f"{BACKUP}.sqlite")
    wait_for("Backup saved", seconds=60)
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
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)
    same("the upgraded ledger", before, export("after"))
    leave()
    recovery = Path(f"{own}.v10-recovery")
    check("the recovery copy is the ledger as it was", digest(recovery) == own_was)
    launch(new)
    time.sleep(5)
    check("no second question", "Upgrade Ledger" not in texts())
    same("the reopened ledger", before, export("reopened"))
    leave()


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
    leave()
    launch(new)
    wait_for("Upgrade Ledger")
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)

    go("Backup & Restore")
    press("Restore backup")
    time.sleep(2)
    choose_file(backup)
    wait_for("Replace open ledger")
    press("Replace open ledger")
    screen = wait_for("needs an upgrade")
    picture("question-for-a-restored-backup")
    check(
        "the question names the restored backup", f"“{BACKUP} restored” needs an upgrade" in screen
    )
    press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=120)
    same("the restored backup", before, export("restored"))

    press("Import portable package")
    time.sleep(2)
    choose_file(package)
    wait_for("Replace open ledger")
    press("Replace open ledger")
    wait_for("Portable package imported", seconds=120)
    time.sleep(2)
    same("the imported package", before, export("package-export"))
    picture("imported-package")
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


def scenario_stops(old, new):
    """A ledger the size of a real one: a full disk, then the app stopped during its upgrade."""
    source = folder("phone") / "MM(walk).mmbak"
    made = subprocess.run(
        ["python3", "scripts/ci/make-synthetic-backup.py", str(source), "7500"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.split()[-1]
    launch(old)
    press("Choose Money Manager backup to import")
    time.sleep(2)
    choose_file(source)
    wait_for("Approve import", seconds=900)
    picture("import-review")
    press("Approve import")
    wait_for("Approve import", gone=True, seconds=900)
    end = time.time() + 900
    while not ledger_files() and time.time() < end:
        time.sleep(1)
    time.sleep(5)
    before = export("before")
    check(f"all {made} entries were imported", len(before["Transactions"]) - 1 == int(made))
    leave()
    own = LEDGERS / ledger_files()[0]
    own_was, size = digest(own), own.stat().st_size

    launch(new)
    wait_for("Upgrade Ledger")
    filler = fill_disk(leaving=size * 2)
    try:
        press("Upgrade Ledger")
        screen = wait_for("Ledger unavailable", seconds=300)
        picture("too-little-space")
        say(
            "with too little space the app says: "
            + " / ".join(
                line.split("\t")[1]
                for line in screen.splitlines()
                if line.startswith("AXStaticText")
            )[:700]
        )
        check("it names the missing space", "space" in screen)
        check("a full disk leaves the ledger as it was", digest(own) == own_was)
    finally:
        filler.unlink()
    leave()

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
        time.sleep(3)
        if "Upgrade Ledger" not in texts():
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
    time.sleep(5)
    if "Upgrade Ledger" in texts():
        press("Upgrade Ledger")
    wait_for("Upgrade Ledger", "Opening", "Upgrading", gone=True, seconds=600)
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
        ["osascript", "-l", "JavaScript", "-e", TREE_JS, "press", "Upgrade Ledger"],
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
        + ", ".join(f"{p.name} {p.stat().st_size}" for p in sorted(LEDGERS.iterdir()))
    )
    return halfway


def fill_disk(leaving):
    """Takes the disk's free space but `leaving` bytes, without writing them (F_PREALLOCATE)."""
    path = HOME / "upgrade-walk/filler"
    with open(path, "wb") as file:
        for _ in range(50):
            free = shutil.disk_usage(HOME).free
            take = min(free - leaving, 20 << 30)
            if take < 1 << 20:
                break
            # fstore_t: F_ALLOCATEALL, F_PEOFPOSMODE, offset, length, bytes allocated.
            store = struct.pack("@Iiqqq", 4, 3, 0, take, 0)
            fcntl.fcntl(file.fileno(), 42, store)
    say(f"free space is now {shutil.disk_usage(HOME).free} bytes")
    return path


def go_settings():
    keys('keystroke "," using {command down}')


SCENARIOS = {
    "copy": scenario_copy,
    "direct": scenario_direct,
    "files": scenario_files,
    "lock": scenario_lock,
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
    try:
        SCENARIOS[name](app_from(old, "old version"), app_from(new, "test build"))
    except Failed as problem:
        picture("stopped-here")
        say(f"FAILED: {problem}")
        sys.exit(1)
    finally:
        subprocess.run(["pkill", "-x", APP], check=False)
        if LEDGERS.exists():
            for file in sorted(LEDGERS.iterdir()):
                say(f"{file.stat().st_size:>10} {file.name}")
    say(f"{name}: passed")


if __name__ == "__main__":
    main()
