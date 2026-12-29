import CSQLite
import Foundation
import LedgerCore
import LedgerStore

/// The accounts, categories and repeating entries of a Money Manager backup.
extension SQLiteCanonicalCommitter {
  /// Materializes the vendor's account and category entities from the authenticated staging
  /// graph before event revisions are created. Events keep the source row as their provenance;
  /// this pass only supplies the stable canonical references needed by the native ledger.
  func materializeMoneyManagerV19Entities(
    graph: StagingGraph, request: CanonicalCommitRequest, database: OpaquePointer
  ) throws -> [String: String] {
    guard request.isObservedV19AdapterAuthorized else { return [:] }
    let origin = try LedgerOrigin.imported()
    try run(
      database,
      sql: "INSERT INTO main.ledger_origin(origin_id, label, provenance_id) VALUES (?, ?, ?) ON CONFLICT(origin_id) DO NOTHING",
      values: [.text(origin.id), .text(origin.label), .optionalText(origin.provenanceID)])
    guard try importedOriginMatches(origin, database: database) else {
      throw CanonicalCommitError.unsafeMapping
    }

    var recordIDsByKey: [String: String] = [:]
    for (id, record) in graph.records {
      let key = record.tableID + "\u{0}" + record.recordKey
      recordIDsByKey[key] = min(recordIDsByKey[key] ?? id, id)
    }
    func recordID(for record: StagedRecordTarget, graph _: StagingGraph) -> String {
      recordIDsByKey[record.tableID + "\u{0}" + record.recordKey] ?? ""
    }
    var fieldsByRecord: [String: [StagedFieldTarget]] = [:]
    for field in graph.fields.values { fieldsByRecord[field.recordID, default: []].append(field) }
    func fields(for recordID: String) -> [StagedFieldTarget] {
      fieldsByRecord[recordID] ?? []
    }
    let profileID = request.expectedManifest.profileID
    func literal(_ fields: [StagedFieldTarget], aliases: [String]) -> String? {
      let table = fields.first.flatMap { graph.records[$0.recordID] }
        .flatMap { graph.tables[$0.tableID]?.name } ?? ""
      for alias in aliases {
        guard let field = fields.first(where: {
          MoneyManagerV19Vocabulary.column($0.columnName, table: table, profileID: profileID)
            .caseInsensitiveCompare(alias) == .orderedSame
        }) else { continue }
        return MoneyManagerV19Vocabulary.mappingLiteral(
          profileID: profileID, table: table, column: field.columnName,
          storageClass: field.storageClass, payload: field.payload)
      }
      return nil
    }
    func nonEmpty(_ value: String?) -> String? {
      guard let value, !value.isEmpty, value != "NULL", value != "null" else { return nil }
      return value
    }
    func validText(_ value: String, maximum: Int) -> Bool {
      !value.isEmpty && value.utf8.count <= maximum && !value.utf8.contains(0)
    }

    let currencyRecords = graph.records.values.filter {
      MoneyManagerV19Vocabulary.currencyTables.contains(graph.tables[$0.tableID]?.name ?? "")
    }
    var currenciesByUID: [String: String] = [:]
    for record in currencyRecords {
      let sourceFields = fields(for: record.recordKey == "" ? "" : recordID(for: record, graph: graph))
      guard let uid = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.uidAliases)),
        let iso = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.isoAliases)),
        validText(iso, maximum: 64),
        (try? CurrencyAmount(unitCode: iso, amount: ExactDecimal("0"))) != nil,
        currenciesByUID[uid] == nil
      else { throw CanonicalCommitError.unsafeMapping }
      currenciesByUID[uid] = iso
    }

    let accountRecords = graph.records.values.filter {
      MoneyManagerV19Vocabulary.accountTables.contains(graph.tables[$0.tableID]?.name ?? "")
    }
    var importedAccountsByUID: [String: (id: String, currency: String)] = [:]
    for record in accountRecords.sorted(by: { $0.recordKey < $1.recordKey }) {
      let sourceRecordID = recordID(for: record, graph: graph)
      let sourceFields = fields(for: sourceRecordID)
      guard let uid = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.uidAliases))
      else { throw CanonicalCommitError.unsafeMapping }
      let accountID = try StableCanonicalID.account(
        profileID: request.expectedManifest.profileID, sourceAccountID: uid)
      let name = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.nameAliases)) ?? uid
      guard validText(name, maximum: 256) else { throw CanonicalCommitError.unsafeMapping }
      let explicitCurrencyUID = nonEmpty(
        literal(sourceFields, aliases: MoneyManagerV19Vocabulary.currencyUIDAliases))
      let explicitCurrency = explicitCurrencyUID.flatMap { currenciesByUID[$0] }
      if explicitCurrencyUID != nil && explicitCurrency == nil {
        throw CanonicalCommitError.unsafeMapping
      }
      let eventUnits = Set(
        request.events.filter { $0.accountID == accountID }.map { $0.amount.unitCode })
      let inferredCurrency: String?
      if let explicitCurrency {
        inferredCurrency = explicitCurrency
      } else if eventUnits.count == 1 {
        inferredCurrency = eventUnits.first
      } else if currenciesByUID.count == 1 {
        inferredCurrency = currenciesByUID.values.first
      } else {
        inferredCurrency = nil
      }
      guard let currency = inferredCurrency,
        (try? CurrencyAmount(unitCode: currency, amount: ExactDecimal("0"))) != nil
      else { throw CanonicalCommitError.unsafeMapping }
      try insertImportedAccount(
        id: accountID, name: name, currency: currency, origin: origin, database: database)
      importedAccountsByUID[uid] = (accountID, currency)
    }

    let categoryRecords = graph.records.values.filter {
      MoneyManagerV19Vocabulary.categoryTables.contains(graph.tables[$0.tableID]?.name ?? "")
    }
    let categoryRecordIDsByUID: [String: String] = try Dictionary(
      uniqueKeysWithValues: categoryRecords.map { record in
        let sourceRecordID = recordID(for: record, graph: graph)
        let sourceFields = fields(for: sourceRecordID)
        guard let uid = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.uidAliases))
        else { throw CanonicalCommitError.unsafeMapping }
        return (uid, sourceRecordID)
      })
    var usageByCategory: [String: Set<String>] = [:]
    var categoryUIDByEventID: [String: String] = [:]
    for event in request.events {
      // Transfer legs carry no category; the adapter admits them only when it is empty.
      if event.kind == .transferDebit || event.kind == .transferCredit { continue }
      let sourceFields = fields(for: event.sourceRecordID)
      guard let categoryUID = nonEmpty(
        literal(sourceFields, aliases: MoneyManagerV19Vocabulary.categoryAliases))
      else { throw CanonicalCommitError.unsafeMapping }
      // A balance edit has no category row: the event stays uncategorized.
      if categoryUID == MoneyManagerV19Vocabulary.balanceEditCategoryUID { continue }
      guard categoryRecordIDsByUID[categoryUID] != nil
      else { throw CanonicalCommitError.unsafeMapping }
      let kind = event.kind == .income ? LedgerTransactionKind.income.rawValue
        : LedgerTransactionKind.expense.rawValue
      usageByCategory[categoryUID, default: []].insert(kind)
      categoryUIDByEventID[event.eventID] = categoryUID
    }

    var categoryRows: [ImportedCategoryRow] = []
    var siblingOrders: [String: Int] = [:]
    // The phone's own list order, which stays the same from one backup to the next.
    let orderedCategories = categoryRecords.map { record -> (position: Int, uid: String, record: StagedRecordTarget) in
      let sourceFields = fields(for: recordID(for: record, graph: graph))
      return (
        literal(sourceFields, aliases: MoneyManagerV19Vocabulary.displayOrderAliases)
          .flatMap(Int.init) ?? 0,
        literal(sourceFields, aliases: MoneyManagerV19Vocabulary.uidAliases) ?? "", record
      )
    }.sorted { ($0.position, $0.uid) < ($1.position, $1.uid) }
    for record in orderedCategories.map(\.record) {
      let sourceRecordID = recordID(for: record, graph: graph)
      let sourceFields = fields(for: sourceRecordID)
      guard let uid = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.uidAliases))
      else { throw CanonicalCommitError.unsafeMapping }
      let parentUID = Self.normalizedParentUID(
        nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.parentCategoryAliases)))
      guard parentUID != uid, parentUID == nil || categoryRecordIDsByUID[parentUID!] != nil
      else { throw CanonicalCommitError.unsafeMapping }
      let name = nonEmpty(literal(sourceFields, aliases: MoneyManagerV19Vocabulary.nameAliases)) ?? uid
      guard validText(name, maximum: 256) else { throw CanonicalCommitError.unsafeMapping }
      let kind: LedgerCategoryKind
      switch usageByCategory[uid, default: []] {
      case [LedgerTransactionKind.income.rawValue]: kind = .income
      case [LedgerTransactionKind.expense.rawValue]: kind = .expense
      default:
        // Never used, or used both ways: what the phone calls it. A neutral category could not
        // be picked for any income or expense.
        switch literal(sourceFields, aliases: MoneyManagerV19Vocabulary.categoryTypeAliases) {
        case "0": kind = .income
        case "1": kind = .expense
        default: kind = .neutral
        }
      }
      let siblingKey = parentUID ?? ""
      let displayOrder = siblingOrders[siblingKey, default: 0]
      siblingOrders[siblingKey] = displayOrder + 1
      categoryRows.append(
        ImportedCategoryRow(
          uid: uid, id: try StableCanonicalID.category(
            profileID: request.expectedManifest.profileID, sourceCategoryID: uid),
          name: name, kind: kind, parentUID: parentUID, displayOrder: displayOrder))
    }
    let categoryIDsByUID = Dictionary(uniqueKeysWithValues: categoryRows.map { ($0.uid, $0.id) })
    var pending = categoryRows
    var insertedUIDs: Set<String> = []
    while !pending.isEmpty {
      let ready = pending.filter { $0.parentUID == nil || insertedUIDs.contains($0.parentUID!) }
      guard !ready.isEmpty else { throw CanonicalCommitError.unsafeMapping }
      for row in ready.sorted(by: { $0.id < $1.id }) {
        let parentID = row.parentUID.flatMap { categoryIDsByUID[$0] }
        try insertImportedCategory(
          id: row.id, name: row.name, kind: row.kind, parentID: parentID,
          displayOrder: row.displayOrder, origin: origin, database: database)
        insertedUIDs.insert(row.uid)
      }
      pending.removeAll { insertedUIDs.contains($0.uid) }
    }

    try materializeMoneyManagerV19Recurrences(
      graph: graph, request: request, origin: origin, accountsByUID: importedAccountsByUID,
      categoriesByUID: Dictionary(uniqueKeysWithValues: categoryRows.map { ($0.uid, $0) }),
      currenciesByUID: currenciesByUID, database: database)

    var eventCategoryIDs: [String: String] = [:]
    for event in request.events {
      // The first pass throws for every event except balance edits and transfer legs, which
      // stay uncategorized.
      guard let categoryUID = categoryUIDByEventID[event.eventID] else { continue }
      guard let row = categoryRows.first(where: { $0.uid == categoryUID })
      else { throw CanonicalCommitError.unsafeMapping }
      let compatible = (row.kind == .income && event.kind == .income)
        || (row.kind == .expense && event.kind == .expense)
      if compatible { eventCategoryIDs[event.eventID] = row.id }
    }
    return eventCategoryIDs
  }

  /// Writes the repeating rules `importedRecurrences` can express exactly. Every other rule
  /// stays byte-preserved in the receipt; it never blocks the import.
  private func materializeMoneyManagerV19Recurrences(
    graph: StagingGraph, request: CanonicalCommitRequest, origin: LedgerOrigin,
    accountsByUID: [String: (id: String, currency: String)],
    categoriesByUID: [String: ImportedCategoryRow], currenciesByUID: [String: String],
    database: OpaquePointer
  ) throws {
    guard let zone = request.observedV19SourceTimeZone else { return }
    let zoneColumns: (String, String)
    if let identifier = zone.ianaIdentifier {
      zoneColumns = ("iana", identifier)
    } else if let offset = zone.fixedOffsetSeconds {
      zoneColumns = ("fixed", String(offset))
    } else {
      return
    }
    let fieldsByRecord = Dictionary(grouping: graph.fields.values, by: \.recordID)
    let tables = MoneyManagerV19Vocabulary.accountTables
      .union(MoneyManagerV19Vocabulary.assetGroupTables)
      .union(MoneyManagerV19Vocabulary.recurrenceTables)
    let records = graph.records.sorted(by: { $0.key < $1.key }).compactMap {
      recordID, record -> LedgerImportedSource.Record? in
      guard let table = graph.tables[record.tableID]?.name, tables.contains(table) else {
        return nil
      }
      return .init(
        id: recordID, table: table,
        fields: (fieldsByRecord[recordID] ?? []).map {
          .init(
            column: $0.columnName, table: table, profileID: request.expectedManifest.profileID,
            storageClass: $0.storageClass, payload: $0.payload)
        })
    }
    let rules = Self.importedRecurrences(
      records: records, profileID: request.expectedManifest.profileID, zone: zone, origin: origin,
      accountsByUID: accountsByUID,
      categoriesByUID: categoriesByUID.mapValues { ($0.id, $0.kind) },
      currenciesByUID: currenciesByUID)
    for rule in rules {
      try run(
        database,
        sql: """
          INSERT INTO main.ledger_recurrence_rule(
            rule_id, origin_id, account_id, category_id, kind, amount_literal, currency_unit,
            frequency, interval, day_of_month, timezone_kind, timezone_value, start_year,
            start_month, start_day, until_year, until_month, until_day, paused, skipped, lifecycle
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, 0, '', ?)
          ON CONFLICT(rule_id) DO NOTHING
          """,
        values: [
          .text(rule.id), .text(origin.id), .text(rule.accountID), .optionalText(rule.categoryID),
          .text(rule.kind.rawValue), .text(rule.amount.amount.rawLiteral),
          .text(rule.amount.unitCode), .text(rule.frequency.rawValue), .int(rule.interval),
          .optionalInt(rule.dayOfMonth), .text(zoneColumns.0), .text(zoneColumns.1),
          .int(rule.start.year), .int(rule.start.month), .int(rule.start.day),
          .text(rule.lifecycle.rawValue),
        ])
    }
  }

  /// Maps REPEATTRANSACTION rows that Ledger Atlas can express exactly into recurring rules.
  /// A rule starts on its NEXT_DATE, so occurrences Money Manager already generated (imported
  /// as plain transactions) are never generated twice. A rule that cannot be mapped exactly
  /// (unknown schedule, transfer, inexact REAL amount, unresolved account) is left out.
  static func importedRecurrences(
    records: [LedgerImportedSource.Record], profileID: String, zone: SourceTimeZone,
    origin: LedgerOrigin, accountsByUID: [String: (id: String, currency: String)],
    categoriesByUID: [String: (id: String, kind: LedgerCategoryKind)],
    currenciesByUID: [String: String]
  ) -> [LedgerRecurrenceRule] {
    // A rule on a debit card moves the account that pays it, like the card's entries (#207).
    func literals(in tables: Set<String>) -> [[String: String]] {
      records.filter { tables.contains($0.table) }.map { record in
        record.fields.reduce(into: [:]) { values, field in
          if let literal = field.literal { values[field.column] = literal }
        }
      }
    }
    let cards = MoneyManagerV19Vocabulary.DebitCards(
      accounts: literals(in: MoneyManagerV19Vocabulary.accountTables),
      groups: literals(in: MoneyManagerV19Vocabulary.assetGroupTables))
    var rules: [LedgerRecurrenceRule] = []
    for record in records where MoneyManagerV19Vocabulary.recurrenceTables.contains(record.table) {
      guard let uid = record.text(MoneyManagerV19Vocabulary.uidAliases),
        let code = record.text(MoneyManagerV19Vocabulary.repeatTypeAliases),
        let schedule = MoneyManagerV19Vocabulary.recurrence(forRepeatType: code),
        let doType = record.text(MoneyManagerV19Vocabulary.doTypeAliases),
        doType == "0" || doType == "1",
        record.text(MoneyManagerV19Vocabulary.toAssetAliases) == nil,
        let accountUID = record.text(MoneyManagerV19Vocabulary.assetAliases),
        let account = accountsByUID[cards.movedAccount(accountUID)],
        let amountField = record.field(MoneyManagerV19Vocabulary.recurrenceAmountAliases),
        amountField.storageClass == CanonicalFieldStorageClass.real.rawValue,
        let amount = MoneyManagerV19Vocabulary.recurrenceAmountLiteral(
          realPayload: amountField.payload),
        let nextLiteral = record.text(MoneyManagerV19Vocabulary.nextDateAliases),
        let nextMilliseconds = Int64(nextLiteral),
        let start = MoneyManagerV19Vocabulary.localDate(
          epochMilliseconds: nextMilliseconds, in: zone)
      else { continue }
      let endLiteral = record.text(MoneyManagerV19Vocabulary.endDateAliases) ?? "0"
      guard endLiteral == "0" else { continue }
      let currency: String
      if let currencyUID = record.text(MoneyManagerV19Vocabulary.currencyUIDAliases) {
        guard let iso = currenciesByUID[currencyUID] else { continue }
        currency = iso
      } else {
        currency = account.currency
      }
      guard currency == account.currency else { continue }
      let kind: LedgerTransactionKind = doType == "0" ? .income : .expense
      let categoryID = record.text(MoneyManagerV19Vocabulary.categoryAliases)
        .flatMap { categoriesByUID[$0] }
        .flatMap { $0.kind.accepts(kind) ? $0.id : nil }
      let deleted = (record.text(MoneyManagerV19Vocabulary.deletedAliases) ?? "0") != "0"
      guard
        let rule = try? LedgerRecurrenceRule(
          id: MoneyManagerV19Vocabulary.recurrenceRuleID(profileID: profileID, sourceRuleUID: uid),
          origin: origin, accountID: account.id, categoryID: categoryID, kind: kind,
          amount: CurrencyAmount(unitCode: currency, amount: ExactDecimal(amount)),
          frequency: schedule.frequency, interval: schedule.interval,
          dayOfMonth: schedule.frequency == .monthly ? start.day : nil, timeZone: zone,
          start: start, lifecycle: deleted ? .tombstoned : .active)
      else { continue }
      rules.append(rule)
    }
    return rules
  }

  static func normalizedParentUID(_ value: String?) -> String? {
    guard let value else { return nil }
    switch value.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "", "0", "-1", "NULL", "null": return nil
    default: return value
    }
  }

  private func importedOriginMatches(_ origin: LedgerOrigin, database: OpaquePointer) throws -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
      database,
      "SELECT label, provenance_id FROM main.ledger_origin WHERE origin_id=?",
      -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(origin.id), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalWriteFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    return columnText(statement, 0) == origin.label
      && columnOptionalText(statement, 1) == origin.provenanceID
  }

  private func insertImportedAccount(
    id: String, name: String, currency: String, origin: LedgerOrigin, database: OpaquePointer
  ) throws {
    guard try countRows(
      database, sql: "SELECT count(*) FROM main.ledger_account WHERE account_id=?",
      values: [.text(id)]) == 0 else {
      guard try accountMatches(id: id, name: name, currency: currency, origin: origin, database: database)
      else { throw CanonicalCommitError.unsafeMapping }
      return
    }
    try run(
      database,
      sql: "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
      values: [
        .text(id), .text(name), .text(currency), .text(origin.id),
        .text(LedgerLifecycleState.active.rawValue),
      ])
  }

  private func accountMatches(
    id: String, name: String, currency: String, origin: LedgerOrigin, database: OpaquePointer
  ) throws -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
      database,
      "SELECT name, currency_unit, origin_id, lifecycle FROM main.ledger_account WHERE account_id=?",
      -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(id), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    return columnText(statement, 0) == name && columnText(statement, 1) == currency
      && columnText(statement, 2) == origin.id
      && columnText(statement, 3) == LedgerLifecycleState.active.rawValue
  }

  private func insertImportedCategory(
    id: String, name: String, kind: LedgerCategoryKind, parentID: String?, displayOrder: Int,
    origin: LedgerOrigin, database: OpaquePointer
  ) throws {
    let existing = try countRows(
      database, sql: "SELECT count(*) FROM main.ledger_category WHERE category_id=?",
      values: [.text(id)])
    if existing == 0 {
      try run(
        database,
        sql: "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(id), .text(name), .text(kind.rawValue), .text(origin.id),
          .text(LedgerLifecycleState.active.rawValue),
        ])
      try run(
        database,
        sql: "INSERT INTO main.ledger_category_tree(category_id, parent_category_id, display_order, hidden) VALUES (?, ?, ?, ?)",
        values: [.text(id), .optionalText(parentID), .int(displayOrder), .int(0)])
    }
    guard try categoryMatches(
      id: id, name: name, kind: kind, parentID: parentID, displayOrder: displayOrder,
      origin: origin, database: database)
    else { throw CanonicalCommitError.unsafeMapping }
  }

  private func categoryMatches(
    id: String, name: String, kind: LedgerCategoryKind, parentID: String?, displayOrder: Int,
    origin: LedgerOrigin, database: OpaquePointer
  ) throws -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
      database,
      "SELECT c.name, c.kind, c.origin_id, c.lifecycle, t.parent_category_id, t.display_order, t.hidden FROM main.ledger_category c LEFT JOIN main.ledger_category_tree t ON t.category_id=c.category_id WHERE c.category_id=?",
      -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(id), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    let storedParent = columnOptionalText(statement, 4)
    let storedOrder = sqlite3_column_type(statement, 5) == SQLITE_NULL ? 0 : Int(sqlite3_column_int64(statement, 5))
    let storedHidden = sqlite3_column_type(statement, 6) == SQLITE_NULL ? false : sqlite3_column_int(statement, 6) == 1
    return columnText(statement, 0) == name && columnText(statement, 1) == kind.rawValue
      && columnText(statement, 2) == origin.id
      && columnText(statement, 3) == LedgerLifecycleState.active.rawValue
      && storedParent == parentID && storedOrder == displayOrder && !storedHidden
  }

  func temporalBindingLiteral(_ value: SourceTemporal) -> String {
    let zone =
      value.timeZone.ianaIdentifier.map { "iana:\($0)" }
      ?? "fixed:\(value.timeZone.fixedOffsetSeconds!)"
    let date = value.localDateTime.date
    return [
      String(value.instant.epochMilliseconds), String(date.year), String(date.month),
      String(date.day), String(value.localDateTime.hour), String(value.localDateTime.minute),
      String(value.localDateTime.second), String(value.localDateTime.millisecond), zone,
      value.precision.rawValue, String(value.resolvedOffsetSeconds),
    ].joined(separator: "|")
  }

  func readRows(
    _ database: OpaquePointer, sql: String,
    consume: (OpaquePointer) throws -> Void
  ) throws {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.unauthenticatedStaging }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return }
      guard result == SQLITE_ROW else { throw CanonicalCommitError.unauthenticatedStaging }
      try consume(statement)
    }
  }
}
