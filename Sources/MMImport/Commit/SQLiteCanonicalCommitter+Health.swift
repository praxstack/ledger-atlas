import CSQLite
import CryptoKit
import Darwin
import Foundation
import LedgerCore
import LedgerStore

/// Whether the rows in a ledger still match what was imported.
extension SQLiteCanonicalCommitter {
  func canonicalEventsAreHealthy(_ database: OpaquePointer) throws -> Bool {
    let sql = """
      SELECT event_id, account_id, event_kind, amount_literal, currency_unit,
             instant_milliseconds, local_year, local_month, local_day,
             local_hour, local_minute, local_second, local_millisecond,
             timezone_kind, timezone_value, temporal_precision,
             resolved_offset_seconds, source_record_id, provenance_id
      FROM economic_event ORDER BY event_id
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return true }
      guard result == SQLITE_ROW,
        let eventID = columnText(statement, 0), CanonicalIdentifier.isValid(eventID),
        let accountID = columnText(statement, 1), CanonicalIdentifier.isValid(accountID),
        let eventKind = columnText(statement, 2),
        CanonicalEventKind(rawValue: eventKind) != nil,
        let amountLiteral = columnText(statement, 3),
        let amount = try? ExactDecimal(amountLiteral),
        let currencyUnit = columnText(statement, 4),
        (try? CurrencyAmount(unitCode: currencyUnit, amount: amount)) != nil,
        let sourceRecordID = columnText(statement, 17),
        CanonicalIdentifier.isValid(sourceRecordID),
        let provenanceID = columnText(statement, 18),
        CanonicalIdentifier.isValid(provenanceID)
      else { return false }
      let zoneKind = columnText(statement, 13)
      guard let zoneValue = columnText(statement, 14), !zoneValue.isEmpty,
        let precision = SourceTemporalPrecision(rawValue: columnText(statement, 15) ?? ""),
        let date = try? SourceLocalDate(
          year: Int(sqlite3_column_int64(statement, 6)),
          month: Int(sqlite3_column_int64(statement, 7)),
          day: Int(sqlite3_column_int64(statement, 8))),
        let localDateTime = try? SourceLocalDateTime(
          date: date,
          hour: Int(sqlite3_column_int64(statement, 9)),
          minute: Int(sqlite3_column_int64(statement, 10)),
          second: Int(sqlite3_column_int64(statement, 11)),
          millisecond: Int(sqlite3_column_int64(statement, 12))),
        let resolvedOffset = Int(exactly: sqlite3_column_int64(statement, 16))
      else { return false }
      switch zoneKind {
      case "fixed":
        guard let fixedOffset = Int(zoneValue),
          let fixed = try? SourceTimeZone(fixedOffsetSeconds: fixedOffset)
        else { return false }
        guard
          (try? SourceTemporal(
            instant: UTCInstant(epochMilliseconds: sqlite3_column_int64(statement, 5)),
            localDateTime: localDateTime, timeZone: fixed, precision: precision,
            resolvedOffsetSeconds: resolvedOffset)) != nil
        else { return false }
      case "iana":
        // An existing ledger is historical evidence. Its IANA label may have disappeared
        // from a later OS tzdata release, but its persisted resolved offset remains enough
        // to validate the recorded local/UTC relationship. New writes still construct
        // SourceTemporal with SourceTimeZone(ianaIdentifier:), so this does not admit an
        // unknown identifier into a newly-created event.
        guard isPlausiblePersistedIANAIdentifier(zoneValue),
          (try? SourceTemporal.validatingPersistedIANA(
            instant: UTCInstant(epochMilliseconds: sqlite3_column_int64(statement, 5)),
            localDateTime: localDateTime, identifier: zoneValue, precision: precision,
            resolvedOffsetSeconds: resolvedOffset)) != nil
        else { return false }
      default:
        return false
      }
    }
  }

  private func isPlausiblePersistedIANAIdentifier(_ identifier: String) -> Bool {
    let bytes = Array(identifier.utf8)
    guard !bytes.isEmpty, bytes.count <= 255, !identifier.contains("\0") else { return false }
    return bytes.allSatisfy { byte in
      (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
        || byte == 47 || byte == 95 || byte == 45 || byte == 43
    }
  }

  /// A matching receipt only proves a prior transaction if every state row it names still
  /// agrees with the authenticated retry request. This makes a damaged ledger fail closed
  /// instead of reporting a false unchanged result.
  func receiptBackedStateMatches(
    request: CanonicalCommitRequest, plan: TrustedCommitPlan, database: OpaquePointer
  ) throws -> Bool {
    let receipt = request.expectedManifest.stagingID
    // Validate every receipt envelope before trusting the requested one. A syntactically valid
    // orphan receipt must not make an unchanged retry report a checksum over tampered state.
    guard
      queryHasNoRows(
        database,
        """
        SELECT 1 FROM import_receipt r
        WHERE r.event_count < 0
           OR r.event_count != (
             SELECT count(*) FROM receipt_event e WHERE e.idempotency_key=r.idempotency_key
           )
           OR (r.event_count = 0 AND NOT EXISTS (
             SELECT 1 FROM receipt_preservation_membership m
             WHERE m.idempotency_key=r.idempotency_key
           ))
        """
      )
    else { return false }
    let expectedBindingCount = request.events.reduce(0) { $0 + $1.sourceBindings.count }
    let expectedSidecarCount = request.events.reduce(0) {
      $0 + (plan.sidecarsByEvent[$1.eventID] ?? []).count
    }
    let expectedPreservationCount =
      plan.receiptOwnedAnchors.count + plan.receiptOwnedPayloads.count
    guard
      try countRows(
        database, sql: "SELECT count(*) FROM receipt_event WHERE idempotency_key=?",
        values: [.text(receipt)]) == request.events.count,
      try countRows(
        database, sql: "SELECT count(*) FROM receipt_binding WHERE idempotency_key=?",
        values: [.text(receipt)]) == expectedBindingCount,
      try countRows(
        database, sql: "SELECT count(*) FROM receipt_sidecar WHERE idempotency_key=?",
        values: [.text(receipt)]) == expectedSidecarCount,
      try countRows(
        database,
        sql: "SELECT count(*) FROM receipt_preservation_membership WHERE idempotency_key=?",
        values: [.text(receipt)]) == expectedPreservationCount,
      try readReceiptOwnedPreservation(database, receipt: receipt)
        == CanonicalReceiptOwnedPreservation(
          anchors: plan.receiptOwnedAnchors, payloads: plan.receiptOwnedPayloads)
    else {
      return false
    }
    guard try transferPairsMatch(request, database: database) else { return false }
    for event in request.events {
      guard
        try countRows(
          database,
          sql: "SELECT count(*) FROM receipt_event WHERE idempotency_key=? AND event_id=?",
          values: [.text(receipt), .text(event.eventID)]) == 1,
        try eventMatches(event, database: database),
        scalarInt(
          database,
          "SELECT count(*) FROM event_source_binding WHERE event_id='\(event.eventID)'"
        ) == event.sourceBindings.count
      else { return false }
      for binding in event.sourceBindings {
        guard
          try countRows(
            database,
            sql:
              "SELECT count(*) FROM receipt_binding WHERE idempotency_key=? AND event_id=? AND semantic=? AND provenance_id=?",
            values: [
              .text(receipt), .text(event.eventID), .text(binding.semantic.rawValue),
              .text(binding.provenance.deterministicID),
            ]) == 1,
          try bindingMatches(binding, eventID: event.eventID, database: database),
          try provenanceMatches(binding.provenance, database: database)
        else { return false }
      }
      let expectedSidecars = (plan.sidecarsByEvent[event.eventID] ?? []).sorted {
        $0.sidecarID < $1.sidecarID
      }
      let persistedSidecars = try readSidecars(database, eventID: event.eventID)
      guard persistedSidecars == expectedSidecars else { return false }
      for sidecar in expectedSidecars {
        guard
          try countRows(
            database,
            sql:
              "SELECT count(*) FROM receipt_sidecar WHERE idempotency_key=? AND sidecar_id=? AND event_id=? AND provenance_id=?",
            values: [
              .text(receipt), .text(sidecar.sidecarID), .text(event.eventID),
              .text(sidecar.provenance.deterministicID),
            ]) == 1,
          try provenanceMatches(sidecar.provenance, database: database)
        else { return false }
      }
    }
    guard
      queryHasNoRows(
        database,
        "SELECT event_id FROM economic_event EXCEPT SELECT event_id FROM receipt_event WHERE event_id IS NOT NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT event_id, semantic, provenance_id FROM event_source_binding EXCEPT SELECT event_id, semantic, provenance_id FROM receipt_binding WHERE event_id IS NOT NULL AND semantic IS NOT NULL AND provenance_id IS NOT NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT sidecar_id, event_id, provenance_id FROM sidecar_reference EXCEPT SELECT sidecar_id, event_id, provenance_id FROM receipt_sidecar WHERE sidecar_id IS NOT NULL AND event_id IS NOT NULL AND provenance_id IS NOT NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT anchor_id, source_subject_id FROM receipt_preservation_anchor EXCEPT SELECT anchor_id, source_subject_id FROM receipt_preservation_membership WHERE payload_id IS NULL AND anchor_id IS NOT NULL AND source_subject_id IS NOT NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT payload_id, source_subject_id FROM receipt_preservation_payload EXCEPT SELECT payload_id, source_subject_id FROM receipt_preservation_membership WHERE payload_id IS NOT NULL AND source_subject_id IS NOT NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT provenance_id FROM provenance_reference EXCEPT SELECT provenance_id FROM event_source_binding WHERE provenance_id IS NOT NULL EXCEPT SELECT provenance_id FROM sidecar_reference WHERE provenance_id IS NOT NULL EXCEPT SELECT provenance_id FROM receipt_preservation_payload WHERE provenance_id IS NOT NULL"
      )
    else { return false }
    // Checksum computation is deliberately included in retry validation: any malformed
    // canonical value is rejected rather than being hidden behind the receipt fast path.
    return !(try checksum(database)).isEmpty
  }

  /// The persisted pairs that touch this receipt's events are exactly the requested pairs.
  private func transferPairsMatch(_ request: CanonicalCommitRequest, database: OpaquePointer)
    throws -> Bool
  {
    let receipt = request.expectedManifest.stagingID
    guard CanonicalIdentifier.isValid(receipt) else { return false }
    var persisted: [[String]] = []
    try readRows(
      database,
      sql: """
        SELECT t.transfer_id, t.debit_event_id, t.credit_event_id FROM economic_event_transfer t
        WHERE EXISTS (SELECT 1 FROM receipt_event r WHERE r.idempotency_key='\(receipt)'
          AND (r.event_id=t.debit_event_id OR r.event_id=t.credit_event_id))
        ORDER BY t.transfer_id
        """
    ) { statement in
      persisted.append([
        columnText(statement, 0) ?? "", columnText(statement, 1) ?? "",
        columnText(statement, 2) ?? "",
      ])
    }
    let expected = request.transferPairs.sorted { $0.transferID < $1.transferID }.map {
      [$0.transferID, $0.debitEventID, $0.creditEventID]
    }
    return persisted == expected
  }

  private func eventMatches(_ event: CanonicalEconomicEvent, database: OpaquePointer) throws -> Bool
  {
    var statement: OpaquePointer?
    let sql = """
      SELECT account_id, event_kind, amount_literal, currency_unit, instant_milliseconds,
        local_year, local_month, local_day, local_hour, local_minute, local_second,
        local_millisecond, timezone_kind, timezone_value, temporal_precision,
        resolved_offset_seconds, source_record_id, provenance_id
      FROM economic_event WHERE event_id=?
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(event.eventID), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    let zoneKind = event.occurredAt.timeZone.ianaIdentifier == nil ? "fixed" : "iana"
    let zoneValue =
      event.occurredAt.timeZone.ianaIdentifier
      ?? String(event.occurredAt.timeZone.fixedOffsetSeconds ?? Int.min)
    let date = event.occurredAt.localDateTime.date
    return columnText(statement, 0) == event.accountID
      && columnText(statement, 1) == event.kind.rawValue
      && columnText(statement, 2) == event.amount.amount.rawLiteral
      && columnText(statement, 3) == event.amount.unitCode
      && sqlite3_column_int64(statement, 4) == event.occurredAt.instant.epochMilliseconds
      && Int(sqlite3_column_int64(statement, 5)) == date.year
      && Int(sqlite3_column_int64(statement, 6)) == date.month
      && Int(sqlite3_column_int64(statement, 7)) == date.day
      && Int(sqlite3_column_int64(statement, 8)) == event.occurredAt.localDateTime.hour
      && Int(sqlite3_column_int64(statement, 9)) == event.occurredAt.localDateTime.minute
      && Int(sqlite3_column_int64(statement, 10)) == event.occurredAt.localDateTime.second
      && Int(sqlite3_column_int64(statement, 11)) == event.occurredAt.localDateTime.millisecond
      && columnText(statement, 12) == zoneKind && columnText(statement, 13) == zoneValue
      && columnText(statement, 14) == event.occurredAt.precision.rawValue
      && Int(sqlite3_column_int64(statement, 15)) == event.occurredAt.resolvedOffsetSeconds
      && columnText(statement, 16) == event.sourceRecordID
      && columnText(statement, 17) == event.amountProvenance.deterministicID
  }

