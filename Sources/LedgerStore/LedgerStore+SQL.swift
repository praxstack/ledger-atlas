import CSQLite
import Foundation
import LedgerCore

/// The schema check, and small helpers around SQLite.
extension LedgerStore {
  static func dataVersion(of database: OpaquePointer) -> Int64? {
    scalarInt("PRAGMA data_version", on: database).map(Int64.init)
  }

  static func validateCanonicalSchema(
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

  static func schemaObjects(on database: OpaquePointer) -> [CanonicalSchemaObject]? {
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

  static func scalarInt(_ sql: String, on database: OpaquePointer) -> Int? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      return nil
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return Int(sqlite3_column_int64(statement, 0))
  }

  static func scalarText(_ sql: String, on database: OpaquePointer) -> String? {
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

  static func optionalText(_ statement: OpaquePointer, column: Int32) -> String? {
    sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : text(statement, column: column)
  }

  static func hasNoRows(_ sql: String, on database: OpaquePointer) -> Bool {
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
  static func reported(_ error: any Swift.Error, on database: OpaquePointer) -> Error {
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
}
