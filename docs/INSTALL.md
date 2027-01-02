# Installing Ledger Atlas on your Mac

Ledger Atlas is a free, open-source Mac app. It is not sold through the App Store and is not
notarized by Apple, so macOS asks you to approve it once. These steps take about two minutes.

**You need:** macOS 15 (Sequoia) or later.

## 1. Download

1. Open the [Releases page](https://github.com/praxstack/ledger-atlas/releases) and pick the
   newest release.
2. Download `LedgerAtlas-<version>.dmg` and the matching `.sha256` file.
3. Optional but recommended: check the download is intact. In Terminal, in your Downloads folder:

   ```sh
   shasum -a 256 -c LedgerAtlas-<version>.dmg.sha256
   ```

   It should print `OK`.

## 2. Install

1. Double-click the DMG.
2. Drag **Ledger Atlas** onto the **Applications** shortcut.
3. Eject the DMG.

## 3. Open it the first time

macOS blocks apps that are not notarized the first time you open them.

1. Open **Ledger Atlas** from Applications. macOS says it can't verify the app. Click **Done**.
2. Open **System Settings › Privacy & Security**, scroll to **Security**, and click
   **Open Anyway** next to the Ledger Atlas message. Confirm with your password or Touch ID.
3. Open Ledger Atlas again and click **Open** (or **Open Anyway**).

You only do this once per version. (Right-click › Open no longer skips this on macOS 15.)

## Bring in your Money Manager data

Click **Import** in the toolbar of any screen but Transactions (or **File › Import Money Manager Backup…**, ⇧⌘I). Pick the backup's time zone and choose the `.mmbak` file. It may come from an Android phone or an
iPhone, and a later backup from either one updates the same ledger. The review shows what the new ledger
will hold and every account's balance next to Money Manager's own. Approve it and the ledger opens;
leave it and nothing is kept.

**Open Ledger…** is for Ledger Atlas ledgers. If you pick a Money Manager backup there, the
app offers to import it instead.

### A newer backup from the phone

Import it the same way while the ledger is open and choose **Update This Ledger**. The review shows
what the phone added, changed and removed, and what this Mac keeps, before anything is written. Where
the same entry changed on both, the Mac's version stays and waits in **To Review**. The ledger from
before the update is kept under its own name, listed in **Backup › Ledgers on this Mac**.

### A statement from your bank or card

Choose **File › Import Bank File…**, or **Import bank file…** on the Backup screen, for a CSV, QIF, OFX
or QFX file. You see every entry first, and those the ledger already has are left out until you tick
them. Importing the same file twice adds nothing the second time.

## The widget

The free (ad-hoc signed) build can't share data with its widget: macOS only allows that for apps
signed with a paid developer account. The widget shows "Open Ledger Atlas to continue." and the app works
normally without it.

## Where your ledgers live

Ledgers live **inside the app's own storage**, not in a folder you pick:

```
~/Library/Containers/com.praxstack.ledgeratlas/Data/Library/Application Support/Ledger Atlas/Ledgers/
```

- macOS's App Sandbox only lets the app keep a ledger's journal file in its own storage, so
  this is the one place a ledger can be safely edited.
- **Opening a ledger from somewhere else copies it in.** The original file is left untouched.
- **Importing a Money Manager backup** builds a new ledger here. The backup file itself is only read.
- **Don't move, rename or edit files in that folder by hand.** Use the app's **Backup** screen.
- **Backup › Ledgers on this Mac** lists every ledger kept here with its size. Restoring, merging,
  resetting and importing each keep the ledger from before, so this is where to clear old ones:
  **Move to Trash…** takes a ledger with everything kept beside it, and the folder button shows it
  in Finder. The open ledger can't be moved; open another one first. The same list is on the first
  screen while no ledger is open, where the last ledger you used stays. **File › Manage Ledgers…**
  goes to the list from anywhere.
- **The list says what an older ledger is**, such as "Kept from before an update" or "Made by a
  restore". It reads that from the file's name, so a ledger you named yourself shows such a note only
  if its name looks like one the app gives. **Select Several…** moves more than one to the Trash at once.
- **After an update from the phone** the app offers to move the copies from before earlier updates
  to the Trash. It names each with its size and last change, and does nothing if you cancel. The copy it just made
  stays, and a copy changed after the day in its name is not offered. A change made on that same day
  can't be told apart, so check the names before you agree.
- **The first opening after an update of the app takes longer.** It checks every record again, about
  a minute for a ledger of 1 GB or more. The app says "Opening" until it is done.
- An upgrade keeps a **recovery copy** of the ledger from before it. Once the upgraded ledger
  has opened again without trouble, **Delete recovery copy…** in the same list frees that space.
  The app asks before it upgrades, and earlier versions can't open an upgraded ledger. To go back
  to an earlier version, choose **Show in Finder**, copy the file ending in `.v10-recovery` to
  another folder, rename the copy so that it ends in `.sqlite`, and open it in that version. It
  holds everything up to the upgrade.
- An upgrade needs free space of up to four times the ledger's size, and 64 MB more, for a few
  minutes. If it stops
  halfway, your ledger is unchanged: open it again in the new version and the upgrade starts over. An
  earlier version may refuse that ledger until then, so to go back, use the recovery copy as above.
- Time Machine backs this folder up along with the rest of your home folder.

## Passcode and receipt keys

Ledger Atlas keeps two small secrets: the app-lock passcode (only a salted verifier, never the
passcode itself) and the keys that let the app check its own import receipts.

- By default they are private files that only your Mac account can read, in the same app
  storage (`…/Application Support/Ledger Atlas/Keys` and `…/AppLock`).
- **Settings › Privacy › Keep passcode and receipt keys in** can move them to this Mac's
  Keychain instead. Because the free app is signed differently in every version, macOS then
  asks for your Mac password after each update before Ledger Atlas can read them. Choose
  **Always Allow** each time it asks: two questions in a row for the same key are normal. After
  **Allow**, macOS asks again the next time the app starts.
- Either way they stay on this Mac. They are never inside a ledger or a backup file.
- The app lock hides the open ledger. It does not encrypt ledger files on disk.

## Exchange rates

Ledger Atlas doesn't go online unless you ask it to. If you keep accounts in several currencies,
**Settings › Dates and numbers › Update exchange rates** can be set to **Only when I ask**, **Every
day**, **Every week** or **Every month**. It is **Off** to begin with.

- When it is on, the app downloads the European Central Bank's public list of daily rates from
  `ecb.europa.eu`. Like any website, the bank sees your internet address. Nothing about you or
  your ledger is sent, and the list is the same for everyone.
- Overview then also shows about how much everything is worth together, with the day of the rates.
- It is only an estimate on screen. Entries, balances, reports and exports never change.
- Turning it off also forgets the downloaded rates.

## Backups

On the **Backup** screen:

- **Save 1:1 backup…** writes an exact copy of the open ledger to a place you choose.
  Use this for regular backups and before big changes.
- **Restore backup…** shows what the backup holds, then builds a new ledger from it. With a
  ledger open you choose **Replace open ledger** or **Merge into open ledger…**. Either way the
  current ledger file is kept, so you can go back to it. A backup saved by an earlier version works
  too: a copy of it is upgraded first, and the backup itself never changes.
- Backups are not encrypted in v1. Store them somewhere private.

### Moving to another Mac

A ledger with imported Money Manager history is checked with its receipt key, and that key
stays on the Mac that imported it (see above). On a new Mac, or after the `Keys` folder is
lost, the ledger itself is fine, but Ledger Atlas can't check it without the key.

- With the ledger open, choose **Save recovery key…** on the Backup screen once. Keep the
  `.ledgerkey` file **separate from your backups**, ideally in a password manager: the key is
  what shows that imported history wasn't changed, so anyone holding both a backup and its key
  could alter that history without it showing.
- On the other Mac, open or restore the ledger, or import its portable package. When Ledger Atlas says the receipt key isn't
  on this Mac, choose **Choose Recovery Key…** and pick that file. The key is checked against
  the ledger before it is added. If a stored key opens no ledger on this Mac, the app asks before
  replacing it, and keeps the old one. If you cancel, the same
  button is on the screen that says the ledger couldn't open.
- A ledger you made in Ledger Atlas without importing needs no key.
- No recovery key saved? If the keys were kept as files (the default) and the old Mac is in a
  Time Machine backup, restoring that Mac's `…/Application Support/Ledger Atlas/Keys` folder
  brings them back. Restore it only where that folder is missing or empty: never over a `Keys`
  folder holding other keys. Keys kept in the Keychain stay on the old Mac and can't be
  restored this way, so save a recovery key there.

## Updating

Download the new DMG and drag the new **Ledger Atlas** into Applications, replacing the old
one. Your ledgers stay where they are. Approve the new version once in
**Privacy & Security**, as in step 3.

The first time a new version opens a ledger with imported Money Manager history, it checks all of
that history again. With a large import this can take a minute or more. After that it opens
quickly until the next update.

## Uninstalling

1. Drag **Ledger Atlas** from Applications to the Trash.
2. Your ledgers are **not** deleted. To remove them too, first save any backups you want, and a
   recovery key if they hold imported history (see above), then delete
   `~/Library/Containers/com.praxstack.ledgeratlas`.
3. If they exist, also delete `~/Library/Containers/com.praxstack.ledgeratlas.widget` and
   `~/Library/Group Containers/group.com.praxstack.ledgeratlas`. They belong to the widget and
   hold no ledgers.
4. Only if you chose the Keychain in **Settings › Privacy**: open **Keychain Access**, search for
   `com.praxstack.ledger` and delete what it finds.

## Something went wrong?

Open an issue at <https://github.com/praxstack/ledger-atlas/issues>. Never attach a ledger
or a Money Manager backup: they contain your financial data.
