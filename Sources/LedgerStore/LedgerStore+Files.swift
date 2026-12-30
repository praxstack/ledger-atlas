import CSQLite
import Foundation
import LedgerCore

/// The ledger file and the files SQLite keeps beside it.
extension LedgerStore {
  /// What `repairCompanions` did to the files SQLite keeps beside a ledger.
  package enum CompanionRepair: Equatable, Sendable {
    case none
    /// A save was cut off (crash, kill, power loss). Its rollback journal was bound to this
    /// exact file, so SQLite undid it and the ledger is back at its last complete save (#178).
    case rolledBackInterruptedSave
    /// The journal was empty but its binding named other inodes, or was missing, as after a
    /// Time Machine restore or a move to another Mac. An empty journal holds nothing to roll
    /// back, so it was bound to this file again (#181).
    case reboundEmptyJournal
  }

  /// Brings the journal beside a ledger back to the inactive shape every open accepts: an empty
  /// `-journal` with a binding that names this file. Run before the companion checks, under
  /// the lifecycle lease. Anything it can't vouch for (a WAL, a journal that isn't a private
  /// regular file, a non-empty journal with no valid binding) is left alone for those checks
  /// to refuse, so this never makes an open accept more than it did before, except the two
  /// cases above.
  package static func repairCompanions(at url: URL) throws -> CompanionRepair {
    for suffix in ["-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else { return .none }
    }
    let journalPath = url.path + "-journal"
    var journal = stat()
    guard lstat(journalPath, &journal) == 0, isSafeJournalFile(journal) else { return .none }
    if journal.st_size > 0 {
      return try rollBackInterruptedSave(at: url) ? .rolledBackInterruptedSave : .none
    }
    return try rebindEmptyJournal(at: url) ? .reboundEmptyJournal : .none
  }

  /// Opens the ledger through the pinned VFS with its authenticated hot journal. The first read
  /// takes SQLite's shared lock, finds the hot journal and rolls it back; the VFS then empties
  /// the journal in place. A journal whose binding doesn't name this file is never used.
  private static func rollBackInterruptedSave(at url: URL) throws -> Bool {
    guard let journalDescriptor = try? openRecoveryJournal(at: url) else { return false }
    defer { Darwin.close(journalDescriptor) }
    let descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return false }
    defer { Darwin.close(descriptor) }
    var identity = stat()
    var atPath = stat()
    guard fstat(descriptor, &identity) == 0, lstat(url.path, &atPath) == 0,
      sameFile(identity, atPath), isSafeCanonicalFile(identity)
    else { return false }
    let parentDescriptor = Darwin.open(
      url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parentDescriptor >= 0 else { return false }
    defer { Darwin.close(parentDescriptor) }
    let leaf = url.lastPathComponent
    var database: OpaquePointer?
    var registration: UnsafeMutableRawPointer?
    let openResult = url.path.withCString { path in
      leaf.withCString { leaf in
        csqlite_open_pinned_rw(
          path, descriptor, parentDescriptor, journalDescriptor, leaf, &database, &registration)
      }
    }
    guard openResult == SQLITE_OK, let database, let registration else { return false }
    sqlite3_busy_timeout(database, busyTimeoutMilliseconds)
    let read = scalarInt("SELECT count(*) FROM sqlite_schema", on: database) != nil
    guard csqlite_close_pinned(database, registration) == SQLITE_OK, read else {
      throw Error.incompatibleCanonicalStore
    }
    var after = stat()
    guard lstat(url.path + "-journal", &after) == 0 else { return errno == ENOENT }
    return after.st_size == 0
  }

