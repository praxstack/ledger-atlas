import CSQLite
import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// The upgraded copy: the space it needs, and making it.
extension LedgerStoreLifecycle {
  /// Refuses an upgrade the disk hasn't room for, before anything is written. `copies` is how
  /// many files the size of the ledger the step writes.
  /// Ledger-sized copies an upgrade writes to the ledger's own volume: the replacement, the
  /// recovery image unless it already exists, and the scratch migration when the temporary
  /// folder shares the volume. The scratch counts twice, for the packing at its end: every
  /// upgrade to this version passes through a step that packs.
  package static func migrationCopiesOnLedgerVolume(
    recoveryExists: Bool, scratchSharesVolume: Bool
  ) -> UInt64 {
    1 + (recoveryExists ? 0 : 1) + (scratchSharesVolume ? 2 : 0)
  }

  /// Whether the folder at `path` is on the volume of the file open at `descriptor`. When
  /// either can't be checked, the answer is yes, so the space check counts more, never less.
  static func sharesVolume(_ descriptor: Int32, with path: String) -> Bool {
    var file = stat()
    var folder = stat()
    guard fstat(descriptor, &file) == 0, stat(path, &folder) == 0 else { return true }
    return file.st_dev == folder.st_dev
  }

  static func requireMigrationSpace(_ descriptor: Int32, copies: UInt64) throws {
    try requireMigrationSpace(of: descriptor, copies: copies, onVolumeOf: descriptor)
  }

  /// The same check for `copies` files the size of the ledger open at `ledger`, written to the
  /// volume holding the file open at `volumeFile`.
  static func requireMigrationSpace(
    of ledger: Int32, copies: UInt64, onVolumeOf volumeFile: Int32
  ) throws {
    let value = try identity(of: ledger)
    guard value.st_size >= 0 else { throw Error.invalidStore }
    // fstatfs, not fstatvfs: macOS's statvfs counts blocks in 32 bits and misreports a
    // large disk.
    var volume = statfs()
    guard fstatfs(volumeFile, &volume) == 0 else { throw Error.insufficientSpace }
    try requireMigrationSpace(
      ledgerBytes: UInt64(value.st_size), copies: copies,
      availableBytes: UInt64(volume.f_bavail) &* UInt64(volume.f_bsize))
  }

  package static func requireMigrationSpace(
    ledgerBytes: UInt64, copies: UInt64, availableBytes: UInt64
  ) throws {
    let (needed, overflow) = ledgerBytes.multipliedReportingOverflow(by: copies)
    guard !overflow, needed <= availableBytes,
      availableBytes - needed >= migrationSpaceMargin
    else { throw Error.insufficientSpace }
  }

  /// A migrated ledger in a private scratch file. Until #180 the migration ran in memory and was
  /// capped at 512 MiB, so a large imported ledger could never be upgraded. The scratch file is
  /// removed when this is released.
  final class MigratedImage {
    let descriptor: Int32
    private let directory: String
    private let path: String
    private let lock: Int32

    fileprivate init(descriptor: Int32, directory: String, path: String, lock: Int32) {
      self.descriptor = descriptor
      self.directory = directory
      self.path = path
      self.lock = lock
    }

    deinit {
      Darwin.close(descriptor)
      MigratedImage.remove(directory: directory, path: path)
      Darwin.close(lock)
    }

    /// Methods, so the file stays open for as long as they read it.
    func digest() throws -> String { try LedgerStoreLifecycle.digest(descriptor) }
    func copy(to temporary: TemporaryFile) throws {
      try LedgerStoreLifecycle.copy(descriptor, to: temporary)
    }

    fileprivate static func remove(directory: String, path: String) {
      for suffix in ["", "-journal", "-wal", "-shm"] { unlink(path + suffix) }
      unlink(directory + "/" + scratchLockName)
      rmdir(directory)
    }
  }

