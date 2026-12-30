import CSQLite
import Foundation
import LedgerCore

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
