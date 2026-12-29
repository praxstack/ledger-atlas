import CSQLite
import CryptoKit
import Foundation
import LedgerCore

/// A persistence boundary for a canonical SQLite handle opened and pinned by its caller.
/// It deliberately does not open paths, create databases, or apply migrations.
public final class LedgerStore {
  public struct LedgerReadSnapshot: Sendable {
    public let accounts: [LedgerAccount]
    public let accountGroups: [LedgerAccountGroup]
    public let transactions: [LedgerTransactionSnapshot]
    public let revisionHistory: [LedgerTransactionRevision]
    public let undisplayedImportedEventCount: Int
    public let categories: [LedgerCategory]
    public let recurrenceRules: [LedgerRecurrenceRule]
    public let budgets: [LedgerBudget]
    /// Closing and due days of the cards that have them (#174).
    public let accountStatements: [LedgerAccountStatement]
    public let goals: [LedgerGoal]
    public let installmentPlans: [LedgerInstallmentPlan]
    public let preservedSource: [LedgerPreservedSourceRecord]
    public let tags: [LedgerTag]
    public let transactionTemplates: [LedgerTransactionTemplate]
    public let memos: [LedgerMemo]
    /// Tag links by revision ID. Revisions without tags are absent.
    public let revisionTags: [String: LedgerTagLinks]

    public init(
      accounts: [LedgerAccount], accountGroups: [LedgerAccountGroup] = [],
      transactions: [LedgerTransactionSnapshot],
      revisionHistory: [LedgerTransactionRevision], undisplayedImportedEventCount: Int,
      categories: [LedgerCategory] = [], recurrenceRules: [LedgerRecurrenceRule] = [],
      budgets: [LedgerBudget] = [], installmentPlans: [LedgerInstallmentPlan] = [],
      preservedSource: [LedgerPreservedSourceRecord] = [], tags: [LedgerTag] = [],
      transactionTemplates: [LedgerTransactionTemplate] = [], memos: [LedgerMemo] = [],
      revisionTags: [String: LedgerTagLinks] = [:],
      accountStatements: [LedgerAccountStatement] = [], goals: [LedgerGoal] = []
    ) {
      self.accountStatements = accountStatements
      self.goals = goals
      self.accounts = accounts
      self.accountGroups = accountGroups
      self.transactions = transactions
      self.revisionHistory = revisionHistory
      self.undisplayedImportedEventCount = undisplayedImportedEventCount
      self.categories = categories
      self.recurrenceRules = recurrenceRules
      self.budgets = budgets
      self.installmentPlans = installmentPlans
      self.preservedSource = preservedSource
      self.tags = tags
      self.transactionTemplates = transactionTemplates
      self.memos = memos
      self.revisionTags = revisionTags
    }

    /// The tags on a revision, empty when it has none.
    public func tags(forRevision revisionID: String) -> LedgerTagLinks {
      revisionTags[revisionID] ?? .empty
    }
  }

  package struct PortablePackageExportSnapshot: Sendable {
    package let ledger: LedgerReadSnapshot
    package let isRepresentable: Bool
    package let hasImportHistory: Bool
    /// Read in the same transaction as `ledger` when the ledger has import history.
    package let importGraph: LedgerImportGraph?
    /// Imported events with no transaction yet. A package can only carry a fully shown ledger.
    package let unmaterializedEventCount: Int
    /// True when the import graph is too large for a package, so it was not read at all.
    package let importGraphTooLarge: Bool
    /// Read in the same transaction as `ledger`, unless there are too many of them.
    package let receipts: [LedgerPackagedReceipt]
    package let receiptsTooLarge: Bool
  }
  public struct SchemaIdentity: Equatable, Sendable {
    public let version: Int
    public let fingerprint: String

    public init(version: Int, fingerprint: String) {
      self.version = version
      self.fingerprint = fingerprint
    }
  }

  public enum Error: Swift.Error, Equatable, Sendable {
    case backupDestinationExists
    case backupPublicationCompleted
    case incompatibleCanonicalStore
    case categoryCycleDetected
    case categoryHasActiveChildren
    case accountGroupHasActiveAccounts
    /// The transaction changed after the caller read it: the expected revision is no longer
    /// current.  Nothing was written; reread and show the latest revision.
    case revisionConflict
    case duplicateTagName
    /// The import plan has conflicts, or the ledger changed after the plan was made. Nothing
    /// was written; plan the import again.
    case importPlanNotApplicable
    /// Not a JPEG, PNG, HEIC or PDF, empty, or over the per-receipt or per-ledger limit.
    case unsupportedReceipt
    /// The receipt was removed. Removed receipts never change again.
    case receiptRemoved
    /// Another connection or app held the ledger's lock past the busy timeout. Nothing was
    /// written; the same request can be tried again.
    case busy
    /// The disk has no room left for the write. Nothing was written.
    case storageFull
    /// Reading or writing the disk failed. The code is SQLite's extended result code, or the
    /// `errno` of a backup's own file copy.
    case ioFailure(code: Int32)
    /// A Ledger Atlas ledger saved with another schema version than this build's.
    case schemaMismatch
    /// Any other SQLite failure, by its extended result code.
    case sqliteFailure(code: Int32)
    /// A package with import history needs this Mac to hold the ledger's receipt key, which
    /// iCloud Keychain carries between Macs. Nothing was written.
    case importGraphKeyMissing
    /// A package with import history was written by a different canonical schema. Nothing was
    /// written.
    case importGraphSchemaMismatch
    /// A package with import history did not rebuild the ledger it was exported from. Nothing
    /// was written.
    case importGraphMismatch
    /// The ledger holds imported history, and its receipt key is not on this Mac (a new Mac,
    /// a wiped container, a lost Keys folder). Nothing is damaged; the key has to come back
    /// first (#182).
    case receiptKeyMissing
    /// A refund pays back more than is left of the expense it was made from. Nothing was written.
    case refundOverLimit
    /// The expense would cost less than has already been refunded of it, or use another
    /// currency. Nothing was written.
    case refundedMoreThanCost
    /// The expense was closed, or stopped being an expense, while a refund made from it is
    /// open. Nothing was written.
    case expenseHasRefund

