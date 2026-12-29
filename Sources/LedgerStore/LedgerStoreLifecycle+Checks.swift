import CSQLite
import CryptoKit
import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// Checks that the files are still the ones that were opened, and that their contents are a ledger.
extension LedgerStoreLifecycle {
  /// Revalidates only descriptor/path identity.  Callers perform the full digest/schema
  /// authentication first, then use this lightweight binding immediately before the final lease
  /// check and destructive syscall so no O(file-size) read occurs after lease acquisition.
  static func requireFileBinding(
    _ descriptor: Int32, expectedIdentity: stat, leaf: String,
    parentDescriptor: Int32, allowRenameCtime: Bool = false
  ) throws {
    let value = try identity(of: descriptor)
    var atPath = stat()
    let identityMatches =
      allowRenameCtime
      ? sameContentIdentity(value, expectedIdentity) : sameFile(value, expectedIdentity)
    guard
      safeFile(value), identityMatches,
      fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
      safeFile(atPath),
      allowRenameCtime ? sameContentIdentity(value, atPath) : sameFile(value, atPath)
    else { throw Error.pathChanged }
  }

  @discardableResult
  static func requireFileStillSafe(
    _ descriptor: Int32, expectedIdentity: stat, expectedDigest: String?, leaf: String,
    parentDescriptor: Int32, allowRenameCtime: Bool = false
  ) throws -> stat {
    try requireFileBinding(
      descriptor, expectedIdentity: expectedIdentity, leaf: leaf,
      parentDescriptor: parentDescriptor, allowRenameCtime: allowRenameCtime)
    if let expectedDigest {
      let authenticated = try digestedState(descriptor)
      guard authenticated.digest == expectedDigest else { throw Error.pathChanged }
      return authenticated.identity
    }
    return try identity(of: descriptor)
  }

  static func requirePinnedFileBinding(
    _ file: PinnedFile, leaf: String? = nil, parentDescriptor: Int32
  ) throws {
    try requireFileBinding(
      file.descriptor, expectedIdentity: file.identity, leaf: leaf ?? file.url.lastPathComponent,
      parentDescriptor: parentDescriptor)
  }

  static func requirePinnedFileStillSafe(
    _ file: PinnedFile, leaf: String? = nil, parentDescriptor: Int32
  ) throws {
    try requireFileStillSafe(
      file.descriptor, expectedIdentity: file.identity, expectedDigest: file.contentDigest,
      leaf: leaf ?? file.url.lastPathComponent, parentDescriptor: parentDescriptor)
  }