  func sourceIdentityAlreadyBound(
    _ event: CanonicalEconomicEvent, plan: TrustedCommitPlan, database: OpaquePointer
  ) throws -> Bool {
    // Stable source uid detection belongs at this boundary. An entry keeps its uid when the
    // person moves from one kind of phone to another, so the other phone's rows count too.
    if let sidecars = plan.sidecarsByEvent[event.eventID],
      let uid = sidecars.first(where: { sidecar in
        let locator = sidecar.provenance.locator
        guard MoneyManagerV19Vocabulary.transactionTables.contains(locator.table),
          let sourceColumn = locator.columnName,
          MoneyManagerV19Vocabulary.column(
            sourceColumn, table: locator.table, profileID: sidecar.provenance.profileID
          ).caseInsensitiveCompare("uid") == .orderedSame
        else { return false }
        return sidecar.storageClass == .text
      })
    {
      let sql = """
        SELECT count(*)
        FROM sidecar_reference s
        JOIN provenance_reference p ON p.provenance_id=s.provenance_id
        WHERE p.adapter_version=:adapter
          AND ((p.source_table='INOUTCOME' AND lower(p.source_column_name)='uid')
            OR (p.source_table='ZINOUTCOME' AND p.source_column_name='ZUID'))
          AND s.storage_class='text' AND s.payload=:payload
        """
      return try countRows(
        database, sql: sql,
        values: [
          .text(event.amountProvenance.adapterVersion), .blob(uid.payload),
        ]) > 0
    }
    let locator = event.amountProvenance.locator
    let sql = """
      SELECT count(*) FROM economic_event e
      JOIN provenance_reference p ON p.provenance_id=e.provenance_id
      WHERE p.profile_id=? AND p.adapter_version=? AND p.source_table=?
        AND p.source_record_key=? AND e.account_id=? AND e.event_kind=?
        AND e.amount_literal=? AND e.currency_unit=?
      """
    let count = try countRows(
      database, sql: sql,
      values: [
        .text(event.amountProvenance.profileID), .text(event.amountProvenance.adapterVersion),
        .text(locator.table), .text(locator.recordKey), .text(event.accountID),
        .text(event.kind.rawValue), .text(event.amount.amount.rawLiteral),
        .text(event.amount.unitCode),
      ])
    return count > 0
  }

