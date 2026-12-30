import CSQLite
import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// Small helpers around SQLite.
extension LedgerStoreLifecycle {
  static func openReadOnlyDatabase(_ descriptor: Int32) throws -> OpaquePointer {
    let duplicate = dup(descriptor)
    guard duplicate >= 0 else { throw Error.invalidStore }
    defer { Darwin.close(duplicate) }
    var database: OpaquePointer?
    let uri = "file:/dev/fd/\(duplicate)?mode=ro"
    guard
      sqlite3_open_v2(
        uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK,
      let database, sqlite3_db_readonly(database, "main") == 1
    else {
      if database != nil { sqlite3_close(database) }
      throw Error.invalidStore
    }
    return database
  }

  static func schemaObjects(_ database: OpaquePointer) -> [CanonicalSchemaObject]? {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
        -1, &statement, nil) == SQLITE_OK,
      let statement
    else { return nil }
    defer { sqlite3_finalize(statement) }
    var objects: [CanonicalSchemaObject] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let type = text(statement, 0), let name = text(statement, 1),
        let table = text(statement, 2), let ddl = text(statement, 3)
      else { return nil }
      objects.append(
        CanonicalSchemaObject(
          type: type, name: name, tableName: table,
          ddl: CanonicalLedgerSchema.normalizedDDL(ddl)))
    }
    return objects.sorted { ($0.type, $0.name) < ($1.type, $1.name) }
  }

  static func scalarInt(_ database: OpaquePointer, _ sql: String) -> Int? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return nil
    }
    defer { sqlite3_finalize(statement) }
    return Int(sqlite3_column_int64(statement, 0))
  }

  static func scalarText(_ database: OpaquePointer, _ sql: String) -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return nil
    }
    defer { sqlite3_finalize(statement) }
    return text(statement, 0)
  }

  private static func textRows(_ database: OpaquePointer, _ sql: String) throws -> [String] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw Error.invalidStore }
    defer { sqlite3_finalize(statement) }
    var values: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let value = text(statement, 0) else { throw Error.invalidStore }
      values.append(value)
    }
    guard sqlite3_errcode(database) == SQLITE_OK || sqlite3_errcode(database) == SQLITE_DONE else {
      throw Error.invalidStore
    }
    return values
  }

  private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
    guard let value = sqlite3_column_text(statement, column) else { return nil }
    let count = sqlite3_column_bytes(statement, column)
    guard count >= 0 else { return nil }
    let data = Data(bytes: value, count: Int(count))
    guard !data.contains(0) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func hasNoRows(_ database: OpaquePointer, _ sql: String) -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { return false }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_DONE
  }

  static func execute(_ database: OpaquePointer, _ sql: String) -> Bool {
    sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK
  }
}