    /// The Mac stopped the work (a lock, a full disk, a failed read or write). The ledger
    /// itself was not found to be wrong, so it must never be called damaged.
    package var isStorageFailure: Bool {
      switch self {
      case .busy, .storageFull, .ioFailure: true
      default: false
      }
    }
  }

  package enum MutationTestPhase: Equatable, Sendable {
    case afterRecoveryJournalAuthenticated
    case afterPinnedOpen
    case afterBeginImmediate
    case afterMutationWrite
    case afterInsertingTransaction
    case afterApplyingExportCore
    case afterReadSnapshotCoreRead
    case afterPortableExportSnapshotRead
  }

  package typealias MutationTestHook = (MutationTestPhase) throws -> Void

  package enum BackupTestPhase: Equatable, Sendable {
    case afterTemporaryFileCreated
    case afterTemporaryFileValidated
    case beforeDestinationPublication
    case afterDestinationCopyBeforeValidation
    case afterDestinationPublished
  }

  package typealias BackupTestHook = (BackupTestPhase) throws -> Void

  public struct Transaction {
    fileprivate let database: OpaquePointer
  }

  public enum MutationStatus: Sendable { case committed, unchanged }

  public struct CreateTransactionRequest: Sendable {
    package let idempotencyKey: String
    package let draft: LedgerTransactionDraft
    package let createdAt: UTCInstant
    package let tags: LedgerTagLinks

    package init(
      idempotencyKey: String, draft: LedgerTransactionDraft, createdAt: UTCInstant,
      tags: LedgerTagLinks = .empty
    ) {
      self.idempotencyKey = idempotencyKey
      self.draft = draft
      self.createdAt = createdAt
      self.tags = tags
    }
  }

  public struct CorrectTransactionRequest: Sendable {
    package let transactionID: String
    package let expectedCurrentRevisionID: String
    package var draft: LedgerTransactionDraft
    package let createdAt: UTCInstant
    /// The new revision's tags. Nil keeps the tags of the revision being corrected.
    package let tags: LedgerTagLinks?

    package init(
      transactionID: String, expectedCurrentRevisionID: String, draft: LedgerTransactionDraft,
      createdAt: UTCInstant, tags: LedgerTagLinks? = nil
    ) {
      self.transactionID = transactionID
      self.expectedCurrentRevisionID = expectedCurrentRevisionID
      self.draft = draft
      self.createdAt = createdAt
      self.tags = tags
    }
  }

  public struct TombstoneTransactionRequest: Sendable {
    package let transactionID: String
    package let expectedCurrentRevisionID: String
    package let createdAt: UTCInstant
    /// What the entry says from this step on. Nil keeps what it says.
    package let draft: LedgerTransactionDraft?

    package init(
      transactionID: String, expectedCurrentRevisionID: String, createdAt: UTCInstant,
      draft: LedgerTransactionDraft? = nil
    ) {
      self.transactionID = transactionID
      self.expectedCurrentRevisionID = expectedCurrentRevisionID
      self.createdAt = createdAt
      self.draft = draft
    }
  }

  /// Reopening names the closed revision it goes on top of, as closing names the open one.
  public typealias ReopenTransactionRequest = TombstoneTransactionRequest

  public struct MutationResult: Sendable {
    package let status: MutationStatus
    package let revision: LedgerTransactionRevision
  }

  let database: OpaquePointer
  private let pinnedIdentity: stat?
  let url: URL?
  private let isMutable: Bool
  private let pinnedWriterRegistration: UnsafeMutableRawPointer?
  let mutationTestHook: MutationTestHook?
  /// The tables this connection has written since its last verified save.
  private let writeWatch: TableWriteWatch?
  /// When the import graph was last fully replayed on this connection. A write that leaves it
  /// unchanged skips the replay, which on a large import is most of a save's time.
  private var importGraphVerifiedAt: CanonicalLedgerHealth.ImportGraphMark?
  /// The preserved source rows, which only an import writes, from the last committed read.
  /// On a large import they are most of a snapshot's time, and every screen refresh takes one.
  private var preservedSourceCache: PreservedSourceCache?
  /// The core snapshot from the last full read or checked save, with the file state it read.
  /// Reading it again is most of a save's time on a large ledger, and an unchanged file gives
  /// the same snapshot.
  private var coreSnapshotCache: CoreSnapshotCache?
  /// The file as fully checked at open, or as the last checked save on top of it left it. Nil
  /// once anything else may have written it.
  private var trustedFile: TrustedFile?

  private struct TrustedFile {
    var identity: stat
    /// Whether the volume keeps nanosecond change times, so that any write moves them.
    let fineTimestamps: Bool
    let stamper: LedgerFileStamper

