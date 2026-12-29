import CSQLite
import Foundation
import LedgerCore

// MARK: - Portable package import graph (LA-048)

extension LedgerStore {
  /// More rows than any real ledger has. A package over this is refused before anything is
  /// written.
  static let maximumImportGraphRows = 2_000_000

  /// Rebuilds an imported ledger from a package. The graph rows go in first, verbatim, then
  /// the product rows, then materialization; health validation and the receipt signature check
  /// run before commit, and the whole ledger must hash to the checksum taken at export.
  func applyImportedExport(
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

  static func importGraphFits(maximumPayloadBytes: Int, on database: OpaquePointer)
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
