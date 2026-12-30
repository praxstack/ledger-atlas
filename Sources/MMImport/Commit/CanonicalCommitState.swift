import CSQLite
import Darwin
import Foundation
import LedgerCore
import LedgerStore

enum SQLValue {
  case text(String)
  case optionalText(String?)
  case int(Int)
  case optionalInt(Int?)
  case int64(Int64)
  case blob(Data)
}

struct Receipt {
  let stagingDigest: String
  let artifactSHA256: String
  let profileID: String
  let adapterVersion: String
  /// Stored in the legacy `reconciliation_hash` column as a canonical receipt-integrity anchor.
  let integrityHash: String
  let eventSetHash: String
  let eventCount: Int
}

struct OpenedCanonicalDatabase {
  let database: OpaquePointer
  let pinnedIdentity: stat
  let created: Bool
  let creationDescriptor: Int32?
}

/// Text that repeats, such as the ID of a row in each of its fields, kept once (#204).
struct RepeatedText {
  private var kept: [String: String] = [:]

  /// The same text as `value`, byte for byte. Swift calls the two ways to write "é" equal, but a
  /// source's names are kept as they were written, so another spelling isn't replaced.
  mutating func shared(_ value: String) -> String {
    guard let known = kept[value] else {
      kept[value] = value
      return value
    }
    return known.utf8.elementsEqual(value.utf8) ? known : value
  }
}

struct StagingGraph {
  var tables: [String: StagedTableTarget] = [:]
  var records: [String: StagedRecordTarget] = [:]
  var fields: [String: StagedFieldTarget] = [:]
}

struct StagedTableTarget {
  let name: String
}

struct StagedRecordTarget {
  let tableID: String
  let recordKey: String
}

struct StagedFieldTarget {
  let recordID: String
  let ordinal: Int
  let columnName: String
  let declaredType: String?
  let storageClass: String
  let payload: Data
  let sidecarVersion: Int
  let containerMember: String?
}

struct TrustedCommitPlan {
  /// Only for the reconciliation, which is done before anything is written.
  var decisions: [ReconciliationDecision] = []
  var sidecarsByEvent: [String: [CanonicalPersistedSidecar]] = [:]
  var receiptOwnedAnchors: [CanonicalReceiptOwnedAnchor] = []
  var receiptOwnedPayloads: [CanonicalReceiptOwnedPayload] = []
}

final class CanonicalReadSnapshot {
  let database: OpaquePointer
  private let descriptor: Int32
  private let identity: stat
  private let url: URL
  private var isClosed = false

  init(database: OpaquePointer, descriptor: Int32, identity: stat, url: URL) {
    self.database = database
    self.descriptor = descriptor
    self.identity = identity
    self.url = url
  }

  func validatePathIdentity() throws {
    var descriptorAfter = stat()
    var pathAfter = stat()
    guard !isClosed,
      fstat(descriptor, &descriptorAfter) == 0,
      lstat(url.path, &pathAfter) == 0,
      Self.sameIdentity(identity, descriptorAfter),
      Self.sameIdentity(identity, pathAfter),
      Self.noSQLiteCompanions(url)
    else { throw CanonicalCommitError.incompatibleCanonicalStore }
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    sqlite3_close(database)
    Darwin.close(descriptor)
  }

  deinit { close() }

  static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }

  private static func noSQLiteCompanions(_ url: URL) -> Bool {
    for suffix in ["-journal", "-wal", "-shm"] {
      var companion = stat()
      errno = 0
      guard lstat(url.path + suffix, &companion) != 0, errno == ENOENT else { return false }
    }
    return true
  }
}

final class StagingSnapshot: @unchecked Sendable {
  let database: OpaquePointer
  var descriptorSize: Int64 { Int64(identity.st_size) }
  private let descriptor: Int32
  private let identity: stat
  private let url: URL
  private var isClosed = false

  private init(database: OpaquePointer, descriptor: Int32, identity: stat, url: URL) {
    self.database = database
    self.descriptor = descriptor
    self.identity = identity
    self.url = url
  }

