import CSQLite
import Foundation
import LedgerCore
import LedgerStore

/// Small helpers around SQLite.
extension SQLiteCanonicalCommitter {
  func run(_ database: OpaquePointer, sql: String, values: [SQLValue]) throws {
    if let statement = CommitStatementCache.statement(database, sql) {
      defer {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
      }
      for (offset, value) in values.enumerated() {
        guard bind(value, to: statement, at: Int32(offset + 1)) else {
          throw CanonicalCommitError.canonicalWriteFailed
        }
      }
      guard sqlite3_step(statement) == SQLITE_DONE else {
        throw CanonicalCommitError.canonicalWriteFailed
      }
      return
    }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.canonicalWriteFailed }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() {
      guard bind(value, to: statement, at: Int32(offset + 1)) else {
        throw CanonicalCommitError.canonicalWriteFailed
      }
    }
    guard sqlite3_step(statement) == SQLITE_DONE else {
      throw CanonicalCommitError.canonicalWriteFailed
    }
  }

  func bind(_ value: SQLValue, to statement: OpaquePointer, at index: Int32) -> Bool {
    switch value {
    case .text(let text):
      return text.withCString {
        sqlite3_bind_text(
          statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
          == SQLITE_OK
      }
    case .optionalText(let text):
      guard let text else { return sqlite3_bind_null(statement, index) == SQLITE_OK }
      return bind(.text(text), to: statement, at: index)
    case .int(let value):
      return sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
    case .optionalInt(let value):
      guard let value else { return sqlite3_bind_null(statement, index) == SQLITE_OK }
      return sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
    case .int64(let value):
      return sqlite3_bind_int64(statement, index, value) == SQLITE_OK
    case .blob(let data):
      if data.isEmpty { return sqlite3_bind_zeroblob(statement, index, 0) == SQLITE_OK }
      return data.withUnsafeBytes {
        sqlite3_bind_blob(
          statement, index, $0.baseAddress, Int32(data.count),
          unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
      }
    }
  }

  func execute(_ database: OpaquePointer, _ sql: String) -> Bool {
    sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK
  }

  func scalarInt(_ database: OpaquePointer, _ sql: String) -> Int? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
      sqlite3_column_type(statement, 0) == SQLITE_INTEGER
    else { return nil }
    return Int(sqlite3_column_int64(statement, 0))
  }

  func countRows(
    _ database: OpaquePointer, sql: String, values: [SQLValue]
  ) throws -> Int {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    for (offset, value) in values.enumerated() {
      guard bind(value, to: statement, at: Int32(offset + 1)) else {
        throw CanonicalCommitError.canonicalReadFailed
      }
    }
    guard sqlite3_step(statement) == SQLITE_ROW,
      sqlite3_column_type(statement, 0) == SQLITE_INTEGER
    else { throw CanonicalCommitError.canonicalReadFailed }
    return Int(sqlite3_column_int64(statement, 0))
  }

  func scalarText(_ database: OpaquePointer, _ sql: String) -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return columnText(statement, 0)
  }

  func tableNames(_ database: OpaquePointer) -> [String] {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
        -1, &statement, nil) == SQLITE_OK, let statement
    else { return [] }
    defer { sqlite3_finalize(statement) }
    var names: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let name = columnText(statement, 0) else { return [] }
      names.append(name)
    }
    return names
  }

  func schemaObjects(_ database: OpaquePointer) -> [CanonicalSchemaObject] {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
        -1, &statement, nil) == SQLITE_OK, let statement
    else { return [] }
    defer { sqlite3_finalize(statement) }
    var objects: [CanonicalSchemaObject] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let type = columnText(statement, 0), let name = columnText(statement, 1),
        let tableName = columnText(statement, 2), let ddl = columnText(statement, 3)
      else { return [] }
      objects.append(
        CanonicalSchemaObject(
          type: type, name: name, tableName: tableName,
          ddl: CanonicalLedgerSchema.normalizedDDL(ddl)))
    }
    return objects
  }

  func queryHasNoRows(_ database: OpaquePointer, _ sql: String) -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { return false }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_DONE
  }

  func persistedPayloadSizesAreBounded(_ database: OpaquePointer) -> Bool {
    queryHasNoRows(
      database,
      "SELECT 1 FROM sidecar_reference WHERE length(payload)>\(CanonicalCommitDigest.maximumSidecarBytes)"
    )
      && queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_payload WHERE length(payload)>\(CanonicalCommitDigest.maximumSidecarBytes)"
      )
      && queryHasNoRows(
        database,
        "SELECT 1 WHERE (SELECT coalesce(sum(length(payload)),0) FROM sidecar_reference) + (SELECT coalesce(sum(length(payload)),0) FROM receipt_preservation_payload) > \(CanonicalCommitDigest.maximumTotalSidecarBytes)"
      )
  }

  func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
    guard sqlite3_column_type(statement, index) == SQLITE_TEXT else { return nil }
    let count = Int(sqlite3_column_bytes(statement, index))
    if count == 0 { return "" }
    guard let bytes = sqlite3_column_text(statement, index) else { return nil }
    return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
  }

  func columnOptionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
    sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : columnText(statement, index)
  }

  func columnOptionalInt(_ statement: OpaquePointer, _ index: Int32) -> Int? {
    sqlite3_column_type(statement, index) == SQLITE_NULL
      ? nil : Int(sqlite3_column_int64(statement, index))
  }

  func columnBlob(_ statement: OpaquePointer, _ index: Int32) -> Data? {
    guard sqlite3_column_type(statement, index) == SQLITE_BLOB else { return nil }
    let count = Int(sqlite3_column_bytes(statement, index))
    if count == 0 { return Data() }
    guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
    return Data(bytes: bytes, count: count)
  }
}
