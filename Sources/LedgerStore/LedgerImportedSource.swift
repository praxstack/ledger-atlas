import CSQLite
import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// What Money Manager itself said about the rows of an imported ledger, read back from the
/// source fields the import kept. The import writes notes and account groups from it, and
/// updating from a newer backup uses it to match the two backups row by row.
package struct LedgerImportedSource: Sendable {
  package struct Field: Sendable {
    /// The column's Android name, whichever phone wrote the backup.
    package let column: String
    package let storageClass: String
    package let payload: Data
    package let literal: String?

    package init(
      column: String, table: String, profileID: String, storageClass: String, payload: Data
    ) {
      self.column = MoneyManagerV19Semantics.column(column, table: table, profileID: profileID)
      self.storageClass = storageClass
      self.payload = payload
      literal = MoneyManagerV19Semantics.mappingLiteral(
        profileID: profileID, table: table, column: column, storageClass: storageClass,
        payload: payload)
    }
  }

  /// One kept source record that didn't become an entry, such as an account, a repeating rule or
  /// a transaction the import left out.
  package struct Record: Sendable {
    package let id: String
    package let table: String
    package let fields: [Field]

    package init(id: String, table: String, fields: [Field]) {
      self.id = id
      self.table = table
      self.fields = fields
    }

    /// The first of `aliases` this record has, as text; nil when empty or missing.
    package func text(_ aliases: [String]) -> String? {
      field(aliases).flatMap { Self.nonEmpty($0.literal) }
    }

    package func field(_ aliases: [String]) -> Field? {
      for alias in aliases {
        if let match = fields.first(where: {
          $0.column.caseInsensitiveCompare(alias) == .orderedSame
        }) { return match }
      }
      return nil
    }

    static func nonEmpty(_ value: String?) -> String? {
      guard let value, !value.isEmpty, value != "NULL", value != "null" else { return nil }
      return value
    }
  }

  /// The source fields of one imported entry that tell which phone entry it is.
  package struct Event: Equatable, Sendable {
    /// The phone's own identifier for the entry, the same in every backup of that phone.
    package var key: String
    package var note: String?
    package var categoryUID: String?
    /// When the phone last saved the entry, in milliseconds.
    package var changedAt: Int64?

    package init(key: String, note: String?, categoryUID: String?, changedAt: Int64?) {
      self.key = key
      self.note = note
      self.categoryUID = categoryUID
      self.changedAt = changedAt
    }
  }

  package let profileID: String?
  package let events: [String: Event]
  /// Accounts, account groups, categories and repeating rules.
  package let records: [Record]

  package func records(in tables: Set<String>) -> [Record] {
    records.filter { tables.contains($0.table) }
  }

  /// The latest time any entry in the backup was saved on the phone.
  package var latestChange: Int64? { events.values.compactMap(\.changedAt).max() }

  /// The most a ledger note holds.
  static let maximumNoteBytes = 4_096

  /// A phone entry's note and description as one ledger note. The untouched originals stay with
  /// the kept source fields, so shortening an oversized one here loses nothing.
  package static func note(content: String?, description: String?) -> String? {
    let parts = [content, description].compactMap { part -> String? in
      let text = part?.replacingOccurrences(of: "\0", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return text?.isEmpty == false ? text : nil
    }
    guard !parts.isEmpty else { return nil }
    return bounded(parts.joined(separator: "\n"))
  }

  /// `text` cut at a character boundary to what a ledger note holds.
  package static func bounded(_ text: String) -> String {
    guard text.utf8.count > maximumNoteBytes else { return text }
    var result = ""
    var bytes = 0
    for character in text {
      bytes += String(character).utf8.count
      guard bytes <= maximumNoteBytes else { break }
      result.append(character)
    }
    return result
  }

  /// The ledger's ID for a phone account group: the same in every import of that phone.
  package static func accountGroupID(profileID: String, sourceGroupUID: String) -> String {
    CanonicalReceiptDigest.hash(["ledger-atlas/mm-account-group/v1", profileID, sourceGroupUID])
  }

  /// What the phone's Accounts screen does with an account.
  package struct AccountMarks: Equatable, Sendable {
    /// Closed for an account deleted on the phone, whose entries it keeps.
    package let lifecycle: LedgerLifecycleState
    package let hidden: Bool
    package let includeInTotals: Bool

    package static let none = AccountMarks(
      lifecycle: .active, hidden: false, includeInTotals: true)

    package init(lifecycle: LedgerLifecycleState, hidden: Bool, includeInTotals: Bool) {
      self.lifecycle = lifecycle
      self.hidden = hidden
      self.includeInTotals = includeInTotals
    }

    package init(_ account: LedgerAccount) {
      self.init(
        lifecycle: account.lifecycle, hidden: account.hidden,
        includeInTotals: account.includeInTotals)
    }

    package init(_ record: Record) {
      let state = record.text(MoneyManagerV19Semantics.accountStateAliases)
      self.init(
        lifecycle: state == MoneyManagerV19Semantics.deletedAccountState ? .tombstoned : .active,
        hidden: state == MoneyManagerV19Semantics.hiddenAccountState,
        includeInTotals: record.text(MoneyManagerV19Semantics.leftOutOfTotalsAliases)
          != MoneyManagerV19Semantics.leftOutOfTotalsFlag)
    }
  }

  /// A phone list position as a display order.
  package static func displayOrder(_ record: Record) -> Int {
    max(0, record.text(MoneyManagerV19Semantics.displayOrderAliases).flatMap(Int.init) ?? 0)
  }
}

extension LedgerStore {
  /// The source fields kept by this ledger's import; empty for a ledger with none.
  package func importedSource() throws -> LedgerImportedSource {
    try Self.importedSource(on: database)
  }

  package static func importedSource(on database: OpaquePointer) throws -> LedgerImportedSource {
    let profileID = try load(
      sql: "SELECT DISTINCT profile_id FROM main.import_receipt", on: database, map: { $0[0] })
    return LedgerImportedSource(
      profileID: profileID.count == 1 ? profileID[0] : nil,
      events: try importedEventFields(on: database),
      records: try importedRecords(on: database))
  }

  private static func importedEventFields(on database: OpaquePointer) throws
    -> [String: LedgerImportedSource.Event]
  {
    typealias Semantics = MoneyManagerV19Semantics
    let columns = Semantics.sourceColumns(
      Set(
        Semantics.uidAliases + Semantics.noteAliases + Semantics.descriptionAliases
          + Semantics.categoryAliases + Semantics.changedAtAliases))
    var literals: [String: [String: String]] = [:]
    var recordKeys: [String: String] = [:]
    try eachKeptField(
      """
      SELECT s.event_id, p.source_table, p.source_record_key, p.source_column_name,
        s.storage_class, s.payload, p.profile_id
      FROM main.sidecar_reference s
      JOIN main.provenance_reference p ON p.provenance_id=s.provenance_id
      WHERE p.source_table IN (\(quoted(Semantics.transactionTables)))
        AND p.source_column_name IN (\(quoted(columns)))
      """, on: database
    ) { eventID, table, key, field in
      recordKeys[eventID] = table + "\u{0}" + key
      if let literal = field.literal { literals[eventID, default: [:]][field.column] = literal }
    }
    return recordKeys.reduce(into: [:]) { events, item in
      let values = literals[item.key] ?? [:]
      let uid = LedgerImportedSource.Record.nonEmpty(Semantics.aliased(values, Semantics.uidAliases))
      events[item.key] = .init(
        // A row with no identifier of its own is known by its place in the phone's table.
        key: uid.map { "uid\u{0}" + $0 } ?? "row\u{0}" + item.value,
        note: LedgerImportedSource.note(
          content: Semantics.aliased(values, Semantics.noteAliases),
          description: Semantics.aliased(values, Semantics.descriptionAliases)),
        categoryUID: LedgerImportedSource.Record.nonEmpty(
          Semantics.aliased(values, Semantics.categoryAliases)),
        changedAt: Semantics.aliased(values, Semantics.changedAtAliases).flatMap(Int64.init))
    }
  }

  private static func importedRecords(on database: OpaquePointer) throws
    -> [LedgerImportedSource.Record]
  {
    typealias Semantics = MoneyManagerV19Semantics
    let tables = Semantics.accountTables.union(Semantics.assetGroupTables)
      .union(Semantics.categoryTables).union(Semantics.currencyTables)
      .union(Semantics.recurrenceTables).union(Semantics.transactionTables)
    var fields: [String: [LedgerImportedSource.Field]] = [:]
    var tableByRecord: [String: String] = [:]
    try eachKeptField(
      """
      SELECT a.source_subject_id, a.source_table, coalesce(a.source_record_key, ''),
        p.source_column_name, y.storage_class, y.payload, p.profile_id
      FROM main.receipt_preservation_anchor a
      JOIN main.receipt_preservation_payload y
        ON y.idempotency_key=a.idempotency_key AND y.anchor_id=a.anchor_id
      JOIN main.provenance_reference p ON p.provenance_id=y.provenance_id
      WHERE a.subject_kind='record' AND a.source_table IN (\(quoted(tables)))
        AND p.source_column_name IS NOT NULL
      ORDER BY a.source_subject_id, p.source_column_ordinal
      """, on: database
    ) { recordID, table, _, field in
      tableByRecord[recordID] = table
      fields[recordID, default: []].append(field)
    }
    return tableByRecord.keys.sorted().map {
      .init(id: $0, table: tableByRecord[$0]!, fields: fields[$0] ?? [])
    }
  }

  /// Fixed vendor names only, never a value from a backup.
  private static func quoted(_ names: Set<String>) -> String {
    names.sorted().map { "'\($0)'" }.joined(separator: ",")
  }

  private static func eachKeptField(
    _ sql: String, on database: OpaquePointer,
    _ body: (String, String, String, LedgerImportedSource.Field) -> Void
  ) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      guard let owner = text(statement, column: 0), let table = text(statement, column: 1),
        let key = text(statement, column: 2), let column = text(statement, column: 3),
        let storageClass = text(statement, column: 4),
        let profileID = text(statement, column: 6)
      else { throw Error.incompatibleCanonicalStore }
      let count = Int(sqlite3_column_bytes(statement, 5))
      let payload = sqlite3_column_blob(statement, 5).map { Data(bytes: $0, count: count) } ?? Data()
      body(
        owner, table, key,
        .init(
          column: column, table: table, profileID: profileID, storageClass: storageClass,
          payload: payload))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
  }

  /// Gives a fresh import the phone's account groups, list order and marks: an account deleted
  /// there is closed here, and one hidden or left out of totals there is so here. Without the
  /// marks net worth adds up accounts the phone doesn't count.
  package static func applyImportedAccountSettings(on database: OpaquePointer) throws {
    let source = try importedSource(on: database)
    guard let profileID = source.profileID else { return }
    let known = Set(try load(sql: "SELECT account_id FROM main.ledger_account", on: database) { $0[0] })
    var groups: [String: LedgerAccountGroup] = [:]
    for record in source.records(in: MoneyManagerV19Semantics.assetGroupTables) {
      guard let uid = record.text(MoneyManagerV19Semantics.uidAliases),
        record.text(MoneyManagerV19Semantics.deletedAliases) ?? "0" == "0",
        let name = record.text(MoneyManagerV19Semantics.assetGroupNameAliases),
        let group = try? LedgerAccountGroup(
          id: LedgerImportedSource.accountGroupID(profileID: profileID, sourceGroupUID: uid),
          name: name, displayOrder: LedgerImportedSource.displayOrder(record))
      else { continue }
      groups[uid] = groups[uid] ?? group
    }
    var written: Set<String> = []
    for record in source.records(in: MoneyManagerV19Semantics.accountTables) {
      guard let uid = record.text(MoneyManagerV19Semantics.uidAliases),
        case let accountID = try StableCanonicalID.account(
          profileID: profileID, sourceAccountID: uid), known.contains(accountID)
      else { continue }
      let group = record.text(MoneyManagerV19Semantics.groupUIDAliases).flatMap { groups[$0] }
      if let group, written.insert(group.id).inserted {
        try run(
          "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
          values: [
            .text(group.id), .text(group.name), .int(group.displayOrder),
            .text(group.lifecycle.rawValue),
          ], on: database)
      }
      let order = LedgerImportedSource.displayOrder(record)
      let marks = LedgerImportedSource.AccountMarks(record)
      if marks.lifecycle != .active {
        try run(
          "UPDATE main.ledger_account SET lifecycle=? WHERE account_id=?",
          values: [.text(marks.lifecycle.rawValue), .text(accountID)], on: database)
      }
      guard group != nil || order != 0 || marks.hidden || !marks.includeInTotals else { continue }
      try run(
        """
        INSERT INTO main.ledger_account_preferences(
          account_id, group_id, display_order, hidden, include_in_totals, variant
        ) VALUES (?, ?, ?, ?, ?, ?)
        """,
        values: [
          .text(accountID), .optionalText(group?.id), .int(order),
          .int(marks.hidden ? 1 : 0), .int(marks.includeInTotals ? 1 : 0),
          .text(LedgerAccountVariant.standard.rawValue),
        ], on: database)
    }
  }

  /// Each imported entry's note, by event ID.
  static func importedNotes(on database: OpaquePointer) throws -> [String: String] {
    try importedEventFields(on: database).compactMapValues(\.note)
  }
}