  /// The app's temporary folder with its symlinks resolved. On macOS it lives under /var, a
  /// symlink to /private/var, and SQLite's no-follow open refuses any path through a symlink.
  static func scratchRoot() -> String {
    let path = FileManager.default.temporaryDirectory.path
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static let scratchPrefix = "ledger-atlas-migration-"
  private static let scratchName = "migration.sqlite"
  /// Held (flock) for as long as its upgrade runs, so a sweep can tell a live scratch
  /// migration from one a killed upgrade left behind.
  private static let scratchLockName = "lock"

  /// Removes scratch migrations that an upgrade killed part-way left in `root`. Each is a full
  /// plaintext copy of a ledger and takes the room the next upgrade needs. A live upgrade holds
  /// its lock and is skipped. An upgrade creates its lock file and then takes the lock, so a lock
  /// file nobody holds is left alone until it is `lockGrace` old, and a folder with no lock file
  /// until it is `grace` old. The sweep keeps the lock until the folder is gone, so an upgrade
  /// can't take it over midway.
  package static func removeAbandonedMigrations(
    in given: String? = nil, grace: TimeInterval = 600, lockGrace: TimeInterval = 60
  ) {
    let root = given ?? scratchRoot()
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else { return }
    for name in names where name.hasPrefix(scratchPrefix) {
      let directory = root + "/" + name
      var info = stat()
      guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
        info.st_uid == geteuid()
      else { continue }
      let now = Date().timeIntervalSince1970
      let lock = Darwin.open(directory + "/" + scratchLockName, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
      // Closed at the end of this pass, after the folder is removed.
      defer { if lock >= 0 { Darwin.close(lock) } }
      if lock >= 0 {
        var lockInfo = stat()
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, fstat(lock, &lockInfo) == 0,
          now - TimeInterval(lockInfo.st_mtimespec.tv_sec) >= lockGrace
        else { continue }
      } else {
        guard now - TimeInterval(info.st_mtimespec.tv_sec) >= grace else { continue }
      }
      MigratedImage.remove(directory: directory, path: directory + "/" + scratchName)
    }
  }

  /// Builds the migrated ledger from the legacy ledger open at `descriptor`. The same input
  /// always gives the same bytes, which the upgrade's restart checks rely on.
  static func migratedImage(from descriptor: Int32, at url: URL) throws -> MigratedImage {
    let source = try openReadOnlyDatabase(descriptor)
    defer { sqlite3_close(source) }
    try checkingContentsOnce(of: descriptor, as: .legacy, trustKey: nil) {
      try validateDatabase(source, as: .legacy)
    }
    guard let release = legacyRelease(of: source),
      let path = CanonicalLedgerSchema.lifecycleUpgradePath(from: release)
    else { throw Error.unsupportedStore }
    try requireMigrationSupported(source, from: release)

    // A private directory (mkdtemp makes it owner-only) in the app's own temporary folder.
    // That folder is in the app's container, but the space check below looks at the volume it
    // is actually on rather than assuming it shares the ledger's.
    let root = scratchRoot()
    removeAbandonedMigrations(in: root)
    var template = Array((root + "/" + scratchPrefix + "XXXXXX").utf8CString)
    // The path is read inside the closure: mkdtemp's result points into `template`'s buffer.
    let made: String? = template.withUnsafeMutableBufferPointer { buffer in
      mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
    }
    guard let directory = made else {
      throw errno == ENOSPC ? Error.insufficientSpace : Error.invalidStore
    }
    let scratch = directory + "/" + scratchName
    let lock = Darwin.open(
      directory + "/" + scratchLockName, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    var built = false
    defer {
      if !built {
        MigratedImage.remove(directory: directory, path: scratch)
        if lock >= 0 { Darwin.close(lock) }
      }
    }
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Error.invalidStore }
    // Packing the finished copy writes it out once more.
    let packs = path.contains(where: \.freesPages)
    try requireMigrationSpace(of: descriptor, copies: packs ? 2 : 1, onVolumeOf: lock)
    #if DEBUG
      if scratchIsRefused?() == true { throw Error.insufficientSpace }
    #endif

    var destination: OpaquePointer?
    guard
      sqlite3_open_v2(
        scratch, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW,
        nil) == SQLITE_OK,
      let destination
    else {
      sqlite3_close(destination)
      throw Error.invalidStore
    }
    do {
      defer { sqlite3_close(destination) }
      // A scratch copy nothing else reads: no journal and no fsync. A failure throws the whole
      // file away, and the result is checked before it is used.
      guard execute(destination, "PRAGMA journal_mode=OFF"),
        execute(destination, "PRAGMA synchronous=OFF")
      else { throw Error.invalidStore }
      guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
        throw Error.invalidStore
      }
      let step = sqlite3_backup_step(backup, -1)
      let finish = sqlite3_backup_finish(backup)
      guard step == SQLITE_DONE, finish == SQLITE_OK,
        execute(destination, "PRAGMA foreign_keys=ON"), execute(destination, "BEGIN IMMEDIATE")
      else {
        throw scratchFailure(step == SQLITE_DONE ? sqlite3_extended_errcode(destination) : step)
      }
      // One transaction for every step, so the checks below see the finished migration only.
      do {
        for upgrade in path {
          for statement in upgrade.statements {
            guard execute(destination, statement) else { throw Error.invalidStore }
          }
          guard
            execute(
              destination,
              "UPDATE ledger_meta SET value='\(upgrade.to.version)' WHERE key='schema_version'; UPDATE ledger_meta SET value='\(upgrade.to.fingerprint)' WHERE key='schema_fingerprint'"
            ),
            schemaObjects(destination) == upgrade.to.objects
          else { throw Error.invalidStore }
        }
        guard execute(destination, "COMMIT") else { throw Error.invalidStore }
      } catch {
        let code = sqlite3_extended_errcode(destination)
        _ = execute(destination, "ROLLBACK")
        throw code & 0xff == SQLITE_FULL || code & 0xff == SQLITE_IOERR
          ? scratchFailure(code) : error
      }
      if packs, !execute(destination, "VACUUM") {
        throw scratchFailure(sqlite3_extended_errcode(destination))
      }
    }

    let image = Darwin.open(scratch, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard image >= 0 else { throw Error.invalidStore }
    do {
      guard fchmod(image, mode_t(S_IRUSR | S_IWUSR)) == 0,
        matchInMemoryHeader(image, source: descriptor)
      else { throw Error.invalidStore }
      // The first sync of the scratch copy: only now does macOS say that it had no room for it.
      guard fsync(image) == 0 else { throw writeFailure(errno, "sync the upgraded copy") }
      // The key an imported ledger's receipts were signed with is what proves them; without it the
      // finished copy of a sound ledger would be refused.
      try validate(
        image, as: .current, trustKey: try LedgerReceiptTrust.key(for: url, create: false))
    } catch {
      Darwin.close(image)
      throw error
    }
    built = true
    return MigratedImage(descriptor: image, directory: directory, path: scratch, lock: lock)
  }

  #if DEBUG
    /// Tests only: while this says true, no scratch copy finds room, as on a disk that stays full.
    @TaskLocal package static var scratchIsRefused: (@Sendable () -> Bool)?

    /// Tests only: true when the on-disk migration of the legacy ledger at `url` gives exactly
    /// the bytes the in-memory migration of builds before #180 gave.
    package static func migrationMatchesInMemoryForTesting(at url: URL) throws -> Bool {
      let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard descriptor >= 0 else { throw Error.invalidStore }
      defer { Darwin.close(descriptor) }
      let image = try migratedImage(from: descriptor, at: url)
      let size = try identity(of: image.descriptor).st_size
      var onDisk = [UInt8](repeating: 0, count: Int(size))
      guard pread(image.descriptor, &onDisk, onDisk.count, 0) == onDisk.count else {
        throw Error.invalidStore
      }
      return Data(onDisk) == (try inMemoryMigratedImage(from: descriptor))
    }

    private static func inMemoryMigratedImage(from descriptor: Int32) throws -> Data {
      let source = try openReadOnlyDatabase(descriptor)
      defer { sqlite3_close(source) }
      guard let release = legacyRelease(of: source),
        let path = CanonicalLedgerSchema.lifecycleUpgradePath(from: release)
      else { throw Error.unsupportedStore }
      var destination: OpaquePointer?
      guard sqlite3_open(":memory:", &destination) == SQLITE_OK, let destination else {
        throw Error.invalidStore
      }
      defer { sqlite3_close(destination) }
      guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
        throw Error.invalidStore
      }
      let step = sqlite3_backup_step(backup, -1)
      let finish = sqlite3_backup_finish(backup)
      guard step == SQLITE_DONE, finish == SQLITE_OK,
        execute(destination, "PRAGMA foreign_keys=ON"), execute(destination, "BEGIN IMMEDIATE")
      else { throw Error.invalidStore }
      for upgrade in path {
        for statement in upgrade.statements {
          guard execute(destination, statement) else { throw Error.invalidStore }
        }
        guard
          execute(
            destination,
            "UPDATE ledger_meta SET value='\(upgrade.to.version)' WHERE key='schema_version'; UPDATE ledger_meta SET value='\(upgrade.to.fingerprint)' WHERE key='schema_fingerprint'"
          )
        else { throw Error.invalidStore }
      }
      guard execute(destination, "COMMIT") else { throw Error.invalidStore }
      guard path.contains(where: \.freesPages) else { return try serialized(destination) }
      // Packing in memory clears the commit counts that `matchInMemoryHeader` copies from the
      // source. No build packed in memory, so there is nothing to agree with there.
      guard execute(destination, "VACUUM") else { throw Error.invalidStore }
      var image = try serialized(destination)
      var original = [UInt8](repeating: 0, count: 100)
      guard pread(descriptor, &original, 100, 0) == 100, image.count >= 100 else {
        throw Error.invalidStore
      }
      for range in [24..<28, 92..<100] { image.replaceSubrange(range, with: original[range]) }
      return image
    }
  #endif

  /// SQLite counts commits in the header of a file database (the change counter at offset 24,
  /// copied to offset 92 with the library version at 96) but not in an in-memory one. Builds
  /// before #180 migrated in memory, so the scratch file takes the source's values back. The
  /// bytes then match what those builds wrote, and an upgrade one of them started still
  /// finishes.
  private static func matchInMemoryHeader(_ image: Int32, source: Int32) -> Bool {
    var original = [UInt8](repeating: 0, count: 100)
    var migrated = [UInt8](repeating: 0, count: 100)
    guard pread(source, &original, 100, 0) == 100, pread(image, &migrated, 100, 0) == 100
    else { return false }
    for range in [24..<28, 92..<100] {
      migrated.replaceSubrange(range, with: original[range])
    }
    return pwrite(image, migrated, 100, 0) == 100
  }

  static func requireLegacyMigrationSupported(_ descriptor: Int32) throws {
    let database = try openReadOnlyDatabase(descriptor)
    defer { sqlite3_close(database) }
    guard let release = legacyRelease(of: database) else { throw Error.invalidStore }
    try requireMigrationSupported(database, from: release)
  }

  /// The upgraded ledger is only published once its receipts verify, so a key that is missing or
  /// belongs to another ledger is said now, before a large ledger is copied and migrated.
  static func requireReceiptKey(_ key: Data?, for descriptor: Int32) throws {
    let database = try openReadOnlyDatabase(descriptor)
    defer { sqlite3_close(database) }
    switch LedgerReceiptTrust.fit(of: key, on: database) {
    case .missing: throw Error.receiptKeyMissing
    case .wrong: throw Error.receiptKeyMismatch
    // A release from before signatures has none to read.
    case .notNeeded, .right, nil: break
    }
  }

  /// A release without receipt trust anchors has no external authenticator for the semantic
  /// fields later schemas protect.  Refuse to bless an admitted vendor graph after it has crossed
  /// that mutable boundary; callers must re-import from the immutable, authenticated source.
  private static func requireMigrationSupported(
    _ database: OpaquePointer, from release: CanonicalLedgerSchema.SchemaRelease
  ) throws {
    guard
      release.authenticatesImportedEvents
        || scalarText(
          database,
          "SELECT 1 FROM import_receipt WHERE profile_id IN (\(admittedProfileSQL())) LIMIT 1"
        ) == nil
    else { throw Error.unsupportedStore }
  }

  private static func admittedProfileSQL() -> String {
    MoneyManagerV19Semantics.admittedProfileIDs.sorted()
      .map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }
      .joined(separator: ",")
  }

  static func serialized(_ database: OpaquePointer) throws -> Data {
    var count: sqlite3_int64 = 0
    guard let bytes = sqlite3_serialize(database, "main", &count, 0), count > 0,
      count <= sqlite3_int64(Int.max)
    else { throw Error.invalidStore }
    defer { sqlite3_free(bytes) }
    return Data(bytes: bytes, count: Int(count))
  }
}