  /// Writes a binding for an empty journal whose binding is missing or names other files.
  private static func rebindEmptyJournal(at url: URL) throws -> Bool {
    let journalPath = url.path + "-journal"
    let bindingPath = journalPath + ".ledger-atlas-binding"
    let databaseDescriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard databaseDescriptor >= 0 else { return false }
    defer { Darwin.close(databaseDescriptor) }
    let journalDescriptor = Darwin.open(journalPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard journalDescriptor >= 0 else { return false }
    defer { Darwin.close(journalDescriptor) }
    var database = stat()
    var databaseAtPath = stat()
    var journal = stat()
    var journalAtPath = stat()
    guard fstat(databaseDescriptor, &database) == 0, lstat(url.path, &databaseAtPath) == 0,
      sameFile(database, databaseAtPath), isSafeCanonicalFile(database),
      fstat(journalDescriptor, &journal) == 0, lstat(journalPath, &journalAtPath) == 0,
      sameFile(journal, journalAtPath), isSafeJournalFile(journal), journal.st_size == 0
    else { return false }
    let expected = Data(journalBindingPayload(database: database, journal: journal).utf8)
    var binding = stat()
    if lstat(bindingPath, &binding) == 0 {
      // Only a private regular file is ever replaced; anything else stays for the checks.
      guard isSafeJournalFile(binding) else { return false }
      if binding.st_size == expected.count, let actual = FileManager.default.contents(
        atPath: bindingPath), actual == expected
      {
        return false
      }
    } else {
      guard errno == ENOENT else { return false }
    }
    let parent = url.deletingLastPathComponent()
    let parentDescriptor = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parentDescriptor >= 0 else { return false }
    defer { Darwin.close(parentDescriptor) }
    let bindingLeaf = url.lastPathComponent + "-journal.ledger-atlas-binding"
    let temporaryLeaf = bindingLeaf + ".rebind-\(getpid())-\(UUID().uuidString)"
    let temporary = openat(
      parentDescriptor, temporaryLeaf, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard temporary >= 0 else { throw Error.incompatibleCanonicalStore }
    var published = false
    defer {
      Darwin.close(temporary)
      if !published { unlinkat(parentDescriptor, temporaryLeaf, 0) }
    }
    let written = expected.withUnsafeBytes { bytes in
      Darwin.write(temporary, bytes.baseAddress, bytes.count)
    }
    guard written == expected.count, fchmod(temporary, mode_t(S_IRUSR | S_IWUSR)) == 0,
      fsync(temporary) == 0
    else { throw Error.incompatibleCanonicalStore }
    // The journal and the ledger must still be the files the payload names.
    var journalNow = stat()
    var databaseNow = stat()
    guard lstat(journalPath, &journalNow) == 0, sameFile(journal, journalNow),
      lstat(url.path, &databaseNow) == 0, sameFile(database, databaseNow),
      renameat(parentDescriptor, temporaryLeaf, parentDescriptor, bindingLeaf) == 0
    else { throw Error.incompatibleCanonicalStore }
    published = true
    guard fsync(parentDescriptor) == 0 else { throw Error.incompatibleCanonicalStore }
    return true
  }

  static func openRecoveryJournal(at url: URL) throws -> Int32? {
    for suffix in ["-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else {
        throw Error.incompatibleCanonicalStore
      }
    }
    let path = url.path + "-journal"
    let descriptor = Darwin.open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    if descriptor < 0 {
      guard errno == ENOENT else { throw Error.incompatibleCanonicalStore }
      return nil
    }
    var identity = stat()
    var atPath = stat()
    guard fstat(descriptor, &identity) == 0, lstat(path, &atPath) == 0,
      sameFile(identity, atPath), (identity.st_mode & S_IFMT) == S_IFREG,
      identity.st_uid == getuid(), identity.st_nlink == 1,
      (identity.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
    else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    if identity.st_size == 0 {
      let bindingPath = path + ".ledger-atlas-binding"
      var binding = stat()
      guard lstat(bindingPath, &binding) == 0, isSafeJournalBinding(binding) else {
        Darwin.close(descriptor)
        throw Error.incompatibleCanonicalStore
      }
      Darwin.close(descriptor)
      return nil
    }
    guard identity.st_size >= 512, identity.st_size <= 1_073_741_824 else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    return descriptor
  }

  static func validateNoSQLiteCompanions(at url: URL) throws {
    for suffix in ["-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else {
        throw Error.incompatibleCanonicalStore
      }
    }
    let journalPath = url.path + "-journal"
    var journal = stat()
    if lstat(journalPath, &journal) == 0 {
      guard journal.st_size == 0, isSafeJournalFile(journal) else {
        throw Error.incompatibleCanonicalStore
      }
      var binding = stat()
      guard lstat(journalPath + ".ledger-atlas-binding", &binding) == 0,
        isSafeJournalBinding(binding)
      else {
        throw Error.incompatibleCanonicalStore
      }
    } else {
      guard errno == ENOENT else { throw Error.incompatibleCanonicalStore }
    }
  }

  package static func validateInactiveSQLiteCompanions(
    at url: URL, databaseDescriptor: Int32
  ) throws {
    var database = stat()
    guard fstat(databaseDescriptor, &database) == 0, isSafeCanonicalFile(database) else {
      throw Error.incompatibleCanonicalStore
    }
    for suffix in ["-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else {
        throw Error.incompatibleCanonicalStore
      }
    }
    let journalPath = url.path + "-journal"
    let journalDescriptor = Darwin.open(journalPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    if journalDescriptor < 0 {
      guard errno == ENOENT else { throw Error.incompatibleCanonicalStore }
      var binding = stat()
      errno = 0
      guard lstat(journalPath + ".ledger-atlas-binding", &binding) != 0, errno == ENOENT else {
        throw Error.incompatibleCanonicalStore
      }
      return
    }
    defer { Darwin.close(journalDescriptor) }
    var journal = stat()
    var journalAtPath = stat()
    guard fstat(journalDescriptor, &journal) == 0, lstat(journalPath, &journalAtPath) == 0,
      sameFile(journal, journalAtPath), journal.st_size == 0, isSafeJournalFile(journal)
    else { throw Error.incompatibleCanonicalStore }

    let bindingPath = journalPath + ".ledger-atlas-binding"
    let bindingDescriptor = Darwin.open(bindingPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard bindingDescriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    defer { Darwin.close(bindingDescriptor) }
    var binding = stat()
    var bindingAtPath = stat()
    guard fstat(bindingDescriptor, &binding) == 0, lstat(bindingPath, &bindingAtPath) == 0,
      sameFile(binding, bindingAtPath), isSafeJournalBinding(binding)
    else { throw Error.incompatibleCanonicalStore }
    let expected = Data(journalBindingPayload(database: database, journal: journal).utf8)
    guard binding.st_size == expected.count else { throw Error.incompatibleCanonicalStore }
    var actual = Data(count: Int(binding.st_size))
    let count = actual.withUnsafeMutableBytes { bytes in
      pread(bindingDescriptor, bytes.baseAddress, bytes.count, 0)
    }
    guard count == actual.count, actual == expected else { throw Error.incompatibleCanonicalStore }
    var retainedJournal = stat()
    var retainedJournalAtPath = stat()
    var retainedBinding = stat()
    var retainedBindingAtPath = stat()
    guard
      fstat(journalDescriptor, &retainedJournal) == 0,
      lstat(journalPath, &retainedJournalAtPath) == 0,
      sameFile(journal, retainedJournal), sameFile(journal, retainedJournalAtPath),
      fstat(bindingDescriptor, &retainedBinding) == 0,
      lstat(bindingPath, &retainedBindingAtPath) == 0,
      sameFile(binding, retainedBinding), sameFile(binding, retainedBindingAtPath)
    else { throw Error.incompatibleCanonicalStore }
    for suffix in ["-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else {
        throw Error.incompatibleCanonicalStore
      }
    }
  }

  private static func journalBindingPayload(database: stat, journal: stat) -> String {
    """
    ledger-atlas-journal-v3
    \(UInt64(bitPattern: Int64(database.st_dev)))
    \(database.st_ino)
    \(database.st_birthtimespec.tv_sec)
    \(database.st_birthtimespec.tv_nsec)
    \(UInt64(bitPattern: Int64(journal.st_dev)))
    \(journal.st_ino)
    \(journal.st_birthtimespec.tv_sec)
    \(journal.st_birthtimespec.tv_nsec)

    """
  }

  private static func isSafeJournalFile(_ value: stat) -> Bool {
    (value.st_mode & S_IFMT) == S_IFREG && value.st_uid == getuid() && value.st_nlink == 1
      && (value.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
  }

  private static func isSafeJournalBinding(_ value: stat) -> Bool {
    isSafeJournalFile(value) && value.st_size > 0 && value.st_size <= 256
  }

  static func validatePath(_ url: URL, matches expected: stat) throws {
    var atPath = stat()
    guard lstat(url.path, &atPath) == 0, sameFile(expected, atPath) else {
      throw Error.incompatibleCanonicalStore
    }
  }

  static func validateMutablePath(_ url: URL, matches expected: stat) throws {
    var atPath = stat()
    guard lstat(url.path, &atPath) == 0, sameInode(expected, atPath),
      (atPath.st_mode & S_IFMT) == S_IFREG, atPath.st_uid == getuid(), atPath.st_nlink == 1,
      (atPath.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
    else { throw Error.incompatibleCanonicalStore }
  }

  static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }

  static func sameInode(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
  }

  static func isSafeCanonicalFile(_ value: stat) -> Bool {
    (value.st_mode & S_IFMT) == S_IFREG && value.st_uid == getuid() && value.st_nlink == 1
      && (value.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
  }

  static func openReadOnlyDatabase(_ descriptor: Int32) throws -> OpaquePointer {
    let sqliteDescriptor = dup(descriptor)
    guard sqliteDescriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    defer { Darwin.close(sqliteDescriptor) }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(sqliteDescriptor)?mode=ro"
    guard
      sqlite3_open_v2(
        uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK,
      let database, sqlite3_db_readonly(database, "main") == 1
    else {
      if database != nil { sqlite3_close(database) }
      throw Error.incompatibleCanonicalStore
    }
    return database
  }

  static func validateCanonicalJournalMode(on database: OpaquePointer) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw Error.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
      text(statement, column: 0)?.lowercased() == "delete"
    else { throw Error.incompatibleCanonicalStore }
  }
}