    /// Whether the file still has `identity`, so nothing has written it since.
    func isIntact(at url: URL) -> Bool {
      var current = stat()
      return lstat(url.path, &current) == 0 && LedgerStore.sameFile(identity, current)
        && (fineTimestamps || identity.st_ctimespec.tv_sec + 2 < time(nil))
    }
  }

  private struct CoreSnapshotCache {
    let state: FileState
    let snapshot: LedgerReadSnapshot
  }

  /// What can change the rows a snapshot reads: another connection's commit (`data_version`),
  /// a row written on this one, even by a trigger or in a rolled-back transaction
  /// (`total_changes()`), or a schema change (`schema_version`).
  private struct FileState: Equatable {
    let dataVersion: Int64
    let totalChanges: Int64
    let schemaVersion: Int64
  }

  private static func fileState(of database: OpaquePointer) -> FileState? {
    guard let dataVersion = scalarInt("PRAGMA data_version", on: database),
      let totalChanges = scalarInt("SELECT total_changes()", on: database),
      let schemaVersion = scalarInt("PRAGMA schema_version", on: database)
    else { return nil }
    return FileState(
      dataVersion: Int64(dataVersion), totalChanges: Int64(totalChanges),
      schemaVersion: Int64(schemaVersion))
  }

  /// The cached core snapshot, if nothing has changed since it was read.
  private func cachedCoreSnapshot() -> LedgerReadSnapshot? {
    guard let cache = coreSnapshotCache, let state = Self.fileState(of: database),
      cache.state == state
    else { return nil }
    return cache.snapshot
  }

  /// Keeps `snapshot` only if the file state was the same before and after it was read, so no
  /// other commit can have landed in between.
  private func rememberCoreSnapshot(
    _ snapshot: LedgerReadSnapshot, readFrom before: FileState?
  ) {
    guard let before, Self.fileState(of: database) == before else {
      coreSnapshotCache = nil
      return
    }
    coreSnapshotCache = CoreSnapshotCache(state: before, snapshot: snapshot)
  }

  private struct PreservedSourceCache {
    let mark: CanonicalLedgerHealth.ImportGraphMark
    let importGraphWrites: Int
    let rows: [LedgerPreservedSourceRecord]
  }

  /// Internal seam for the future pinned canonical opener and typed mutation implementation.
  init(takingOwnershipOfValidatedCanonicalDatabase database: OpaquePointer?) throws {
    guard let database else { throw Error.incompatibleCanonicalStore }
    do {
      try Self.execute("PRAGMA foreign_keys=ON", on: database)
      guard Self.scalarInt("PRAGMA foreign_keys", on: database) == 1 else {
        throw Error.incompatibleCanonicalStore
      }
      try Self.validateCanonicalSchema(on: database)
      importGraphVerifiedAt = try CanonicalLedgerHealth.validate(database)
      self.database = database
      pinnedIdentity = nil
      url = nil
      isMutable = true
      pinnedWriterRegistration = nil
      mutationTestHook = nil
      writeWatch = TableWriteWatch(watching: database)
    } catch {
      sqlite3_close(database)
      throw Error.incompatibleCanonicalStore
    }
  }

  deinit {
    if writeWatch != nil { sqlite3_update_hook(database, nil, nil) }
    if let pinnedWriterRegistration {
      _ = csqlite_close_pinned(database, pinnedWriterRegistration)
    } else {
      sqlite3_close(database)
    }
  }

  public var schemaIdentity: SchemaIdentity {
    .init(version: CanonicalLedgerSchema.version, fingerprint: CanonicalLedgerSchema.fingerprint)
  }

  func performAtomically<T>(_ body: (Transaction) throws -> T) throws -> T {
    try Self.execute("BEGIN IMMEDIATE", on: database)
    do {
      let value = try body(Transaction(database: database))
      try Self.execute("COMMIT", on: database)
      return value
    } catch {
      _ = try? Self.execute("ROLLBACK", on: database)
      throw error
    }
  }

  /// How long a statement waits for another connection's lock before failing as busy. The app
  /// loads a ledger on a background connection while the editor saves through its own, so
  /// without a wait one of them fails outright whenever the two meet.
  static let busyTimeoutMilliseconds: Int32 = 5_000

  public static func openReadOnly(at url: URL) throws -> LedgerStore {
    try openReadOnly(at: url, trustKey: nil)
  }

  /// Installs the receipt key from a recovery key file made on another Mac, after checking
  /// that the file was made for the ledger at `url` and that its key opens it (#182).
  ///
  /// A different key already on this Mac is replaced only when it opens neither this ledger nor
  /// any of `others`, the recovery key opens this one, and the person agreed (`replacing`).
  /// Without that agreement the call throws `storedKeyIsWrong`; a stored key that still opens a
  /// ledger gives `conflictingKeys` (#226).
  ///
  /// A replacement cut short leaves the right key in one place and the old one in another.
  /// Choosing the recovery key again finds the old copy and finishes it.
  package static func installRecoveryKey(
    _ file: Data, for url: URL, replacing: Bool = false, keepingKeyFor others: [URL] = []
  ) throws {
    let candidate = try LedgerReceiptTrust.recoveryKey(from: file, for: url)
    if let existing = try LedgerReceiptTrust.key(for: url, create: false) {
      let wrong = Set([existing] + (try LedgerReceiptTrust.storedKeys(account: candidate.account)))
        .subtracting([candidate.key])
      if wrong.isEmpty { return }
      guard wrong.allSatisfy({ signaturesFail(at: url, trustKey: $0) }) else {
        throw LedgerReceiptTrustError.conflictingKeys
      }
      try requireOpens(candidate.key, ledgerAt: url)
      // Two ledgers made from the same backup share one key account.
      for other in others where !sameLedgerFile(other, url) {
        guard (try? LedgerReceiptTrust.recoveryKey(from: file, for: other)) != nil else { continue }
        guard wrong.allSatisfy({ signaturesFail(at: other, trustKey: $0) }) else {
          throw LedgerReceiptTrustError.conflictingKeys
        }
      }
      guard replacing else { throw LedgerReceiptTrustError.storedKeyIsWrong }
      try LedgerReceiptTrust.replaceKeys(
        wrong, with: candidate.key, account: candidate.account)
      return
    }
    try requireOpens(candidate.key, ledgerAt: url)
    try LedgerReceiptTrust.installRecoveryKey(candidate.key, account: candidate.account)
  }