  private func bindingMatches(
    _ binding: CanonicalEventSourceBinding, eventID: String, database: OpaquePointer
  ) throws -> Bool {
    var statement: OpaquePointer?
    let sql = """
      SELECT declared_type, storage_class FROM event_source_binding
      WHERE event_id=? AND semantic=? AND provenance_id=?
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement,
      bind(.text(eventID), to: statement, at: 1),
      bind(.text(binding.semantic.rawValue), to: statement, at: 2),
      bind(.text(binding.provenance.deterministicID), to: statement, at: 3)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    return columnOptionalText(statement, 0) == binding.declaredType
      && columnText(statement, 1) == binding.storageClass.rawValue
  }

  func provenanceMatches(_ value: FieldProvenance, database: OpaquePointer) throws -> Bool {
    var statement: OpaquePointer?
    let sql =
      "SELECT artifact_sha256, profile_id, adapter_version, container_member, source_table, source_record_key, source_column_ordinal, source_column_name FROM provenance_reference WHERE provenance_id=?"
    let cached = CommitStatementCache.statement(database, sql)
    if cached == nil {
      guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
        throw CanonicalCommitError.canonicalReadFailed
      }
    } else {
      statement = cached
    }
    guard let statement, bind(.text(value.deterministicID), to: statement, at: 1) else {
      if cached == nil { sqlite3_finalize(statement) }
      throw CanonicalCommitError.canonicalReadFailed
    }
    defer {
      if cached == nil {
        sqlite3_finalize(statement)
      } else {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
      }
    }
    guard sqlite3_step(statement) == SQLITE_ROW else { return false }
    return columnText(statement, 0) == value.artifactSHA256
      && columnText(statement, 1) == value.profileID
      && columnText(statement, 2) == value.adapterVersion
      && columnOptionalText(statement, 3) == value.locator.containerMember
      && columnText(statement, 4) == value.locator.table
      && columnText(statement, 5) == value.locator.recordKey
      && columnOptionalInt(statement, 6) == value.locator.columnOrdinal
      && columnOptionalText(statement, 7) == value.locator.columnName
  }

  func readSidecars(
    _ database: OpaquePointer, eventID: String
  ) throws -> [CanonicalPersistedSidecar] {
    var statement: OpaquePointer?
    let sql = """
      SELECT s.sidecar_id, s.provenance_id, s.format_version, s.declared_type, s.storage_class,
             length(s.payload), s.payload,
             p.artifact_sha256, p.profile_id, p.adapter_version, p.container_member,
             p.source_table, p.source_record_key, p.source_column_ordinal, p.source_column_name
      FROM sidecar_reference s
      JOIN provenance_reference p ON p.provenance_id=s.provenance_id
      WHERE s.event_id=? ORDER BY s.sidecar_id
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(eventID), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    var values: [CanonicalPersistedSidecar] = []
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return values }
      guard result == SQLITE_ROW, let sidecarID = columnText(statement, 0),
        let provenanceID = columnText(statement, 1),
        sqlite3_column_type(statement, 2) == SQLITE_INTEGER,
        let storageLiteral = columnText(statement, 4),
        let storageClass = CanonicalFieldStorageClass(rawValue: storageLiteral),
        sqlite3_column_type(statement, 5) == SQLITE_INTEGER,
        sqlite3_column_int64(statement, 5) >= 0,
        sqlite3_column_int64(statement, 5)
          <= Int64(CanonicalCommitDigest.maximumSidecarBytes),
        let payload = columnBlob(statement, 6), let artifactSHA256 = columnText(statement, 7),
        let profileID = columnText(statement, 8), let adapterVersion = columnText(statement, 9),
        let sourceTable = columnText(statement, 11), let recordKey = columnText(statement, 12)
      else { throw CanonicalCommitError.canonicalReadFailed }
      let provenance = FieldProvenance(
        artifactSHA256: artifactSHA256, profileID: profileID, adapterVersion: adapterVersion,
        locator: SourceLocator(
          containerMember: columnOptionalText(statement, 10), table: sourceTable,
          recordKey: recordKey, columnOrdinal: columnOptionalInt(statement, 13),
          columnName: columnOptionalText(statement, 14)), deterministicID: provenanceID)
      do {
        values.append(
          try CanonicalPersistedSidecar(
            sidecarID: sidecarID, eventID: eventID,
            formatVersion: Int(sqlite3_column_int64(statement, 2)),
            declaredType: columnOptionalText(statement, 3), storageClass: storageClass,
            payload: payload, provenance: provenance,
            maximumBytes: CanonicalCommitDigest.maximumSidecarBytes))
      } catch { throw CanonicalCommitError.canonicalReadFailed }
    }
  }

  func readReceiptOwnedPreservation(
    _ database: OpaquePointer, receipt: String
  ) throws -> CanonicalReceiptOwnedPreservation {
    var anchors: [CanonicalReceiptOwnedAnchor] = []
    var anchorStatement: OpaquePointer?
    let anchorSQL = """
      SELECT a.anchor_id, a.idempotency_key, a.source_subject_id, a.subject_kind,
             m.subject_kind, m.anchor_subject_kind, a.artifact_sha256, a.profile_id, a.adapter_version,
             a.container_member, a.source_table, a.source_record_key
      FROM receipt_preservation_membership m
      JOIN receipt_preservation_anchor a ON a.idempotency_key=m.idempotency_key
        AND a.anchor_id=m.anchor_id
      WHERE m.idempotency_key=? AND m.subject_kind IN ('table', 'record')
      ORDER BY a.anchor_id
      """
    guard sqlite3_prepare_v2(database, anchorSQL, -1, &anchorStatement, nil) == SQLITE_OK,
      let anchorStatement, bind(.text(receipt), to: anchorStatement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(anchorStatement) }
    while true {
      let result = sqlite3_step(anchorStatement)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW, let anchorID = columnText(anchorStatement, 0),
        columnText(anchorStatement, 1) == receipt,
        let subjectID = columnText(anchorStatement, 2),
        let kindLiteral = columnText(anchorStatement, 3),
        let kind = CanonicalPreservationSubjectKind(rawValue: kindLiteral),
        columnText(anchorStatement, 4) == kindLiteral,
        columnText(anchorStatement, 5) == kindLiteral,
        let artifact = columnText(anchorStatement, 6),
        let profile = columnText(anchorStatement, 7),
        let adapter = columnText(anchorStatement, 8),
        let table = columnText(anchorStatement, 10),
        subjectID
          == (kind == .table
            ? StableStagingID.table(stagingID: receipt, table: table)
            : StableStagingID.record(
              stagingID: receipt, table: table,
              recordKey: columnOptionalText(anchorStatement, 11) ?? ""))
      else { throw CanonicalCommitError.canonicalReadFailed }
      do {
        anchors.append(
          try CanonicalReceiptOwnedAnchor(
            anchorID: anchorID, receiptID: receipt,
            sourceSubjectID: subjectID, subjectKind: kind,
            artifactSHA256: artifact, profileID: profile, adapterVersion: adapter,
            containerMember: columnOptionalText(anchorStatement, 9), sourceTable: table,
            sourceRecordKey: columnOptionalText(anchorStatement, 11)))
      } catch { throw CanonicalCommitError.canonicalReadFailed }
    }

    var payloads: [CanonicalReceiptOwnedPayload] = []
    var payloadStatement: OpaquePointer?
    let payloadSQL = """
      SELECT x.payload_id, x.idempotency_key, x.anchor_id, x.source_subject_id, x.provenance_id,
             x.format_version, x.declared_type, x.storage_class, length(x.payload), x.payload,
             m.subject_kind, m.anchor_subject_kind,
             p.artifact_sha256, p.profile_id, p.adapter_version, p.container_member,
             p.source_table, p.source_record_key, p.source_column_ordinal, p.source_column_name
      FROM receipt_preservation_membership m
      JOIN receipt_preservation_payload x ON x.idempotency_key=m.idempotency_key
        AND x.payload_id=m.payload_id
      JOIN provenance_reference p ON p.provenance_id=x.provenance_id
      WHERE m.idempotency_key=? AND m.subject_kind='field'
      ORDER BY x.payload_id
      """
    guard sqlite3_prepare_v2(database, payloadSQL, -1, &payloadStatement, nil) == SQLITE_OK,
      let payloadStatement, bind(.text(receipt), to: payloadStatement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(payloadStatement) }
    while true {
      let result = sqlite3_step(payloadStatement)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW, let payloadID = columnText(payloadStatement, 0),
        columnText(payloadStatement, 1) == receipt,
        let anchorID = columnText(payloadStatement, 2),
        let subjectID = columnText(payloadStatement, 3),
        let provenanceID = columnText(payloadStatement, 4),
        sqlite3_column_type(payloadStatement, 5) == SQLITE_INTEGER,
        let storageLiteral = columnText(payloadStatement, 7),
        let storageClass = CanonicalFieldStorageClass(rawValue: storageLiteral),
        sqlite3_column_type(payloadStatement, 8) == SQLITE_INTEGER,
        sqlite3_column_int64(payloadStatement, 8) >= 0,
        sqlite3_column_int64(payloadStatement, 8)
          <= Int64(CanonicalCommitDigest.maximumSidecarBytes),
        let payload = columnBlob(payloadStatement, 9),
        columnText(payloadStatement, 10) == "field",
        columnText(payloadStatement, 11) == CanonicalPreservationSubjectKind.record.rawValue,
        let artifact = columnText(payloadStatement, 12),
        let profile = columnText(payloadStatement, 13),
        let adapter = columnText(payloadStatement, 14),
        let table = columnText(payloadStatement, 16),
        let recordKey = columnText(payloadStatement, 17)
      else { throw CanonicalCommitError.canonicalReadFailed }
      let locator = SourceLocator(
        containerMember: columnOptionalText(payloadStatement, 15), table: table,
        recordKey: recordKey, columnOrdinal: columnOptionalInt(payloadStatement, 18),
        columnName: columnOptionalText(payloadStatement, 19))
      guard subjectID == StableStagingID.field(stagingID: receipt, locator: locator) else {
        throw CanonicalCommitError.canonicalReadFailed
      }
      let provenance = FieldProvenance(
        artifactSHA256: artifact, profileID: profile, adapterVersion: adapter,
        locator: locator, deterministicID: provenanceID)
      do {
        payloads.append(
          try CanonicalReceiptOwnedPayload(
            payloadID: payloadID, receiptID: receipt,
            anchorID: anchorID, sourceSubjectID: subjectID,
            formatVersion: Int(sqlite3_column_int64(payloadStatement, 5)),
            declaredType: columnOptionalText(payloadStatement, 6), storageClass: storageClass,
            payload: payload, provenance: provenance,
            maximumBytes: CanonicalCommitDigest.maximumSidecarBytes))
      } catch { throw CanonicalCommitError.canonicalReadFailed }
    }
    return CanonicalReceiptOwnedPreservation(anchors: anchors, payloads: payloads)
  }
}
