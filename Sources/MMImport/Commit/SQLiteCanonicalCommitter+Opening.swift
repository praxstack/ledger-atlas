import CSQLite
import Darwin
import Foundation
import LedgerCore
import LedgerStore

/// Opening the ledger file an import writes, and checking that it is the one that was asked for.
extension SQLiteCanonicalCommitter {
  func authenticateExistingCanonical(at url: URL) throws -> stat? {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else {
      guard errno == ENOENT else { throw CanonicalCommitError.incompatibleCanonicalStore }
      return nil
    }
    defer { Darwin.close(descriptor) }

    var identity = stat()
    var atPath = stat()
    guard fstat(descriptor, &identity) == 0,
      lstat(url.path, &atPath) == 0,
      sameFile(identity, atPath)
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
    try validatePinnedFile(identity)
    // A live rollback journal, WAL, or shared-memory file means this pathname is not a
    // self-contained canonical store. Refuse it before SQLite is allowed to open the
    // destination read-write: SQLite may otherwise recover or checkpoint the foreign
    // state as an incidental consequence of opening it.
    try validateNoSQLiteCompanions(at: url)

    // Opening /dev/fd/N keeps SQLite bound to the O_NOFOLLOW descriptor, rather than
    // reopening an attacker-controlled path. This remains read-only, so it cannot perform recovery writes; do not use immutable=1
    // here because that masks the header's actual journal mode.
    let sqliteDescriptor = dup(descriptor)
    guard sqliteDescriptor >= 0 else { throw CanonicalCommitError.canonicalReadFailed }
    defer { Darwin.close(sqliteDescriptor) }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(sqliteDescriptor)?mode=ro"
    guard
      sqlite3_open_v2(
        uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        == SQLITE_OK,
      let database,
      sqlite3_db_readonly(database, "main") == 1
    else {
      if database != nil { sqlite3_close(database) }
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
    defer { sqlite3_close(database) }
    try validateSchemaIdentity(database, allowingLegacyV8: true)
    try validateCanonicalJournalMode(database)

    var afterAuthentication = stat()
    var afterPathAuthentication = stat()
    guard fstat(descriptor, &afterAuthentication) == 0,
      lstat(url.path, &afterPathAuthentication) == 0,
      sameFile(identity, afterAuthentication), sameFile(identity, afterPathAuthentication)
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
    try validateNoSQLiteCompanions(at: url)
    return identity
  }

  func openWritable(at url: URL, expectedExistingIdentity: stat?) throws
    -> OpenedCanonicalDatabase
  {
    var pinned = stat()
    var created = false
    var creationDescriptor: Int32?
    var openedSuccessfully = false
    defer {
      if created && !openedSuccessfully {
        removeCreatedCanonicalIfStillPristine(at: url, pinned: pinned)
      }
    }
    if lstat(url.path, &pinned) != 0 {
      guard errno == ENOENT else { throw CanonicalCommitError.incompatibleCanonicalStore }
      guard expectedExistingIdentity == nil else {
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
      let descriptor = Darwin.open(
        url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
        mode_t(S_IRUSR | S_IWUSR))
      guard descriptor >= 0 else { throw CanonicalCommitError.canonicalWriteFailed }
      guard fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0,
        fstat(descriptor, &pinned) == 0
      else {
        Darwin.close(descriptor)
        throw CanonicalCommitError.canonicalWriteFailed
      }
      created = true
      testingAfterCanonicalCreate?()
      var atPath = stat()
      guard lstat(url.path, &atPath) == 0, sameFile(pinned, atPath) else {
        Darwin.close(descriptor)
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
      creationDescriptor = descriptor
    } else if let expectedExistingIdentity {
      guard sameFile(expectedExistingIdentity, pinned) else {
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
      try validateNoSQLiteCompanions(at: url)
    } else {
      // A file appearing after the read-only authentication pass is not a destination we
      // may initialize or modify.
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
    try validatePinnedFile(pinned)
    var database: OpaquePointer?
    guard
      sqlite3_open_v2(
        url.path, &database,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
      let database
    else {
      if database != nil { sqlite3_close(database) }
      if let creationDescriptor { Darwin.close(creationDescriptor) }
      throw CanonicalCommitError.canonicalWriteFailed
    }
    do {
      try validateOpenCanonicalIdentity(
        database, path: url, pinned: pinned, creationDescriptor: creationDescriptor)
      if expectedExistingIdentity != nil {
        try validateNoSQLiteCompanions(at: url)
      }
    } catch {
      sqlite3_close(database)
      if let creationDescriptor { Darwin.close(creationDescriptor) }
      throw error
    }
    sqlite3_busy_timeout(database, 5_000)
    openedSuccessfully = true
    return OpenedCanonicalDatabase(
      database: database, pinnedIdentity: pinned, created: created,
      creationDescriptor: creationDescriptor)
  }

  func openReadOnly(at url: URL) throws -> CanonicalReadSnapshot {
    try validateNoSQLiteCompanions(at: url)
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw CanonicalCommitError.canonicalReadFailed }
    var pinned = stat()
    var atPath = stat()
    guard fstat(descriptor, &pinned) == 0, lstat(url.path, &atPath) == 0,
      CanonicalReadSnapshot.sameIdentity(pinned, atPath)
    else {
      Darwin.close(descriptor)
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
    do {
      try validatePinnedFile(pinned)
    } catch {
      Darwin.close(descriptor)
      throw error
    }
    testingDuringCanonicalRead?(.afterDescriptorOpen)
    let sqliteDescriptor = dup(descriptor)
    guard sqliteDescriptor >= 0 else {
      Darwin.close(descriptor)
      throw CanonicalCommitError.canonicalReadFailed
    }
    defer { Darwin.close(sqliteDescriptor) }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(sqliteDescriptor)?mode=ro"
    guard
      sqlite3_open_v2(
        uri, &database,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
      let database
    else {
      if database != nil { sqlite3_close(database) }
      Darwin.close(descriptor)
      throw CanonicalCommitError.canonicalReadFailed
    }
    testingDuringCanonicalRead?(.afterSQLiteOpen)
    let snapshot = CanonicalReadSnapshot(
      database: database, descriptor: descriptor, identity: pinned, url: url)
    do {
      try snapshot.validatePathIdentity()
      try validateNoSQLiteCompanions(at: url)
    } catch {
      snapshot.close()
      throw error
    }
    return snapshot
  }

  private func validatePinnedFile(_ value: stat) throws {
    guard (value.st_mode & S_IFMT) == S_IFREG, value.st_uid == getuid(), value.st_nlink == 1,
      (value.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
  }

  private func sameFile(_ left: stat, _ right: stat) -> Bool {
    left.st_dev == right.st_dev && left.st_ino == right.st_ino
  }

  func validateOpenCanonicalIdentity(
    _ database: OpaquePointer, path: URL, pinned: stat, creationDescriptor: Int32? = nil
  ) throws {
    var atPath = stat()
    guard lstat(path.path, &atPath) == 0, sameFile(pinned, atPath) else {
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
    if let creationDescriptor {
      var descriptorIdentity = stat()
      guard fstat(creationDescriptor, &descriptorIdentity) == 0,
        sameFile(pinned, descriptorIdentity)
      else {
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
    }
    var hasMoved: Int32 = 0
    guard sqlite3_file_control(database, "main", SQLITE_FCNTL_HAS_MOVED, &hasMoved) == SQLITE_OK,
      hasMoved == 0
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
  }

  func validateNoSQLiteCompanions(at url: URL) throws {
    for suffix in ["-journal", "-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else {
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
    }
  }

  private func validateCanonicalJournalMode(_ database: OpaquePointer) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
      let mode = sqlite3_column_text(statement, 0)
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
    guard String(cString: mode).lowercased() == "delete" else {
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
  }

  func canonicalStateIsInitial(_ database: OpaquePointer) -> Bool {
    scalarInt(database, "SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'") == 0
  }

  func removeCreatedCanonicalIfStillPristine(at path: URL, pinned: stat) {
    var current = stat()
    guard lstat(path.path, &current) == 0, sameFile(pinned, current),
      (try? validatePinnedFile(current)) != nil,
      current.st_size == 0
    else { return }
    _ = unlink(path.path)
  }

  func ensureSchema(_ database: OpaquePointer) throws -> Bool {
    var migrated = false
    guard
      let objectCount = scalarInt(
        database, "SELECT count(*) FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'")
    else { throw CanonicalCommitError.canonicalReadFailed }
    if objectCount == 0 {
      guard execute(database, "PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)") else {
        throw CanonicalCommitError.canonicalWriteFailed
      }
      for statement in CanonicalLedgerSchema.creationStatements {
        guard execute(database, statement) else {
          throw CanonicalCommitError.canonicalWriteFailed
        }
      }
      try insertMeta(database, key: "schema_version", value: String(CanonicalLedgerSchema.version))
      try insertMeta(database, key: "ledger_identity", value: "ledger-atlas-canonical")
      try insertMeta(database, key: "schema_fingerprint", value: CanonicalLedgerSchema.fingerprint)
    } else if scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_version'")
      == "8"
    {
      let objects = schemaObjects(database)
      guard
        scalarInt(database, "PRAGMA application_id") == Int(CanonicalLedgerSchema.applicationID),
        scalarText(database, "SELECT value FROM ledger_meta WHERE key='ledger_identity'")
          == "ledger-atlas-canonical",
        scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
          == CanonicalLedgerSchema.legacyV8Fingerprint,
        scalarInt(database, "SELECT count(*) FROM ledger_meta") == 3,
        tableNames(database) == CanonicalLedgerSchema.legacyV8TableNames,
        CanonicalLedgerSchema.schemaFingerprint(for: objects)
          == CanonicalLedgerSchema.legacyV8Fingerprint
      else { throw CanonicalCommitError.incompatibleCanonicalStore }
      for statement in CanonicalLedgerSchema.v8ToV9MigrationStatements {
        guard execute(database, statement) else { throw CanonicalCommitError.canonicalWriteFailed }
      }
      guard
        execute(
          database,
          "UPDATE ledger_meta SET value='9' WHERE key='schema_version'")
      else { throw CanonicalCommitError.canonicalWriteFailed }
      migrated = true
    }
    if let current = scalarText(
      database, "SELECT value FROM ledger_meta WHERE key='schema_version'"),
      let version = Int(current), version < CanonicalLedgerSchema.version
    {
      var cursor = version
      while cursor < CanonicalLedgerSchema.version {
        guard
          let statements = CanonicalLedgerSchema.additiveMigrationStatements(fromVersion: cursor)
        else { throw CanonicalCommitError.incompatibleCanonicalStore }
        for statement in statements {
          guard execute(database, statement) else {
            throw CanonicalCommitError.canonicalWriteFailed
          }
        }
        cursor += 1
      }
      guard
        execute(
          database,
          "UPDATE ledger_meta SET value='\(CanonicalLedgerSchema.version)' WHERE key='schema_version'"
        ),
        execute(
          database,
          "UPDATE ledger_meta SET value='\(CanonicalLedgerSchema.fingerprint)' WHERE key='schema_fingerprint'"
        )
      else { throw CanonicalCommitError.canonicalWriteFailed }
      migrated = true
    }
    try validateSchema(database)
    return migrated
  }

  func validateSchema(_ database: OpaquePointer) throws {
    try validateSchemaIdentity(database)
    guard scalarText(database, "PRAGMA quick_check") == "ok",
      queryHasNoRows(database, "PRAGMA foreign_key_check")
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
  }

  private func validateSchemaIdentity(_ database: OpaquePointer, allowingLegacyV8: Bool = false)
    throws
  {
    let expectedTables = CanonicalLedgerSchema.expectedObjects
      .filter { $0.type == "table" }.map(\.name).sorted()
    let legacyTables = CanonicalLedgerSchema.legacyV8TableNames
    guard scalarInt(database, "PRAGMA application_id") == Int(CanonicalLedgerSchema.applicationID),
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='ledger_identity'")
        == "ledger-atlas-canonical",
      scalarInt(database, "SELECT count(*) FROM ledger_meta") == 3
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
    let current =
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_version'")
      == String(CanonicalLedgerSchema.version)
      && scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
        == CanonicalLedgerSchema.fingerprint
      && tableNames(database) == expectedTables
      && schemaObjects(database) == CanonicalLedgerSchema.expectedObjects
    let legacyObjects = schemaObjects(database)
    let legacy =
      allowingLegacyV8
      && scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_version'") == "8"
      && scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
        == CanonicalLedgerSchema.legacyV8Fingerprint
      && tableNames(database) == legacyTables
      && CanonicalLedgerSchema.schemaFingerprint(for: legacyObjects)
        == CanonicalLedgerSchema.legacyV8Fingerprint
    // Any frozen release on the lifecycle upgrade chain (v10, v11, ...) may extend additively.
    let chainRelease = scalarText(
      database, "SELECT value FROM ledger_meta WHERE key='schema_version'"
    ).flatMap(Int.init).flatMap { version in
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
        .flatMap {
          CanonicalLedgerSchema.lifecycleLegacyRelease(version: version, fingerprint: $0)
        }
    }
    let legacyChain =
      allowingLegacyV8 && chainRelease.map { schemaObjects(database) == $0.objects } == true
    guard current || legacy || legacyChain else {
      throw CanonicalCommitError.incompatibleCanonicalStore
    }
  }
}