  /// True when this Mac has a receipt key for the ledger and the receipt signatures it checks are
  /// the only thing wrong: the key is an old or different one, or the import record was changed.
  /// Never makes a ledger openable; it only decides what the person is told (#226).
  package static func receiptKeyDoesNotMatch(at url: URL) -> Bool {
    guard let key = try? LedgerReceiptTrust.key(for: url, create: false) else { return false }
    return signaturesFail(at: url, trustKey: key)
  }

  /// True only when the ledger can be read, `trustKey` doesn't open it, and everything but the
  /// receipt signatures is sound. A ledger that can't be read says nothing about the key.
  private static func signaturesFail(at url: URL, trustKey: Data) -> Bool {
    if let fit = fitForOlderLedger(trustKey, at: url) { return fit == .wrong }
    do {
      _ = try openReadOnly(at: url, trustKey: trustKey, wrongKeyIsMissing: true)
      return false
    } catch { return error as? Error == .receiptKeyMissing }
  }

  private static func requireOpens(_ key: Data, ledgerAt url: URL) throws {
    if let fit = fitForOlderLedger(key, at: url) {
      guard fit == .right else { throw Error.incompatibleCanonicalStore }
    } else {
      _ = try openReadOnly(at: url, trustKey: key)
    }
  }

  /// How `key` fits a ledger saved by an earlier version, which can't be opened until it is
  /// upgraded, and can't be upgraded without its key. The upgrade checks the rest of the file.
  /// Nil for a ledger of this version, or one that can't be read.
  private static func fitForOlderLedger(_ key: Data, at url: URL) -> LedgerReceiptTrust.KeyFit? {
    guard (try? validateNoSQLiteCompanions(at: url)) != nil else { return nil }
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard
      sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        || {
          sqlite3_close(database)
          database = nil
          return sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        }(), let database,
      sqlite3_exec(database, "PRAGMA query_only=1", nil, nil, nil) == SQLITE_OK,
      let version = scalarInt(
        "SELECT CAST(value AS INTEGER) FROM ledger_meta WHERE key='schema_version'", on: database),
      version < CanonicalLedgerSchema.version
    else { return nil }
    return LedgerReceiptTrust.fit(of: key, on: database)
  }

  private static func sameLedgerFile(_ left: URL, _ right: URL) -> Bool {
    var first = stat()
    var second = stat()
    return stat(left.path, &first) == 0 && stat(right.path, &second) == 0
      && first.st_dev == second.st_dev && first.st_ino == second.st_ino
  }

  /// `suppliedKey` checks the ledger with a key that is not on this Mac yet. `wrongKeyIsMissing`
  /// reports a ledger that only that key's signatures refuse as `receiptKeyMissing`.
  private static func openReadOnly(
    at url: URL, trustKey suppliedKey: Data?, wrongKeyIsMissing: Bool = false
  ) throws -> LedgerStore {
    try validateNoSQLiteCompanions(at: url)
    // Prefer a read-write description even though SQLite opens this connection read-only. With a
    // read-only one, a save on another connection in this process intermittently failed to take
    // its write lock (SQLITE_IOERR_LOCK, errno EBADF) on macOS: 3 to 7 of 25 stress runs of the
    // journey tests, against 0 of 25 with this. A file the process can only read falls back.
    var descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    if descriptor < 0 { descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) }
    guard descriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    var identity = stat()
    var atPath = stat()
    guard fstat(descriptor, &identity) == 0, lstat(url.path, &atPath) == 0,
      sameFile(identity, atPath), isSafeCanonicalFile(identity)
    else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    let sqliteDescriptor = dup(descriptor)
    guard sqliteDescriptor >= 0 else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(sqliteDescriptor)?mode=ro"
    let openResult = sqlite3_open_v2(
      uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
    Darwin.close(sqliteDescriptor)
    Darwin.close(descriptor)
    guard openResult == SQLITE_OK, let database, sqlite3_db_readonly(database, "main") == 1 else {
      if database != nil { sqlite3_close(database) }
      throw Error.incompatibleCanonicalStore
    }
    sqlite3_busy_timeout(database, Self.busyTimeoutMilliseconds)
    var trustKey: Data?
    var keyLookedUp = false
    do {
      // HAS_MOVED is not meaningful for a standard VFS opened through a file descriptor.
      // The descriptor was authenticated before opening and the path is revalidated below.
      try validateCanonicalSchema(on: database)
      trustKey = try suppliedKey ?? LedgerReceiptTrust.key(for: url, create: false)
      keyLookedUp = true
      try CanonicalLedgerHealth.validate(database, trustKey: trustKey, remembering: .shared)
      try validatePath(url, matches: identity)
      try validateNoSQLiteCompanions(at: url)
      return LedgerStore(database: database, identity: identity, url: url)
    } catch {
      let failure = reported(error, on: database)
      let keyMissing =
        failure == .incompatibleCanonicalStore && keyLookedUp
        && (trustKey == nil || wrongKeyIsMissing)
        && failedOnlyForMissingKey(database)
      sqlite3_close(database)
      throw keyMissing ? Error.receiptKeyMissing : failure
    }
  }

