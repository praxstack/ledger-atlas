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
  private let url: URL?
  private let isMutable: Bool
  private let pinnedWriterRegistration: UnsafeMutableRawPointer?
  private let mutationTestHook: MutationTestHook?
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

  public func createTransaction(_ request: CreateTransactionRequest) throws -> MutationResult {
    let revision = try preparedRevision(for: request)
    return try mutate { snapshot in
      let result = try Self.insertNew(
        revision, tags: request.tags, in: snapshot, on: database)
      try mutationTestHook?(.afterInsertingTransaction)
      try settleRefunds(after: [result], in: snapshot)
      return result
    }
  }

  public func createTransfer(
    transfer: CreateTransactionRequest, fee: CreateTransactionRequest?
  ) throws -> (transfer: MutationResult, fee: MutationResult?) {
    let transferRevision = try preparedRevision(for: transfer)
    let feeRevision = try fee.map { try preparedRevision(for: $0) }
    var feeResult: MutationResult?
    let transferResult = try mutate { snapshot in
      let transferResult = try Self.insertNew(
        transferRevision, tags: transfer.tags, in: snapshot, on: database)
      if let feeRevision, let fee {
        feeResult = try Self.insertNew(feeRevision, tags: fee.tags, in: snapshot, on: database)
        let link = try LedgerTransactionLink(
          id: StableLedgerID.link(
            fromTransactionID: transferRevision.transactionID,
            toTransactionID: feeRevision.transactionID, kind: .related),
          fromTransactionID: transferRevision.transactionID,
          toTransactionID: feeRevision.transactionID, kind: .related)
        try Self.run(
          "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
          values: [
            .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
            .text(link.kind.rawValue),
          ], on: database)
      }
      return transferResult
    }
    return (transferResult, feeResult)
  }

  public func createLinkedTransactions(
    _ requests: [CreateTransactionRequest], linkKind: LedgerTransactionLinkKind
  ) throws -> [MutationResult] {
    let revisions = try requests.map { try preparedRevision(for: $0) }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      results = []
      for (revision, request) in zip(revisions, requests) {
        results.append(
          try Self.insertNew(revision, tags: request.tags, in: snapshot, on: database))
      }
      if let parent = revisions.first, revisions.count > 1 {
        for child in revisions.dropFirst() {
          try Self.insertLink(
            from: parent.transactionID, to: child.transactionID, kind: linkKind, on: database)
        }
      }
      guard let first = results.first else { throw Error.incompatibleCanonicalStore }
      return first
    }
    return results
  }

  /// Changes a linked group in one database transaction: corrects some members, closes others
  /// and adds new ones linked from `parentID`, so the group never reads as half changed (#275).
  public func changeLinkedTransactions(
    correcting corrections: [CorrectTransactionRequest],
    closing: [TombstoneTransactionRequest], adding additions: [CreateTransactionRequest],
    linkedFrom parentID: String, linkKind: LedgerTransactionLinkKind
  ) throws {
    let touched = corrections.map(\.transactionID) + closing.map(\.transactionID)
    guard !touched.isEmpty || !additions.isEmpty, Set(touched).count == touched.count else {
      throw Error.incompatibleCanonicalStore
    }
    let revisions = try additions.map { try preparedRevision(for: $0) }
    _ = try mutate { snapshot in
      guard snapshot.transactions.contains(where: { $0.id == parentID }) else {
        throw Error.incompatibleCanonicalStore
      }
      let lookup = try revisionLookup(in: snapshot)
      // The tags a new line takes over from the entry it is split from, retired ones too.
      let parentTags = lookup.current[parentID].flatMap { lookup.tags[$0] } ?? .empty
      var results = try corrections.map { try applyCorrection($0, in: snapshot, lookup: lookup) }
      results += try closing.map {
        try applyLifecycle(.tombstoned, to: $0, in: snapshot, lookup: lookup)
      }
      for (revision, request) in zip(revisions, additions) {
        results.append(
          try Self.insertNew(
            revision, tags: request.tags, inheriting: parentTags, in: snapshot, on: database))
        try Self.insertLink(
          from: parentID, to: revision.transactionID, kind: linkKind, on: database)
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
  }

  private static func insertLink(
    from parentID: String, to childID: String, kind: LedgerTransactionLinkKind,
    on database: OpaquePointer
  ) throws {
    let link = try LedgerTransactionLink(
      id: StableLedgerID.link(fromTransactionID: parentID, toTransactionID: childID, kind: kind),
      fromTransactionID: parentID, toTransactionID: childID, kind: kind)
    try run(
      "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
      values: [
        .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
        .text(link.kind.rawValue),
      ], on: database)
  }

  private func preparedRevision(for request: CreateTransactionRequest) throws
    -> LedgerTransactionRevision
  {
    let transactionID = try StableLedgerID.transaction(
      origin: request.draft.origin, localKey: request.idempotencyKey)
    return try makeRevision(
      transactionID: transactionID, number: 1, predecessorID: nil, draft: request.draft,
      lifecycle: .active, createdAt: request.createdAt)
  }

  private static func insertNew(
    _ revision: LedgerTransactionRevision, tags: LedgerTagLinks = .empty,
    inheriting parentTags: LedgerTagLinks = .empty, newAccount: LedgerAccount? = nil, in snapshot: LedgerReadSnapshot,
    on database: OpaquePointer
  ) throws -> MutationResult {
    // A repeated submission (same idempotency key and content) returns what is stored, even
    // when it arrives later with a newer timestamp. Its tags must match too.
    if let existing = snapshot.revisionHistory.first(where: { $0.id == revision.id }) {
      guard sameSubmission(existing, revision),
        try loadRevisionTags(on: database)[revision.id] ?? .empty == tags
      else { throw Error.incompatibleCanonicalStore }
      return .init(status: .unchanged, revision: existing)
    }
    guard !snapshot.transactions.contains(where: { $0.id == revision.transactionID }) else {
      throw Error.incompatibleCanonicalStore
    }
    try Self.ensureOrigin(revision.draft.origin, on: database)
    try validateReferences(revision, newAccount: newAccount, in: snapshot, on: database)
    try run(
      "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
      values: [.text(revision.transactionID), .text(revision.id)], on: database)
    try insert(revision, on: database)
    try writeRevisionTags(tags, revisionID: revision.id, previous: parentTags, on: database)
    return .init(status: .committed, revision: revision)
  }

  /// Two revisions record the same submission when everything but the clock reading matches.
  private static func sameSubmission(
    _ lhs: LedgerTransactionRevision, _ rhs: LedgerTransactionRevision
  ) -> Bool {
    lhs.id == rhs.id && lhs.transactionID == rhs.transactionID && lhs.revision == rhs.revision
      && lhs.predecessorID == rhs.predecessorID && lhs.draft == rhs.draft
      && lhs.lifecycle == rhs.lifecycle
  }

  public func correctTransaction(_ request: CorrectTransactionRequest) throws -> MutationResult {
    try mutate { snapshot in
      let result = try applyCorrection(request, in: snapshot)
      try settleRefunds(after: [result], in: snapshot)
      return result
    }
  }

  /// Keeps refunds true to the expenses they were made from, in the same database transaction
  /// as the change: refuses one that pays back too much or loses its expense, and files refunds
  /// under their expense's new category, even those on an account closed since.
  func settleRefunds(after results: [MutationResult], in snapshot: LedgerReadSnapshot)
    throws
  {
    let changed = results.filter { $0.status == .committed }.map(\.revision)
    for refiling in try LedgerRefundRules.check(changed, before: snapshot.transactions) {
      _ = try applyCorrection(
        .init(
          transactionID: refiling.refund.transactionID,
          expectedCurrentRevisionID: refiling.refund.id,
          draft: try LedgerBulkEditPlan.correctedDraft(
            refiling.refund.draft, categoryID: refiling.categoryID),
          createdAt: refiling.createdAt),
        in: snapshot, onClosedAccounts: true)
    }
  }

  /// Corrects several transactions in one database transaction: all are written or none is.
  /// Used for groups such as a split purchase, whose lines must stay consistent.
  public func correctLinkedTransactions(_ requests: [CorrectTransactionRequest]) throws
    -> [MutationResult]
  {
    guard !requests.isEmpty,
      Set(requests.map(\.transactionID)).count == requests.count
    else { throw Error.incompatibleCanonicalStore }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      // A bulk change (#168) can correct thousands of entries: look revisions and tags up once.
      let lookup = try revisionLookup(in: snapshot)
      results = try requests.map { try applyCorrection($0, in: snapshot, lookup: lookup) }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
    return results
  }

  /// Lookups that a batch of changes shares. Each change in a batch is for another
  /// transaction, so what one writes never changes what another reads here.
  struct RevisionLookup {
    let history: [String: LedgerTransactionRevision]
    let current: [String: String]
    let tags: [String: LedgerTagLinks]
  }

  func revisionLookup(in snapshot: LedgerReadSnapshot) throws -> RevisionLookup {
    RevisionLookup(
      history: Dictionary(
        snapshot.revisionHistory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
      current: Dictionary(
        snapshot.transactions.map { ($0.id, $0.currentRevision.id) },
        uniquingKeysWith: { first, _ in first }),
      tags: try Self.loadRevisionTags(on: database))
  }

  func applyCorrection(
    _ request: CorrectTransactionRequest, in snapshot: LedgerReadSnapshot,
    lookup: RevisionLookup? = nil, toOwnClosedCategory: Bool = false,
    onClosedAccounts: Bool = false
  ) throws -> MutationResult {
    let predecessor: LedgerTransactionRevision
    if let lookup {
      guard let found = lookup.history[request.expectedCurrentRevisionID],
        found.transactionID == request.transactionID
      else { throw Error.incompatibleCanonicalStore }
      predecessor = found
    } else {
      predecessor = try Self.predecessor(
        transactionID: request.transactionID, revisionID: request.expectedCurrentRevisionID,
        in: snapshot)
    }
    guard predecessor.lifecycle == .active else {
      throw Error.incompatibleCanonicalStore
    }
    guard request.draft.origin == predecessor.draft.origin else {
      throw Error.incompatibleCanonicalStore
    }
    // The history below proves the original category. Undo files it at the merge destination.
    let draft = toOwnClosedCategory
      ? try Self.followingMerges(request.draft, in: snapshot) : request.draft
    let revision = try makeRevision(
      transactionID: request.transactionID, number: predecessor.revision + 1,
      predecessorID: predecessor.id,
      draft: draft, lifecycle: .active,
      createdAt: Self.creationTime(request.createdAt, after: predecessor))
    let storedTags = try lookup?.tags ?? Self.loadRevisionTags(on: database)
    let previousTags = storedTags[predecessor.id] ?? .empty
    let tags = previousTags.carriedForward(replacing: request.tags)
    let existing: LedgerTransactionRevision?
    let currentID: String?
    if let lookup {
      existing = lookup.history[revision.id]
      currentID = lookup.current[request.transactionID]
    } else {
      existing = snapshot.revisionHistory.first(where: { $0.id == revision.id })
      currentID =
        snapshot.transactions.first(where: { $0.id == request.transactionID })?.currentRevision.id
    }
    if let existing {
      guard Self.sameSubmission(existing, revision), storedTags[existing.id] ?? .empty == tags
      else { throw Error.revisionConflict }
      return .init(status: .unchanged, revision: existing)
    }
    guard currentID == predecessor.id else { throw Error.revisionConflict }
    try Self.validateReferences(
      revision, correcting: predecessor,
      hadCategoryBefore: toOwnClosedCategory
        && predecessor.draft.reportCategoryID != revision.draft.reportCategoryID
        && snapshot.categories.contains {
          $0.id == revision.draft.reportCategoryID && $0.lifecycle != .active
        }
        && snapshot.revisionHistory.contains {
          $0.transactionID == revision.transactionID
            && $0.draft.reportCategoryID == request.draft.reportCategoryID
        }, onClosedAccounts: onClosedAccounts, in: snapshot, on: database)
    try Self.insert(revision, on: database)
    try Self.writeRevisionTags(
      tags, revisionID: revision.id, previous: previousTags, on: database)
    try Self.run(
      "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=? AND current_revision_id=?",
      values: [.text(revision.id), .text(request.transactionID), .text(predecessor.id)],
      on: database)
    guard sqlite3_changes(database) == 1 else { throw Error.incompatibleCanonicalStore }
    return .init(status: .committed, revision: revision)
  }

  public func tombstoneTransaction(_ request: TombstoneTransactionRequest) throws -> MutationResult
  {
    try tombstoneLinkedTransactions([request])[0]
  }

  /// Closes several transactions in one database transaction: all are closed or none is.
  public func tombstoneLinkedTransactions(_ requests: [TombstoneTransactionRequest]) throws
    -> [MutationResult]
  {
    try setLifecycle(.tombstoned, of: requests)
  }

  /// Reopens closed transactions in one database transaction: all are reopened or none is. Each
  /// gets a new revision on top of its closing one, with the draft and tags it was closed with,
  /// so history keeps both steps (#236). An entry on an account or category closed since is
  /// reopened too: it was valid there before, and closing it never asked for them to be open.
  public func reopenLinkedTransactions(_ requests: [ReopenTransactionRequest]) throws
    -> [MutationResult]
  {
    try setLifecycle(.active, of: requests)
  }

  /// One entry's part in a change that corrects, closes and reopens entries together.
  enum EntryStep {
    case correct(CorrectTransactionRequest)
    case close(TombstoneTransactionRequest)
    case reopen(ReopenTransactionRequest)

    var transactionID: String {
      switch self {
      case .correct(let request): request.transactionID
      case .close(let request), .reopen(let request): request.transactionID
      }
    }
  }

  /// Writes every step in one database transaction, or none of them.
  func changeEntries(_ steps: [EntryStep]) throws {
    guard !steps.isEmpty, Set(steps.map(\.transactionID)).count == steps.count else {
      throw Error.incompatibleCanonicalStore
    }
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      let results = try steps.map { step -> MutationResult in
        switch step {
        case .correct(let request):
          // A refund refiled with its expense goes back with it, on an account closed since too.
          // An entry can go back to a category of its own that was closed since.
          return try applyCorrection(
            request, in: snapshot, lookup: lookup, toOwnClosedCategory: true,
            onClosedAccounts: request.draft.isRefund
              && lookup.history[request.expectedCurrentRevisionID]?.draft.effects
                == request.draft.effects)
        case .close(let request):
          return try applyLifecycle(.tombstoned, to: request, in: snapshot, lookup: lookup)
        case .reopen(let request):
          return try applyLifecycle(.active, to: request, in: snapshot, lookup: lookup)
        }
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
  }

  private func setLifecycle(
    _ lifecycle: LedgerLifecycleState, of requests: [TombstoneTransactionRequest]
  ) throws -> [MutationResult] {
    guard !requests.isEmpty,
      Set(requests.map(\.transactionID)).count == requests.count
    else { throw Error.incompatibleCanonicalStore }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      results = try requests.map {
        try applyLifecycle(lifecycle, to: $0, in: snapshot, lookup: lookup)
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
    return results
  }

  /// The draft, filed where its category was merged into, if it was.
  private static func followingMerges(
    _ draft: LedgerTransactionDraft, in snapshot: LedgerReadSnapshot
  ) throws -> LedgerTransactionDraft {
    guard let target = draft.reportCategoryID.flatMap(snapshot.categories.mergeDestination(of:))
    else { return draft }
    return try LedgerBulkEditPlan.correctedDraft(draft, categoryID: target.id)
  }

  private func applyLifecycle(
    _ lifecycle: LedgerLifecycleState, to request: TombstoneTransactionRequest,
    in snapshot: LedgerReadSnapshot, lookup: RevisionLookup
  ) throws -> MutationResult {
    guard let predecessor = lookup.history[request.expectedCurrentRevisionID],
      predecessor.transactionID == request.transactionID, predecessor.lifecycle != lifecycle
    else { throw Error.incompatibleCanonicalStore }
    var draft = try Self.withoutImportMarkers(request.draft ?? predecessor.draft)
    // Its category was merged into another while the entry was closed: it goes where the rest went.
    if lifecycle == .active || request.draft != nil {
      draft = try Self.followingMerges(draft, in: snapshot)
    }
    let revision = try makeRevision(
      transactionID: request.transactionID, number: predecessor.revision + 1,
      predecessorID: predecessor.id, draft: draft, lifecycle: lifecycle,
      createdAt: Self.creationTime(request.createdAt, after: predecessor))
    if let existing = lookup.history[revision.id] {
      guard Self.sameSubmission(existing, revision) else { throw Error.revisionConflict }
      return .init(status: .unchanged, revision: existing)
    }
    guard lookup.current[request.transactionID] == predecessor.id else {
      throw Error.revisionConflict
    }
    try Self.insert(revision, on: database)
    // The new revision keeps the labels it had, so history reads the same either way.
    let previousTags = lookup.tags[predecessor.id] ?? .empty
    try Self.writeRevisionTags(
      previousTags, revisionID: revision.id, previous: previousTags, on: database)
    try Self.run(
      "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=? AND current_revision_id=?",
      values: [.text(revision.id), .text(request.transactionID), .text(predecessor.id)],
      on: database)
    guard sqlite3_changes(database) == 1 else { throw Error.incompatibleCanonicalStore }
    return .init(status: .committed, revision: revision)
  }

  /// Versions of an entry never go back in time, which the health check enforces. An imported
  /// entry's first version carries the entry's own date, so one dated next month, or a Mac clock
  /// set back, would otherwise refuse every edit until that day.
  private static func creationTime(
    _ requested: UTCInstant, after predecessor: LedgerTransactionRevision
  ) -> UTCInstant {
    max(requested, predecessor.createdAt)
  }

  /// The import's own markers prove where an entry came from and stay on its first version
  /// only; the health check refuses a second copy. Without this, deleting an imported entry
  /// nobody had edited yet always failed.
  static func withoutImportMarkers(_ draft: LedgerTransactionDraft) throws -> LedgerTransactionDraft
  {
    guard draft.sourceLiterals.contains(where: { $0.field.hasPrefix("import.") }) else {
      return draft
    }
    return try LedgerTransactionDraft(
      effects: draft.effects, categoryID: draft.categoryID, kind: draft.kind,
      occurredAt: draft.occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
      sourceLiterals: draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") },
      origin: draft.origin)
  }

  public func createAccount(_ account: LedgerAccount) throws {
    _ = try mutate { snapshot in
      try Self.placeholderResult(
        origin: account.origin,
        status: try Self.insertNew(account, in: snapshot, on: database) ? .committed : .unchanged)
    }
  }

  /// Creates an account together with the entry that gives it its opening balance: both are
  /// written, or neither.
  public func createAccount(
    _ account: LedgerAccount, opening: CreateTransactionRequest
  ) throws -> MutationResult {
    let revision = try preparedRevision(for: opening)
    return try mutate { snapshot in
      let added = try Self.insertNew(account, in: snapshot, on: database)
      return try Self.insertNew(
        revision, tags: opening.tags, newAccount: added ? account : nil, in: snapshot,
        on: database)
    }
  }

  /// Answers false when the ledger already holds this exact account.
  private static func insertNew(
    _ account: LedgerAccount, in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws -> Bool {
    if let existing = snapshot.accounts.first(where: { $0.id == account.id }) {
      guard existing == account else { throw Error.incompatibleCanonicalStore }
      return false
    }
    try ensureAccountGroup(account.groupID, in: snapshot)
    try ensureOrigin(account.origin, on: database)
    try run(
      "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
      values: [
        .text(account.id), .text(account.name), .text(account.currencyUnit),
        .text(account.origin.id), .text(account.lifecycle.rawValue),
      ], on: database)
    try writeAccountPreferences(account, on: database)
    return true
  }

  public func createAccountGroup(_ group: LedgerAccountGroup) throws {
    _ = try mutate { snapshot in
      if let existing = snapshot.accountGroups.first(where: { $0.id == group.id }) {
        guard existing == group else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: try LedgerOrigin.macNative(), status: .unchanged)
      }
      try Self.run(
        "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(group.id), .text(group.name), .int(group.displayOrder),
          .text(group.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: try LedgerOrigin.macNative())
    }
  }

  public func updateAccount(_ account: LedgerAccount) throws {
    _ = try mutate { snapshot in
      guard let existing = snapshot.accounts.first(where: { $0.id == account.id }),
        existing.origin == account.origin,
        existing.currencyUnit == account.currencyUnit
      else { throw Error.incompatibleCanonicalStore }
      try Self.ensureAccountGroup(account.groupID, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_account SET name=?, lifecycle=? WHERE account_id=?",
        values: [.text(account.name), .text(account.lifecycle.rawValue), .text(account.id)],
        on: database)
      try Self.writeAccountPreferences(account, on: database)
      return try Self.placeholderResult(origin: account.origin)
    }
  }

  public func updateAccountGroup(_ group: LedgerAccountGroup) throws {
    _ = try mutate { snapshot in
      guard snapshot.accountGroups.contains(where: { $0.id == group.id }) else {
        throw Error.incompatibleCanonicalStore
      }
      if group.lifecycle == .tombstoned,
        snapshot.accounts.contains(where: { $0.groupID == group.id && $0.lifecycle == .active })
      {
        throw Error.accountGroupHasActiveAccounts
      }
      try Self.run(
        "UPDATE main.ledger_account_group SET name=?, display_order=?, lifecycle=? WHERE group_id=?",
        values: [
          .text(group.name), .int(group.displayOrder), .text(group.lifecycle.rawValue),
          .text(group.id),
        ], on: database)
      return try Self.placeholderResult(origin: try LedgerOrigin.macNative())
    }
  }

  public func tombstoneAccount(_ accountID: String) throws {
    _ = try mutate { snapshot in
      guard let account = snapshot.accounts.first(where: { $0.id == accountID }) else {
        throw Error.incompatibleCanonicalStore
      }
      try Self.run(
        "UPDATE main.ledger_account SET lifecycle=? WHERE account_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(account.id)],
        on: database)
      return try Self.placeholderResult(origin: account.origin)
    }
  }

  public func createCategory(_ category: LedgerCategory) throws {
    _ = try mutate { snapshot in
      if let existing = snapshot.categories.first(where: { $0.id == category.id }) {
        guard existing == category else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: category.origin, status: .unchanged)
      }
      try Self.ensureCategoryParent(category, in: snapshot)
      try Self.ensureOrigin(category.origin, on: database)
      try Self.run(
        "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
        values: [
            .text(category.id), .text(category.name), .text(category.kind.rawValue),
            .text(category.origin.id), .text(category.lifecycle.rawValue),
          ], on: database)
      try Self.writeCategoryTree(category, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  public func updateCategory(_ category: LedgerCategory) throws {
    _ = try mutate { snapshot in
      guard let existing = snapshot.categories.first(where: { $0.id == category.id }),
        existing.origin == category.origin, existing.kind == category.kind
      else { throw Error.incompatibleCanonicalStore }
      let category = try Self.keepingMergeMark(category, replacing: existing)
      try Self.ensureCategoryParent(category, in: snapshot)
      try Self.ensureCategoryMutation(category, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_category SET name=?, lifecycle=? WHERE category_id=?",
        values: [.text(category.name), .text(category.lifecycle.rawValue), .text(category.id)],
        on: database)
      try Self.writeCategoryTree(category, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  public func tombstoneCategory(_ categoryID: String) throws {
    _ = try mutate { snapshot in
      guard let category = snapshot.categories.first(where: { $0.id == categoryID }) else {
        throw Error.incompatibleCanonicalStore
      }
      let replacement = try LedgerCategory(
        id: category.id, name: category.name, kind: category.kind, origin: category.origin,
        lifecycle: .tombstoned, parentID: category.parentID,
        displayOrder: category.displayOrder, hidden: category.isMergedAway)
      try Self.ensureCategoryMutation(replacement, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_category SET lifecycle=? WHERE category_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(category.id)],
        on: database)
      try Self.writeCategoryTree(replacement, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  /// Closed and hidden together say that a category was merged (`LedgerCategory.isMergedAway`), so
  /// only a merge writes both. One closed by hand is not hidden, and a merged one that is opened
  /// again shows again.
  private static func keepingMergeMark(
    _ category: LedgerCategory, replacing existing: LedgerCategory
  ) throws -> LedgerCategory {
    if existing.isMergedAway, category.lifecycle == .tombstoned, category.parentID != existing.parentID {
      throw Error.incompatibleCanonicalStore
    }
    let hidden =
      category.lifecycle == .tombstoned
      ? existing.isMergedAway
      : category.hidden && !existing.isMergedAway
    guard hidden != category.hidden else { return category }
    return try LedgerCategory(
      id: category.id, name: category.name, kind: category.kind, origin: category.origin,
      lifecycle: category.lifecycle, parentID: category.parentID,
      displayOrder: category.displayOrder, hidden: hidden)
  }

  public func persistLink(_ link: LedgerTransactionLink) throws {
    _ = try mutate { _ in
      try Self.run(
        "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
        values: [
          .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
          .text(link.kind.rawValue),
        ], on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "link"))
    }
  }

  public func persistBudget(_ budget: LedgerBudget) throws {
    _ = try mutate { _ in
      try Self.writeBudget(budget, on: database)
      return try Self.placeholderResult(origin: budget.origin)
    }
  }

  public func persistAccountStatement(_ statement: LedgerAccountStatement) throws {
    _ = try mutate { _ in
      try Self.writeAccountStatement(statement, on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "statement"))
    }
  }

  public func removeAccountStatement(accountID: String) throws {
    _ = try mutate { _ in
      try Self.run(
        "DELETE FROM main.ledger_account_statement WHERE account_id=?",
        values: [.text(accountID)], on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "statement"))
    }
  }

  /// Writes the goals together, so a new order is saved whole.
  public func persistGoals(_ goals: [LedgerGoal]) throws {
    guard let first = goals.first else { return }
    _ = try mutate { _ in
      for goal in goals { try Self.writeGoal(goal, on: database) }
      return try Self.placeholderResult(origin: first.origin)
    }
  }

  public func persistRecurrence(_ rule: LedgerRecurrenceRule) throws {
    _ = try mutate { _ in
      try Self.writeRecurrence(rule, on: database)
      return try Self.placeholderResult(origin: rule.origin)
    }
  }

  public func persistInstallment(_ plan: LedgerInstallmentPlan) throws {
    _ = try mutate { _ in
      try Self.writeInstallment(plan, on: database)
      return try Self.placeholderResult(origin: plan.origin)
    }
  }

  /// Saves a plan and closes or reopens its payments, in one database transaction: the plan
  /// never reads as cancelled while its payments still count, or the other way round (#266).
  ///
  /// `payments` is asked under the write lock, so an entry another program moved meanwhile is
  /// seen where it is now. Answers how many it changed.
  public func persistInstallment(
    _ plan: LedgerInstallmentPlan,
    setting lifecycle: LedgerLifecycleState,
    of payments: (LedgerReadSnapshot) -> [LedgerTransactionSnapshot], createdAt: UTCInstant
  ) throws -> Int {
    var changed = 0
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      let payments = payments(snapshot)
      guard Set(payments.map(\.id)).count == payments.count else {
        throw Error.incompatibleCanonicalStore
      }
      let results = try payments.map { payment in
        try applyLifecycle(
          lifecycle,
          to: .init(
            transactionID: payment.id, expectedCurrentRevisionID: payment.currentRevision.id,
            createdAt: createdAt),
          in: snapshot, lookup: lookup)
      }
      try settleRefunds(after: results, in: snapshot)
      changed = payments.count
      try Self.writeInstallment(plan, on: database)
      return try Self.placeholderResult(origin: plan.origin)
    }
    return changed
  }

  public func createInstallment(
    _ requests: [CreateTransactionRequest], plan: LedgerInstallmentPlan
  ) throws -> [MutationResult] {
    let revisions = try requests.map { try preparedRevision(for: $0) }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      results = []
      for (revision, request) in zip(revisions, requests) {
        results.append(
          try Self.insertNew(revision, tags: request.tags, in: snapshot, on: database))
        try mutationTestHook?(.afterInsertingTransaction)
      }
      if let parent = revisions.first, revisions.count > 1 {
        for child in revisions.dropFirst() {
          let link = try LedgerTransactionLink(
            id: StableLedgerID.link(
              fromTransactionID: parent.transactionID, toTransactionID: child.transactionID,
              kind: .installment),
            fromTransactionID: parent.transactionID, toTransactionID: child.transactionID,
            kind: .installment)
          try Self.run(
            "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
            values: [
              .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
              .text(link.kind.rawValue),
            ], on: database)
        }
      }
      try Self.writeInstallment(plan, on: database)
      guard let first = results.first else { throw Error.incompatibleCanonicalStore }
      return first
    }
    return results
  }

  private static func ensureAccountGroup(
    _ groupID: String?, in snapshot: LedgerReadSnapshot
  ) throws {
    guard let groupID else { return }
    guard snapshot.accountGroups.contains(where: { $0.id == groupID && $0.lifecycle == .active })
    else { throw Error.incompatibleCanonicalStore }
  }

  static func writeAccountPreferences(_ account: LedgerAccount, on database: OpaquePointer)
    throws
  {
    let isDefault = account.groupID == nil && account.displayOrder == 0 && !account.hidden
      && account.includeInTotals && account.variant == .standard
    if isDefault {
      try run(
        "DELETE FROM main.ledger_account_preferences WHERE account_id=?",
        values: [.text(account.id)], on: database)
      return
    }
    try run(
      """
      INSERT INTO main.ledger_account_preferences(
        account_id, group_id, display_order, hidden, include_in_totals, variant
      ) VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(account_id) DO UPDATE SET
        group_id=excluded.group_id, display_order=excluded.display_order,
        hidden=excluded.hidden, include_in_totals=excluded.include_in_totals,
        variant=excluded.variant
      """,
      values: [
        .text(account.id), .optionalText(account.groupID), .int(account.displayOrder),
        .int(account.hidden ? 1 : 0), .int(account.includeInTotals ? 1 : 0),
        .text(account.variant.rawValue),
      ], on: database)
  }

  private static func ensureCategoryParent(
    _ category: LedgerCategory, in snapshot: LedgerReadSnapshot
  ) throws {
    guard let parentID = category.parentID else { return }
    if parentID == category.id { throw Error.categoryCycleDetected }
    guard snapshot.categories.contains(where: {
      $0.id == parentID && $0.lifecycle == .active && !$0.hidden
    })
    else { throw Error.incompatibleCanonicalStore }
    var categories = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0) })
    categories[category.id] = category
    var visited: Set<String> = []
    var cursor: String? = category.id
    while let id = cursor {
      guard visited.insert(id).inserted else { throw Error.categoryCycleDetected }
      cursor = categories[id]?.parentID
    }
  }

  private static func ensureCategoryMutation(
    _ category: LedgerCategory, in snapshot: LedgerReadSnapshot
  ) throws {
    guard category.lifecycle == .tombstoned || category.hidden else { return }
    let children = Dictionary(grouping: snapshot.categories.compactMap { value in
      value.parentID.map { ($0, value) }
    }, by: { $0.0 }).mapValues { $0.map(\.1) }
    var pending = children[category.id] ?? []
    while let descendant = pending.popLast() {
      if descendant.lifecycle == .active { throw Error.categoryHasActiveChildren }
      pending.append(contentsOf: children[descendant.id] ?? [])
    }
  }

  static func writeCategoryTree(_ category: LedgerCategory, on database: OpaquePointer)
    throws
  {
    let isDefault = category.parentID == nil && category.displayOrder == 0 && !category.hidden
    if isDefault {
      try run(
        "DELETE FROM main.ledger_category_tree WHERE category_id=?",
        values: [.text(category.id)], on: database)
      return
    }
    try run(
      """
      INSERT INTO main.ledger_category_tree(category_id, parent_category_id, display_order, hidden)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(category_id) DO UPDATE SET
        parent_category_id=excluded.parent_category_id,
        display_order=excluded.display_order, hidden=excluded.hidden
      """,
      values: [
        .text(category.id), .optionalText(category.parentID), .int(category.displayOrder),
        .int(category.hidden ? 1 : 0),
      ], on: database)
  }

  /// - Parameter isNew: the ledger has no budgets yet. An older schema, which a package is rebuilt
  ///   in before it is upgraded, has nowhere to clear a cycle from.
  static func writeBudget(
    _ budget: LedgerBudget, isNew: Bool = false, on database: OpaquePointer
  ) throws {
    try ensureOrigin(budget.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_budget(
        budget_id, origin_id, name, category_id, currency_unit, amount_literal, period, rollover,
        start_year, start_month, start_day, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(budget_id) DO UPDATE SET
        name=excluded.name, category_id=excluded.category_id,
        currency_unit=excluded.currency_unit, amount_literal=excluded.amount_literal,
        period=excluded.period, rollover=excluded.rollover, start_year=excluded.start_year,
        start_month=excluded.start_month, start_day=excluded.start_day,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(budget.id), .text(budget.origin.id), .text(budget.name), .text(budget.categoryID),
        .text(budget.amount.unitCode), .text(budget.amount.amount.rawLiteral),
        .text(budget.period.rawValue), .int(budget.rollover ? 1 : 0),
        .int(budget.start.year), .int(budget.start.month), .int(budget.start.day),
        .text(budget.lifecycle.rawValue),
      ], on: database)
    if let days = budget.cycleDays {
      try run(
        """
        INSERT INTO main.ledger_budget_cycle(budget_id, day_count) VALUES (?, ?)
        ON CONFLICT(budget_id) DO UPDATE SET day_count=excluded.day_count
        """, values: [.text(budget.id), .int(days)], on: database)
    } else if !isNew {
      try run(
        "DELETE FROM main.ledger_budget_cycle WHERE budget_id=?", values: [.text(budget.id)],
        on: database)
    }
  }

  static func writeAccountStatement(
    _ statement: LedgerAccountStatement, on database: OpaquePointer
  ) throws {
    try run(
      """
      INSERT INTO main.ledger_account_statement(account_id, closing_day, due_day, payment_account_id)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(account_id) DO UPDATE SET closing_day=excluded.closing_day,
        due_day=excluded.due_day, payment_account_id=excluded.payment_account_id
      """,
      values: [
        .text(statement.accountID), .int(statement.closingDay), .int(statement.dueDay),
        .optionalText(statement.paymentAccountID),
      ], on: database)
  }

  static func writeGoal(_ goal: LedgerGoal, on database: OpaquePointer) throws {
    try ensureOrigin(goal.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_goal(
        goal_id, name, account_id, amount_literal, currency_unit, target_year, target_month,
        target_day, display_order, origin_id, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(goal_id) DO UPDATE SET
        name=excluded.name, account_id=excluded.account_id,
        amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
        target_year=excluded.target_year, target_month=excluded.target_month,
        target_day=excluded.target_day, display_order=excluded.display_order,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(goal.id), .text(goal.name), .text(goal.accountID),
        .text(goal.amount.amount.rawLiteral), .text(goal.amount.unitCode),
        .optionalInt(goal.target?.year), .optionalInt(goal.target?.month),
        .optionalInt(goal.target?.day), .int(goal.displayOrder), .text(goal.origin.id),
        .text(goal.lifecycle.rawValue),
      ], on: database)
  }

  static func writeRecurrence(_ rule: LedgerRecurrenceRule, on database: OpaquePointer)
    throws
  {
    try ensureOrigin(rule.origin, on: database)
    let zone: (String, String)
    if let identifier = rule.timeZone.ianaIdentifier {
      zone = ("iana", identifier)
    } else if let offset = rule.timeZone.fixedOffsetSeconds {
      zone = ("fixed", String(offset))
    } else {
      throw Error.incompatibleCanonicalStore
    }
    let skipped = rule.skippedDates.map {
      String(format: "%04d-%02d-%02d", $0.year, $0.month, $0.day)
    }.joined(separator: ",")
    try run(
      """
      INSERT INTO main.ledger_recurrence_rule(
        rule_id, origin_id, account_id, category_id, kind, amount_literal, currency_unit,
        frequency, interval, day_of_month, timezone_kind, timezone_value, start_year, start_month,
        start_day, until_year, until_month, until_day, paused, skipped, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(rule_id) DO UPDATE SET
        account_id=excluded.account_id, category_id=excluded.category_id, kind=excluded.kind,
        amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
        frequency=excluded.frequency, interval=excluded.interval,
        day_of_month=excluded.day_of_month, timezone_kind=excluded.timezone_kind,
        timezone_value=excluded.timezone_value, start_year=excluded.start_year,
        start_month=excluded.start_month, start_day=excluded.start_day,
        until_year=excluded.until_year, until_month=excluded.until_month,
        until_day=excluded.until_day, paused=excluded.paused, skipped=excluded.skipped,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(rule.id), .text(rule.origin.id), .text(rule.accountID),
        .optionalText(rule.categoryID), .text(rule.kind.rawValue),
        .text(rule.amount.amount.rawLiteral), .text(rule.amount.unitCode),
        .text(rule.frequency.rawValue), .int(rule.interval),
        .optionalInt(rule.dayOfMonth), .text(zone.0), .text(zone.1),
        .int(rule.start.year), .int(rule.start.month), .int(rule.start.day),
        .optionalInt(rule.until?.year), .optionalInt(rule.until?.month),
        .optionalInt(rule.until?.day), .int(rule.paused ? 1 : 0), .text(skipped),
        .text(rule.lifecycle.rawValue),
      ], on: database)
  }

  static func writeInstallment(_ plan: LedgerInstallmentPlan, on database: OpaquePointer)
    throws
  {
    try ensureOrigin(plan.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_installment_plan(
        plan_id, origin_id, account_id, category_id, principal_literal, currency_unit,
        occurrence_count, completed_count, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(plan_id) DO UPDATE SET
        completed_count=excluded.completed_count, lifecycle=excluded.lifecycle
      """,
      values: [
        .text(plan.id), .text(plan.origin.id), .text(plan.accountID),
        .optionalText(plan.categoryID), .text(plan.principal.amount.rawLiteral),
        .text(plan.principal.unitCode), .int(plan.occurrenceCount),
        .int(plan.completedCount), .text(plan.lifecycle.rawValue),
      ], on: database)
  }

  public func applyExport(_ package: LedgerCanonicalPackage) throws {
    guard
      (package.formatVersion == LedgerPortablePackageFormat.version
        && package.formatFingerprint == LedgerPortablePackageFormat.fingerprint)
        || (package.formatVersion == LedgerPortablePackageFormat.legacyV1Version
          && package.formatFingerprint == LedgerPortablePackageFormat.legacyV1Fingerprint)
    else { throw Error.incompatibleCanonicalStore }
    if let graph = package.importGraph {
      try applyImportedExport(package, graph: graph)
      return
    }
    try Self.validateProductRows(package, allowingImportProvenance: false)
    _ = try mutate { snapshot in
      try Self.writeProductRows(
        package, snapshot: snapshot, on: database,
        afterCore: { try self.mutationTestHook?(.afterApplyingExportCore) })
      return try Self.placeholderResult(
        origin: package.accounts.first?.origin
          ?? LedgerOrigin(id: String(repeating: "1", count: 64), label: "restore"))
    }
  }

  private static func validateProductRows(
    _ package: LedgerCanonicalPackage, allowingImportProvenance: Bool
  ) throws {
    let origins =
      package.accounts.map(\.origin) + package.categories.map(\.origin)
      + package.revisions.map(\.draft.origin) + package.recurrenceRules.map(\.origin)
      + package.budgets.map(\.origin) + package.installmentPlans.map(\.origin)
      + package.tags.map(\.origin) + package.transactionTemplates.map(\.origin)
      + package.memos.map(\.origin)
    let revisionIDs = Set(package.revisions.map(\.id))
    guard package.preservedSource.isEmpty,
      Set(package.tags.map(\.id)).count == package.tags.count,
      Set(package.transactionTemplates.map(\.id)).count == package.transactionTemplates.count,
      Set(package.memos.map(\.id)).count == package.memos.count,
      package.revisionTags.keys.allSatisfy(revisionIDs.contains),
      (try? LedgerTag.validateActiveNamesAreUnique(package.tags)) != nil,
      Set(package.accounts.map(\.id)).count == package.accounts.count,
      Set(package.accountGroups.map(\.id)).count == package.accountGroups.count,
      Set(package.categories.map(\.id)).count == package.categories.count,
      Set(package.revisions.map(\.id)).count == package.revisions.count,
      Set(package.revisions.map { "\($0.transactionID):\($0.revision)" }).count
        == package.revisions.count,
      Set(package.links.map(\.id)).count == package.links.count,
      Set(package.recurrenceRules.map(\.id)).count == package.recurrenceRules.count,
      Set(package.budgets.map(\.id)).count == package.budgets.count,
      Set(package.installmentPlans.map(\.id)).count == package.installmentPlans.count,
      allowingImportProvenance || !origins.contains(where: \.carriesImportProvenance),
      allowingImportProvenance
        || !package.revisions.contains(where: { revision in
          revision.draft.sourceLiterals.contains {
            $0.provenanceID != nil || $0.field.hasPrefix("import.")
          }
        })
    else { throw Error.incompatibleCanonicalStore }
    let currencyByAccount = Dictionary(
      package.accounts.map { ($0.id, $0.currencyUnit) }, uniquingKeysWith: { first, _ in first })
    guard
      package.transactionTemplates.allSatisfy({ template in
        ([template.accountID] + (template.counterAccountID.map { [$0] } ?? [])).allSatisfy {
          currencyByAccount[$0] == template.amount.unitCode
        }
      })
    else { throw Error.incompatibleCanonicalStore }
    let groupsByID = Dictionary(uniqueKeysWithValues: package.accountGroups.map { ($0.id, $0) })
    guard package.accounts.allSatisfy({ account in
      guard let groupID = account.groupID else { return true }
      guard let group = groupsByID[groupID] else { return false }
      return group.lifecycle == .active || account.lifecycle == .tombstoned
    }) else { throw Error.incompatibleCanonicalStore }
    let categoriesByID = Dictionary(uniqueKeysWithValues: package.categories.map { ($0.id, $0) })
    guard package.categories.allSatisfy({ category in
      guard let parentID = category.parentID else { return true }
      guard let parent = categoriesByID[parentID] else { return false }
      return (parent.lifecycle == .active && !parent.hidden) || category.lifecycle == .tombstoned
    }) else { throw Error.incompatibleCanonicalStore }
    var categoryVisitState: [String: Int] = [:]
    func visit(_ category: LedgerCategory) -> Bool {
      switch categoryVisitState[category.id] {
      case 1: return false
      case 2: return true
      default: break
      }
      categoryVisitState[category.id] = 1
      if let parentID = category.parentID, let parent = categoriesByID[parentID], !visit(parent) {
        return false
      }
      categoryVisitState[category.id] = 2
      return true
    }
    guard package.categories.allSatisfy(visit) else { throw Error.incompatibleCanonicalStore }
  }

  private static func writeProductRows(
    _ package: LedgerCanonicalPackage, snapshot: LedgerReadSnapshot, on database: OpaquePointer,
    afterImportGraph: Bool = false, afterCore: (() throws -> Void)? = nil,
    schemaObjects: [CanonicalSchemaObject] = CanonicalLedgerSchema.expectedObjects
  ) throws {
      // After an import graph write, only its own tables may already hold rows.
      let tables = schemaObjects
        .filter {
          $0.type == "table" && $0.name != "ledger_meta"
            && !(afterImportGraph && LedgerImportGraph.tableNames.contains($0.name))
        }.map(\.name)
      guard snapshot.transactions.isEmpty, snapshot.accounts.isEmpty,
        try !Self.hasRows(in: tables, on: database)
      else {
        throw Error.incompatibleCanonicalStore
      }
      for group in package.accountGroups {
        try Self.run(
          "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
          values: [
            .text(group.id), .text(group.name), .int(group.displayOrder),
            .text(group.lifecycle.rawValue),
          ], on: database)
      }
      for account in package.accounts { try Self.ensureOrigin(account.origin, on: database) }
      for account in package.accounts {
        try Self.run(
          "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
          values: [
            .text(account.id), .text(account.name), .text(account.currencyUnit),
            .text(account.origin.id), .text(account.lifecycle.rawValue),
          ], on: database)
        if !afterImportGraph { try Self.writeAccountPreferences(account, on: database) }
      }
      var pendingCategories = package.categories
      var insertedCategoryIDs: Set<String> = []
      while !pendingCategories.isEmpty {
        let ready = pendingCategories.filter {
          $0.parentID == nil || insertedCategoryIDs.contains($0.parentID!)
        }
        guard !ready.isEmpty else { throw Error.incompatibleCanonicalStore }
        for category in ready {
          try Self.ensureOrigin(category.origin, on: database)
          try Self.run(
            "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
            values: [
              .text(category.id), .text(category.name), .text(category.kind.rawValue),
              .text(category.origin.id), .text(category.lifecycle.rawValue),
            ], on: database)
          if !afterImportGraph { try Self.writeCategoryTree(category, on: database) }
          insertedCategoryIDs.insert(category.id)
        }
        pendingCategories.removeAll { insertedCategoryIDs.contains($0.id) }
      }
      let grouped = Dictionary(grouping: package.revisions, by: \.transactionID)
      for (transactionID, revisions) in grouped {
        let ordered = revisions.sorted { $0.revision < $1.revision }
        guard let first = ordered.first else { continue }
        try Self.ensureOrigin(first.draft.origin, on: database)
        try Self.run(
          "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
          values: [.text(transactionID), .text(first.id)], on: database)
        for revision in ordered {
          // An import graph carries the literal rows verbatim, ordinals included.
          try Self.insert(revision, on: database, includingSourceLiterals: !afterImportGraph)
        }
        if let current = ordered.last {
          try Self.run(
            "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=?",
            values: [.text(current.id), .text(transactionID)], on: database)
        }
      }
      for link in package.links {
        try Self.run(
          "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
          values: [
            .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
            .text(link.kind.rawValue),
          ], on: database)
      }
      try afterCore?()
      for rule in package.recurrenceRules { try Self.writeRecurrence(rule, on: database) }
      for budget in package.budgets { try Self.writeBudget(budget, isNew: true, on: database) }
      for statement in package.accountStatements {
        try Self.writeAccountStatement(statement, on: database)
      }
      for goal in package.goals { try Self.writeGoal(goal, on: database) }
      for plan in package.installmentPlans { try Self.writeInstallment(plan, on: database) }
      try Self.writeImportedAnnotations(
        tags: package.tags, revisionTags: package.revisionTags,
        templates: package.transactionTemplates, memos: package.memos, on: database)
      for receipt in package.receipts {
        try Self.insertReceipt(receipt.attachment, bytes: receipt.bytes, on: database)
      }
  }

  public func materializeImportedEvents() throws {
    _ = try mutate { snapshot in
      try Self.materializeImportedEvents(
        on: database, knownTransactionIDs: Set(snapshot.transactions.map(\.id)))
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "e", count: 64), label: "imported"))
    }
  }

  package static func materializeImportedEvents(
    on database: OpaquePointer, knownTransactionIDs: Set<String>? = nil,
    categoryIDsByTransactionID: [String: String] = [:]
  ) throws {
    let origin = try LedgerOrigin(id: String(repeating: "e", count: 64), label: "imported")
    try ensureOrigin(origin, on: database)
    var knownAccounts = Set(
      (try load(
        sql: "SELECT account_id FROM main.ledger_account", on: database, map: { $0[0] })))
    let existingTransactions: Set<String>
    if let knownTransactionIDs {
      existingTransactions = knownTransactionIDs
    } else {
      existingTransactions = Set(
        try load(
          sql: "SELECT transaction_id FROM main.ledger_transaction", on: database, map: { $0[0] }))
    }
    let events = try loadEconomicEvents(on: database)
    let pairs = try importedTransferPairs(events: events, on: database)
    let notes = try importedNotes(on: database)
    func ensureAccount(for event: ImportedEconomicEvent) throws {
      guard !knownAccounts.contains(event.accountID) else { return }
      try run(
        "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(event.accountID),
          .text((try? sourceAccountUID(eventID: event.id, on: database)) ?? event.accountID),
          .text(event.unitCode),
          .text(origin.id), .text(LedgerLifecycleState.active.rawValue),
        ], on: database)
      knownAccounts.insert(event.accountID)
    }
    // Each paired transfer shows as one transaction named by its transfer ID.
    for pair in pairs where !existingTransactions.contains(pair.id) {
      guard !existingTransactions.contains(pair.debit.id),
        !existingTransactions.contains(pair.credit.id)
      else { throw Error.incompatibleCanonicalStore }
      try ensureAccount(for: pair.debit)
      try ensureAccount(for: pair.credit)
      let revision = try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: pair.id, revision: 1),
        transactionID: pair.id, revision: 1, predecessorID: nil,
        draft: LedgerTransactionDraft(
          effects: [
            try LedgerTransactionEffect(
              accountID: pair.debit.accountID, direction: .decrease, amount: pair.debit.amount),
            try LedgerTransactionEffect(
              accountID: pair.credit.accountID, direction: .increase, amount: pair.credit.amount),
          ], categoryID: nil, kind: .transfer, occurredAt: pair.debit.occurredAt,
          // The phone writes the same note on both sides of a transfer.
          note: notes[pair.debit.id] ?? notes[pair.credit.id],
          sourceLiterals: [
            try LedgerSourceLiteral(field: "import.eventID.debit", literal: pair.debit.id),
            try LedgerSourceLiteral(field: "import.eventID.credit", literal: pair.credit.id),
          ], origin: origin),
        createdAt: UTCInstant(epochMilliseconds: pair.debit.occurredAt.instant.epochMilliseconds))
      try run(
        "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
        values: [.text(pair.id), .text(revision.id)], on: database)
      try insert(revision, on: database)
    }
    for event in events
    where event.kind != .transfer && !existingTransactions.contains(event.id) {
      try ensureAccount(for: event)
      let categoryID = categoryIDsByTransactionID[event.id]
      if let categoryID {
        guard Self.categoryIsActive(
          categoryID,
          for: event.kind == .income ? .income : .expense,
          on: database)
        else { throw Error.incompatibleCanonicalStore }
      }
      let revision = try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: event.id, revision: 1),
        transactionID: event.id, revision: 1, predecessorID: nil,
        draft: LedgerTransactionDraft(
          effects: [
            try LedgerTransactionEffect(
              accountID: event.accountID, direction: event.direction, amount: event.amount)
          ], categoryID: categoryID, kind: event.kind, occurredAt: event.occurredAt,
          note: notes[event.id],
          sourceLiterals: [
            try LedgerSourceLiteral(field: "import.eventID", literal: event.id)
          ], origin: origin),
        createdAt: UTCInstant(epochMilliseconds: event.occurredAt.instant.epochMilliseconds))
      try run(
        "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
        values: [.text(event.id), .text(revision.id)], on: database)
      try insert(revision, on: database)
    }
  }

  private static func loadCategories(on database: OpaquePointer) throws -> [LedgerCategory] {
    try load(
      sql:
        "SELECT c.category_id, c.name, c.kind, c.origin_id, c.lifecycle, o.label, o.provenance_id FROM main.ledger_category c JOIN main.ledger_origin o ON o.origin_id=c.origin_id",
      on: database
    ) { row in
      let origin = try LedgerOrigin(
        id: row[3], label: row[5], provenanceID: row[6].isEmpty ? nil : row[6])
      return try LedgerCategory(
        id: row[0], name: row[1],
        kind: try requireRaw(LedgerCategoryKind.self, row[2]),
        origin: origin, lifecycle: try requireRaw(LedgerLifecycleState.self, row[4]))
    }
  }

  private static func loadRecurrenceRules(on database: OpaquePointer) throws
    -> [LedgerRecurrenceRule]
  {
    try load(
      sql:
        "SELECT r.rule_id, r.origin_id, r.account_id, r.category_id, r.kind, r.amount_literal, r.currency_unit, r.frequency, r.interval, r.day_of_month, r.timezone_kind, r.timezone_value, r.start_year, r.start_month, r.start_day, r.until_year, r.until_month, r.until_day, r.paused, r.skipped, r.lifecycle, o.label, o.provenance_id FROM main.ledger_recurrence_rule r JOIN main.ledger_origin o ON o.origin_id=r.origin_id",
      on: database
    ) { row in
      let origin = try LedgerOrigin(
        id: row[1], label: row[21], provenanceID: row[22].isEmpty ? nil : row[22])
      let zone =
        row[10] == "iana"
        ? try SourceTimeZone(ianaIdentifier: row[11])
        : try SourceTimeZone(fixedOffsetSeconds: try requireInt(row[11]))
      let skipped: [SourceLocalDate]
      if row[19].isEmpty {
        skipped = []
      } else {
        skipped = try row[19].split(separator: ",", omittingEmptySubsequences: false).map {
          token -> SourceLocalDate in
          let parts = token.split(separator: "-", omittingEmptySubsequences: false)
          guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
            let day = Int(parts[2])
          else { throw Error.incompatibleCanonicalStore }
          return try SourceLocalDate(year: year, month: month, day: day)
        }
      }
      let until: SourceLocalDate?
      if row[15].isEmpty && row[16].isEmpty && row[17].isEmpty {
        until = nil
      } else if row[15] == "0" && row[16] == "0" && row[17] == "0" {
        until = nil
      } else {
        until = try SourceLocalDate(
          year: try requireInt(row[15]), month: try requireInt(row[16]),
          day: try requireInt(row[17]))
      }
      let dayOfMonth: Int?
      if row[9].isEmpty || row[9] == "0" {
        dayOfMonth = nil
      } else {
        dayOfMonth = try requireInt(row[9])
      }
      return try LedgerRecurrenceRule(
        id: row[0], origin: origin, accountID: row[2],
        categoryID: row[3].isEmpty ? nil : row[3],
        kind: try requireRaw(LedgerTransactionKind.self, row[4]),
        amount: CurrencyAmount(unitCode: row[6], amount: ExactDecimal(row[5])),
        frequency: try requireRaw(LedgerRecurrenceFrequency.self, row[7]),
        interval: try requireInt(row[8]), dayOfMonth: dayOfMonth, timeZone: zone,
        start: try SourceLocalDate(
          year: try requireInt(row[12]), month: try requireInt(row[13]),
          day: try requireInt(row[14])),
        until: until, paused: row[18] == "1", skippedDates: skipped,
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[20]))
    }
  }

  private static func loadBudgets(on database: OpaquePointer) throws -> [LedgerBudget] {
    try load(
      sql:
        "SELECT b.budget_id, b.origin_id, b.name, b.category_id, b.currency_unit, b.amount_literal, b.period, b.rollover, b.start_year, b.start_month, b.start_day, b.lifecycle, o.label, o.provenance_id, c.day_count FROM main.ledger_budget b JOIN main.ledger_origin o ON o.origin_id=b.origin_id LEFT JOIN main.ledger_budget_cycle c ON c.budget_id=b.budget_id",
      on: database
    ) { row in
      try LedgerBudget(
        id: row[0],
        origin: LedgerOrigin(
          id: row[1], label: row[12], provenanceID: row[13].isEmpty ? nil : row[13]),
        name: row[2],
        categoryID: row[3],
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[5])),
        period: try requireRaw(LedgerBudget.Period.self, row[6]),
        cycleDays: row[14].isEmpty ? nil : try requireInt(row[14]), rollover: row[7] == "1",
        start: try SourceLocalDate(
          year: try requireInt(row[8]), month: try requireInt(row[9]),
          day: try requireInt(row[10])),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[11]))
    }
  }

  private static func loadAccountStatements(on database: OpaquePointer) throws
    -> [LedgerAccountStatement]
  {
    try load(
      sql:
        "SELECT account_id, closing_day, due_day, payment_account_id FROM main.ledger_account_statement ORDER BY account_id",
      on: database
    ) { row in
      try LedgerAccountStatement(
        accountID: row[0], closingDay: try requireInt(row[1]), dueDay: try requireInt(row[2]),
        paymentAccountID: row[3].isEmpty ? nil : row[3])
    }
  }

  private static func loadGoals(on database: OpaquePointer) throws -> [LedgerGoal] {
    try load(
      sql:
        "SELECT g.goal_id, g.name, g.account_id, g.amount_literal, g.currency_unit, g.target_year, g.target_month, g.target_day, g.display_order, g.origin_id, g.lifecycle, o.label, o.provenance_id FROM main.ledger_goal g JOIN main.ledger_origin o ON o.origin_id=g.origin_id ORDER BY g.display_order, g.goal_id",
      on: database
    ) { row in
      try LedgerGoal(
        id: row[0],
        origin: LedgerOrigin(
          id: row[9], label: row[11], provenanceID: row[12].isEmpty ? nil : row[12]),
        name: row[1], accountID: row[2],
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[3])),
        target: row[5].isEmpty
          ? nil
          : SourceLocalDate(
            year: requireInt(row[5]), month: requireInt(row[6]), day: requireInt(row[7])),
        displayOrder: try requireInt(row[8]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[10]))
    }
  }

  private static func loadInstallmentPlans(on database: OpaquePointer) throws
    -> [LedgerInstallmentPlan]
  {
    try load(
      sql:
        "SELECT p.plan_id, p.origin_id, p.account_id, p.category_id, p.principal_literal, p.currency_unit, p.occurrence_count, p.completed_count, p.lifecycle, o.label, o.provenance_id FROM main.ledger_installment_plan p JOIN main.ledger_origin o ON o.origin_id=p.origin_id",
      on: database
    ) { row in
      try LedgerInstallmentPlan(
        id: row[0],
        origin: LedgerOrigin(
          id: row[1], label: row[9], provenanceID: row[10].isEmpty ? nil : row[10]),
        accountID: row[2],
        categoryID: row[3].isEmpty ? nil : row[3],
        principal: CurrencyAmount(unitCode: row[5], amount: ExactDecimal(row[4])),
        occurrenceCount: try requireInt(row[6]), completedCount: try requireInt(row[7]),
        lifecycle: try requireRaw(LedgerInstallmentPlan.Lifecycle.self, row[8]))
    }
  }

  private struct ImportedTransferPair {
    let id: String
    let debit: ImportedEconomicEvent
    let credit: ImportedEconomicEvent
  }

  /// Every imported transfer leg must belong to exactly one pair: a debit leg and a credit leg
  /// in two different accounts. A leg without its partner, or a pair inside one account,
  /// cannot be shown as a transfer honestly, so the store refuses it.
  private static func importedTransferPairs(
    events: [ImportedEconomicEvent], on database: OpaquePointer
  ) throws -> [ImportedTransferPair] {
    let eventsByID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    let pairs = try load(
      sql:
        "SELECT transfer_id, debit_event_id, credit_event_id FROM main.economic_event_transfer ORDER BY transfer_id",
      on: database
    ) { row -> ImportedTransferPair in
      guard CanonicalIdentifier.isValid(row[0]),
        let debit = eventsByID[row[1]], debit.kind == .transfer, debit.direction == .decrease,
        let credit = eventsByID[row[2]], credit.kind == .transfer,
        credit.direction == .increase, debit.accountID != credit.accountID
      else { throw Error.incompatibleCanonicalStore }
      return ImportedTransferPair(id: row[0], debit: debit, credit: credit)
    }
    let pairedEventIDs = Set(pairs.flatMap { [$0.debit.id, $0.credit.id] })
    guard events.allSatisfy({ $0.kind != .transfer || pairedEventIDs.contains($0.id) }),
      !pairs.contains(where: { eventsByID[$0.id] != nil })
    else { throw Error.incompatibleCanonicalStore }
    return pairs
  }

  private struct ImportedEconomicEvent {
    let id: String
    let accountID: String
    let kind: LedgerTransactionKind
    let direction: LedgerEffectDirection
    let amount: CurrencyAmount
    let unitCode: String
    let occurredAt: SourceTemporal
  }

  private static func requireRaw<T: RawRepresentable>(_ type: T.Type, _ raw: String) throws -> T
  where T.RawValue == String {
    guard let value = T(rawValue: raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  private static func requireInt(_ raw: String) throws -> Int {
    guard let value = Int(raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  private static func requireInt64(_ raw: String) throws -> Int64 {
    guard let value = Int64(raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  private static func sourceAccountUID(eventID: String, on database: OpaquePointer) throws
    -> String?
  {
    try load(
      sql: """
        SELECT CAST(s.payload AS TEXT) FROM event_source_binding b
        JOIN sidecar_reference s ON s.sidecar_id = b.provenance_id AND s.event_id = b.event_id
        WHERE b.event_id = '\(eventID)' AND b.semantic = 'account' LIMIT 1
        """,
      on: database, map: { $0[0] }
    ).first
  }

  private static func loadEconomicEvents(on database: OpaquePointer) throws
    -> [ImportedEconomicEvent]
  {
    try load(
      sql:
        """
        SELECT event_id, account_id, event_kind, amount_literal, currency_unit,
          instant_milliseconds, local_year, local_month, local_day, local_hour, local_minute,
          local_second, local_millisecond, timezone_kind, timezone_value, temporal_precision,
          resolved_offset_seconds
        FROM main.economic_event ORDER BY event_id
        """,
      on: database
    ) { row in
      let kind: LedgerTransactionKind
      let direction: LedgerEffectDirection
      switch row[2] {
      case "income":
        kind = .income
        direction = .increase
      case "expense":
        kind = .expense
        direction = .decrease
      case "transfer_debit":
        kind = .transfer
        direction = .decrease
      case "transfer_credit":
        kind = .transfer
        direction = .increase
      case "adjustment":
        kind = .adjustment
        direction = .increase
      case "adjustment_debit":
        kind = .adjustment
        direction = .decrease
      default:
        throw Error.incompatibleCanonicalStore
      }
      let local = try SourceLocalDateTime(
        date: SourceLocalDate(
          year: try requireInt(row[6]), month: try requireInt(row[7]),
          day: try requireInt(row[8])),
        hour: try requireInt(row[9]), minute: try requireInt(row[10]),
        second: try requireInt(row[11]), millisecond: try requireInt(row[12]))
      let precision = try requireRaw(SourceTemporalPrecision.self, row[15])
      let instant = UTCInstant(epochMilliseconds: try requireInt64(row[5]))
      let occurred: SourceTemporal
      if row[13] == "iana" {
        occurred = try SourceTemporal.validatingPersistedIANA(
          instant: instant, localDateTime: local, identifier: row[14], precision: precision,
          resolvedOffsetSeconds: try requireInt(row[16]))
      } else {
        occurred = try SourceTemporal(
          instant: instant, localDateTime: local,
          timeZone: SourceTimeZone(fixedOffsetSeconds: try requireInt(row[14])),
          precision: precision,
          resolvedOffsetSeconds: try requireInt(row[16]))
      }
      return try ImportedEconomicEvent(
        id: row[0], accountID: row[1], kind: kind, direction: direction,
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[3])),
        unitCode: row[4], occurredAt: occurred)
    }
  }

  static func load<T>(
    sql: String, on database: OpaquePointer, map: ([String]) throws -> T
  ) throws -> [T] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    var values: [T] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      let columns = Int(sqlite3_column_count(statement))
      var row: [String] = []
      for index in 0..<columns {
        if sqlite3_column_type(statement, Int32(index)) == SQLITE_NULL {
          row.append("")
        } else if sqlite3_column_type(statement, Int32(index)) == SQLITE_INTEGER {
          row.append(String(sqlite3_column_int64(statement, Int32(index))))
        } else {
          row.append(text(statement, column: Int32(index)) ?? "")
        }
      }
      values.append(try map(row))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
    return values
  }

  public func readPreservedSource() throws -> [LedgerPreservedSourceRecord] {
    try Self.execute("BEGIN", on: database)
    defer { _ = try? Self.execute("COMMIT", on: database) }
    return try Self.loadPreservedSource(on: database)
  }

  package func containsImportHistory() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      guard let count = Self.scalarInt("SELECT count(*) FROM main.import_receipt", on: database)
      else { throw Error.incompatibleCanonicalStore }
      try Self.execute("COMMIT", on: database)
      return count > 0
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  package func portablePackageExportIsRepresentable() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      let result = try Self.portablePackageExportIsRepresentable(on: database)
      try Self.execute("COMMIT", on: database)
      return result
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  private static func portablePackageExportIsRepresentable(on database: OpaquePointer) throws
    -> Bool
  {
    guard
      let standaloneOriginCount = scalarInt(
        """
        SELECT EXISTS(
          SELECT 1 FROM main.ledger_origin o
          WHERE NOT EXISTS (SELECT 1 FROM main.ledger_account a WHERE a.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_category c WHERE c.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_transaction_revision r WHERE r.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_recurrence_rule r WHERE r.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_budget b WHERE b.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_goal g WHERE g.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_installment_plan p WHERE p.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_tag t WHERE t.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_transaction_template t WHERE t.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_memo m WHERE m.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_receipt_attachment r WHERE r.origin_id=o.origin_id)
        )
        """, on: database)
    else { throw Error.incompatibleCanonicalStore }
    return standaloneOriginCount != 1
  }

  package func isEmptyForPortablePackageImport() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      let tables = CanonicalLedgerSchema.expectedObjects
        .filter { $0.type == "table" && $0.name != "ledger_meta" }.map(\.name)
      let empty = try !Self.hasRows(in: tables, on: database)
      try Self.execute("COMMIT", on: database)
      return empty
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  private static func hasRows(in tables: [String], on database: OpaquePointer) throws -> Bool {
    for table in tables {
      guard let count = scalarInt("SELECT EXISTS(SELECT 1 FROM main.\(table))", on: database)
      else { throw Error.incompatibleCanonicalStore }
      if count == 1 { return true }
    }
    return false
  }

  fileprivate static func loadPreservedSource(on database: OpaquePointer) throws
    -> [LedgerPreservedSourceRecord]
  {
    let metadata = try load(
      sql: "SELECT value FROM main.ledger_meta WHERE key='source_preservation_v1'",
      on: database, map: { $0[0] })
    if let meta = metadata.first {
      guard metadata.count == 1,
        let canonicalCount = scalarInt(
          "SELECT (SELECT count(*) FROM main.receipt_preservation_payload) + (SELECT count(*) FROM main.sidecar_reference)",
          on: database), canonicalCount == 0,
        let data = meta.data(using: .utf8),
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: String]]
      else { throw Error.incompatibleCanonicalStore }
      return try rows.map { row in
        guard let table = row["table"], let recordKey = row["recordKey"],
          let columnName = row["columnName"], let storageClass = row["storageClass"],
          let encodedPayload = row["payload"], let payload = Data(base64Encoded: encodedPayload),
          let reasonCode = row["reasonCode"]
        else { throw Error.incompatibleCanonicalStore }
        return LedgerPreservedSourceRecord(
          table: table, recordKey: recordKey, columnName: columnName,
          storageClass: storageClass, payload: payload, reasonCode: reasonCode)
      }
    }
    var statement: OpaquePointer?
    let sql = """
      SELECT p.source_table, coalesce(p.source_record_key,''), coalesce(p.source_column_name,''),
        x.storage_class, x.payload
      FROM main.receipt_preservation_payload x
      JOIN main.provenance_reference p ON p.provenance_id = x.provenance_id
      UNION
      SELECT p.source_table, coalesce(p.source_record_key,''),
        coalesce(p.source_column_name,''), s.storage_class, s.payload
      FROM main.sidecar_reference s
      JOIN main.provenance_reference p ON p.provenance_id = s.provenance_id
      ORDER BY 1, 2, 3
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    var rows: [LedgerPreservedSourceRecord] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      let table = text(statement, column: 0) ?? ""
      let recordKey = text(statement, column: 1) ?? ""
      let columnName = text(statement, column: 2) ?? ""
      let storageClass = text(statement, column: 3) ?? ""
      let payload: Data
      if sqlite3_column_type(statement, 4) == SQLITE_NULL {
        payload = Data()
      } else if sqlite3_column_type(statement, 4) == SQLITE_BLOB {
        let count = Int(sqlite3_column_bytes(statement, 4))
        if count == 0 {
          payload = Data()
        } else if let pointer = sqlite3_column_blob(statement, 4) {
          payload = Data(bytes: pointer, count: count)
        } else {
          throw Error.incompatibleCanonicalStore
        }
      } else if sqlite3_column_type(statement, 4) == SQLITE_TEXT {
        payload = Data((text(statement, column: 4) ?? "").utf8)
      } else {
        throw Error.incompatibleCanonicalStore
      }
      rows.append(
        LedgerPreservedSourceRecord(
          table: table, recordKey: recordKey, columnName: columnName, storageClass: storageClass,
          payload: payload, reasonCode: "opaque_sidecar_preserved"))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
    return rows
  }

  public func semanticChecksum() throws -> String {
    try Self.execute("BEGIN", on: database)
    do {
      let result = try Self.canonicalChecksum(database)
      try Self.execute("COMMIT", on: database)
      return result
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  /// Publish an exact plaintext copy of the ledger with mode 0600.
  ///
  /// The copy is assembled and validated in the app's temporary folder, then written to
  /// `destination` with an exclusive create. Nothing else is created next to `destination`,
  /// because the App Sandbox only lets the app write the one file the person picked.
  /// - Returns: the lowercase SHA-256 hex digest of the published bytes.
  @discardableResult
  public func backupCanonicalDatabase(to destination: URL) throws -> String {
    try backupCanonicalDatabase(to: destination, testing: nil)
  }

  @discardableResult
  package func backupCanonicalDatabase(
    to destination: URL, staging stagingDirectory: URL? = nil,
    testing backupTestHook: BackupTestHook?
  ) throws -> String {
    guard destination.isFileURL, destination.path.hasPrefix("/") else {
      throw Error.incompatibleCanonicalStore
    }
    let stagingURL = (stagingDirectory ?? FileManager.default.temporaryDirectory)
      .resolvingSymlinksInPath()
    guard stagingURL.isFileURL, stagingURL.path.hasPrefix("/") else {
      throw Error.incompatibleCanonicalStore
    }
    try validateBoundPath()
    let parentURL = destination.deletingLastPathComponent()
    let leaf = destination.lastPathComponent
    // A save panel grants just the file. Search lets us bind the folder for openat,
    // identity checks, cleanup and fsync without asking to read its contents.
    let parentDescriptor = Darwin.open(
      parentURL.path, O_SEARCH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parentDescriptor >= 0, !leaf.isEmpty, leaf != ".", leaf != ".." else {
      if parentDescriptor >= 0 { Darwin.close(parentDescriptor) }
      throw Error.incompatibleCanonicalStore
    }
    defer { Darwin.close(parentDescriptor) }
    let stagingDescriptor = Darwin.open(
      stagingURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard stagingDescriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    defer { Darwin.close(stagingDescriptor) }
    let temporaryLeaf = ".ledger-atlas-backup-\(UUID().uuidString).tmp"
    let descriptor = Darwin.openat(
      stagingDescriptor, temporaryLeaf,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard descriptor >= 0 else { throw Self.fileFailure(errno) }
    guard fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var createdIdentity = stat()
    guard fstat(descriptor, &createdIdentity) == 0, Self.isSafeCanonicalFile(createdIdentity) else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var published = false
    // What this backup has written to the temporary file so far. Anything else found there is
    // someone else's and is never deleted.
    var copied = BackupContent()
    defer {
      if !published,
        Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf),
        Self.matches(descriptor, copied),
        Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
      {
        _ = ftruncate(descriptor, 0)
        _ = fsync(descriptor)
        if Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
        {
          _ = unlinkat(stagingDescriptor, temporaryLeaf, 0)
        }
        _ = fsync(stagingDescriptor)
      }
      Darwin.close(descriptor)
    }
    try backupTestHook?(.afterTemporaryFileCreated)
    var retainedEmptyIdentity = stat()
    var emptyAtPath = stat()
    guard fstat(descriptor, &retainedEmptyIdentity) == 0,
      Self.sameFile(createdIdentity, retainedEmptyIdentity),
      fstatat(stagingDescriptor, temporaryLeaf, &emptyAtPath, AT_SYMLINK_NOFOLLOW) == 0,
      Self.sameFile(retainedEmptyIdentity, emptyAtPath),
      Self.isSafeCanonicalFile(retainedEmptyIdentity)
    else { throw Error.incompatibleCanonicalStore }

    // One read transaction covers the checksum and the copy, so both see the same ledger.
    let expectedChecksum: String
    try Self.execute("BEGIN", on: database)
    do {
      expectedChecksum = try Self.canonicalChecksum(database)
      try Self.copyDatabase(database, to: descriptor, copied: &copied)
      try Self.execute("COMMIT", on: database)
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
    guard fsync(descriptor) == 0 else { throw Self.fileFailure(errno) }
    guard fstat(descriptor, &createdIdentity) == 0,
      createdIdentity.st_size == copied.byteCount, Self.isSafeCanonicalFile(createdIdentity)
    else {
      throw Error.incompatibleCanonicalStore
    }
    let validationDatabase = try Self.openReadOnlyDatabase(descriptor)
    do {
      try Self.validateCanonicalSchema(on: validationDatabase)
      try CanonicalLedgerHealth.validate(
        validationDatabase,
        trustKey: try self.url.flatMap {
          try LedgerReceiptTrust.key(for: $0, create: false)
        })
      guard try Self.canonicalChecksum(validationDatabase) == expectedChecksum else {
        throw Error.incompatibleCanonicalStore
      }
      sqlite3_close(validationDatabase)
    } catch {
      let failure = Self.reported(error, on: validationDatabase)
      sqlite3_close(validationDatabase)
      throw failure
    }
    try backupTestHook?(.afterTemporaryFileValidated)
    var retainedValidatedIdentity = stat()
    var validatedAtPath = stat()
    guard fstat(descriptor, &retainedValidatedIdentity) == 0,
      Self.sameFile(createdIdentity, retainedValidatedIdentity),
      retainedValidatedIdentity.st_size == copied.byteCount,
      fstatat(stagingDescriptor, temporaryLeaf, &validatedAtPath, AT_SYMLINK_NOFOLLOW) == 0,
      Self.sameFile(retainedValidatedIdentity, validatedAtPath),
      Self.matches(descriptor, copied)
    else { throw Error.incompatibleCanonicalStore }
    try backupTestHook?(.beforeDestinationPublication)
    let publishedIdentity = try Self.publishBackupCopy(
      descriptor, createdIdentity: createdIdentity, stagingDescriptor: stagingDescriptor,
      parentDescriptor: parentDescriptor, temporaryLeaf: temporaryLeaf, destinationLeaf: leaf,
      content: copied, testing: backupTestHook)
    guard
      Self.backupTemporaryIsBound(
        descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
        temporaryLeaf: temporaryLeaf)
    else { throw Error.backupPublicationCompleted }
    guard unlinkat(stagingDescriptor, temporaryLeaf, 0) == 0, fsync(stagingDescriptor) == 0 else {
      throw Error.backupPublicationCompleted
    }
    published = true
    do {
      try backupTestHook?(.afterDestinationPublished)
      guard
        Self.backupDestinationIsBound(
          parentDescriptor, leaf: leaf, expectedIdentity: publishedIdentity),
        fsync(parentDescriptor) == 0
      else { throw Error.backupPublicationCompleted }
      try Self.validatePath(destination, matches: publishedIdentity)
      try validateBoundPath()
    } catch {
      throw Error.backupPublicationCompleted
    }
    return copied.digest
  }

  /// The bytes a backup has written: how many, and their SHA-256.
  private struct BackupContent {
    private(set) var byteCount: Int64 = 0
    private var hasher = SHA256()

    var digest: String {
      hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) {
      hasher.update(bufferPointer: bytes)
      byteCount += Int64(bytes.count)
    }
  }

  /// Copies the open database to `descriptor` a megabyte at a time, so backing up a ledger of
  /// a gigabyte doesn't need a gigabyte of memory (#189). It reads through SQLite's own open
  /// file: opening the ledger a second time, and closing it, would drop SQLite's locks on it.
  /// The caller holds a read transaction, under which the file is exactly the committed ledger.
  private static func copyDatabase(
    _ database: OpaquePointer, to descriptor: Int32, copied: inout BackupContent
  ) throws {
    func write(_ bytes: UnsafeRawBufferPointer) throws {
      var offset = 0
      while offset < bytes.count {
        let written = Darwin.write(
          descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        guard written > 0 else { throw fileFailure(errno) }
        copied.append(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + written)]))
        offset += written
      }
    }
    var file: UnsafeMutablePointer<sqlite3_file>?
    guard
      sqlite3_file_control(database, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
      let file, let methods = file.pointee.pMethods, let read = methods.pointee.xRead,
      let fileSize = methods.pointee.xFileSize
    else {
      // A ledger in memory has no file; tests use one.
      var count: sqlite3_int64 = 0
      guard let bytes = sqlite3_serialize(database, "main", &count, 0), count > 0 else {
        throw Error.incompatibleCanonicalStore
      }
      defer { sqlite3_free(bytes) }
      return try write(UnsafeRawBufferPointer(start: bytes, count: Int(count)))
    }
    var size: sqlite3_int64 = 0
    guard fileSize(file, &size) == SQLITE_OK, size > 0 else {
      throw Error.incompatibleCanonicalStore
    }
    let chunk = 1 << 20
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
    defer { buffer.deallocate() }
    var offset: sqlite3_int64 = 0
    while offset < size {
      let amount = Int(min(sqlite3_int64(chunk), size - offset))
      let status = read(file, buffer.baseAddress, Int32(amount), offset)
      guard status == SQLITE_OK else {
        throw storageFailure(status) ?? .incompatibleCanonicalStore
      }
      try write(UnsafeRawBufferPointer(rebasing: buffer[..<amount]))
      offset += sqlite3_int64(amount)
    }
  }

  private static func backupTemporaryIsBound(
    _ descriptor: Int32, createdIdentity: stat, parentDescriptor: Int32, temporaryLeaf: String
  ) -> Bool {
    var retained = stat()
    var atPath = stat()
    return fstat(descriptor, &retained) == 0
      && sameInode(retained, createdIdentity)
      && isSafeCanonicalFile(retained)
      && fstatat(parentDescriptor, temporaryLeaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0
      && sameFile(retained, atPath)
      && isSafeCanonicalFile(atPath)
  }

  private static func backupDestinationIsBound(
    _ parentDescriptor: Int32, leaf: String, expectedIdentity: stat
  ) -> Bool {
    var atPath = stat()
    return fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0
      && isSafeCanonicalFile(atPath) && sameFile(atPath, expectedIdentity)
  }

  /// Publish a backup by copying bytes from the authenticated temporary descriptor. The final
  /// destination never consumes a replacement that appeared at the temporary pathname.
  private static func publishBackupCopy(
    _ source: Int32, createdIdentity: stat, stagingDescriptor: Int32, parentDescriptor: Int32,
    temporaryLeaf: String, destinationLeaf: String, content: BackupContent,
    testing backupTestHook: BackupTestHook?
  ) throws -> stat {
    guard
      backupTemporaryIsBound(
        source, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
        temporaryLeaf: temporaryLeaf)
    else { throw Error.incompatibleCanonicalStore }
    let destination = Darwin.openat(
      parentDescriptor, destinationLeaf,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard destination >= 0 else {
      let code = errno
      throw code == EEXIST ? Error.backupDestinationExists : fileFailure(code)
    }
    var destinationIdentity = stat()
    guard fstat(destination, &destinationIdentity) == 0,
      isSafeCanonicalFile(destinationIdentity)
    else {
      Darwin.close(destination)
      _ = unlinkat(parentDescriptor, destinationLeaf, 0)
      _ = fsync(parentDescriptor)
      throw Error.incompatibleCanonicalStore
    }
    do {
      var sourceIdentity = stat()
      guard fstat(source, &sourceIdentity) == 0, isSafeCanonicalFile(sourceIdentity),
        sourceIdentity.st_size == off_t(content.byteCount)
      else { throw Error.incompatibleCanonicalStore }
      var offset: off_t = 0
      var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
      while offset < sourceIdentity.st_size {
        let amount = min(buffer.count, Int(sourceIdentity.st_size - offset))
        let readCount = pread(source, &buffer, amount, offset)
        guard readCount == amount else { throw Error.incompatibleCanonicalStore }
        var written = 0
        while written < amount {
          let count = buffer.withUnsafeBytes {
            Darwin.write(destination, $0.baseAddress!.advanced(by: written), amount - written)
          }
          guard count > 0 else { throw fileFailure(errno) }
          written += count
        }
        offset += off_t(amount)
      }
      guard fsync(destination) == 0 else { throw fileFailure(errno) }
      guard
        backupTemporaryIsBound(
          source, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
      else { throw Error.incompatibleCanonicalStore }
      try backupTestHook?(.afterDestinationCopyBeforeValidation)
      guard matches(destination, content) else { throw Error.incompatibleCanonicalStore }
      destinationIdentity = try destinationIdentityOf(destination)
      guard isSafeCanonicalFile(destinationIdentity),
        backupDestinationIsBound(
          parentDescriptor, leaf: destinationLeaf, expectedIdentity: destinationIdentity),
        fsync(parentDescriptor) == 0
      else { throw Error.incompatibleCanonicalStore }
      Darwin.close(destination)
      return destinationIdentity
    } catch {
      var atPath = stat()
      if fstatat(parentDescriptor, destinationLeaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
        sameInode(atPath, destinationIdentity)
      {
        _ = unlinkat(parentDescriptor, destinationLeaf, 0)
        _ = fsync(parentDescriptor)
      }
      Darwin.close(destination)
      throw error
    }
  }

  private static func destinationIdentityOf(_ descriptor: Int32) throws -> stat {
    var value = stat()
    guard fstat(descriptor, &value) == 0 else { throw Error.incompatibleCanonicalStore }
    return value
  }

  /// Whether the file holds exactly `content`, and did not change while it was read.
  private static func matches(_ descriptor: Int32, _ content: BackupContent) -> Bool {
    var before = stat()
    guard fstat(descriptor, &before) == 0, isSafeCanonicalFile(before),
      before.st_size == off_t(content.byteCount)
    else { return false }
    var found = BackupContent()
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
    defer { buffer.deallocate() }
    while found.byteCount < content.byteCount {
      let amount = min(buffer.count, Int(content.byteCount - found.byteCount))
      guard pread(descriptor, buffer.baseAddress, amount, off_t(found.byteCount)) == amount else {
        return false
      }
      found.append(UnsafeRawBufferPointer(rebasing: buffer[..<amount]))
    }
    var after = stat()
    return found.digest == content.digest && fstat(descriptor, &after) == 0
      && sameFile(before, after)
  }

  private func validateBoundPath() throws {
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

  package static func canonicalChecksum(
    _ database: OpaquePointer, queries: [String] = CanonicalLedgerSchema.checksumQueries
  ) throws -> String {
    var hasher = SHA256()
    updateChecksum(&hasher, Data("ledger-atlas/canonical-checksum/v1".utf8))
    for sql in queries {
      updateChecksum(&hasher, Data(sql.utf8))
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
        let statement
      else { throw Error.incompatibleCanonicalStore }
      defer { sqlite3_finalize(statement) }
      while true {
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { break }
        guard result == SQLITE_ROW else { throw Error.incompatibleCanonicalStore }
        for column in 0..<sqlite3_column_count(statement) {
          switch sqlite3_column_type(statement, column) {
          case SQLITE_NULL:
            updateChecksum(&hasher, Data([0]))
          case SQLITE_INTEGER:
            updateChecksum(&hasher, Data([1]))
            updateChecksum(
              &hasher, Data(String(sqlite3_column_int64(statement, column)).utf8))
          case SQLITE_TEXT:
            updateChecksum(&hasher, Data([2]))
            let count = Int(sqlite3_column_bytes(statement, column))
            if count == 0 {
              updateChecksum(&hasher, Data())
            } else if let bytes = sqlite3_column_text(statement, column) {
              updateChecksum(&hasher, Data(bytes: bytes, count: count))
            } else {
              throw Error.incompatibleCanonicalStore
            }
          case SQLITE_BLOB:
            updateChecksum(&hasher, Data([3]))
            let count = Int(sqlite3_column_bytes(statement, column))
            if count == 0 {
              updateChecksum(&hasher, Data())
            } else if let bytes = sqlite3_column_blob(statement, column) {
              updateChecksum(&hasher, Data(bytes: bytes, count: count))
            } else {
              throw Error.incompatibleCanonicalStore
            }
          default:
            throw Error.incompatibleCanonicalStore
          }
        }
      }
    }
    return CanonicalReceiptDigest.hex(hasher.finalize())
  }

  private static func updateChecksum(_ hasher: inout SHA256, _ data: Data) {
    var length = UInt64(data.count).bigEndian
    withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
    hasher.update(data: data)
  }

  static func ensureOrigin(_ origin: LedgerOrigin, on database: OpaquePointer) throws {
    if originMatches(origin, on: database) { return }
    try run(
      """
      INSERT INTO main.ledger_origin(origin_id, label, provenance_id) VALUES (?, ?, ?)
      ON CONFLICT(origin_id) DO NOTHING
      """,
      values: [.text(origin.id), .text(origin.label), .optionalText(origin.provenanceID)],
      on: database)
    guard originMatches(origin, on: database) else { throw Error.incompatibleCanonicalStore }
  }

  static func placeholderResult(
    origin: LedgerOrigin, status: MutationStatus = .committed
  ) throws -> MutationResult {
    let accountID = String(repeating: "a", count: 64)
    let transactionID = try StableLedgerID.transaction(
      origin: origin, localKey: String(repeating: "e", count: 64))
    let draft = try LedgerTransactionDraft(
      effects: [
        try LedgerTransactionEffect(
          accountID: accountID, direction: .increase,
          amount: CurrencyAmount(unitCode: "USD", amount: ExactDecimal("1")))
      ], categoryID: nil, kind: .adjustment, occurredAt: accountPlaceholderTemporal(),
      origin: origin)
    return .init(
      status: status,
      revision: try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
        transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static func accountPlaceholderTemporal() throws -> SourceTemporal {
    try SourceTemporal(
      resolving: SourceLocalDateTime(date: SourceLocalDate(year: 1970, month: 1, day: 1)),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .day)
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

  private func makeRevision(
    transactionID: String, number: Int, predecessorID: String?, draft: LedgerTransactionDraft,
    lifecycle: LedgerLifecycleState, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try .init(
      id: StableLedgerID.revision(transactionID: transactionID, revision: number),
      transactionID: transactionID, revision: number, predecessorID: predecessorID, draft: draft,
      lifecycle: lifecycle, createdAt: createdAt)
  }

  /// A new entry needs an open category. A correction may keep the category the entry already has
  /// after that category was closed: otherwise nothing about its old entries could be fixed
  /// (#271). A refund's category is the one it takes spending back from.
  private static func validateReferences(
    _ revision: LedgerTransactionRevision, correcting predecessor: LedgerTransactionRevision? = nil,
    newAccount: LedgerAccount? = nil, hadCategoryBefore: Bool = false,
    onClosedAccounts: Bool = false, in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws {
    let accounts = snapshot.accounts + (newAccount.map { [$0] } ?? [])
    guard
      revision.draft.effects.allSatisfy({ effect in
        accounts.contains {
          $0.id == effect.accountID && $0.currencyUnit == effect.amount.unitCode
            && ($0.lifecycle == .active || onClosedAccounts)
        }
      })
        && originMatches(revision.draft.origin, on: database)
        && categoryIsUsable(
          revision.draft.reportCategoryID, for: revision.draft.reportKind,
          evenIfClosed: onClosedAccounts || hadCategoryBefore
            || predecessor?.draft.reportCategoryID == revision.draft.reportCategoryID, on: database)
    else { throw Error.incompatibleCanonicalStore }
  }

  private static func originMatches(_ origin: LedgerOrigin, on database: OpaquePointer) -> Bool {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database, "SELECT label, provenance_id FROM main.ledger_origin WHERE origin_id=?", -1,
        &statement, nil
      ) == SQLITE_OK, let statement,
      bind(.text(origin.id), to: statement, at: 1), sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return false
    }
    defer { sqlite3_finalize(statement) }
    return text(statement, column: 0) == origin.label
      && optionalText(statement, column: 1) == origin.provenanceID
  }

  private static func categoryIsActive(
    _ categoryID: String?, for kind: LedgerTransactionKind, on database: OpaquePointer
  ) -> Bool {
    categoryIsUsable(categoryID, for: kind, evenIfClosed: false, on: database)
  }

  private static func categoryIsUsable(
    _ categoryID: String?, for kind: LedgerTransactionKind, evenIfClosed: Bool, on database: OpaquePointer
  ) -> Bool {
    guard let categoryID else { return true }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database, "SELECT lifecycle, kind FROM main.ledger_category WHERE category_id=?", -1,
        &statement, nil
      ) == SQLITE_OK, let statement,
      bind(.text(categoryID), to: statement, at: 1), sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return false
    }
    defer { sqlite3_finalize(statement) }
    return (evenIfClosed || text(statement, column: 0) == LedgerLifecycleState.active.rawValue)
      && text(statement, column: 1).flatMap(LedgerCategoryKind.init(rawValue:))?.accepts(kind)
        == true
  }

  private static func predecessor(
    transactionID: String, revisionID: String, in snapshot: LedgerReadSnapshot
  ) throws -> LedgerTransactionRevision {
    guard let revision = snapshot.revisionHistory.first(where: { $0.id == revisionID }),
      revision.transactionID == transactionID
    else { throw Error.incompatibleCanonicalStore }
    return revision
  }

  package static func insert(
    _ revision: LedgerTransactionRevision, on database: OpaquePointer,
    includingSourceLiterals: Bool = true
  ) throws {
    let temporal = revision.draft.occurredAt
    let local = temporal.localDateTime
    let zone: (String, String)
    if let identifier = temporal.timeZone.ianaIdentifier {
      zone = ("iana", identifier)
    } else if let offset = temporal.timeZone.fixedOffsetSeconds {
      zone = ("fixed", String(offset))
    } else {
      throw Error.incompatibleCanonicalStore
    }
    try run(
      """
      INSERT INTO main.ledger_transaction_revision(
        revision_id, transaction_id, revision, predecessor_id, category_id, kind,
        instant_milliseconds, local_year, local_month, local_day, local_hour, local_minute,
        local_second, local_millisecond, timezone_kind, timezone_value, temporal_precision,
        resolved_offset_seconds, note, rounding_policy, origin_id, lifecycle, created_at_milliseconds
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      values: [
        .text(revision.id), .text(revision.transactionID), .int(revision.revision),
        .optionalText(revision.predecessorID), .optionalText(revision.draft.categoryID),
        .text(revision.draft.kind.rawValue), .int64(temporal.instant.epochMilliseconds),
        .int(local.date.year), .int(local.date.month), .int(local.date.day), .int(local.hour),
        .int(local.minute), .int(local.second), .int(local.millisecond), .text(zone.0),
        .text(zone.1), .text(temporal.precision.rawValue), .int(temporal.resolvedOffsetSeconds),
        .optionalText(revision.draft.note), .optionalText(revision.draft.roundingPolicy?.rawValue),
        .text(revision.draft.origin.id), .text(revision.lifecycle.rawValue),
        .int64(revision.createdAt.epochMilliseconds),
      ], on: database)
    for effect in revision.draft.effects {
      try run(
        "INSERT INTO main.ledger_transaction_effect(revision_id, account_id, direction, amount_literal, currency_unit) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(revision.id), .text(effect.accountID), .text(effect.direction.rawValue),
          .text(effect.amount.amount.rawLiteral), .text(effect.amount.unitCode),
        ], on: database)
    }
    for (ordinal, literal) in revision.draft.sourceLiterals.enumerated()
    where includingSourceLiterals {
      try run(
        "INSERT INTO main.ledger_transaction_source_literal(revision_id, ordinal, field, literal, provenance_id) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(revision.id), .int(ordinal), .text(literal.field), .text(literal.literal),
          .optionalText(literal.provenanceID),
        ], on: database)
    }
  }

  private static func dataVersion(of database: OpaquePointer) -> Int64? {
    scalarInt("PRAGMA data_version", on: database).map(Int64.init)
  }

  private static func validateCanonicalSchema(
    on database: OpaquePointer, checkingForeignKeys: Bool = true, checkingIntegrity: Bool = true
  ) throws {
    guard
      scalarInt("PRAGMA application_id", on: database) == Int(CanonicalLedgerSchema.applicationID),
      scalarText("SELECT value FROM ledger_meta WHERE key='ledger_identity'", on: database)
        == "ledger-atlas-canonical",
      let version = scalarText(
        "SELECT value FROM ledger_meta WHERE key='schema_version'", on: database)
    else { throw Error.incompatibleCanonicalStore }
    guard version == String(CanonicalLedgerSchema.version) else {
      throw Int(version) == nil ? Error.incompatibleCanonicalStore : Error.schemaMismatch
    }
    guard
      scalarText("SELECT value FROM ledger_meta WHERE key='schema_fingerprint'", on: database)
        == CanonicalLedgerSchema.fingerprint,
      schemaObjects(on: database) == CanonicalLedgerSchema.expectedObjects,
      !checkingIntegrity || scalarText("PRAGMA quick_check", on: database) == "ok",
      !checkingForeignKeys || hasNoRows("PRAGMA foreign_key_check", on: database)
    else { throw Error.incompatibleCanonicalStore }
  }

  private static func schemaObjects(on database: OpaquePointer) -> [CanonicalSchemaObject]? {
    let sql =
      "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return nil
    }
    defer { sqlite3_finalize(statement) }
    var objects: [CanonicalSchemaObject] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let type = text(statement, column: 0),
        let name = text(statement, column: 1),
        let tableName = text(statement, column: 2),
        let ddl = text(statement, column: 3)
      else { return nil }
      objects.append(
        .init(
          type: type, name: name, tableName: tableName,
          ddl: CanonicalLedgerSchema.normalizedDDL(ddl)))
    }
    return objects.sorted { ($0.type, $0.name) < ($1.type, $1.name) }
  }

  private static func scalarInt(_ sql: String, on database: OpaquePointer) -> Int? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return nil
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return Int(sqlite3_column_int64(statement, 0))
  }

  private static func scalarText(_ sql: String, on database: OpaquePointer) -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return nil
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return text(statement, column: 0)
  }

  static func text(_ statement: OpaquePointer, column: Int32) -> String? {
    guard let value = sqlite3_column_text(statement, column) else { return nil }
    let byteCount = sqlite3_column_bytes(statement, column)
    guard byteCount >= 0 else { return nil }
    let data = Data(bytes: value, count: Int(byteCount))
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
    return text
  }

  private static func optionalText(_ statement: OpaquePointer, column: Int32) -> String? {
    sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : text(statement, column: column)
  }

  private static func hasNoRows(_ sql: String, on database: OpaquePointer) -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return false
    }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_DONE
  }

  static func execute(_ sql: String, on database: OpaquePointer) throws {
    let result = sqlite3_exec(database, sql, nil, nil, nil)
    // The extended code names the failure (for example which I/O step), where the primary code
    // alone says only "I/O error".
    guard result == SQLITE_OK else {
      let code = sqlite3_extended_errcode(database)
      #if DEBUG
        // Test builds also say which system call failed. Only the statement's first word, the
        // codes and errno are printed: never values.
        if code & 0xff == SQLITE_IOERR {
          let verb = sql.split(separator: " ").first.map(String.init) ?? ""
          let systemErrno = sqlite3_system_errno(database)
          var described = [CChar](repeating: 0, count: 1024)
          csqlite_debug_describe_main_descriptor(database, &described, described.count)
          FileHandle.standardError.write(
            Data(
              "LedgerStore: \(verb) failed with SQLite \(code), errno \(systemErrno); \(String(cString: described))\n"
                .utf8))
        }
      #endif
      switch code & 0xff {
      case SQLITE_CORRUPT, SQLITE_NOTADB: throw Error.incompatibleCanonicalStore
      default: throw storageFailure(code) ?? Error.sqliteFailure(code: code)
      }
    }
  }

  /// The typed failure for a SQLite code that says the Mac, not the ledger, stopped the work.
  /// `SQLITE_CANTOPEN` is left out: the pinned VFS returns it for files it refuses (ADR 0010).
  /// A ledger file moved or replaced while open is a refused file too. macOS's SQLite watches
  /// for that itself and can stop the write before this store's own check does.
  package static func storageFailure(_ code: Int32) -> Error? {
    if code == fileReplacedCode { return .incompatibleCanonicalStore }
    return switch code & 0xff {
    case SQLITE_BUSY, SQLITE_LOCKED: .busy
    case SQLITE_FULL: .storageFull
    case SQLITE_IOERR: .ioFailure(code: code)
    default: nil
    }
  }

  /// `SQLITE_IOERR_VNODE`: the open file was renamed, replaced or deleted. The macro does not
  /// reach Swift.
  static let fileReplacedCode = SQLITE_IOERR | (27 << 8)

  /// The same for the `errno` of a file call; any other `errno` is a refused file.
  static func fileFailure(_ code: Int32) -> Error {
    switch code {
    case ENOSPC, EDQUOT: .storageFull
    case EIO, ENXIO, ENODEV: .ioFailure(code: code)
    default: .incompatibleCanonicalStore
    }
  }

  /// The error to report for work that failed on `database`. The checks only see a query that
  /// returned nothing, so SQLite's last code tells a locked ledger or a failing disk from a
  /// ledger that is wrong. Call this before ROLLBACK, which replaces that code.
  private static func reported(_ error: any Swift.Error, on database: OpaquePointer) -> Error {
    if let error = error as? Error, error != .incompatibleCanonicalStore { return error }
    return storageFailure(sqlite3_extended_errcode(database)) ?? .incompatibleCanonicalStore
  }

  enum SQLValue {
    case text(String)
    case optionalText(String?)
    case int(Int)
    case optionalInt(Int?)
    case int64(Int64)
    case blob(Data)
  }

  static func run(_ sql: String, values: [SQLValue], on database: OpaquePointer) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() {
      guard bind(value, to: statement, at: Int32(offset + 1)) else {
        throw Error.incompatibleCanonicalStore
      }
    }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
  }

  static func bind(_ value: SQLValue, to statement: OpaquePointer, at index: Int32) -> Bool
  {
    switch value {
    case .text(let text):
      return text.withCString {
        sqlite3_bind_text(
          statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
          == SQLITE_OK
      }
    case .optionalText(let value):
      guard let value else { return sqlite3_bind_null(statement, index) == SQLITE_OK }
      return bind(.text(value), to: statement, at: index)
    case .int(let value): return sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
    case .optionalInt(let value):
      guard let value else { return sqlite3_bind_null(statement, index) == SQLITE_OK }
      return bind(.int(value), to: statement, at: index)
    case .int64(let value): return sqlite3_bind_int64(statement, index, value) == SQLITE_OK
    case .blob(let data):
      return data.withUnsafeBytes {
        sqlite3_bind_blob64(
          statement, index, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), UInt64(data.count),
          unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
      }
    }
  }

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

  private static func openRecoveryJournal(at url: URL) throws -> Int32? {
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

  private static func validateNoSQLiteCompanions(at url: URL) throws {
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

  private static func validatePath(_ url: URL, matches expected: stat) throws {
    var atPath = stat()
    guard lstat(url.path, &atPath) == 0, sameFile(expected, atPath) else {
      throw Error.incompatibleCanonicalStore
    }
  }

  private static func validateMutablePath(_ url: URL, matches expected: stat) throws {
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

  private static func sameInode(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
  }

  private static func isSafeCanonicalFile(_ value: stat) -> Bool {
    (value.st_mode & S_IFMT) == S_IFREG && value.st_uid == getuid() && value.st_nlink == 1
      && (value.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
  }

  private static func openReadOnlyDatabase(_ descriptor: Int32) throws -> OpaquePointer {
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

  private static func validateCanonicalJournalMode(on database: OpaquePointer) throws {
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

// MARK: - Tags, transaction templates and memos (schema v12)

extension LedgerStore {
  /// Adds a tag. Retrying with the same tag is a no-op; a different tag under the same ID fails.
  public func createTag(_ tag: LedgerTag) throws {
    _ = try mutate { _ in
      let tags = try Self.loadTags(on: database)
      if let existing = tags.first(where: { $0.id == tag.id }) {
        guard existing == tag else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: tag.origin, status: .unchanged)
      }
      guard tag.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      try Self.ensureUniqueActiveTagNames(tags + [tag])
      try Self.ensureOrigin(tag.origin, on: database)
      try Self.run(
        "INSERT INTO main.ledger_tag(tag_id, name, origin_id, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(tag.id), .text(tag.name), .text(tag.origin.id), .text(tag.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: tag.origin)
    }
  }

  /// Renames or tombstones a tag. Its ID, origin and every stored link stay as they are, so
  /// history shows the new name and a tombstoned tag still labels the revisions it was on.
  public func updateTag(_ tag: LedgerTag) throws {
    _ = try mutate { _ in
      let tags = try Self.loadTags(on: database)
      guard let existing = tags.first(where: { $0.id == tag.id }), existing.origin == tag.origin
      else { throw Error.incompatibleCanonicalStore }
      if existing == tag {
        return try Self.placeholderResult(origin: tag.origin, status: .unchanged)
      }
      // A retired tag can only come back, as it was.
      guard existing.lifecycle == .active || (tag.lifecycle == .active && tag.name == existing.name)
      else { throw Error.incompatibleCanonicalStore }
      try Self.ensureUniqueActiveTagNames(tags.map { $0.id == tag.id ? tag : $0 })
      try Self.run(
        "UPDATE main.ledger_tag SET name=?, lifecycle=? WHERE tag_id=?",
        values: [.text(tag.name), .text(tag.lifecycle.rawValue), .text(tag.id)], on: database)
      return try Self.placeholderResult(origin: tag.origin)
    }
  }

  /// Creates or edits a template. Editing changes future drafts only; a tombstoned template
  /// cannot change again.
  public func saveTransactionTemplate(_ template: LedgerTransactionTemplate) throws {
    _ = try mutate { snapshot in
      let existing = try Self.loadTransactionTemplates(on: database)
        .first(where: { $0.id == template.id })
      if let existing {
        if existing == template {
          return try Self.placeholderResult(origin: template.origin, status: .unchanged)
        }
        guard existing.origin == template.origin, existing.lifecycle == .active else {
          throw Error.incompatibleCanonicalStore
        }
      } else {
        guard template.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      }
      try Self.validateTemplateReferences(template, previous: existing, in: snapshot, on: database)
      try Self.ensureOrigin(template.origin, on: database)
      try Self.run(
        """
        INSERT INTO main.ledger_transaction_template(
          template_id, name, kind, category_id, amount_literal, currency_unit, note, account_id,
          counter_account_id, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(template_id) DO UPDATE SET
          name=excluded.name, kind=excluded.kind, category_id=excluded.category_id,
          amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
          note=excluded.note, account_id=excluded.account_id,
          counter_account_id=excluded.counter_account_id, lifecycle=excluded.lifecycle
        """,
        values: [
          .text(template.id), .text(template.name), .text(template.kind.rawValue),
          .optionalText(template.categoryID), .text(template.amount.amount.rawLiteral),
          .text(template.amount.unitCode), .optionalText(template.note),
          .text(template.accountID), .optionalText(template.counterAccountID),
          .text(template.origin.id), .text(template.lifecycle.rawValue),
        ], on: database)
      try Self.run(
        "DELETE FROM main.ledger_template_tag WHERE template_id=?",
        values: [.text(template.id)], on: database)
      for tagID in template.tags.tagIDs {
        try Self.run(
          "INSERT INTO main.ledger_template_tag(template_id, tag_id) VALUES (?, ?)",
          values: [.text(template.id), .text(tagID)], on: database)
      }
      return try Self.placeholderResult(origin: template.origin)
    }
  }

  /// Creates, edits or tombstones a dated memo. Memos never touch balances.
  public func saveMemo(_ memo: LedgerMemo) throws {
    _ = try mutate { _ in
      if let existing = try Self.loadMemos(on: database).first(where: { $0.id == memo.id }) {
        if existing == memo {
          return try Self.placeholderResult(origin: memo.origin, status: .unchanged)
        }
        guard existing.origin == memo.origin, existing.lifecycle == .active else {
          throw Error.incompatibleCanonicalStore
        }
      } else {
        guard memo.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      }
      try Self.ensureOrigin(memo.origin, on: database)
      try Self.run(
        """
        INSERT INTO main.ledger_memo(
          memo_id, body, local_year, local_month, local_day, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(memo_id) DO UPDATE SET
          body=excluded.body, local_year=excluded.local_year,
          local_month=excluded.local_month, local_day=excluded.local_day,
          lifecycle=excluded.lifecycle
        """,
        values: [
          .text(memo.id), .text(memo.body), .int(memo.date.year), .int(memo.date.month),
          .int(memo.date.day), .text(memo.origin.id), .text(memo.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: memo.origin)
    }
  }

  /// Restores annotations from a portable package into an empty ledger. Rows are written as
  /// stored, including tombstoned tags that history still points at; foreign keys and the
  /// post-write health check reject dangling links.
  static func writeImportedAnnotations(
    tags: [LedgerTag], revisionTags: [String: LedgerTagLinks],
    templates: [LedgerTransactionTemplate], memos: [LedgerMemo], on database: OpaquePointer
  ) throws {
    for tag in tags {
      try ensureOrigin(tag.origin, on: database)
      try run(
        "INSERT INTO main.ledger_tag(tag_id, name, origin_id, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(tag.id), .text(tag.name), .text(tag.origin.id), .text(tag.lifecycle.rawValue),
        ], on: database)
    }
    for (revisionID, links) in revisionTags {
      for tagID in links.tagIDs {
        try run(
          "INSERT INTO main.ledger_revision_tag(revision_id, tag_id) VALUES (?, ?)",
          values: [.text(revisionID), .text(tagID)], on: database)
      }
    }
    for template in templates {
      try ensureOrigin(template.origin, on: database)
      try run(
        """
        INSERT INTO main.ledger_transaction_template(
          template_id, name, kind, category_id, amount_literal, currency_unit, note, account_id,
          counter_account_id, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        values: [
          .text(template.id), .text(template.name), .text(template.kind.rawValue),
          .optionalText(template.categoryID), .text(template.amount.amount.rawLiteral),
          .text(template.amount.unitCode), .optionalText(template.note),
          .text(template.accountID), .optionalText(template.counterAccountID),
          .text(template.origin.id), .text(template.lifecycle.rawValue),
        ], on: database)
      for tagID in template.tags.tagIDs {
        try run(
          "INSERT INTO main.ledger_template_tag(template_id, tag_id) VALUES (?, ?)",
          values: [.text(template.id), .text(tagID)], on: database)
      }
    }
    for memo in memos {
      try ensureOrigin(memo.origin, on: database)
      try run(
        """
        INSERT INTO main.ledger_memo(
          memo_id, body, local_year, local_month, local_day, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        values: [
          .text(memo.id), .text(memo.body), .int(memo.date.year), .int(memo.date.month),
          .int(memo.date.day), .text(memo.origin.id), .text(memo.lifecycle.rawValue),
        ], on: database)
    }
  }

  private static func ensureUniqueActiveTagNames(_ tags: [LedgerTag]) throws {
    do {
      try LedgerTag.validateActiveNamesAreUnique(tags)
    } catch {
      throw Error.duplicateTagName
    }
  }

  private static func tagsByID(on database: OpaquePointer) throws -> [String: LedgerTag] {
    Dictionary(uniqueKeysWithValues: try loadTags(on: database).map { ($0.id, $0) })
  }

  /// Writes a new revision's links. Links it shares with `previous` may point at tombstoned
  /// tags; any other link must point at an active tag.
  private static func writeRevisionTags(
    _ tags: LedgerTagLinks, revisionID: String, previous: LedgerTagLinks,
    on database: OpaquePointer
  ) throws {
    guard !tags.isEmpty else { return }
    try tags.validateNewLinks(previous: previous, tags: tagsByID(on: database))
    for tagID in tags.tagIDs {
      try run(
        "INSERT INTO main.ledger_revision_tag(revision_id, tag_id) VALUES (?, ?)",
        values: [.text(revisionID), .text(tagID)], on: database)
    }
  }

  private static func validateTemplateReferences(
    _ template: LedgerTransactionTemplate, previous: LedgerTransactionTemplate?,
    in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws {
    let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0) })
    for accountID in [template.accountID] + (template.counterAccountID.map { [$0] } ?? []) {
      guard let account = accounts[accountID], account.lifecycle == .active,
        account.currencyUnit == template.amount.unitCode
      else { throw Error.incompatibleCanonicalStore }
    }
    guard categoryIsActive(template.categoryID, for: template.kind, on: database) else {
      throw Error.incompatibleCanonicalStore
    }
    try template.tags.validateNewLinks(
      previous: previous?.tags ?? .empty, tags: tagsByID(on: database))
  }

  fileprivate static func loadTags(on database: OpaquePointer) throws -> [LedgerTag] {
    let tags = try load(
      sql:
        "SELECT t.tag_id, t.name, t.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_tag t JOIN main.ledger_origin o ON o.origin_id=t.origin_id ORDER BY t.tag_id",
      on: database
    ) { row in
      try LedgerTag(
        id: row[0], name: row[1],
        origin: LedgerOrigin(
          id: row[3], label: row[4], provenanceID: row[5].isEmpty ? nil : row[5]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[2]))
    }
    try LedgerTag.validateActiveNamesAreUnique(tags)
    return tags
  }

  fileprivate static func loadRevisionTags(on database: OpaquePointer) throws
    -> [String: LedgerTagLinks]
  {
    let pairs = try load(
      sql: "SELECT revision_id, tag_id FROM main.ledger_revision_tag ORDER BY revision_id, tag_id",
      on: database
    ) { row in (row[0], row[1]) }
    return try Dictionary(grouping: pairs, by: { $0.0 }).mapValues {
      try LedgerTagLinks($0.map { $0.1 })
    }
  }

  fileprivate static func loadTransactionTemplates(on database: OpaquePointer) throws
    -> [LedgerTransactionTemplate]
  {
    let pairs = try load(
      sql: "SELECT template_id, tag_id FROM main.ledger_template_tag ORDER BY template_id, tag_id",
      on: database
    ) { row in (row[0], row[1]) }
    let links = try Dictionary(grouping: pairs, by: { $0.0 }).mapValues {
      try LedgerTagLinks($0.map { $0.1 })
    }
    return try load(
      sql:
        "SELECT t.template_id, t.name, t.kind, t.category_id, t.amount_literal, t.currency_unit, t.note, t.account_id, t.counter_account_id, t.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_transaction_template t JOIN main.ledger_origin o ON o.origin_id=t.origin_id ORDER BY t.template_id",
      on: database
    ) { row in
      try LedgerTransactionTemplate(
        id: row[0], name: row[1], kind: try requireRaw(LedgerTransactionKind.self, row[2]),
        categoryID: row[3].isEmpty ? nil : row[3],
        amount: CurrencyAmount(unitCode: row[5], amount: ExactDecimal(row[4])),
        note: row[6].isEmpty ? nil : row[6], accountID: row[7],
        counterAccountID: row[8].isEmpty ? nil : row[8], tags: links[row[0]] ?? .empty,
        origin: LedgerOrigin(
          id: row[10], label: row[11], provenanceID: row[12].isEmpty ? nil : row[12]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[9]))
    }
  }

  fileprivate static func loadMemos(on database: OpaquePointer) throws -> [LedgerMemo] {
    try load(
      sql:
        "SELECT m.memo_id, m.body, m.local_year, m.local_month, m.local_day, m.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_memo m JOIN main.ledger_origin o ON o.origin_id=m.origin_id ORDER BY m.memo_id",
      on: database
    ) { row in
      try LedgerMemo(
        id: row[0], body: row[1],
        date: SourceLocalDate(
          year: try requireInt(row[2]), month: try requireInt(row[3]),
          day: try requireInt(row[4])),
        origin: LedgerOrigin(
          id: row[6], label: row[7], provenanceID: row[8].isEmpty ? nil : row[8]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[5]))
    }
  }
}

// MARK: - XLSX import (LA-040)

extension LedgerStore {
  /// Applies an XLSX import plan in one database transaction: every record and transaction
  /// is added, or nothing is.
  ///
  /// Import only adds. The plan must have no conflicts, and none of its new records may have
  /// appeared since it was made. Records are created active so new transactions can point at
  /// them; records the workbook marks deleted are closed at the end, inside the same
  /// transaction, and the usual health check runs on the result before it commits.
  public func applyXLSXImport(_ plan: LedgerXLSXImportPlan, createdAt: UTCInstant) throws {
    guard plan.canApply else { throw Error.importPlanNotApplicable }
    guard !plan.isEmpty else { return }
    let requests = plan.transactions.map {
      CreateTransactionRequest(
        idempotencyKey: $0.idempotencyKey, draft: $0.draft, createdAt: createdAt, tags: $0.tags)
    }
    let revisions = try requests.map { try preparedRevision(for: $0) }
    _ = try mutate { start in
      try Self.ensureImportIsNew(plan, revisions: revisions, in: start)
      let active = LedgerLifecycleState.active.rawValue
      for group in plan.accountGroups {
        try Self.run(
          "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
          values: [.text(group.id), .text(group.name), .int(group.displayOrder), .text(active)],
          on: database)
      }
      for account in plan.accounts {
        try Self.ensureOrigin(account.origin, on: database)
        try Self.run(
          "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
          values: [
            .text(account.id), .text(account.name), .text(account.currencyUnit),
            .text(account.origin.id), .text(active),
          ], on: database)
        try Self.writeAccountPreferences(account, on: database)
      }
      for category in plan.categories {
        try Self.ensureOrigin(category.origin, on: database)
        try Self.run(
          "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
          values: [
            .text(category.id), .text(category.name), .text(category.kind.rawValue),
            .text(category.origin.id), .text(active),
          ], on: database)
        try Self.writeCategoryTree(category, on: database)
      }
      for tag in plan.tags {
        try Self.ensureOrigin(tag.origin, on: database)
        try Self.run(
          "INSERT INTO main.ledger_tag(tag_id, name, origin_id, lifecycle) VALUES (?, ?, ?, ?)",
          values: [.text(tag.id), .text(tag.name), .text(tag.origin.id), .text(active)],
          on: database)
      }

      // Transactions see the records above through a fresh read, and go through the same
      // checks as any new transaction.
      let withRecords = try CanonicalLedgerHealth.readSnapshot(database)
      var last = try Self.placeholderResult(origin: try LedgerXLSXImportPlan.origin())
      for (revision, request) in zip(revisions, requests) {
        last = try Self.insertNew(revision, tags: request.tags, in: withRecords, on: database)
        try mutationTestHook?(.afterInsertingTransaction)
      }

      // Close what the workbook marks deleted, children before parents.
      let tombstoned = LedgerLifecycleState.tombstoned.rawValue
      for tag in plan.tags where tag.lifecycle == .tombstoned {
        try Self.run(
          "UPDATE main.ledger_tag SET lifecycle=? WHERE tag_id=?",
          values: [.text(tombstoned), .text(tag.id)], on: database)
      }
      for category in plan.categories.reversed() where category.lifecycle == .tombstoned {
        try Self.run(
          "UPDATE main.ledger_category SET lifecycle=? WHERE category_id=?",
          values: [.text(tombstoned), .text(category.id)], on: database)
      }
      for account in plan.accounts where account.lifecycle == .tombstoned {
        try Self.run(
          "UPDATE main.ledger_account SET lifecycle=? WHERE account_id=?",
          values: [.text(tombstoned), .text(account.id)], on: database)
      }
      for group in plan.accountGroups where group.lifecycle == .tombstoned {
        try Self.run(
          "UPDATE main.ledger_account_group SET lifecycle=? WHERE group_id=?",
          values: [.text(tombstoned), .text(group.id)], on: database)
      }
      try Self.ensureImportedRecordRules(plan, in: CanonicalLedgerHealth.readSnapshot(database))
      return last
    }
  }

  /// Refuses a plan made against an older state of the ledger.
  private static func ensureImportIsNew(
    _ plan: LedgerXLSXImportPlan, revisions: [LedgerTransactionRevision],
    in snapshot: LedgerReadSnapshot
  ) throws {
    let groups = Set(snapshot.accountGroups.map(\.id))
    let accounts = Set(snapshot.accounts.map(\.id))
    let categories = Set(snapshot.categories.map(\.id))
    let tags = Set(snapshot.tags.map(\.id))
    let transactions = Set(snapshot.transactions.map(\.id))
    guard plan.accountGroups.allSatisfy({ !groups.contains($0.id) }),
      plan.accounts.allSatisfy({ !accounts.contains($0.id) }),
      plan.categories.allSatisfy({ !categories.contains($0.id) }),
      plan.tags.allSatisfy({ !tags.contains($0.id) }),
      revisions.allSatisfy({ !transactions.contains($0.transactionID) })
    else { throw Error.importPlanNotApplicable }
  }

  /// The rules the app keeps when records are made one at a time, checked on the final
  /// state: an active account sits in an active group, an active category under an active,
  /// shown parent of the same kind with no loop, and active tag names stay unique.
  private static func ensureImportedRecordRules(
    _ plan: LedgerXLSXImportPlan, in snapshot: LedgerReadSnapshot
  ) throws {
    let groups = Dictionary(uniqueKeysWithValues: snapshot.accountGroups.map { ($0.id, $0) })
    for account in plan.accounts where account.lifecycle == .active {
      if let groupID = account.groupID, groups[groupID]?.lifecycle != .active {
        throw Error.importPlanNotApplicable
      }
    }
    let categories = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0) })
    for category in plan.categories {
      guard let parentID = category.parentID else { continue }
      guard let parent = categories[parentID], parent.kind == category.kind else {
        throw Error.importPlanNotApplicable
      }
      if category.lifecycle == .active, parent.lifecycle != .active || parent.hidden {
        throw Error.importPlanNotApplicable
      }
      var visited: Set<String> = []
      var cursor: String? = category.id
      while let id = cursor {
        guard visited.insert(id).inserted else { throw Error.categoryCycleDetected }
        cursor = categories[id]?.parentID
      }
    }
    try ensureUniqueActiveTagNames(snapshot.tags)
  }
}

// MARK: - Receipt attachments (schema v13, LA-041; bytes that can go since v14, #120)

extension LedgerStore {
  /// Stores a receipt in the ledger. The media type comes from the bytes, never the caller.
  /// Adding the same image again from the same origin returns the stored receipt and, when
  /// `transactionID` is given, links it there. One that was removed comes back.
  @discardableResult
  public func addReceipt(
    _ bytes: Data, origin: LedgerOrigin, linkedTo transactionID: String? = nil,
    createdAt: UTCInstant
  ) throws -> LedgerReceiptAttachment {
    guard !bytes.isEmpty, bytes.count <= LedgerReceiptAttachment.maximumBytes,
      let mediaType = LedgerReceiptAttachment.MediaType(sniffing: bytes)
    else { throw Error.unsupportedReceipt }
    let sha256 = LedgerReceiptAttachment.digest(bytes)
    let attachment = try LedgerReceiptAttachment(
      id: LedgerReceiptAttachment.id(origin: origin, sha256: sha256),
      transactionID: transactionID, sha256: sha256, byteCount: bytes.count,
      mediaType: mediaType, origin: origin, createdAt: createdAt)
    var stored = attachment
    _ = try mutate { _ in
      if let existing = try Self.loadReceiptAttachments(on: database).first(where: {
        $0.id == attachment.id
      }) {
        guard existing.lifecycle == .active else {
          stored = try Self.bringBackReceipt(
            existing, bytes: bytes, linkedTo: transactionID, on: database)
          return try Self.placeholderResult(origin: origin)
        }
        stored = existing
        guard let transactionID, existing.transactionID != transactionID else {
          return try Self.placeholderResult(origin: origin, status: .unchanged)
        }
        stored = try Self.relinkReceipt(existing, to: transactionID, on: database)
        return try Self.placeholderResult(origin: origin)
      }
      if let transactionID { try Self.ensureReceiptTarget(transactionID, on: database) }
      try Self.insertReceipt(attachment, bytes: bytes, on: database)
      try Self.requireReceiptBudget(on: database)
      return try Self.placeholderResult(origin: origin)
    }
    return stored
  }

  /// Links a receipt to a transaction, or unlinks it with nil. The target may be a ledger
  /// transaction (deleted ones included), an imported event or an imported transfer.
  public func linkReceipt(_ attachmentID: String, to transactionID: String?) throws {
    _ = try mutate { _ in
      guard
        let existing = try Self.loadReceiptAttachments(on: database).first(where: {
          $0.id == attachmentID
        })
      else { throw Error.incompatibleCanonicalStore }
      guard existing.lifecycle == .active else { throw Error.receiptRemoved }
      if existing.transactionID == transactionID {
        return try Self.placeholderResult(origin: existing.origin, status: .unchanged)
      }
      _ = try Self.relinkReceipt(existing, to: transactionID, on: database)
      return try Self.placeholderResult(origin: existing.origin)
    }
  }

  /// Removes a receipt and erases its bytes from the file. What it was (its size, its sha256 and
  /// the entry it belonged to) stays.
  public func tombstoneReceipt(_ attachmentID: String) throws {
    _ = try mutate { _ in
      guard
        let existing = try Self.loadReceiptAttachments(on: database).first(where: {
          $0.id == attachmentID
        })
      else { throw Error.incompatibleCanonicalStore }
      if existing.lifecycle == .tombstoned {
        return try Self.placeholderResult(origin: existing.origin, status: .unchanged)
      }
      try Self.run(
        "UPDATE main.ledger_receipt_attachment SET lifecycle=?, bytes=x'' WHERE attachment_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(attachmentID)],
        on: database)
      return try Self.placeholderResult(origin: existing.origin)
    }
  }

  /// Receipts removed by an earlier version, which kept their bytes.
  public func removedReceiptsStillStored() throws -> (count: Int, byteCount: Int) {
    guard
      let count = Self.scalarInt(
        "SELECT count(*) FROM main.ledger_receipt_attachment WHERE \(Self.removedButStored)",
        on: database),
      let bytes = Self.scalarInt(
        "SELECT coalesce(sum(byte_count), 0) FROM main.ledger_receipt_attachment WHERE \(Self.removedButStored)",
        on: database)
    else { throw Error.incompatibleCanonicalStore }
    return (count, bytes)
  }

  /// Erases the bytes of every receipt removed by an earlier version.
  public func eraseRemovedReceipts() throws {
    guard try removedReceiptsStillStored().count > 0 else { return }
    _ = try mutate { _ in
      try Self.run(
        "UPDATE main.ledger_receipt_attachment SET bytes=x'' WHERE \(Self.removedButStored)",
        values: [], on: database)
      return try Self.placeholderResult(origin: .macNative())
    }
  }

  /// SQLite leaves deleted content in the free pages of the file unless told to overwrite it. Set
  /// for every connection that writes: moving a receipt to another entry already frees its pages.
  private static func overwriteDeletedContent(on database: OpaquePointer) throws {
    guard scalarInt("PRAGMA secure_delete=ON", on: database) == 1 else {
      throw Error.incompatibleCanonicalStore
    }
  }

  private static let removedButStored = "lifecycle='tombstoned' AND length(bytes)>0"

  /// Every receipt's metadata, without the bytes.
  public func receiptAttachments() throws -> [LedgerReceiptAttachment] {
    try Self.loadReceiptAttachments(on: database)
  }

  /// One receipt's bytes, checked against its stored sha256. Throws `receiptRemoved` once they
  /// have been erased.
  public func receiptBytes(_ attachmentID: String) throws -> Data {
    guard let data = try storedReceiptBytes(attachmentID) else { throw Error.receiptRemoved }
    return data
  }

  /// One receipt's bytes, or nil once they have been erased.
  package func storedReceiptBytes(_ attachmentID: String) throws -> Data? {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT bytes, sha256 FROM main.ledger_receipt_attachment WHERE attachment_id=?", -1,
        &statement, nil) == SQLITE_OK, let statement
    else { throw Error.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard Self.bind(.text(attachmentID), to: statement, at: 1),
      sqlite3_step(statement) == SQLITE_ROW,
      sqlite3_column_type(statement, 0) == SQLITE_BLOB
    else { throw Error.incompatibleCanonicalStore }
    let count = Int(sqlite3_column_bytes(statement, 0))
    guard count > 0 else { return nil }
    guard let pointer = sqlite3_column_blob(statement, 0) else {
      throw Error.incompatibleCanonicalStore
    }
    let data = Data(bytes: pointer, count: count)
    guard LedgerReceiptAttachment.digest(data) == Self.text(statement, column: 1) else {
      throw Error.incompatibleCanonicalStore
    }
    return data
  }

  /// Writes a receipt as it stands, erased ones included, into a ledger that lacks it.
  static func insertReceipt(
    _ receipt: LedgerReceiptAttachment, bytes: Data?, on database: OpaquePointer
  ) throws {
    guard bytes != nil || receipt.lifecycle == .tombstoned else {
      throw Error.incompatibleCanonicalStore
    }
    try ensureOrigin(receipt.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_receipt_attachment(
        attachment_id, transaction_id, sha256, byte_count, media_type, bytes, origin_id,
        created_at_milliseconds, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      values: [
        .text(receipt.id), .optionalText(receipt.transactionID), .text(receipt.sha256),
        .int(receipt.byteCount), .text(receipt.mediaType.rawValue), .blob(bytes ?? Data()),
        .text(receipt.origin.id), .int64(receipt.createdAt.epochMilliseconds),
        .text(receipt.lifecycle.rawValue),
      ], on: database)
  }

  /// The total is checked inside the transaction that adds to it, so two adds can't race past it.
  private static func requireReceiptBudget(on database: OpaquePointer) throws {
    guard receiptBytesTotal(on: database) <= LedgerReceiptAttachment.maximumTotalBytes
    else { throw Error.unsupportedReceipt }
  }

  /// A removed receipt whose file is added again. It keeps the entry it belonged to unless the
  /// caller names another.
  private static func bringBackReceipt(
    _ removed: LedgerReceiptAttachment, bytes: Data, linkedTo transactionID: String?,
    on database: OpaquePointer
  ) throws -> LedgerReceiptAttachment {
    // What was kept about a removed image can't be checked until the image is back. A row from an
    // edited package may say it is something else, and a ledger holding that would never open.
    guard removed.matches(bytes) else { throw Error.unsupportedReceipt }
    if let transactionID { try ensureReceiptTarget(transactionID, on: database) }
    let link = transactionID ?? removed.transactionID
    try run(
      "UPDATE main.ledger_receipt_attachment SET lifecycle=?, bytes=?, transaction_id=? WHERE attachment_id=?",
      values: [
        .text(LedgerLifecycleState.active.rawValue), .blob(bytes), .optionalText(link),
        .text(removed.id),
      ], on: database)
    try requireReceiptBudget(on: database)
    return try LedgerReceiptAttachment(
      id: removed.id, transactionID: link, sha256: removed.sha256, byteCount: removed.byteCount,
      mediaType: removed.mediaType, origin: removed.origin, createdAt: removed.createdAt)
  }

  private static func relinkReceipt(
    _ existing: LedgerReceiptAttachment, to transactionID: String?, on database: OpaquePointer
  ) throws -> LedgerReceiptAttachment {
    if let transactionID { try ensureReceiptTarget(transactionID, on: database) }
    try run(
      "UPDATE main.ledger_receipt_attachment SET transaction_id=? WHERE attachment_id=?",
      values: [.optionalText(transactionID), .text(existing.id)], on: database)
    return try LedgerReceiptAttachment(
      id: existing.id, transactionID: transactionID, sha256: existing.sha256,
      byteCount: existing.byteCount, mediaType: existing.mediaType, origin: existing.origin,
      createdAt: existing.createdAt, lifecycle: existing.lifecycle)
  }

  private static func ensureReceiptTarget(_ transactionID: String, on database: OpaquePointer)
    throws
  {
    guard CanonicalIdentifier.isValid(transactionID) else {
      throw Error.incompatibleCanonicalStore
    }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        """
        SELECT 1 FROM main.ledger_transaction WHERE transaction_id=?1
        UNION ALL SELECT 1 FROM main.economic_event WHERE event_id=?1
        UNION ALL SELECT 1 FROM main.economic_event_transfer WHERE transfer_id=?1
        """, -1, &statement, nil) == SQLITE_OK, let statement
    else { throw Error.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard bind(.text(transactionID), to: statement, at: 1),
      sqlite3_step(statement) == SQLITE_ROW
    else { throw Error.incompatibleCanonicalStore }
  }

  private static func receiptBytesTotal(on database: OpaquePointer) -> Int {
    scalarInt(
      "SELECT coalesce(sum(length(bytes)), 0) FROM main.ledger_receipt_attachment",
      on: database) ?? Int.max
  }

  static func loadReceiptAttachments(on database: OpaquePointer) throws
    -> [LedgerReceiptAttachment]
  {
    try load(
      sql:
        "SELECT r.attachment_id, r.transaction_id, r.sha256, r.byte_count, r.media_type, o.origin_id, o.label, o.provenance_id, r.created_at_milliseconds, r.lifecycle FROM main.ledger_receipt_attachment r JOIN main.ledger_origin o ON o.origin_id=r.origin_id ORDER BY r.created_at_milliseconds, r.attachment_id",
      on: database
    ) { row in
      guard let byteCount = Int(row[3]), let created = Int64(row[8]),
        let mediaType = LedgerReceiptAttachment.MediaType(rawValue: row[4])
      else { throw Error.incompatibleCanonicalStore }
      return try LedgerReceiptAttachment(
        id: row[0], transactionID: row[1].isEmpty ? nil : row[1], sha256: row[2],
        byteCount: byteCount, mediaType: mediaType,
        origin: LedgerOrigin(id: row[5], label: row[6], provenanceID: row[7].isEmpty ? nil : row[7]),
        createdAt: UTCInstant(epochMilliseconds: created),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[9]))
    }
  }
}

// MARK: - Portable package import graph (LA-048)

extension LedgerStore {
  /// More rows than any real ledger has. A package over this is refused before anything is
  /// written.
  static let maximumImportGraphRows = 2_000_000

  /// Rebuilds an imported ledger from a package. The graph rows go in first, verbatim, then
  /// the product rows, then materialization; health validation and the receipt signature check
  /// run before commit, and the whole ledger must hash to the checksum taken at export.
  fileprivate func applyImportedExport(
    _ package: LedgerCanonicalPackage, graph: LedgerImportGraph
  ) throws {
    guard
      let release = LedgerImportGraph.release(
        schemaVersion: graph.schemaVersion, schemaFingerprint: graph.schemaFingerprint)
    else { throw Error.importGraphSchemaMismatch }
    guard package.preservedSource.isEmpty,
      graph.tables.map(\.name) == LedgerImportGraph.tableNames(in: release),
      graph.tables.reduce(0, { $0 + $1.rows.count }) <= Self.maximumImportGraphRows,
      let identity = graph.trustIdentity
    else { throw Error.importGraphMismatch }
    guard let url, try LedgerReceiptTrust.key(for: url, create: false, stableIdentity: identity) != nil
    else { throw Error.importGraphKeyMissing }
    // Only a real mismatch (wrong tables or columns, a refused insert, a different checksum)
    // reports as tampered. A busy or full disk or a health failure surfaces as itself.
    try Self.validateProductRows(package, allowingImportProvenance: true)
    _ = try mutate(trustIdentity: identity) { snapshot in
      let tables = CanonicalLedgerSchema.expectedObjects
        .filter { $0.type == "table" && $0.name != "ledger_meta" }.map(\.name)
      guard try !Self.hasRows(in: tables, on: database) else {
        throw Error.incompatibleCanonicalStore
      }
      // A package from an older schema is rebuilt and checked at that schema first, then
      // upgraded; the target must then match the upgraded ledger.
      let graph =
        release == CanonicalLedgerSchema.currentRelease
        ? graph
        : try Self.upgradedImportGraph(package, graph: graph, from: release, snapshot: snapshot)
      try Self.writeImportGraph(graph, phase: .beforeProductRows, on: database)
      try Self.writeProductRows(
        package, snapshot: snapshot, on: database, afterImportGraph: true)
      try Self.writeImportGraph(graph, phase: .afterProductRows, on: database)
      try Self.materializeImportedEvents(on: database)
      guard try Self.canonicalChecksum(database) == graph.canonicalChecksum else {
        throw Error.importGraphMismatch
      }
      return try Self.placeholderResult(origin: LedgerOrigin.imported())
    }
  }

  /// Rebuilds the packaged ledger in memory at the schema it was exported from, checks the
  /// checksum recorded at export there, runs the lifecycle upgrade chain, and returns the graph
  /// at today's schema with the upgraded ledger's checksum. Receipt signatures are checked
  /// afterwards, on the target, with this Mac's key.
  private static func upgradedImportGraph(
    _ package: LedgerCanonicalPackage, graph: LedgerImportGraph,
    from release: CanonicalLedgerSchema.SchemaRelease, snapshot: LedgerReadSnapshot
  ) throws -> LedgerImportGraph {
    guard let path = CanonicalLedgerSchema.lifecycleUpgradePath(from: release) else {
      throw Error.importGraphSchemaMismatch
    }
    var opened: OpaquePointer?
    guard sqlite3_open(":memory:", &opened) == SQLITE_OK, let scratch = opened else {
      sqlite3_close(opened)
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_close(scratch) }
    try execute("PRAGMA foreign_keys=ON", on: scratch)
    try execute("BEGIN IMMEDIATE", on: scratch)
    // Tables before the triggers and indexes that refer to them.
    for object in release.objects.filter({ $0.type == "table" })
      + release.objects.filter({ $0.type != "table" })
    {
      try execute(object.ddl, on: scratch)
    }
    for (key, value) in release.metaRows.sorted(by: { $0.key < $1.key }) {
      try run(
        "INSERT INTO main.ledger_meta(key, value) VALUES (?, ?)", values: [.text(key), .text(value)],
        on: scratch)
    }
    try writeImportGraph(graph, phase: .beforeProductRows, on: scratch)
    try writeProductRows(
      package, snapshot: snapshot, on: scratch, afterImportGraph: true,
      schemaObjects: release.objects)
    try writeImportGraph(graph, phase: .afterProductRows, on: scratch)
    guard try canonicalChecksum(scratch, queries: release.checksumQueries) == graph.canonicalChecksum
    else { throw Error.importGraphMismatch }
    for step in path {
      for statement in step.statements { try execute(statement, on: scratch) }
      try run(
        "UPDATE main.ledger_meta SET value=? WHERE key='schema_version'",
        values: [.text(String(step.to.version))], on: scratch)
      try run(
        "UPDATE main.ledger_meta SET value=? WHERE key='schema_fingerprint'",
        values: [.text(step.to.fingerprint)], on: scratch)
    }
    let upgraded = try readImportGraph(on: scratch)
    try execute("COMMIT", on: scratch)
    return upgraded
  }

  /// A lower bound on the graph's size in a package: every cell costs at least 6 JSON bytes
  /// (`["n"],`), and preserved payload bytes travel as base64 (4 per 3). Nil when the graph
  /// has more rows than a package may carry.
  private static func importGraphMinimumPackageBytes(on database: OpaquePointer) throws -> Int? {
    var rows = 0
    var cells = 0
    for name in LedgerImportGraph.tableNames {
      guard let count = scalarInt("SELECT count(*) FROM main.\(name)", on: database) else {
        throw Error.incompatibleCanonicalStore
      }
      rows += count
      cells += count * (try tableColumns(name, on: database)).count
    }
    guard rows <= maximumImportGraphRows else { return nil }
    // CAST counts bytes even if a payload was ever stored as TEXT.
    guard
      let payloadBytes = scalarInt(
        "SELECT (SELECT coalesce(sum(length(CAST(payload AS BLOB))), 0) FROM main.sidecar_reference) + (SELECT coalesce(sum(length(CAST(payload AS BLOB))), 0) FROM main.receipt_preservation_payload)",
        on: database)
    else { throw Error.incompatibleCanonicalStore }
    return cells * 6 + payloadBytes / 3 * 4
  }

  private static func importGraphFits(maximumPayloadBytes: Int, on database: OpaquePointer)
    throws -> Bool
  {
    guard let bytes = try importGraphMinimumPackageBytes(on: database) else { return false }
    return bytes <= maximumPayloadBytes
  }

  /// Tests only: the lower bound export compares against the package cap.
  package func importGraphMinimumPackageBytes() throws -> Int? {
    try Self.execute("BEGIN", on: database)
    defer { _ = try? Self.execute("COMMIT", on: database) }
    return try Self.importGraphMinimumPackageBytes(on: database)
  }

  /// Reads every import-graph table in the order its rows went in, so the first receipt stays first
  /// and keeps naming the ledger's receipt key; a table without rowids has only its key order. Runs
  /// inside the caller's read transaction.
  static func readImportGraph(on database: OpaquePointer) throws -> LedgerImportGraph {
    guard
      let version = scalarText(
        "SELECT value FROM main.ledger_meta WHERE key='schema_version'", on: database),
      let schemaVersion = Int(version),
      let fingerprint = scalarText(
        "SELECT value FROM main.ledger_meta WHERE key='schema_fingerprint'", on: database)
    else { throw Error.incompatibleCanonicalStore }
    var tables: [LedgerImportGraph.Table] = []
    for name in LedgerImportGraph.tableNames {
      let columns = try tableColumns(name, on: database)
      let quoted = columns.map { "\"\($0)\"" }.joined(separator: ", ")
      let order =
        try CanonicalLedgerHealth.keepsRowIDs(name, in: database)
        ? "rowid" : CanonicalLedgerHealth.primaryKey(of: name, in: database)
      var statement: OpaquePointer?
      guard
        sqlite3_prepare_v2(
          database, "SELECT \(quoted) FROM main.\(name) ORDER BY \(order)", -1, &statement, nil)
          == SQLITE_OK, let statement
      else { throw Error.incompatibleCanonicalStore }
      defer { sqlite3_finalize(statement) }
      var rows: [[LedgerImportGraph.Value]] = []
      while true {
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { break }
        guard step == SQLITE_ROW else { throw Error.incompatibleCanonicalStore }
        rows.append(try (0..<Int32(columns.count)).map { try graphValue(statement, column: $0) })
      }
      tables.append(.init(name: name, columns: columns, rows: rows))
    }
    return .init(
      schemaVersion: schemaVersion, schemaFingerprint: fingerprint,
      canonicalChecksum: try canonicalChecksum(database), tables: tables)
  }

  private enum ImportGraphPhase { case beforeProductRows, afterProductRows }

  private static func writeImportGraph(
    _ graph: LedgerImportGraph, phase: ImportGraphPhase, on database: OpaquePointer
  ) throws {
    for table in graph.tables
    where LedgerImportGraph.productLinkedTableNames.contains(table.name)
      == (phase == .afterProductRows)
    {
      // Column names come from this ledger's own schema, never from the package.
      guard LedgerImportGraph.tableNames.contains(table.name),
        try tableColumns(table.name, on: database) == table.columns
      else { throw Error.importGraphMismatch }
      let quoted = table.columns.map { "\"\($0)\"" }.joined(separator: ", ")
      let placeholders = Array(repeating: "?", count: table.columns.count).joined(separator: ", ")
      var statement: OpaquePointer?
      guard
        sqlite3_prepare_v2(
          database, "INSERT INTO main.\(table.name)(\(quoted)) VALUES (\(placeholders))", -1,
          &statement, nil) == SQLITE_OK, let statement
      else { throw Error.incompatibleCanonicalStore }
      defer { sqlite3_finalize(statement) }
      for row in table.rows {
        guard row.count == table.columns.count,
          sqlite3_reset(statement) == SQLITE_OK, sqlite3_clear_bindings(statement) == SQLITE_OK
        else { throw Error.importGraphMismatch }
        for (offset, value) in row.enumerated() {
          guard bindGraphValue(value, to: statement, at: Int32(offset + 1)) else {
            throw Error.importGraphMismatch
          }
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_DONE else {
          // A row the schema rejects is a mismatch; anything else (busy, full) is a failure.
          switch step & 0xff {
          case SQLITE_CONSTRAINT, SQLITE_MISMATCH, SQLITE_TOOBIG, SQLITE_RANGE:
            throw Error.importGraphMismatch
          default: throw storageFailure(step) ?? Error.sqliteFailure(code: step)
          }
        }
      }
    }
  }

  private static func tableColumns(_ table: String, on database: OpaquePointer) throws -> [String] {
    let columns = try load(
      sql: "SELECT name FROM pragma_table_info('\(table)') ORDER BY cid", on: database,
      map: { $0[0] })
    guard !columns.isEmpty else { throw Error.incompatibleCanonicalStore }
    return columns
  }

  private static func graphValue(_ statement: OpaquePointer, column: Int32) throws
    -> LedgerImportGraph.Value
  {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_NULL: return .null
    case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
    case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
    case SQLITE_TEXT:
      guard let text = text(statement, column: column) else {
        throw Error.incompatibleCanonicalStore
      }
      return .text(text)
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(statement, column))
      guard count > 0 else { return .blob(Data()) }
      guard let bytes = sqlite3_column_blob(statement, column) else {
        throw Error.incompatibleCanonicalStore
      }
      return .blob(Data(bytes: bytes, count: count))
    default: throw Error.incompatibleCanonicalStore
    }
  }

  private static func bindGraphValue(
    _ value: LedgerImportGraph.Value, to statement: OpaquePointer, at index: Int32
  ) -> Bool {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    switch value {
    case .null: return sqlite3_bind_null(statement, index) == SQLITE_OK
    case .integer(let value): return sqlite3_bind_int64(statement, index, value) == SQLITE_OK
    case .real(let value): return sqlite3_bind_double(statement, index, value) == SQLITE_OK
    case .text(let text):
      // Bind the full UTF-8 byte count so an embedded NUL can't cut the text short.
      var text = text
      return text.withUTF8 {
        sqlite3_bind_text(
          statement, index,
          UnsafeRawPointer($0.baseAddress ?? UnsafePointer(bitPattern: 1)!)
            .assumingMemoryBound(to: CChar.self),
          Int32($0.count), transient) == SQLITE_OK
      }
    case .blob(let data):
      // An empty blob binds as a zero-length blob, not as NULL.
      return data.withUnsafeBytes {
        sqlite3_bind_blob(
          statement, index, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(data.count),
          transient) == SQLITE_OK
      }
    }
  }
}


/// Records which tables this connection writes rows to, through SQLite's update hook. The hook
/// misses a whole-table delete, which the import-graph mark's row counts catch.
final class TableWriteWatch {
  private static let importOnlyTables = Set(CanonicalLedgerHealth.importOnlyTables)
  private static let importGraphInputs = importOnlyTables.union(["ledger_meta"])
  private(set) var writtenTables: Set<String> = []
  /// Counts row writes to import-only tables and `ledger_meta` for the connection's lifetime;
  /// `reset` and `restore` leave it alone.
  private(set) var importGraphWrites = 0

  var wroteImportGraph: Bool { !writtenTables.isDisjoint(with: Self.importOnlyTables) }

  func reset() { writtenTables.removeAll(keepingCapacity: true) }
  func restore(_ tables: Set<String>) { writtenTables = tables }

  init(watching database: OpaquePointer) {
    sqlite3_update_hook(
      database,
      { context, _, _, table, _ in
        guard let context, let table else { return }
        let watch = Unmanaged<TableWriteWatch>.fromOpaque(context).takeUnretainedValue()
        let name = String(cString: table)
        watch.writtenTables.insert(name)
        if TableWriteWatch.importGraphInputs.contains(name) { watch.importGraphWrites &+= 1 }
      }, Unmanaged.passUnretained(self).toOpaque())
  }
}
