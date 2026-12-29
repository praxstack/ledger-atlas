import CSQLite
import Foundation
import LedgerCore

/// Reading the ledger's records, and turning imported events into entries.
extension LedgerStore {
  public func materializeImportedEvents() throws {
    _ = try mutate { snapshot in
      try Self.materializeImportedEvents(
        on: database, knownTransactionIDs: Set(snapshot.transactions.map(\.id)))
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "e", count: 64), label: "imported"))
    }
  }

  package static func materializeImportedEvents(
    on database: OpaquePointer, knownTransactionIDs: Set<String>? = nil,
    categoryIDsByTransactionID: [String: String] = [:]
  ) throws {
    let origin = try LedgerOrigin(id: String(repeating: "e", count: 64), label: "imported")
    try ensureOrigin(origin, on: database)
    var knownAccounts = Set(
      (try load(
        sql: "SELECT account_id FROM main.ledger_account", on: database, map: { $0[0] })))
    let existingTransactions: Set<String>
    if let knownTransactionIDs {
      existingTransactions = knownTransactionIDs
    } else {
      existingTransactions = Set(
        try load(
          sql: "SELECT transaction_id FROM main.ledger_transaction", on: database, map: { $0[0] }))
    }
    let events = try loadEconomicEvents(on: database)
    let pairs = try importedTransferPairs(events: events, on: database)
    let notes = try importedNotes(on: database)
    func ensureAccount(for event: ImportedEconomicEvent) throws {
      guard !knownAccounts.contains(event.accountID) else { return }
      try run(
        "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(event.accountID),
          .text((try? sourceAccountUID(eventID: event.id, on: database)) ?? event.accountID),
          .text(event.unitCode),
          .text(origin.id), .text(LedgerLifecycleState.active.rawValue),
        ], on: database)
      knownAccounts.insert(event.accountID)
    }
    // Each paired transfer shows as one transaction named by its transfer ID.
    for pair in pairs where !existingTransactions.contains(pair.id) {
      guard !existingTransactions.contains(pair.debit.id),
        !existingTransactions.contains(pair.credit.id)
      else { throw Error.incompatibleCanonicalStore }
      try ensureAccount(for: pair.debit)
      try ensureAccount(for: pair.credit)
      let revision = try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: pair.id, revision: 1),
        transactionID: pair.id, revision: 1, predecessorID: nil,
        draft: LedgerTransactionDraft(
          effects: [
            try LedgerTransactionEffect(
              accountID: pair.debit.accountID, direction: .decrease, amount: pair.debit.amount),
            try LedgerTransactionEffect(
              accountID: pair.credit.accountID, direction: .increase, amount: pair.credit.amount),
          ], categoryID: nil, kind: .transfer, occurredAt: pair.debit.occurredAt,
          // The phone writes the same note on both sides of a transfer.
          note: notes[pair.debit.id] ?? notes[pair.credit.id],
          sourceLiterals: [
            try LedgerSourceLiteral(field: "import.eventID.debit", literal: pair.debit.id),
            try LedgerSourceLiteral(field: "import.eventID.credit", literal: pair.credit.id),
          ], origin: origin),
        createdAt: UTCInstant(epochMilliseconds: pair.debit.occurredAt.instant.epochMilliseconds))
      try run(
        "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
        values: [.text(pair.id), .text(revision.id)], on: database)
      try insert(revision, on: database)
    }
    for event in events
    where event.kind != .transfer && !existingTransactions.contains(event.id) {
      try ensureAccount(for: event)
      let categoryID = categoryIDsByTransactionID[event.id]
      if let categoryID {
        guard Self.categoryIsActive(
          categoryID,
          for: event.kind == .income ? .income : .expense,
          on: database)
        else { throw Error.incompatibleCanonicalStore }
      }
      let revision = try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: event.id, revision: 1),
        transactionID: event.id, revision: 1, predecessorID: nil,
        draft: LedgerTransactionDraft(
          effects: [
            try LedgerTransactionEffect(
              accountID: event.accountID, direction: event.direction, amount: event.amount)
          ], categoryID: categoryID, kind: event.kind, occurredAt: event.occurredAt,
          note: notes[event.id],
          sourceLiterals: [
            try LedgerSourceLiteral(field: "import.eventID", literal: event.id)
          ], origin: origin),
        createdAt: UTCInstant(epochMilliseconds: event.occurredAt.instant.epochMilliseconds))
      try run(
        "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
        values: [.text(event.id), .text(revision.id)], on: database)
      try insert(revision, on: database)
    }
  }

  private static func loadCategories(on database: OpaquePointer) throws -> [LedgerCategory] {
    try load(
      sql:
        "SELECT c.category_id, c.name, c.kind, c.origin_id, c.lifecycle, o.label, o.provenance_id FROM main.ledger_category c JOIN main.ledger_origin o ON o.origin_id=c.origin_id",
      on: database
    ) { row in
      let origin = try LedgerOrigin(
        id: row[3], label: row[5], provenanceID: row[6].isEmpty ? nil : row[6])
      return try LedgerCategory(
        id: row[0], name: row[1],
        kind: try requireRaw(LedgerCategoryKind.self, row[2]),
        origin: origin, lifecycle: try requireRaw(LedgerLifecycleState.self, row[4]))
    }
  }

  static func loadRecurrenceRules(on database: OpaquePointer) throws
    -> [LedgerRecurrenceRule]
  {
    try load(
      sql:
        "SELECT r.rule_id, r.origin_id, r.account_id, r.category_id, r.kind, r.amount_literal, r.currency_unit, r.frequency, r.interval, r.day_of_month, r.timezone_kind, r.timezone_value, r.start_year, r.start_month, r.start_day, r.until_year, r.until_month, r.until_day, r.paused, r.skipped, r.lifecycle, o.label, o.provenance_id FROM main.ledger_recurrence_rule r JOIN main.ledger_origin o ON o.origin_id=r.origin_id",
      on: database
    ) { row in
      let origin = try LedgerOrigin(
        id: row[1], label: row[21], provenanceID: row[22].isEmpty ? nil : row[22])
      let zone =
        row[10] == "iana"
        ? try SourceTimeZone(ianaIdentifier: row[11])
        : try SourceTimeZone(fixedOffsetSeconds: try requireInt(row[11]))
      let skipped: [SourceLocalDate]
      if row[19].isEmpty {
        skipped = []
      } else {
        skipped = try row[19].split(separator: ",", omittingEmptySubsequences: false).map {
          token -> SourceLocalDate in
          let parts = token.split(separator: "-", omittingEmptySubsequences: false)
          guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
            let day = Int(parts[2])
          else { throw Error.incompatibleCanonicalStore }
          return try SourceLocalDate(year: year, month: month, day: day)
        }
      }
      let until: SourceLocalDate?
      if row[15].isEmpty && row[16].isEmpty && row[17].isEmpty {
        until = nil
      } else if row[15] == "0" && row[16] == "0" && row[17] == "0" {
        until = nil
      } else {
        until = try SourceLocalDate(
          year: try requireInt(row[15]), month: try requireInt(row[16]),
          day: try requireInt(row[17]))
      }
      let dayOfMonth: Int?
      if row[9].isEmpty || row[9] == "0" {
        dayOfMonth = nil
      } else {
        dayOfMonth = try requireInt(row[9])
      }
      return try LedgerRecurrenceRule(
        id: row[0], origin: origin, accountID: row[2],
        categoryID: row[3].isEmpty ? nil : row[3],
        kind: try requireRaw(LedgerTransactionKind.self, row[4]),
        amount: CurrencyAmount(unitCode: row[6], amount: ExactDecimal(row[5])),
        frequency: try requireRaw(LedgerRecurrenceFrequency.self, row[7]),
        interval: try requireInt(row[8]), dayOfMonth: dayOfMonth, timeZone: zone,
        start: try SourceLocalDate(
          year: try requireInt(row[12]), month: try requireInt(row[13]),
          day: try requireInt(row[14])),
        until: until, paused: row[18] == "1", skippedDates: skipped,
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[20]))
    }
  }

  static func loadBudgets(on database: OpaquePointer) throws -> [LedgerBudget] {
    try load(
      sql:
        "SELECT b.budget_id, b.origin_id, b.name, b.category_id, b.currency_unit, b.amount_literal, b.period, b.rollover, b.start_year, b.start_month, b.start_day, b.lifecycle, o.label, o.provenance_id, c.day_count FROM main.ledger_budget b JOIN main.ledger_origin o ON o.origin_id=b.origin_id LEFT JOIN main.ledger_budget_cycle c ON c.budget_id=b.budget_id",
      on: database
    ) { row in
      try LedgerBudget(
        id: row[0],
        origin: LedgerOrigin(
          id: row[1], label: row[12], provenanceID: row[13].isEmpty ? nil : row[13]),
        name: row[2],
        categoryID: row[3],
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[5])),
        period: try requireRaw(LedgerBudget.Period.self, row[6]),
        cycleDays: row[14].isEmpty ? nil : try requireInt(row[14]), rollover: row[7] == "1",
        start: try SourceLocalDate(
          year: try requireInt(row[8]), month: try requireInt(row[9]),
          day: try requireInt(row[10])),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[11]))
    }
  }

  static func loadAccountStatements(on database: OpaquePointer) throws
    -> [LedgerAccountStatement]
  {
    try load(
      sql:
        "SELECT account_id, closing_day, due_day, payment_account_id FROM main.ledger_account_statement ORDER BY account_id",
      on: database
    ) { row in
      try LedgerAccountStatement(
        accountID: row[0], closingDay: try requireInt(row[1]), dueDay: try requireInt(row[2]),
        paymentAccountID: row[3].isEmpty ? nil : row[3])
    }
  }

  static func loadGoals(on database: OpaquePointer) throws -> [LedgerGoal] {
    try load(
      sql:
        "SELECT g.goal_id, g.name, g.account_id, g.amount_literal, g.currency_unit, g.target_year, g.target_month, g.target_day, g.display_order, g.origin_id, g.lifecycle, o.label, o.provenance_id FROM main.ledger_goal g JOIN main.ledger_origin o ON o.origin_id=g.origin_id ORDER BY g.display_order, g.goal_id",
      on: database
    ) { row in
      try LedgerGoal(
        id: row[0],
        origin: LedgerOrigin(
          id: row[9], label: row[11], provenanceID: row[12].isEmpty ? nil : row[12]),
        name: row[1], accountID: row[2],
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[3])),
        target: row[5].isEmpty
          ? nil
          : SourceLocalDate(
            year: requireInt(row[5]), month: requireInt(row[6]), day: requireInt(row[7])),
        displayOrder: try requireInt(row[8]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[10]))
    }
  }

  static func loadInstallmentPlans(on database: OpaquePointer) throws
    -> [LedgerInstallmentPlan]
  {
    try load(
      sql:
        "SELECT p.plan_id, p.origin_id, p.account_id, p.category_id, p.principal_literal, p.currency_unit, p.occurrence_count, p.completed_count, p.lifecycle, o.label, o.provenance_id FROM main.ledger_installment_plan p JOIN main.ledger_origin o ON o.origin_id=p.origin_id",
      on: database
    ) { row in
      try LedgerInstallmentPlan(
        id: row[0],
        origin: LedgerOrigin(
          id: row[1], label: row[9], provenanceID: row[10].isEmpty ? nil : row[10]),
        accountID: row[2],
        categoryID: row[3].isEmpty ? nil : row[3],
        principal: CurrencyAmount(unitCode: row[5], amount: ExactDecimal(row[4])),
        occurrenceCount: try requireInt(row[6]), completedCount: try requireInt(row[7]),
        lifecycle: try requireRaw(LedgerInstallmentPlan.Lifecycle.self, row[8]))
    }
  }

  private struct ImportedTransferPair {
    let id: String
    let debit: ImportedEconomicEvent
    let credit: ImportedEconomicEvent
  }

  /// Every imported transfer leg must belong to exactly one pair: a debit leg and a credit leg
  /// in two different accounts. A leg without its partner, or a pair inside one account,
  /// cannot be shown as a transfer honestly, so the store refuses it.
  private static func importedTransferPairs(
    events: [ImportedEconomicEvent], on database: OpaquePointer
  ) throws -> [ImportedTransferPair] {
    let eventsByID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    let pairs = try load(
      sql:
        "SELECT transfer_id, debit_event_id, credit_event_id FROM main.economic_event_transfer ORDER BY transfer_id",
      on: database
    ) { row -> ImportedTransferPair in
      guard CanonicalIdentifier.isValid(row[0]),
        let debit = eventsByID[row[1]], debit.kind == .transfer, debit.direction == .decrease,
        let credit = eventsByID[row[2]], credit.kind == .transfer,
        credit.direction == .increase, debit.accountID != credit.accountID
      else { throw Error.incompatibleCanonicalStore }
      return ImportedTransferPair(id: row[0], debit: debit, credit: credit)
    }
    let pairedEventIDs = Set(pairs.flatMap { [$0.debit.id, $0.credit.id] })
    guard events.allSatisfy({ $0.kind != .transfer || pairedEventIDs.contains($0.id) }),
      !pairs.contains(where: { eventsByID[$0.id] != nil })
    else { throw Error.incompatibleCanonicalStore }
    return pairs
  }

  private struct ImportedEconomicEvent {
    let id: String
    let accountID: String
    let kind: LedgerTransactionKind
    let direction: LedgerEffectDirection
    let amount: CurrencyAmount
    let unitCode: String
    let occurredAt: SourceTemporal
  }

  static func requireRaw<T: RawRepresentable>(_ type: T.Type, _ raw: String) throws -> T
  where T.RawValue == String {
    guard let value = T(rawValue: raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  static func requireInt(_ raw: String) throws -> Int {
    guard let value = Int(raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  private static func requireInt64(_ raw: String) throws -> Int64 {
    guard let value = Int64(raw) else { throw Error.incompatibleCanonicalStore }
    return value
  }

  private static func sourceAccountUID(eventID: String, on database: OpaquePointer) throws
    -> String?
  {
    try load(
      sql: """
        SELECT CAST(s.payload AS TEXT) FROM event_source_binding b
        JOIN sidecar_reference s ON s.sidecar_id = b.provenance_id AND s.event_id = b.event_id
        WHERE b.event_id = '\(eventID)' AND b.semantic = 'account' LIMIT 1
        """,
      on: database, map: { $0[0] }
    ).first
  }

  private static func loadEconomicEvents(on database: OpaquePointer) throws
    -> [ImportedEconomicEvent]
  {
    try load(
      sql:
        """
        SELECT event_id, account_id, event_kind, amount_literal, currency_unit,
          instant_milliseconds, local_year, local_month, local_day, local_hour, local_minute,
          local_second, local_millisecond, timezone_kind, timezone_value, temporal_precision,
          resolved_offset_seconds
        FROM main.economic_event ORDER BY event_id
        """,
      on: database
    ) { row in
      let kind: LedgerTransactionKind
      let direction: LedgerEffectDirection
      switch row[2] {
      case "income":
        kind = .income
        direction = .increase
      case "expense":
        kind = .expense
        direction = .decrease
      case "transfer_debit":
        kind = .transfer
        direction = .decrease
      case "transfer_credit":
        kind = .transfer
        direction = .increase
      case "adjustment":
        kind = .adjustment
        direction = .increase
      case "adjustment_debit":
        kind = .adjustment
        direction = .decrease
      default:
        throw Error.incompatibleCanonicalStore
      }
      let local = try SourceLocalDateTime(
        date: SourceLocalDate(
          year: try requireInt(row[6]), month: try requireInt(row[7]),
          day: try requireInt(row[8])),
        hour: try requireInt(row[9]), minute: try requireInt(row[10]),
        second: try requireInt(row[11]), millisecond: try requireInt(row[12]))
      let precision = try requireRaw(SourceTemporalPrecision.self, row[15])
      let instant = UTCInstant(epochMilliseconds: try requireInt64(row[5]))
      let occurred: SourceTemporal
      if row[13] == "iana" {
        occurred = try SourceTemporal.validatingPersistedIANA(
          instant: instant, localDateTime: local, identifier: row[14], precision: precision,
          resolvedOffsetSeconds: try requireInt(row[16]))
      } else {
        occurred = try SourceTemporal(
          instant: instant, localDateTime: local,
          timeZone: SourceTimeZone(fixedOffsetSeconds: try requireInt(row[14])),
          precision: precision,
          resolvedOffsetSeconds: try requireInt(row[16]))
      }
      return try ImportedEconomicEvent(
        id: row[0], accountID: row[1], kind: kind, direction: direction,
        amount: CurrencyAmount(unitCode: row[4], amount: ExactDecimal(row[3])),
        unitCode: row[4], occurredAt: occurred)
    }
  }

  static func load<T>(
    sql: String, on database: OpaquePointer, map: ([String]) throws -> T
  ) throws -> [T] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    var values: [T] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      let columns = Int(sqlite3_column_count(statement))
      var row: [String] = []
      for index in 0..<columns {
        if sqlite3_column_type(statement, Int32(index)) == SQLITE_NULL {
          row.append("")
        } else if sqlite3_column_type(statement, Int32(index)) == SQLITE_INTEGER {
          row.append(String(sqlite3_column_int64(statement, Int32(index))))
        } else {
          row.append(text(statement, column: Int32(index)) ?? "")
        }
      }
      values.append(try map(row))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
    return values
  }

  public func readPreservedSource() throws -> [LedgerPreservedSourceRecord] {
    try Self.execute("BEGIN", on: database)
    defer { _ = try? Self.execute("COMMIT", on: database) }
    return try Self.loadPreservedSource(on: database)
  }

  static func loadPreservedSource(on database: OpaquePointer) throws
    -> [LedgerPreservedSourceRecord]
  {
    let metadata = try load(
      sql: "SELECT value FROM main.ledger_meta WHERE key='source_preservation_v1'",
      on: database, map: { $0[0] })
    if let meta = metadata.first {
      guard metadata.count == 1,
        let canonicalCount = scalarInt(
          "SELECT (SELECT count(*) FROM main.receipt_preservation_payload) + (SELECT count(*) FROM main.sidecar_reference)",
          on: database), canonicalCount == 0,
        let data = meta.data(using: .utf8),
        let rows = try JSONSerialization.jsonObject(with: data) as? [[String: String]]
      else { throw Error.incompatibleCanonicalStore }
      return try rows.map { row in
        guard let table = row["table"], let recordKey = row["recordKey"],
          let columnName = row["columnName"], let storageClass = row["storageClass"],
          let encodedPayload = row["payload"], let payload = Data(base64Encoded: encodedPayload),
          let reasonCode = row["reasonCode"]
        else { throw Error.incompatibleCanonicalStore }
        return LedgerPreservedSourceRecord(
          table: table, recordKey: recordKey, columnName: columnName,
          storageClass: storageClass, payload: payload, reasonCode: reasonCode)
      }
    }
    var statement: OpaquePointer?
    let sql = """
      SELECT p.source_table, coalesce(p.source_record_key,''), coalesce(p.source_column_name,''),
        x.storage_class, x.payload
      FROM main.receipt_preservation_payload x
      JOIN main.provenance_reference p ON p.provenance_id = x.provenance_id
      UNION
      SELECT p.source_table, coalesce(p.source_record_key,''),
        coalesce(p.source_column_name,''), s.storage_class, s.payload
      FROM main.sidecar_reference s
      JOIN main.provenance_reference p ON p.provenance_id = s.provenance_id
      ORDER BY 1, 2, 3
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Error.incompatibleCanonicalStore
    }
    defer { sqlite3_finalize(statement) }
    var rows: [LedgerPreservedSourceRecord] = []
    var result = sqlite3_step(statement)
    while result == SQLITE_ROW {
      let table = text(statement, column: 0) ?? ""
      let recordKey = text(statement, column: 1) ?? ""
      let columnName = text(statement, column: 2) ?? ""
      let storageClass = text(statement, column: 3) ?? ""
      let payload: Data
      if sqlite3_column_type(statement, 4) == SQLITE_NULL {
        payload = Data()
      } else if sqlite3_column_type(statement, 4) == SQLITE_BLOB {
        let count = Int(sqlite3_column_bytes(statement, 4))
        if count == 0 {
          payload = Data()
        } else if let pointer = sqlite3_column_blob(statement, 4) {
          payload = Data(bytes: pointer, count: count)
        } else {
          throw Error.incompatibleCanonicalStore
        }
      } else if sqlite3_column_type(statement, 4) == SQLITE_TEXT {
        payload = Data((text(statement, column: 4) ?? "").utf8)
      } else {
        throw Error.incompatibleCanonicalStore
      }
      rows.append(
        LedgerPreservedSourceRecord(
          table: table, recordKey: recordKey, columnName: columnName, storageClass: storageClass,
          payload: payload, reasonCode: "opaque_sidecar_preserved"))
      result = sqlite3_step(statement)
    }
    guard result == SQLITE_DONE else { throw Error.incompatibleCanonicalStore }
    return rows
  }
}