  /// A ledger with an import receipt can't be fully checked without its receipt key. A failed
  /// check with no key on this Mac is reported as the missing key, not as damage, when the
  /// ledger has a receipt and passes everything but the receipt signatures.
  private static func failedOnlyForMissingKey(_ database: OpaquePointer) -> Bool {
    (scalarInt("SELECT count(*) FROM main.import_receipt", on: database) ?? 0) > 0
      && (try? validateCanonicalSchema(on: database)) != nil
      && CanonicalLedgerHealth.passesAllButReceiptSignatures(database)
  }

  public static func openForMutation(at url: URL) throws -> LedgerStore {
    try openForMutation(at: url, expectedIdentity: nil, testing: nil)
  }

  private typealias CheckedRead = (
    mark: CanonicalLedgerHealth.ImportGraphMark, snapshot: LedgerReadSnapshot
  )

  /// `contentDigest` is the SHA-256 of the file's bytes, read by the caller while the file had
  /// `expectedIdentity`, whose change time is old enough that any later write would move it.
  /// When this build has already fully checked those exact bytes under the ledger's trust key
  /// (a stamp in `verifiedFiles`), and the file still has that identity once the check holds
  /// its read lock, the slow checks are skipped.
  package static func openForMutation(
    at url: URL, expectedIdentity: stat? = nil, contentDigest: String? = nil,
    verifiedFiles: CanonicalLedgerHealth.VerifiedImportGraphs = CanonicalLedgerHealth.verifiedFiles,
    testing mutationTestHook: MutationTestHook?
  ) throws -> LedgerStore {
    if let expectedIdentity { try validatePath(url, matches: expectedIdentity) }
    let recoveryJournalDescriptor = try openRecoveryJournal(at: url)
    defer {
      if let recoveryJournalDescriptor { Darwin.close(recoveryJournalDescriptor) }
    }
    try mutationTestHook?(.afterRecoveryJournalAuthenticated)
    let descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    var identity = stat()
    var atPath = stat()
    guard fstat(descriptor, &identity) == 0, lstat(url.path, &atPath) == 0,
      sameFile(identity, atPath), isSafeCanonicalFile(identity),
      expectedIdentity.map({ sameFile($0, identity) }) ?? true
    else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    // The full schema and health check runs once, below, on the pinned connection this store
    // keeps. A separate read-only pass first would repeat a check that takes most of the time
    // to open a large ledger; the recovery-journal path has always relied on the pinned check.
    let parentURL = url.deletingLastPathComponent()
    let parentDescriptor = Darwin.open(
      parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parentDescriptor >= 0 else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    defer { Darwin.close(parentDescriptor) }
    let leaf = url.lastPathComponent
    var atParent = stat()
    guard !leaf.isEmpty,
      fstatat(parentDescriptor, leaf, &atParent, AT_SYMLINK_NOFOLLOW) == 0,
      sameFile(identity, atParent)
    else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var retainedIdentity = stat()
    var retainedAtParent = stat()
    guard fstat(descriptor, &retainedIdentity) == 0,
      fstatat(parentDescriptor, leaf, &retainedAtParent, AT_SYMLINK_NOFOLLOW) == 0,
      sameFile(identity, retainedIdentity), sameFile(retainedIdentity, retainedAtParent),
      isSafeCanonicalFile(retainedIdentity),
      expectedIdentity.map({ sameFile($0, retainedIdentity) }) ?? true
    else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var database: OpaquePointer?
    var registration: UnsafeMutableRawPointer?
    let openResult = url.path.withCString { path in
      leaf.withCString { leaf in
        csqlite_open_pinned_rw(
          path, descriptor, parentDescriptor, recoveryJournalDescriptor ?? -1, leaf, &database,
          &registration)
      }
    }
    let fineTimestamps = csqlite_has_fine_timestamps(descriptor) == 1
    Darwin.close(descriptor)
    guard
      openResult == SQLITE_OK, let database, let registration
    else {
      throw Error.incompatibleCanonicalStore
    }
    sqlite3_busy_timeout(database, busyTimeoutMilliseconds)
    var trustKey: Data?
    var keyLookedUp = false
    do {
      try mutationTestHook?(.afterPinnedOpen)
      try execute("PRAGMA foreign_keys=ON", on: database)
      try overwriteDeletedContent(on: database)
      // Each commit reaches the disk itself, not just its cache, as the journal's folder
      // already does (`csqlite_sync_directory`).
      try execute("PRAGMA fullfsync=ON", on: database)
      guard scalarInt("PRAGMA foreign_keys", on: database) == 1,
        scalarInt("PRAGMA fullfsync", on: database) == 1
      else {
        throw Error.incompatibleCanonicalStore
      }
      try validateCanonicalJournalMode(on: database)
      trustKey = try LedgerReceiptTrust.key(for: url, create: false)
      keyLookedUp = true
      // A file with the same inode, size, modification and change time as when it was digested
      // still has the digested bytes: any write moves its change time (the caller only passes a
      // digest for a file whose change time is old enough for that to hold), and only a change
      // to the system clock could set it back.
      func stillDigested() -> Bool {
        var current = stat()
        return expectedIdentity.map { lstat(url.path, &current) == 0 && sameFile($0, current) }
          ?? false
      }
      let fileStamp = contentDigest.flatMap { digest in
        trustKey.flatMap {
          CanonicalLedgerHealth.verifiedFileStamp(contentDigest: digest, trustKey: $0)
        }
      }
      // A remembered file is checked in one read transaction, so nothing can write it between
      // proving its bytes are the digested ones and reading them.
      try execute("BEGIN", on: database)
      var verified: (state: FileState?, checked: CheckedRead)?
      do {
        try validateCanonicalSchema(
          on: database, checkingForeignKeys: false, checkingIntegrity: false)
        // The reads above hold the shared lock, so the file can't change while this one reads.
        if let fileStamp, verifiedFiles.contains(fileStamp), stillDigested() {
          verified = (
            fileState(of: database),
            try CanonicalLedgerHealth.validateReading(
              database, trustKey: trustKey, remembering: .shared, fileAlreadyVerified: true)
          )
        }
        try execute("COMMIT", on: database)
      } catch {
        let failure = reported(error, on: database)
        sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
        throw failure
      }
      let stateBeforeCheck: FileState?
      let checked: CheckedRead
      if let verified {
        (stateBeforeCheck, checked) = verified
      } else {
        // The full check keeps its own transactions, so a save on another connection never
        // waits for the whole check.
        try validateCanonicalSchema(on: database)
        stateBeforeCheck = fileState(of: database)
        checked = try CanonicalLedgerHealth.validateReading(
          database, trustKey: trustKey, remembering: .shared)
      }
      try validateMutablePath(url, matches: identity)
      try validateNoSQLiteCompanions(at: url)
      // Remember the bytes only if nothing wrote the file from its digest to the end of the
      // check, so the bytes checked are the bytes digested.
      // The file is trusted from here on only if the bytes checked (or remembered) are the
      // digested ones; saves then keep it trusted and remember each result (`LedgerFileStamper`).
      let trusted = fileStamp != nil && (verified != nil || stillDigested())
      if verified == nil, trusted, let fileStamp { verifiedFiles.insert(fileStamp) }
      let store = LedgerStore(
        mutableDatabase: database, identity: identity, url: url,
        registration: registration, mutationTestHook: mutationTestHook,
        importGraphVerifiedAt: checked.mark,
        trustedFile: trusted
          ? expectedIdentity.map {
            TrustedFile(
              identity: $0, fineTimestamps: fineTimestamps,
              stamper: LedgerFileStamper(
                url: url, verifiedFiles: verifiedFiles, fineTimestamps: fineTimestamps))
          } : nil)
      store.rememberCoreSnapshot(checked.snapshot, readFrom: stateBeforeCheck)
      return store
    } catch {
      let failure = reported(error, on: database)
      let keyMissing =
        failure == .incompatibleCanonicalStore && keyLookedUp && trustKey == nil
        && failedOnlyForMissingKey(database)
      _ = csqlite_close_pinned(database, registration)
      throw keyMissing ? Error.receiptKeyMissing : failure
    }
  }

  /// The idempotency key of the newest import committed to this ledger, or nil when it has
  /// none. The import balance receipt (#172) records it, so a receipt is shown only beside the
  /// import that made it.
  public func latestImportID() -> String? {
    Self.scalarText(
      "SELECT idempotency_key FROM main.import_receipt ORDER BY rowid DESC LIMIT 1", on: database)
  }

  public func readSnapshot() throws -> LedgerReadSnapshot {
    do {
      try Self.execute("BEGIN", on: database)
      let snapshot = try readSnapshotContents(reusingPreservedSource: true)
      try Self.execute("COMMIT", on: database)
      if let descriptor = pinnedIdentity, let url {
        if isMutable {
          try Self.validateMutablePath(url, matches: descriptor)
        } else {
          try Self.validatePath(url, matches: descriptor)
        }
        try Self.validateNoSQLiteCompanions(at: url)
      }
      return snapshot
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  /// The package encoder consumes this one coherent SQLite read view; no export decision may
  /// inspect a later database state.
  ///
  /// The import graph is sized with SQL first and only read when it can fit in a package of
  /// `maximumPayloadBytes`: a real imported ledger can hold a million graph rows and hundreds of
  /// megabytes of preserved payloads, which must not be loaded just to be refused.
  package func portablePackageExportSnapshot(maximumPayloadBytes: Int = .max) throws
    -> PortablePackageExportSnapshot
  {
    do {
      try Self.execute("BEGIN", on: database)
      let snapshot = try readSnapshotContents(forPortableExport: true)
      guard
        let importReceiptCount = Self.scalarInt(
          "SELECT count(*) FROM main.import_receipt", on: database)
      else { throw Error.incompatibleCanonicalStore }
      // Legacy preservation metadata lives in ledger_meta, which no package carries.
      guard
        let legacyPreservation = Self.scalarInt(
          "SELECT count(*) FROM main.ledger_meta WHERE key='source_preservation_v1'",
          on: database)
      else { throw Error.incompatibleCanonicalStore }
      let representable =
        try Self.portablePackageExportIsRepresentable(on: database) && legacyPreservation == 0
      let importGraphTooLarge =
        try importReceiptCount > 0
        && !Self.importGraphFits(maximumPayloadBytes: maximumPayloadBytes, on: database)
      let importGraph =
        importReceiptCount > 0 && !importGraphTooLarge
        ? try Self.readImportGraph(on: database) : nil
      // A package holds them as base64, 4 characters for every 3 bytes.
      let receiptsTooLarge =
        Self.receiptBytesTotal(on: database) / 3 * 4 > maximumPayloadBytes
      let receipts =
        try receiptsTooLarge
        ? []
        : Self.loadReceiptAttachments(on: database).map {
          LedgerPackagedReceipt(attachment: $0, bytes: try storedReceiptBytes($0.id))
        }
      guard
        let unmaterialized = Self.scalarInt(
          "SELECT count(*) FROM main.economic_event e WHERE NOT EXISTS (SELECT 1 FROM main.ledger_transaction_source_literal l WHERE l.field IN ('import.eventID', 'import.eventID.debit', 'import.eventID.credit') AND l.literal=e.event_id)",
          on: database)
      else { throw Error.incompatibleCanonicalStore }
      try Self.execute("COMMIT", on: database)
      if let descriptor = pinnedIdentity, let url {
        if isMutable {
          try Self.validateMutablePath(url, matches: descriptor)
        } else {
          try Self.validatePath(url, matches: descriptor)
        }
        try Self.validateNoSQLiteCompanions(at: url)
      }
      return .init(
        ledger: snapshot, isRepresentable: representable,
        hasImportHistory: importReceiptCount > 0, importGraph: importGraph,
        unmaterializedEventCount: unmaterialized, importGraphTooLarge: importGraphTooLarge,
        receipts: receipts, receiptsTooLarge: receiptsTooLarge)
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  /// `reusingPreservedSource` only from a read transaction this store began itself, so the
  /// rows it caches are committed ones.
  func readSnapshotContents(
    forPortableExport: Bool = false, reusingPreservedSource: Bool = false,
    includingPreservedSource: Bool = true
  ) throws -> LedgerReadSnapshot {
    let snapshot: LedgerReadSnapshot
    if reusingPreservedSource, let cached = cachedCoreSnapshot() {
      snapshot = cached
    } else {
      let stateBeforeRead = Self.fileState(of: database)
      snapshot = try CanonicalLedgerHealth.readSnapshot(database)
      if reusingPreservedSource {
        rememberCoreSnapshot(snapshot, readFrom: stateBeforeRead)
      }
    }
    try mutationTestHook?(
      forPortableExport ? .afterPortableExportSnapshotRead : .afterReadSnapshotCoreRead)
    let importedCount =
      Self.scalarInt("SELECT count(*) FROM main.economic_event", on: database) ?? -1
    guard importedCount >= 0 else { throw Error.incompatibleCanonicalStore }
    return .init(
      accounts: snapshot.accounts, accountGroups: snapshot.accountGroups,
      transactions: snapshot.transactions,
      revisionHistory: snapshot.revisionHistory,
      undisplayedImportedEventCount: importedCount,
      categories: snapshot.categories,
      recurrenceRules: try Self.loadRecurrenceRules(on: database),
      budgets: try Self.loadBudgets(on: database),
      installmentPlans: try Self.loadInstallmentPlans(on: database),
      preservedSource: !includingPreservedSource
        ? [] : reusingPreservedSource
          ? try cachedPreservedSource() : try Self.loadPreservedSource(on: database),
      tags: try Self.loadTags(on: database),
      transactionTemplates: try Self.loadTransactionTemplates(on: database),
      memos: try Self.loadMemos(on: database),
      revisionTags: try Self.loadRevisionTags(on: database),
      accountStatements: try Self.loadAccountStatements(on: database),
      goals: try Self.loadGoals(on: database))
  }

  /// Preserved source rows live in import-only tables and `ledger_meta`. They are reloaded when
  /// another connection committed (`data_version`), when this connection wrote any of those
  /// tables, even in a transaction it rolled back, or when a row count or meta row differs
  /// (which also covers a whole-table delete the update hook does not report).
  private func cachedPreservedSource() throws -> [LedgerPreservedSourceRecord] {
    let mark: CanonicalLedgerHealth.ImportGraphMark
    do { mark = try CanonicalLedgerHealth.importGraphMark(database) } catch {
      throw Error.incompatibleCanonicalStore
    }
    let writes = writeWatch?.importGraphWrites ?? 0
    if let cache = preservedSourceCache, cache.mark == mark, cache.importGraphWrites == writes {
      return cache.rows
    }
    let rows = try Self.loadPreservedSource(on: database)
    preservedSourceCache = PreservedSourceCache(mark: mark, importGraphWrites: writes, rows: rows)
    return rows
  }

  func validateBoundPath() throws {
    guard let pinnedIdentity, let url else { return }
    if isMutable {
      try Self.validateMutablePath(url, matches: pinnedIdentity)
    } else {
      try Self.validatePath(url, matches: pinnedIdentity)
    }
  }

  package func matchesPinnedInode(_ expected: stat) -> Bool {
    pinnedIdentity.map { Self.sameInode($0, expected) } == true
  }

  private init(database: OpaquePointer, identity: stat, url: URL) {
    self.database = database
    pinnedIdentity = identity
    self.url = url
    isMutable = false
    pinnedWriterRegistration = nil
    mutationTestHook = nil
    writeWatch = nil
    importGraphVerifiedAt = nil
  }

  private init(
    mutableDatabase database: OpaquePointer, identity: stat, url: URL,
    registration: UnsafeMutableRawPointer, mutationTestHook: MutationTestHook?,
    importGraphVerifiedAt: CanonicalLedgerHealth.ImportGraphMark, trustedFile: TrustedFile?
  ) {
    self.trustedFile = trustedFile
    self.database = database
    pinnedIdentity = identity
    self.url = url
    isMutable = true
    pinnedWriterRegistration = registration
    self.mutationTestHook = mutationTestHook
    self.importGraphVerifiedAt = importGraphVerifiedAt
    writeWatch = TableWriteWatch(watching: database)
  }

  /// `trustIdentity` names the receipt key for a write that adds the ledger's first receipt,
  /// which the file on disk cannot name until the transaction commits.
  package func mutate(
    trustIdentity: String? = nil, _ body: (LedgerReadSnapshot) throws -> MutationResult
  ) throws -> MutationResult {
    try validateMutationIdentity(requiringNoCompanions: true)
    let writtenBefore = writeWatch?.writtenTables ?? []
    // A background check of the file holds a read lock for seconds; a save always wins.
    trustedFile?.stamper.cancel()
    try Self.execute("BEGIN IMMEDIATE", on: database)
    do {
      try mutationTestHook?(.afterBeginImmediate)
      // `data_version` moves only when another connection commits. If it hasn't since this
      // connection last verified the file, every row since then went in through a checked save
      // with foreign keys enforced, so the whole-file key check need not run again.
      let fileUnchanged =
        writeWatch?.writtenTables.isEmpty == true
        && importGraphVerifiedAt.map { $0.dataVersion == Self.dataVersion(of: database) } == true
      // The write lock taken above keeps other SQLite connections out until this commits.
      let stillTrusted = fileUnchanged && url.map { trustedFile?.isIntact(at: $0) == true } == true
      // The same goes for SQLite's own structure check: the file was checked when it was
      // opened, and every page since then was written by this connection's checked saves.
      try Self.validateCanonicalSchema(
        on: database, checkingForeignKeys: !fileUnchanged, checkingIntegrity: !fileUnchanged)
      let snapshot = try cachedCoreSnapshot() ?? CanonicalLedgerHealth.readSnapshot(database)
      let result = try body(snapshot)
      try mutationTestHook?(.afterMutationWrite)
      let stateAfterWrite = Self.fileState(of: database)
      let checked = try CanonicalLedgerHealth.validateReading(
        database,
        trustKey: try self.url.flatMap {
          try LedgerReceiptTrust.key(for: $0, create: false, stableIdentity: trustIdentity)
        }, verifyingReceiptImages: false,
        importGraphVerifiedAt: fileUnchanged && writeWatch?.wroteImportGraph == false
          ? importGraphVerifiedAt : nil)
      let mark = checked.mark
      // Foreign keys are enforced on this connection (checked at open, and the setting can't
      // change inside a transaction), so a key check of the tables this save wrote is enough.
      let foreignKeyChecks =
        fileUnchanged
        ? (writeWatch?.writtenTables ?? []).sorted().map {
          "PRAGMA main.foreign_key_check(\"\($0)\")"
        }
        : ["PRAGMA foreign_key_check"]
      for check in foreignKeyChecks where !Self.hasNoRows(check, on: database) {
        throw Error.incompatibleCanonicalStore
      }
      try validateMutationIdentity(requiringNoCompanions: false)
      let versionBeforeCommit = Self.dataVersion(of: database)
      try Self.execute("COMMIT", on: database)
      importGraphVerifiedAt = mark
      writeWatch?.reset()
      // The identity this save left: still the pinned file, and with no other connection's
      // commit between this one and reading it.
      var afterCommit = stat()
      if stillTrusted, let url, let pinnedIdentity, lstat(url.path, &afterCommit) == 0,
        Self.sameInode(pinnedIdentity, afterCommit),
        versionBeforeCommit != nil, Self.dataVersion(of: database) == versionBeforeCommit
      {
        trustedFile?.identity = afterCommit
        trustedFile?.stamper.schedule(afterCommit)
      } else {
        trustedFile?.stamper.cancel()
        trustedFile = nil
      }
      rememberCoreSnapshot(checked.snapshot, readFrom: stateAfterWrite)
      return result
    } catch {
      let failure = Self.reported(error, on: database)
      // A rolled-back save leaves nothing behind, so forget the tables it wrote; otherwise one
      // refused save would send the next save down the full check.
      if (try? Self.execute("ROLLBACK", on: database)) != nil {
        writeWatch?.restore(writtenBefore)
      }
      throw failure
    }
  }

  /// Tests: the background check that remembers this store's file, if the store trusts it.
  package var fileStamper: LedgerFileStamper? { trustedFile?.stamper }

  /// Tests: remember the file as the last save left it now, instead of after the quiet delay.
  /// False when the file isn't trusted or no longer has that identity.
  package func rememberFileNow() -> Bool {
    trustedFile.map { $0.stamper.stamp($0.identity) } ?? false
  }

  private func validateMutationIdentity(requiringNoCompanions: Bool) throws {
    guard isMutable, let identity = pinnedIdentity, let url else { return }
    try Self.validateMutablePath(url, matches: identity)
    if requiringNoCompanions { try Self.validateNoSQLiteCompanions(at: url) }
  }
}