  static func open(_ url: URL) throws -> StagingSnapshot {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw CanonicalCommitError.unauthenticatedStaging }
    var identity = stat()
    var pathIdentity = stat()
    guard fstat(descriptor, &identity) == 0,
      lstat(url.path, &pathIdentity) == 0,
      isAcceptable(identity), sameIdentity(identity, pathIdentity), noSQLiteCompanions(url)
    else {
      Darwin.close(descriptor)
      throw CanonicalCommitError.unauthenticatedStaging
    }
    let sqliteDescriptor = dup(descriptor)
    guard sqliteDescriptor >= 0 else {
      Darwin.close(descriptor)
      throw CanonicalCommitError.unauthenticatedStaging
    }
    defer { Darwin.close(sqliteDescriptor) }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(sqliteDescriptor)?mode=ro&immutable=1"
    guard
      sqlite3_open_v2(
        uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        == SQLITE_OK, let database, sqlite3_db_readonly(database, "main") == 1,
      // The staging copy of a real backup is a few hundred MB and is read in key order across
      // several indexes; SQLite's default 2 MB page cache re-reads the same pages from disk.
      sqlite3_exec(database, "PRAGMA cache_size=-262144", nil, nil, nil) == SQLITE_OK
    else {
      if database != nil { sqlite3_close(database) }
      Darwin.close(descriptor)
      throw CanonicalCommitError.unauthenticatedStaging
    }
    return StagingSnapshot(database: database, descriptor: descriptor, identity: identity, url: url)
  }

  func validatePathIdentity() throws {
    var descriptorAfter = stat()
    var pathAfter = stat()
    guard !isClosed,
      fstat(descriptor, &descriptorAfter) == 0,
      lstat(url.path, &pathAfter) == 0,
      Self.sameIdentity(identity, descriptorAfter), Self.sameIdentity(identity, pathAfter),
      Self.noSQLiteCompanions(url)
    else { throw CanonicalCommitError.unauthenticatedStaging }
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    sqlite3_close(database)
    Darwin.close(descriptor)
  }

  deinit { close() }

  private static func isAcceptable(_ value: stat) -> Bool {
    (value.st_mode & S_IFMT) == S_IFREG && value.st_size > 0
      && value.st_size <= CanonicalStagingPreflight.maximumDatabaseBytes
  }

  private static func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }

  private static func noSQLiteCompanions(_ url: URL) -> Bool {
    for suffix in ["-journal", "-wal", "-shm"] {
      var companion = stat()
      errno = 0
      if lstat(url.path + suffix, &companion) == 0 || errno != ENOENT { return false }
    }
    return true
  }
}

struct PreparedCommit {
  let snapshot: StagingSnapshot
  var graph: StagingGraph
  var plan: TrustedCommitPlan
  var report: ReconciliationReport
}

struct ImportedCategoryRow {
  let uid: String
  let id: String
  let name: String
  let kind: LedgerCategoryKind
  let parentUID: String?
  let displayOrder: Int
}

/// Prepared statements reused for the length of one commit connection. A real backup runs the
/// same few INSERT and lookup statements hundreds of thousands of times, and preparing each
/// one again was about a sixth of the commit. Users reset a statement after each use; `end`
/// finalizes them all before the connection closes.
enum CommitStatementCache {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var caches: [OpaquePointer: [String: OpaquePointer]] = [:]
  /// Enough for every fixed statement the commit runs; anything beyond is prepared each time.
  private static let limit = 64

  static func begin(_ database: OpaquePointer) {
    lock.withLock { caches[database] = [:] }
  }

  static func end(_ database: OpaquePointer) {
    let statements = lock.withLock { caches.removeValue(forKey: database) } ?? [:]
    for statement in statements.values { sqlite3_finalize(statement) }
  }

  /// The cached statement for `sql`, prepared on first use, or nil when `database` has no
  /// cache (or it is full), in which case the caller prepares and finalizes its own.
  static func statement(_ database: OpaquePointer, _ sql: String) -> OpaquePointer? {
    lock.withLock {
      guard var cache = caches[database] else { return nil }
      if let statement = cache[sql] { return statement }
      guard cache.count < limit else { return nil }
      var statement: OpaquePointer?
      guard sqlite3_prepare_v3(
        database, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil) == SQLITE_OK,
        let statement
      else {
        sqlite3_finalize(statement)
        return nil
      }
      cache[sql] = statement
      caches[database] = cache
      return statement
    }
  }
}
