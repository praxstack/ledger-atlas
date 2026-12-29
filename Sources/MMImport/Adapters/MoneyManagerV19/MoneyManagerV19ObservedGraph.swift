import Foundation
import LedgerCore

/// Re-derives observed-v19 semantics from the authenticated staging graph.
/// Vendor table/column spellings stay in the adapter; the committer only invokes this check.
enum MoneyManagerV19ObservedGraph {
  static func validate(_ request: CanonicalCommitRequest, graph: StagingGraph) throws {
    let tableIDs = Dictionary(uniqueKeysWithValues: graph.tables.map { ($0.value.name, $0.key) })
    let recognizedTables = MoneyManagerV19Vocabulary.recognizedTables
    let recognizedTableIDs = Set(recognizedTables.compactMap { tableIDs[$0] })
    func hasAny(_ names: Set<String>) -> Bool { names.contains { tableIDs[$0] != nil } }
    guard hasAny(MoneyManagerV19Vocabulary.accountTables),
      hasAny(MoneyManagerV19Vocabulary.categoryTables),
      hasAny(MoneyManagerV19Vocabulary.currencyTables),
      hasAny(MoneyManagerV19Vocabulary.transactionTables),
      graph.fields.values.allSatisfy({ field in
        guard let record = graph.records[field.recordID] else { return false }
        guard recognizedTableIDs.contains(record.tableID) else { return true }
        // Real backups carry NULLs and REAL copies (e.g. AMOUNT_ACCOUNT) on every row. They are
        // preserved byte-exact and never read as mapping literals, so they only need a sound shape.
        switch field.storageClass {
        case CanonicalFieldStorageClass.text.rawValue:
          // Text cut in the middle of a character is kept as it is and never read as a literal.
          return true
        case CanonicalFieldStorageClass.integer.rawValue, CanonicalFieldStorageClass.real.rawValue:
          return field.payload.count == 8
        case CanonicalFieldStorageClass.null.rawValue:
          return field.payload.isEmpty
        default:
          return false
        }
      })
    else { throw CanonicalCommitError.unsafeMapping }

    // Index fields by record and records by table once: looking them up by scanning the whole
    // graph per record was quadratic and took minutes on a real-size backup.
    var fieldIDsByRecord: [String: [String]] = [:]
    for (fieldID, field) in graph.fields {
      fieldIDsByRecord[field.recordID, default: []].append(fieldID)
    }
    var recordIDsByTable: [String: [String]] = [:]
    for (recordID, record) in graph.records {
      recordIDsByTable[record.tableID, default: []].append(recordID)
    }

    let profileID = request.expectedManifest.profileID
    func table(_ field: StagedFieldTarget) -> String {
      graph.records[field.recordID].flatMap { graph.tables[$0.tableID]?.name } ?? ""
    }
    // By Android name, whichever phone wrote the backup.
    func fields(for recordID: String) throws -> [String: (String, StagedFieldTarget)] {
      var result: [String: (String, StagedFieldTarget)] = [:]
      for fieldID in fieldIDsByRecord[recordID] ?? [] {
        guard let field = graph.fields[fieldID] else { throw CanonicalCommitError.unsafeMapping }
        let column = MoneyManagerV19Vocabulary.column(
          field.columnName, table: table(field), profileID: profileID)
        guard result.updateValue((fieldID, field), forKey: column) == nil else {
          throw CanonicalCommitError.unsafeMapping
        }
      }
      return result
    }
    func mappingLiteral(_ value: (String, StagedFieldTarget)?) -> String? {
      guard let field = value?.1 else { return nil }
      return MoneyManagerV19Vocabulary.mappingLiteral(
        profileID: profileID, table: table(field), column: field.columnName,
        storageClass: field.storageClass, payload: field.payload)
    }
    func aliased(
      _ values: [String: (String, StagedFieldTarget)], _ names: [String]
    ) -> (String, StagedFieldTarget)? {
      MoneyManagerV19Vocabulary.aliased(values, names)
    }
    func records(in table: String) -> [String] {
      guard let tableID = tableIDs[table] else { return [] }
      return (recordIDsByTable[tableID] ?? []).sorted()
    }
    func records(inTables tables: [String]) -> [String] {
      tables.flatMap { records(in: $0) }
    }
    func uniqueUIDs(inTables tables: [String]) throws -> Set<String> {
      var values: Set<String> = []
      for recordID in records(inTables: tables) {
        guard
          let uid = mappingLiteral(
            aliased(try fields(for: recordID), MoneyManagerV19Vocabulary.uidAliases)),
          !uid.isEmpty, values.insert(uid).inserted
        else { throw CanonicalCommitError.unsafeMapping }
      }
      return values
    }

    let accountUIDs = try uniqueUIDs(inTables: Array(MoneyManagerV19Vocabulary.accountTables))
    // Debit cards (#207): a card's rows move the account that pays it, and their account
    // binding is the card's `cardAssetUid` field instead of the row's `assetUid`.
    func literals(_ recordID: String) throws -> [String: String] {
      try fields(for: recordID).compactMapValues { mappingLiteral($0) }
    }
    var cardAssetFieldByAccount: [String: String] = [:]
    var accountLiterals: [[String: String]] = []
    for recordID in records(inTables: Array(MoneyManagerV19Vocabulary.accountTables)) {
      let values = try fields(for: recordID)
      let literals = values.compactMapValues { mappingLiteral($0) }
      accountLiterals.append(literals)
      if let uid = aliased(values, MoneyManagerV19Vocabulary.uidAliases).flatMap(mappingLiteral),
        let field = aliased(values, MoneyManagerV19Vocabulary.cardAssetAliases)
      {
        cardAssetFieldByAccount[uid] = field.0
      }
    }
    let cards = MoneyManagerV19Vocabulary.DebitCards(
      accounts: accountLiterals,
      groups: try records(inTables: Array(MoneyManagerV19Vocabulary.assetGroupTables))
        .map(literals))
    let categoryUIDs = try uniqueUIDs(inTables: Array(MoneyManagerV19Vocabulary.categoryTables))
    var currencies: [String: String] = [:]
    for recordID in records(inTables: Array(MoneyManagerV19Vocabulary.currencyTables)) {
      let values = try fields(for: recordID)
      guard let uid = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.uidAliases)),
        let iso = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.isoAliases)),
        !uid.isEmpty, !iso.isEmpty, currencies.updateValue(iso, forKey: uid) == nil
      else { throw CanonicalCommitError.unsafeMapping }
    }

    let allTransactionIDs = Set(
      records(inTables: Array(MoneyManagerV19Vocabulary.transactionTables)))
    let eventsByRecord = Dictionary(grouping: request.events, by: \.sourceRecordID)
    let mappedRecordIDs = Set(eventsByRecord.keys)
    guard mappedRecordIDs.isSubset(of: allTransactionIDs)
    else { throw CanonicalCommitError.unsafeMapping }
    for (recordID, effects) in eventsByRecord {
      guard effects.count == 1,
        effects[0].eventID
          == (try? StableCanonicalID.event(sourceRecordID: recordID, effectOrdinal: 0))
      else {
        throw CanonicalCommitError.unsafeMapping
      }
      let sourceFieldIDs = Set(fieldIDsByRecord[recordID] ?? [])
      guard effects.allSatisfy({ Set($0.sidecarReferences.map(\.sidecarID)) == sourceFieldIDs })
      else { throw CanonicalCommitError.unsafeMapping }
    }
    let eventTableIDs = Set(
      graph.records.filter { mappedRecordIDs.contains($0.key) }.map { $0.value.tableID })
    let receiptOwnedSubjectIDs = Set(
      graph.tables.filter { !eventTableIDs.contains($0.key) }.map(\.key)
        + graph.records.filter { !mappedRecordIDs.contains($0.key) }.map(\.key)
        + graph.fields.filter { !mappedRecordIDs.contains($0.value.recordID) }.map(\.key))
    guard request.observedV19ReceiptOwnedSubjectIDs == receiptOwnedSubjectIDs,
      !request.events.isEmpty || !receiptOwnedSubjectIDs.isEmpty
    else { throw CanonicalCommitError.unsafeMapping }

    var commonZone: SourceTimeZone?
    var transactionUIDs = Set<String>()
    var transferGroups: [String: String] = [:]
    var accountsByRecord: [String: String] = [:]
    for (recordID, effects) in eventsByRecord {
      let values = try fields(for: recordID)
      let categoryUID = mappingLiteral(
        aliased(values, MoneyManagerV19Vocabulary.categoryAliases))
      let rawType = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.doTypeAliases)) ?? ""
      let isTransfer = MoneyManagerV19Vocabulary.isTransferType(rawType)
      if isTransfer {
        guard
          let group = mappingLiteral(
            aliased(values, MoneyManagerV19Vocabulary.transferGroupAliases)),
          !group.isEmpty
        else { throw CanonicalCommitError.unsafeMapping }
        transferGroups[recordID] = group
      }
      guard let amount = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.amountAliases)),
        let currencyUID = mappingLiteral(
          aliased(values, MoneyManagerV19Vocabulary.currencyUIDAliases)),
        let accountUID = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.assetAliases)),
        isTransfer || categoryUID != nil,
        let transactionUID = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.uidAliases)),
        !transactionUID.isEmpty, transactionUIDs.insert(transactionUID).inserted,
        let type = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.doTypeAliases)),
        let wdate = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.wdateAliases)),
        let zdate = mappingLiteral(aliased(values, MoneyManagerV19Vocabulary.zdateAliases)),
        accountUIDs.contains(accountUID),
        isTransfer
          || MoneyManagerV19Vocabulary.categoryResolves(categoryUID ?? "", known: categoryUIDs),
        MoneyManagerV19Vocabulary.reason(forType: type, categoryUID: categoryUID) == nil,
        currencies[currencyUID] != nil
      else { throw CanonicalCommitError.unsafeMapping }
      let movedAccountUID = cards.movedAccount(accountUID)
      let accountFieldID: String?
      if movedAccountUID == accountUID {
        accountFieldID = aliased(values, MoneyManagerV19Vocabulary.assetAliases)?.0
      } else {
        accountFieldID = cardAssetFieldByAccount[accountUID]
      }
      accountsByRecord[recordID] = movedAccountUID
      for event in effects {
        guard currencies[currencyUID] == event.amount.unitCode,
          amount == event.amount.amount.rawLiteral,
          event.accountID
            == (try? StableCanonicalID.account(
              profileID: request.expectedManifest.profileID, sourceAccountID: movedAccountUID)),
          MoneyManagerV19Vocabulary.eventKind(forType: type)?.canonical == event.kind,
          event.occurredAt.precision == .millisecond,
          Int64(zdate).flatMap({
            MoneyManagerV19Vocabulary.temporal(
              zdateEpochMilliseconds: $0, in: event.occurredAt.timeZone)
          }) == event.occurredAt,
          observedDay(wdate) == event.occurredAt.localDay
        else { throw CanonicalCommitError.unsafeMapping }
        if let chosen = request.observedV19SourceTimeZone {
          // The chosen zone, or for an entry the phone made in another one, exactly the offset
          // that keeps the phone's day.
          guard let instant = Int64(zdate), let day = observedDay(wdate),
            MoneyManagerV19Vocabulary.temporal(
              zdateEpochMilliseconds: instant, on: day, in: chosen) == event.occurredAt
          else { throw CanonicalCommitError.unsafeMapping }
        } else if let commonZone {
          guard commonZone == event.occurredAt.timeZone else {
            throw CanonicalCommitError.unsafeMapping
          }
        } else {
          commonZone = event.occurredAt.timeZone
        }
        for binding in event.sourceBindings {
          if binding.semantic == .currency {
            guard
              MoneyManagerV19Vocabulary.currencyTables.contains(binding.provenance.locator.table),
              MoneyManagerV19Vocabulary.isoAliases.contains(
                MoneyManagerV19Vocabulary.column(
                  binding.provenance.locator.columnName ?? "",
                  table: binding.provenance.locator.table, profileID: profileID)),
              binding.provenance.locator.recordKey.isEmpty == false
            else { throw CanonicalCommitError.unsafeMapping }
            continue
          }
          let expectedFieldID: String?
          switch binding.semantic {
          case .amount: expectedFieldID = aliased(values, MoneyManagerV19Vocabulary.amountAliases)?.0
          case .occurredAt:
            expectedFieldID = aliased(values, MoneyManagerV19Vocabulary.zdateAliases)?.0
          case .account: expectedFieldID = accountFieldID
          case .kind: expectedFieldID = aliased(values, MoneyManagerV19Vocabulary.doTypeAliases)?.0
          default: throw CanonicalCommitError.unsafeMapping
          }
          guard let expectedFieldID, expectedFieldID == binding.provenance.deterministicID else {
            throw CanonicalCommitError.unsafeMapping
          }
        }
      }
    }
    // Each requested pair must be the source's own grouping: both legs share one group id and
    // name different accounts, and no other mapped leg uses that group.
    let recordByEventID = Dictionary(
      uniqueKeysWithValues: request.events.map { ($0.eventID, $0.sourceRecordID) })
    var pairedGroups = Set<String>()
    for pair in request.transferPairs {
      guard let debitRecord = recordByEventID[pair.debitEventID],
        let creditRecord = recordByEventID[pair.creditEventID],
        let group = transferGroups[debitRecord], transferGroups[creditRecord] == group,
        accountsByRecord[debitRecord] != accountsByRecord[creditRecord],
        pairedGroups.insert(group).inserted
      else { throw CanonicalCommitError.unsafeMapping }
    }
    guard pairedGroups.count * 2 == transferGroups.count else {
      throw CanonicalCommitError.unsafeMapping
    }
  }

  /// Mechanically decodes the vendor's local epoch-millisecond representation into wall-clock
  /// components. This does not interpret the literal as a UTC instant.
  static func observedLocalDateTime(_ literal: String) -> SourceLocalDateTime? {
    guard let milliseconds = Int64(literal) else { return nil }
    let civil = GregorianCivil.components(epochMilliseconds: milliseconds)
    guard let date = try? SourceLocalDate(year: civil.year, month: civil.month, day: civil.day)
    else { return nil }
    return try? SourceLocalDateTime(
      date: date, hour: civil.hour, minute: civil.minute, second: civil.second,
      millisecond: civil.millisecond)
  }

  static func observedDay(_ literal: String) -> SourceLocalDate? {
    let parts = literal.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
      let day = Int(parts[2])
    else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }
}
