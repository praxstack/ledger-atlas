import Darwin
import Foundation
import LedgerStore
internal import MMImport

/// Where ledgers live on the Mac.
///
/// The App Sandbox lets the app write a file the person picked in a panel, but nothing next to
/// it. SQLite needs a `-journal` file beside the ledger, so a ledger at a picked path cannot be
/// edited. Ledgers therefore live in the app's own storage, where the journal is allowed.
/// Opening a ledger from elsewhere copies it in and leaves the original untouched.
package enum LedgerLocations {
  /// `Application Support/Ledger Atlas/Ledgers`, created owner-only on first use.
  package static func ledgersDirectory(base: URL? = nil) throws -> URL {
    let root =
      try base
      ?? FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let directory = root.appendingPathComponent("Ledger Atlas", isDirectory: true)
      .appendingPathComponent("Ledgers", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: NSNumber(value: 0o700)])
    return directory
  }

  /// True when `url` names a file directly inside `directory`.
  package static func isInside(_ url: URL, _ directory: URL) -> Bool {
    url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path
      == directory.standardizedFileURL.resolvingSymlinksInPath().path
  }

  /// A safe file name for a ledger the person named: letters, digits, spaces, `-` and `_` only.
  package static func fileStem(for name: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: " -_"))
    let cleaned = String(
      String.UnicodeScalarView(name.unicodeScalars.filter { allowed.contains($0) })
    )
    .trimmingCharacters(in: .whitespaces)
    let stem = String(cleaned.prefix(64)).trimmingCharacters(in: .whitespaces)
    return stem.isEmpty ? "Ledger" : stem
  }

  /// The lists the app keeps beside a ledger, which go wherever the ledger goes.
  private static let sidecars = [
    ImportBalanceReceipt.sidecarSuffix, LedgerReviewQueue.sidecarSuffix,
    LedgerDistinctEntries.sidecarSuffix,
  ]

  /// What the app and SQLite keep beside a ledger, by suffix. The recovery image of an upgrade
  /// and its state file are the ledger before that upgrade and belong with it.
  package static let companionSuffixes = [
    "-journal", "-journal.ledger-atlas-binding", "-wal", "-shm",
    ".v10-recovery", ".upgrade-state",
  ] + sidecars

  /// The first free `<stem>.sqlite`, `<stem> 2.sqlite`, … in `directory`. A name with anything
  /// left beside it from a ledger that is gone isn't free: a new ledger must not inherit it.
  package static func availableURL(named name: String, in directory: URL) -> URL {
    let stem = fileStem(for: name)
    var candidate = directory.appendingPathComponent("\(stem).sqlite", isDirectory: false)
    var number = 2
    while ([""] + companionSuffixes).contains(where: {
      FileManager.default.fileExists(atPath: candidate.path + $0)
    }) {
      candidate = directory.appendingPathComponent("\(stem) \(number).sqlite", isDirectory: false)
      number += 1
    }
    return candidate
  }

  /// An import writes its ledger under a hidden name and moves it to its own name only once it
  /// is complete. An import cut off by a crash or a kill leaves only the hidden file, which Open
  /// Ledger doesn't list and the next import removes (#178).
  package static let importInProgressPrefix = ".importing-"

  package static func importInProgressURL(in directory: URL) -> URL {
    directory.appendingPathComponent(
      "\(importInProgressPrefix)\(UUID().uuidString).sqlite", isDirectory: false)
  }

  /// Removes what earlier imports that never finished left in `directory`.
  package static func removeUnfinishedImports(in directory: URL) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    for name in names where name.hasPrefix(importInProgressPrefix) {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
  }

  /// Moves a complete import from its hidden name to `destination`, or to the next free name
  /// beside it if something took that name meanwhile. Never replaces a file.
  package static func publishImport(_ inProgress: URL, as destination: URL) throws -> URL {
    // The importer's journal is deleted when its transaction commits; one still there means
    // the ledger isn't complete.
    guard !FileManager.default.fileExists(atPath: inProgress.path + "-journal") else {
      throw CocoaError(.fileWriteUnknown)
    }
    let directory = destination.deletingLastPathComponent()
    var candidate = destination
    for _ in 0..<100 {
      if renamex_np(inProgress.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
        // What SQLite or the store kept beside the hidden name is for that name only. The
        // journal itself was checked absent above.
        for suffix in ["-journal.ledger-atlas-binding", "-wal", "-shm"] {
          unlink(inProgress.path + suffix)
        }
        synchronize(directory)
        return candidate
      }
      guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
      candidate = availableURL(
        named: destination.deletingPathExtension().lastPathComponent, in: directory)
    }
    throw CocoaError(.fileWriteFileExists)
  }

  /// Puts a complete update from its hidden name under `ledger`'s name, and keeps the ledger it
  /// replaces under `name`, with everything kept beside it. Returns where that is.
  ///
  /// `ledger` always names a complete ledger that opens, even after a crash half way: the old one
  /// is copied under its new name first, and the new one then takes the first name in one step. A
  /// second name for the same file would do without the copy, but no ledger with two names opens.
  /// What the update keeps beside itself moves first, so the new ledger is never without it. Its To
  /// Review list holds what waited in the old one too. On a failure everything is as it was.
  package static func publishUpdate(
    _ inProgress: URL, replacing ledger: URL, keepingItAs name: String
  ) throws -> URL {
    let exists = { (path: String) in FileManager.default.fileExists(atPath: path) }
    // A save leaves its journal behind empty. One with content is a write to finish first.
    for url in [inProgress, ledger] {
      var journal = stat()
      let isFinished = lstat(url.path + "-journal", &journal) != 0 || journal.st_size == 0
      guard isFinished, !exists(url.path + "-wal"), !exists(url.path + "-shm") else {
        throw CocoaError(.fileWriteUnknown)
      }
    }
    let directory = ledger.deletingLastPathComponent()
    let kept = availableURL(named: name, in: directory)
    // Instant on APFS, where both files share their bytes. The copy gets its own name only once it
    // is complete, and a hidden one left by a crash goes with the next copy. The lists beside the
    // ledger are copied too, so the old ledger has its To Review list until the new one is there.
    let copy = directory.appendingPathComponent(
      "\(copyInProgressPrefix)\(UUID().uuidString).sqlite", isDirectory: false)
    var named: [String] = []
    do {
      for suffix in [""] + sidecars where exists(ledger.path + suffix) {
        let part = URL(fileURLWithPath: copy.path + suffix)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: ledger.path + suffix), to: part)
        try synchronizeFile(part)
      }
      for suffix in sidecars + [""] where exists(copy.path + suffix) {
        guard renamex_np(copy.path + suffix, kept.path + suffix, UInt32(RENAME_EXCL)) == 0 else {
          throw CocoaError(.fileWriteUnknown)
        }
        named.append(suffix)
      }
    } catch {
      for suffix in [""] + sidecars { unlink(copy.path + suffix) }
      for suffix in named { unlink(kept.path + suffix) }
      throw error
    }
    // What an upgrade kept belongs to the old ledger alone.
    var moved: [String] = []
    for suffix in [".v10-recovery", ".upgrade-state"] {
      if renamex_np(ledger.path + suffix, kept.path + suffix, UInt32(RENAME_EXCL)) == 0 {
        moved.append(suffix)
      }
    }
    var brought: [String] = []
    let new = sidecars.filter { exists(inProgress.path + $0) }
    for suffix in new where rename(inProgress.path + suffix, ledger.path + suffix) == 0 {
      brought.append(suffix)
    }
    guard brought == new, rename(inProgress.path, ledger.path) == 0 else {
      for suffix in brought { _ = rename(ledger.path + suffix, inProgress.path + suffix) }
      for suffix in moved + sidecars { _ = rename(kept.path + suffix, ledger.path + suffix) }
      unlink(kept.path)
      throw CocoaError(.fileWriteUnknown)
    }
    // An update without a receipt must not show the one of the backup before it.
    for suffix in sidecars where !new.contains(suffix) { unlink(ledger.path + suffix) }
    // The empty journals name files that are gone or renamed. The binding goes first: opening a
    // ledger repairs a journal without one, but refuses a binding without its journal.
    for url in [ledger, inProgress] {
      unlink(url.path + "-journal.ledger-atlas-binding")
      unlink(url.path + "-journal")
    }
    synchronize(directory)
    return kept
  }

  private static func synchronizeFile(_ url: URL) throws {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { Darwin.close(descriptor) }
    guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }

  /// Makes the names in `directory` as lasting as the files behind them.
  private static func synchronize(_ directory: URL) {
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else { return }
    _ = fsync(descriptor)
    Darwin.close(descriptor)
  }

  /// Starts access to a ledger URL. Files in app storage need no security scope.
  package static func startAccess(_ url: URL, ledgersDirectory: URL? = nil) -> Bool {
    if let directory = ledgersDirectory ?? (try? Self.ledgersDirectory()),
      isInside(url, directory)
    {
      return true
    }
    return url.startAccessingSecurityScopedResource()
  }

  package static func stopAccess(_ url: URL, ledgersDirectory: URL? = nil) {
    if let directory = ledgersDirectory ?? (try? Self.ledgersDirectory()),
      isInside(url, directory)
    {
      return
    }
    url.stopAccessingSecurityScopedResource()
  }

  /// Removes a ledger file in app storage and the files SQLite and the store keep beside it. Only
  /// those exact names, so a ledger whose name starts the same ("Home" and "Home 2") is never touched.
  package static func removeLedgerFiles(at url: URL) {
    for suffix in ["", "-journal", "-journal.ledger-atlas-binding", "-wal", "-shm"] + sidecars {
      try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
    }
  }

  /// A copy being made of a picked ledger has a hidden name until it is complete (#196).
  package static let copyInProgressPrefix = ".copying-"

  /// A picked ledger whose last save was cut off, or is still being written: some of its pages are
  /// from before that save and some from after.
  package struct UnfinishedSave: Error, Equatable {}

  /// Throws if SQLite left what it needs to undo a half-made save beside `source`. The App Sandbox
  /// lets the app see that file's size but not read it, so the save can't be undone in a copy, and
  /// a copy without it can open with entries missing from an index (#311). An empty journal is what
  /// every finished save leaves. Where macOS hides even the size, the ledger is copied as before.
  private static func requireFinishedSave(_ source: URL) throws {
    var journal = stat()
    guard lstat(source.path + "-journal", &journal) == 0, journal.st_size > 0 else { return }
    throw UnfinishedSave()
  }

  private static let privateBackupPrefix = "ledger-atlas-backup-copy-"

  /// A new folder of the app's own for a copy that is only read. The caller deletes it; one that
  /// a crash left behind goes a day later, when the next is made.
  package static func makePrivateBackupFolder(
    in temporary: URL = FileManager.default.temporaryDirectory, now: Date = Date()
  ) throws -> URL {
    let files = FileManager.default
    for name in (try? files.contentsOfDirectory(atPath: temporary.path)) ?? []
    where name.hasPrefix(privateBackupPrefix) {
      let left = temporary.appendingPathComponent(name)
      if let made = try? files.attributesOfItem(atPath: left.path)[.modificationDate] as? Date,
        now.timeIntervalSince(made) > 86_400
      {
        try? files.removeItem(at: left)
      }
    }
    let folder = temporary.appendingPathComponent(
      privateBackupPrefix + UUID().uuidString, isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// A picked backup in a form the store reads.
  package struct ReadableBackup: Sendable {
    package let url: URL
    fileprivate let folder: URL?

    /// Deletes the copy, if one was made. Never touches the picked file.
    package func discard() {
      if let folder { try? FileManager.default.removeItem(at: folder) }
    }
  }

  /// The store opens only a file nobody else may read. A backup kept on an exFAT disk or fetched
  /// from a cloud drive has other permissions, and the picked file is never changed, so such a
  /// backup is read from a private copy.
  package static func readableBackup(_ source: URL) throws -> ReadableBackup {
    var value = stat()
    guard lstat(source.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
      value.st_mode & mode_t(0o777) != mode_t(S_IRUSR | S_IWUSR) || value.st_uid != getuid()
        || value.st_nlink != 1
    else { return ReadableBackup(url: source, folder: nil) }
    let folder = try makePrivateBackupFolder()
    do {
      return ReadableBackup(url: try importCopy(of: source, into: folder), folder: folder)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  /// Copies a ledger the person picked into app storage and returns the copy. The original is
  /// only read. A ledger with a half-made save is refused with `UnfinishedSave`. The caller opens (and if needed upgrades) the copy through the normal lifecycle,
  /// which validates it.
  ///
  /// The copy gets its own name only once it is complete. One cut short by a full disk or an
  /// unplugged drive is removed; one cut short by a crash is removed by the next copy.
  package static func importCopy(
    of source: URL, into directory: URL, named name: String? = nil
  ) throws -> URL {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    for name in names where name.hasPrefix(copyInProgressPrefix) {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
    let copy = directory.appendingPathComponent(
      "\(copyInProgressPrefix)\(UUID().uuidString).sqlite", isDirectory: false)
    do {
      try requireFinishedSave(source)
      try FileManager.default.copyItem(at: source, to: copy)
      // Another app may have started a save while the file was being copied.
      try requireFinishedSave(source)
      try FileManager.default.setAttributes(
        [.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: copy.path)
      return try publishImport(
        copy,
        as: availableURL(
          named: name ?? source.deletingPathExtension().lastPathComponent, in: directory))
    } catch {
      try? FileManager.default.removeItem(at: copy)
      throw error
    }
  }
}
