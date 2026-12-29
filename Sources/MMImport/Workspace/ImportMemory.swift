import CSQLite
import Foundation
import LedgerAdapterSemantics

/// How much memory an import needs, so the app can ask before one this Mac may not have room for
/// (#204).
public enum ImportMemory {
  /// Measured with made-up backups of 7,500 and 22,500 entries, on Linux in a release build: the
  /// import holds every row and its receipt at once, about 0.15 GB for every 1,000 entries.
  public static let bytesPerEntry: UInt64 = 160_000

  /// The entries in a Money Manager backup, or nil when the file isn't a plain backup this can
  /// read quickly, such as one in a ZIP. The file is only read.
  public static func entryCount(of backup: URL) -> Int? {
    var components = URLComponents()
    components.scheme = "file"
    components.path = backup.path
    components.queryItems = [.init(name: "mode", value: "ro"), .init(name: "immutable", value: "1")]
    guard let uri = components.string else { return nil }
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard
      sqlite3_open_v2(uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
    else { return nil }
    for table in MoneyManagerV19Semantics.transactionTables.sorted() {
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      if sqlite3_prepare_v2(database, "SELECT count(*) FROM \"\(table)\"", -1, &statement, nil)
        == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW
      {
        return Int(sqlite3_column_int64(statement, 0))
      }
    }
    return nil
  }

  /// The memory an import of `entries` needs, when that is more than three quarters of what the
  /// Mac has: macOS and the other open apps need the rest. Nil when there is room.
  public static func bytesNeeded(
    entries: Int, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> UInt64? {
    let needed = UInt64(max(0, entries)).multipliedReportingOverflow(by: bytesPerEntry)
    if needed.overflow { return .max }
    return needed.partialValue > physicalMemory / 4 * 3 ? needed.partialValue : nil
  }
}
