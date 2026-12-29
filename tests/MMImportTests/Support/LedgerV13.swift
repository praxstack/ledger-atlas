import CSQLite
import Foundation
import LedgerCore
import LedgerStore
import Testing

/// Ledger files as v1.2.0 and earlier keep them.
enum LedgerV13 {
  /// Turns a closed ledger file of today's format into one of format 13 with the same rows, and
  /// opens it, which upgrades it again.
  static func upgradedAgain(_ url: URL) throws -> LedgerStore {
    let copy = url.deletingLastPathComponent().appendingPathComponent(".v13-copy")
    var database: OpaquePointer?
    try #require(sqlite3_open(copy.path, &database) == SQLITE_OK)
    func run(_ sql: String) throws {
      let status = sqlite3_exec(database, sql, nil, nil, nil)
      try #require(
        status == SQLITE_OK, Comment(rawValue: String(cString: sqlite3_errmsg(database))))
    }
    do {
      defer { sqlite3_close(database) }
      try run("PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)")
      try run("ATTACH '\(url.path)' AS new")
      let objects = CanonicalLedgerSchema.legacyV13Objects
      // Triggers and indexes come last: they refuse rows added one table at a time.
      for table in objects where table.type == "table" {
        try run(table.ddl)
        try run("INSERT INTO main.\(table.name) SELECT * FROM new.\(table.name)")
      }
      for object in objects where object.type != "table" { try run(object.ddl) }
      try run(
        """
        UPDATE main.ledger_meta SET value='13' WHERE key='schema_version';
        UPDATE main.ledger_meta SET value='\(CanonicalLedgerSchema.legacyV13Fingerprint)'
          WHERE key='schema_fingerprint';
        DETACH new;
        """)
    }
    let files = FileManager.default
    for suffix in ["", "-journal", "-journal.ledger-atlas-binding"] {
      try? files.removeItem(atPath: url.path + suffix)
    }
    try files.moveItem(at: copy, to: url)
    try files.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: url.path)
    let opened = try LedgerStoreLifecycle.open(at: url)
    #expect(opened.disposition == .upgraded)
    return opened.store
  }
}