  static func openValidatedRecovery(
    source: PinnedFile, url: URL, leaf: String, parentDescriptor: Int32
  ) throws -> PinnedFile {
    try requireNoCompanions(leaf: leaf, in: parentDescriptor)
    let descriptor = Darwin.openat(parentDescriptor, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw Error.recoveryImageExists }
    do {
      let value = try identity(of: descriptor)
      var atPath = stat()
      guard
        safeFile(value),
        fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
        sameFile(value, atPath), filesEqual(source.descriptor, descriptor)
      else { throw Error.recoveryImageExists }
      try validate(descriptor, as: .legacy)
      return PinnedFile(
        descriptor: descriptor, identity: value, url: url, contentDigest: try digest(descriptor))
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }

  static func requireTemporaryFileStillSafe(_ temporary: TemporaryFile) throws {
    try requireFileStillSafe(
      temporary.descriptor, expectedIdentity: temporary.lastAuthoredState.identity,
      expectedDigest: temporary.lastAuthoredState.digest, leaf: temporary.leaf,
      parentDescriptor: temporary.parentDescriptor)
  }

  static func requireTemporaryFileBinding(_ temporary: TemporaryFile) throws {
    try requireFileBinding(
      temporary.descriptor, expectedIdentity: temporary.lastAuthoredState.identity,
      leaf: temporary.leaf, parentDescriptor: temporary.parentDescriptor)
  }

  static func requireTemporaryRecoveryStillSafe(
    _ recovery: TemporaryFile, source: PinnedFile, parentDescriptor: Int32
  ) throws {
    try requireTemporaryFileStillSafe(recovery)
    guard filesEqual(source.descriptor, recovery.descriptor) else { throw Error.pathChanged }
  }

  static func requireRecoveryStillSafe(
    _ recovery: PinnedFile, source: PinnedFile, leaf: String, parentDescriptor: Int32
  ) throws {
    try requireNoCompanions(leaf: leaf, in: parentDescriptor)
    let retained = try identity(of: recovery.descriptor)
    var atPath = stat()
    guard
      safeFile(retained), sameFile(recovery.identity, retained),
      fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
      safeFile(atPath), sameFile(retained, atPath),
      filesEqual(source.descriptor, recovery.descriptor)
    else { throw Error.pathChanged }
  }

  static func requirePublishedRecoveryStillSafe(
    _ recovery: PinnedFile, expectedDigest: String, leaf: String, parentDescriptor: Int32
  ) throws {
    try requireNoCompanions(leaf: leaf, in: parentDescriptor)
    let retained = try identity(of: recovery.descriptor)
    var atPath = stat()
    guard
      safeFile(retained), sameFile(recovery.identity, retained),
      fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
      safeFile(atPath), sameFile(retained, atPath),
      try digest(recovery.descriptor) == expectedDigest
    else { throw Error.pathChanged }
    try validate(recovery.descriptor, as: .legacy)
  }

  static func hasValidRecoveryImage(
    leaf: String, parentDescriptor: Int32, expectedDigest: String? = nil,
    expectedIdentity: stat? = nil
  ) -> Bool {
    guard (try? requireNoCompanions(leaf: leaf, in: parentDescriptor)) != nil,
      let recovery = try? openPinnedLeaf(leaf, parentDescriptor: parentDescriptor)
    else { return false }
    defer { Darwin.close(recovery.descriptor) }
    // Publishing by rename changes ctime.  The inode, size, mtime, digest, schema, and final
    // descriptor-to-path binding below are the retained-image identity at this boundary.
    guard expectedIdentity == nil || sameContentIdentity(recovery.identity, expectedIdentity!)
    else {
      return false
    }
    guard expectedDigest == nil || recovery.contentDigest == expectedDigest,
      (try? validate(recovery.descriptor, as: .legacy)) != nil
    else { return false }
    // Validation reads the database after the initial digest.  Re-read the digest at the
    // reporting boundary so a valid recovery image cannot be replaced during validation and
    // still be reported as present.
    guard let postValidationDigest = try? digest(recovery.descriptor),
      expectedDigest == nil || postValidationDigest == expectedDigest
    else {
      return false
    }
    guard (try? requireNoCompanions(leaf: leaf, in: parentDescriptor)) != nil,
      (try? requireFileStillSafe(
        recovery.descriptor, expectedIdentity: recovery.identity,
        expectedDigest: postValidationDigest, leaf: leaf,
        parentDescriptor: parentDescriptor)) != nil
    else { return false }
    return true
  }

  static func scavengeOrphanedTemporaries(
    in destination: Destination, authenticatingAgainst _: PinnedFile
  ) throws {
    let duplicate = dup(destination.parentDescriptor)
    guard duplicate >= 0, let directory = fdopendir(duplicate) else {
      if duplicate >= 0 { Darwin.close(duplicate) }
      throw Error.pathChanged
    }
    defer { closedir(directory) }
    while let entry = readdir(directory) {
      let leaf = withUnsafePointer(to: entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
      }
      guard
        ["recovery", "upgrade", "migration-state"].contains(where: {
          leaf.hasPrefix(destination.temporaryPrefix($0))
        }),
        leaf.hasSuffix(".tmp")
      else { continue }
      // What a killed upgrade was still writing. Nothing was put in place of the ledger (there is
      // no active record), the ledger has just passed its check, and the lease shows that no
      // other upgrade of it is running, so these bytes are only an unfinished copy of it.
      let temporary = try openPinnedLeaf(
        leaf, parentDescriptor: destination.parentDescriptor)
      defer { Darwin.close(temporary.descriptor) }
      let value = try identity(of: temporary.descriptor)
      try requireFileStillSafe(
        temporary.descriptor, expectedIdentity: temporary.identity,
        expectedDigest: temporary.contentDigest, leaf: leaf,
        parentDescriptor: destination.parentDescriptor)
      if value.st_size > 0 {
        try requirePinnedFileBinding(
          temporary, leaf: leaf, parentDescriptor: destination.parentDescriptor)
        guard unlinkat(destination.parentDescriptor, leaf, 0) == 0 else { throw Error.pathChanged }
      }
    }
  }

  static func hasNonemptyUpgradeArtifacts(in destination: Destination) throws -> Bool {
    try hasNonemptyLifecycleTemporaries(
      in: destination, kinds: ["recovery", "upgrade", "migration-state"])
  }

  static func hasNonemptyLifecycleTemporaries(
    in destination: Destination, kinds: [String] = ["recovery", "upgrade", "migration-state"]
  ) throws -> Bool {
    let duplicate = dup(destination.parentDescriptor)
    guard duplicate >= 0, let directory = fdopendir(duplicate) else {
      if duplicate >= 0 { Darwin.close(duplicate) }
      throw Error.pathChanged
    }
    defer { closedir(directory) }
    while let entry = readdir(directory) {
      let leaf = withUnsafePointer(to: entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
      }
      guard kinds.contains(where: { leaf.hasPrefix(destination.temporaryPrefix($0)) }),
        leaf.hasSuffix(".tmp")
      else {
        continue
      }
      let temporary = try openPinnedLeaf(
        leaf, parentDescriptor: destination.parentDescriptor)
      defer { Darwin.close(temporary.descriptor) }
      let value = try identity(of: temporary.descriptor)
      try requirePinnedFileStillSafe(
        temporary, leaf: leaf, parentDescriptor: destination.parentDescriptor)
      if value.st_size > 0 { return true }
    }
    return false
  }

  /// `checkingCurrent: false` only classifies a current-schema file; the caller must then run
  /// the full check itself before trusting it.
  static func inspect(
    _ source: PinnedFile, trustKey: Data? = nil, checkingCurrent: Bool = true
  ) throws -> Inspection {
    let database = try openReadOnlyDatabase(source.descriptor)
    defer { sqlite3_close(database) }
    do {
      return try inspect(
        database, of: source.descriptor, trustKey: trustKey, checkingCurrent: checkingCurrent)
    } catch let error as Error where error == .invalidStore {
      // The checks only see a query that returned nothing, so a locked file or a failing disk
      // would read as a damaged ledger without SQLite's own code.
      throw storageFailure(sqlite3_extended_errcode(database)) ?? error
    }
  }

  static func inspect(
    _ database: OpaquePointer, of descriptor: Int32, trustKey: Data?, checkingCurrent: Bool
  ) throws -> Inspection {
    let version = scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_version'")
    let fingerprint = scalarText(
      database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
    if version == String(CanonicalLedgerSchema.version),
      fingerprint == CanonicalLedgerSchema.fingerprint
    {
      if checkingCurrent {
        try checkingContentsOnce(of: descriptor, as: .current, trustKey: trustKey) {
          try validateDatabase(database, as: .current, trustKey: trustKey)
        }
      } else {
        try validateHeader(database, as: CanonicalLedgerSchema.currentRelease)
      }
      return .current
    }
    if let version, let fingerprint, let versionNumber = Int(version),
      String(versionNumber) == version,
      let release = CanonicalLedgerSchema.lifecycleLegacyRelease(
        version: versionNumber, fingerprint: fingerprint),
      CanonicalLedgerSchema.lifecycleUpgradePath(from: release) != nil
    {
      // Validate only the cheap legacy metadata here. The migration itself runs on disk and
      // checks for room when it starts (#180).
      try checkingContentsOnce(of: descriptor, as: .legacy, trustKey: nil) {
        try validateDatabase(database, as: .legacy)
      }
      return .upgradeRequired
    }
    if scalarInt(database, "PRAGMA application_id") == Int(CanonicalLedgerSchema.applicationID),
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='ledger_identity'")
        == "ledger-atlas-canonical"
    {
      throw Error.unsupportedStore
    }
    throw Error.invalidStore
  }

  /// `.legacy` is any released schema in the upgrade chain, identified by the file's own
  /// version and fingerprint and checked against that release's exact objects.
  enum Schema { case current, legacy }

  static func validate(_ descriptor: Int32, as schema: Schema, trustKey: Data? = nil) throws
  {
    try checkingContentsOnce(of: descriptor, as: schema, trustKey: trustKey) {
      let database = try openReadOnlyDatabase(descriptor)
      defer { sqlite3_close(database) }
      try validateDatabase(database, as: schema, trustKey: trustKey)
    }
  }

  /// Contents that already passed the full check, as the schema, the key and the SHA-256 of every
  /// byte. An upgrade reads the same ledger many times to prove that nothing changed, and a check
  /// of a large one takes most of a minute. The check reads nothing but the bytes and the key, so
  /// the same bytes pass it again. Kept in memory only, and only passes are kept.
  private static let checkedContents = CanonicalLedgerHealth.VerifiedImportGraphs(defaults: nil)

  /// Runs `check` unless these exact bytes passed it before in this run of the app. The bytes are
  /// digested again afterwards, so a file that changed during its check is never remembered.
  static func checkingContentsOnce(
    of descriptor: Int32, as schema: Schema, trustKey: Data?, _ check: () throws -> Void
  ) throws {
    let key = trustKey.map { CanonicalReceiptDigest.hex(SHA256.hash(data: $0)) } ?? "no key"
    let stamp = "\(schema)/\(key)/\(try digest(descriptor))"
    if checkedContents.contains(stamp) { return }
    try check()
    if stamp == "\(schema)/\(key)/\(try digest(descriptor))" { checkedContents.insert(stamp) }
  }

  static func validateDatabase(
    _ database: OpaquePointer, as schema: Schema, trustKey: Data? = nil
  ) throws {
    switch schema {
    case .current:
      try validateDatabase(database, as: CanonicalLedgerSchema.currentRelease, trustKey: trustKey)
    case .legacy:
      guard let release = legacyRelease(of: database) else { throw Error.invalidStore }
      try validateDatabase(database, as: release, trustKey: trustKey)
    }
  }

  static func legacyRelease(of database: OpaquePointer)
    -> CanonicalLedgerSchema.SchemaRelease?
  {
    guard
      let versionText = scalarText(
        database, "SELECT value FROM ledger_meta WHERE key='schema_version'"),
      let version = Int(versionText), String(version) == versionText,
      let fingerprint = scalarText(
        database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
    else { return nil }
    return CanonicalLedgerSchema.lifecycleLegacyRelease(version: version, fingerprint: fingerprint)
  }

  static func validateDatabase(
    _ database: OpaquePointer, as release: CanonicalLedgerSchema.SchemaRelease,
    trustKey: Data? = nil
  ) throws {
    try validateHeader(database, as: release)
    guard
      scalarText(database, "PRAGMA quick_check") == "ok",
      hasNoRows(database, "PRAGMA foreign_key_check"),
      CanonicalLedgerHealth.isHealthy(database, trustKey: trustKey)
    else { throw Error.invalidStore }
  }

  /// The metadata and schema checks: cheap, and independent of the file's size.
  private static func validateHeader(
    _ database: OpaquePointer, as release: CanonicalLedgerSchema.SchemaRelease
  ) throws {
    guard
      scalarInt(database, "PRAGMA application_id") == Int(CanonicalLedgerSchema.applicationID),
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_version'")
        == String(release.version),
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='ledger_identity'")
        == "ledger-atlas-canonical",
      scalarText(database, "SELECT value FROM ledger_meta WHERE key='schema_fingerprint'")
        == release.fingerprint,
      scalarInt(database, "SELECT count(*) FROM ledger_meta") == 3,
      schemaObjects(database) == release.objects
    else { throw Error.invalidStore }
  }

  static func currentImage() throws -> Data {
    var database: OpaquePointer?
    guard sqlite3_open(":memory:", &database) == SQLITE_OK, let database else {
      throw Error.invalidStore
    }
    defer { sqlite3_close(database) }
    guard execute(database, "PRAGMA foreign_keys=ON"),
      execute(database, "PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)")
    else { throw Error.invalidStore }
    for statement in CanonicalLedgerSchema.creationStatements {
      guard execute(database, statement) else { throw Error.invalidStore }
    }
    for (key, value) in CanonicalLedgerSchema.currentRelease.metaRows.sorted(by: { $0.key < $1.key })
    {
      guard execute(database, "INSERT INTO ledger_meta(key, value) VALUES('\(key)', '\(value)')")
      else { throw Error.invalidStore }
    }
    try validateDatabase(database, as: .current)
    return try serialized(database)
  }
}
