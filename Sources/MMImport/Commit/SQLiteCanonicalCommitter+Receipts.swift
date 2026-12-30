import CSQLite
import CryptoKit
import Darwin
import Foundation
import LedgerCore
import LedgerStore

/// The ledger's checksum and its import receipts.
extension SQLiteCanonicalCommitter {
  func checksum(_ database: OpaquePointer) throws -> String {
    do {
      return try LedgerStore.canonicalChecksum(database)
    } catch {
      throw CanonicalCommitError.canonicalReadFailed
    }
  }

  func readReceipt(_ database: OpaquePointer, idempotencyKey: String) throws -> Receipt? {
    var statement: OpaquePointer?
    let sql =
      "SELECT staging_digest, artifact_sha256, profile_id, adapter_version, reconciliation_hash, event_set_hash, event_count FROM import_receipt WHERE idempotency_key=?"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(idempotencyKey), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW,
      let stagingDigest = columnText(statement, 0),
      let artifactSHA256 = columnText(statement, 1),
      let profileID = columnText(statement, 2),
      let adapterVersion = columnText(statement, 3),
      let reconciliationHash = columnText(statement, 4),
      let eventSetHash = columnText(statement, 5)
    else { throw CanonicalCommitError.canonicalReadFailed }
    return Receipt(
      stagingDigest: stagingDigest, artifactSHA256: artifactSHA256, profileID: profileID,
      adapterVersion: adapterVersion, integrityHash: reconciliationHash,
      eventSetHash: eventSetHash, eventCount: Int(sqlite3_column_int64(statement, 6)))
  }

  func existingCanonicalStateIsHealthy(_ database: OpaquePointer, trustKey: Data? = nil)
    throws -> Bool
  {
    guard
      queryHasNoRows(
        database,
        "SELECT 1 FROM economic_event WHERE length(event_id)<>64 OR event_id GLOB '*[^0-9a-f]*' OR length(account_id)<>64 OR account_id GLOB '*[^0-9a-f]*' OR length(source_record_id)<>64 OR source_record_id GLOB '*[^0-9a-f]*' OR length(provenance_id)<>64 OR provenance_id GLOB '*[^0-9a-f]*'"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM economic_event WHERE amount_literal IS NULL OR amount_literal='' OR amount_literal GLOB '*[^0-9.+-]*' OR amount_literal NOT GLOB '*[0-9]*' OR currency_unit IS NULL OR length(currency_unit)<1 OR length(currency_unit)>32 OR currency_unit GLOB '*[^A-Za-z0-9_-]*' OR event_kind NOT IN ('income','expense','transfer_debit','transfer_credit','adjustment','adjustment_debit')"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM economic_event_transfer t LEFT JOIN economic_event d ON d.event_id=t.debit_event_id LEFT JOIN economic_event c ON c.event_id=t.credit_event_id WHERE length(t.transfer_id)<>64 OR t.transfer_id GLOB '*[^0-9a-f]*' OR d.event_kind IS NOT 'transfer_debit' OR c.event_kind IS NOT 'transfer_credit' OR d.account_id=c.account_id"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM economic_event e WHERE e.event_kind IN ('transfer_debit','transfer_credit') AND NOT EXISTS (SELECT 1 FROM economic_event_transfer t WHERE t.debit_event_id=e.event_id OR t.credit_event_id=e.event_id)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM import_receipt WHERE length(idempotency_key)<>64 OR idempotency_key GLOB '*[^0-9a-f]*' OR length(staging_digest)<>64 OR staging_digest GLOB '*[^0-9a-f]*' OR length(artifact_sha256)<>64 OR artifact_sha256 GLOB '*[^0-9a-f]*' OR length(reconciliation_hash)<>64 OR reconciliation_hash GLOB '*[^0-9a-f]*' OR length(event_set_hash)<>64 OR event_set_hash GLOB '*[^0-9a-f]*' OR event_count<0"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM import_receipt r WHERE r.event_count <> (SELECT count(*) FROM receipt_event e WHERE e.idempotency_key=r.idempotency_key)"
      ),
      // Coverage checks are set differences (EXCEPT), not correlated NOT EXISTS: the receipt
      // tables are keyed by idempotency_key first, so a per-row lookup scanned the whole table
      // and a real-size backup took minutes per check. Right-hand NULLs are filtered so the
      // answer matches NOT EXISTS exactly.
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
        "SELECT 1 FROM receipt_binding r WHERE NOT EXISTS (SELECT 1 FROM receipt_event e WHERE e.idempotency_key=r.idempotency_key AND e.event_id=r.event_id)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_sidecar r WHERE NOT EXISTS (SELECT 1 FROM receipt_event e WHERE e.idempotency_key=r.idempotency_key AND e.event_id=r.event_id)"
      ),
      queryHasNoRows(
        database,
        "SELECT event_id FROM receipt_event GROUP BY event_id HAVING count(*) <> 1"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM import_receipt r WHERE r.event_count=0 AND NOT EXISTS (SELECT 1 FROM receipt_preservation_membership m WHERE m.idempotency_key=r.idempotency_key)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_anchor WHERE length(anchor_id)<>64 OR anchor_id GLOB '*[^0-9a-f]*' OR length(source_subject_id)<>64 OR source_subject_id GLOB '*[^0-9a-f]*' OR length(artifact_sha256)<>64 OR artifact_sha256 GLOB '*[^0-9a-f]*'"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_payload WHERE length(payload_id)<>64 OR payload_id GLOB '*[^0-9a-f]*' OR length(anchor_id)<>64 OR anchor_id GLOB '*[^0-9a-f]*' OR length(source_subject_id)<>64 OR source_subject_id GLOB '*[^0-9a-f]*' OR length(provenance_id)<>64 OR provenance_id GLOB '*[^0-9a-f]*'"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM sidecar_reference WHERE provenance_id<>sidecar_id OR format_version<>1 OR storage_class NOT IN ('null','integer','real','blob','text') OR length(coalesce(declared_type,''))>1024 OR length(payload)>\(CanonicalCommitDigest.maximumSidecarBytes) OR (storage_class='null' AND length(payload)<>0) OR (storage_class IN ('integer','real') AND length(payload)<>8)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_payload WHERE provenance_id<>source_subject_id OR format_version<>1 OR storage_class NOT IN ('null','integer','real','blob','text') OR length(coalesce(declared_type,''))>1024 OR length(payload)>\(CanonicalCommitDigest.maximumSidecarBytes) OR (storage_class='null' AND length(payload)<>0) OR (storage_class IN ('integer','real') AND length(payload)<>8)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 WHERE (SELECT coalesce(sum(length(payload)),0) FROM sidecar_reference) + (SELECT coalesce(sum(length(payload)),0) FROM receipt_preservation_payload) > \(CanonicalCommitDigest.maximumTotalSidecarBytes)"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_membership m LEFT JOIN receipt_preservation_anchor a ON a.idempotency_key=m.idempotency_key AND a.anchor_id=m.anchor_id AND a.source_subject_id=m.anchor_subject_id AND a.subject_kind=m.anchor_subject_kind LEFT JOIN receipt_preservation_payload x ON x.idempotency_key=m.idempotency_key AND x.anchor_id=m.anchor_id AND x.payload_id=m.payload_id AND x.source_subject_id=m.source_subject_id WHERE a.anchor_id IS NULL OR m.subject_kind NOT IN ('table','record','field') OR (m.subject_kind IN ('table','record') AND (m.payload_id IS NOT NULL OR m.source_subject_id<>m.anchor_subject_id OR m.subject_kind<>m.anchor_subject_kind)) OR (m.subject_kind='field' AND (m.payload_id IS NULL OR x.payload_id IS NULL OR m.source_subject_id=m.anchor_subject_id OR m.anchor_subject_kind<>'record'))"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_anchor a LEFT JOIN import_receipt r ON r.idempotency_key=a.idempotency_key WHERE r.idempotency_key IS NULL OR a.artifact_sha256<>r.artifact_sha256 OR a.profile_id<>r.profile_id OR a.adapter_version<>r.adapter_version"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_payload x LEFT JOIN receipt_preservation_anchor a ON a.idempotency_key=x.idempotency_key AND a.anchor_id=x.anchor_id WHERE a.anchor_id IS NULL"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_preservation_payload x JOIN receipt_preservation_anchor a ON a.idempotency_key=x.idempotency_key AND a.anchor_id=x.anchor_id JOIN provenance_reference p ON p.provenance_id=x.provenance_id WHERE x.provenance_id<>x.source_subject_id OR a.subject_kind<>'record' OR p.artifact_sha256<>a.artifact_sha256 OR p.profile_id<>a.profile_id OR p.adapter_version<>a.adapter_version OR p.source_table<>a.source_table OR p.source_record_key<>a.source_record_key"
      ),
      queryHasNoRows(
        database,
        "SELECT 1 FROM receipt_sidecar r JOIN import_receipt i ON i.idempotency_key=r.idempotency_key JOIN sidecar_reference s ON s.sidecar_id=r.sidecar_id AND s.event_id=r.event_id AND s.provenance_id=r.provenance_id JOIN provenance_reference p ON p.provenance_id=s.provenance_id WHERE s.provenance_id<>s.sidecar_id OR p.artifact_sha256<>i.artifact_sha256 OR p.profile_id<>i.profile_id OR p.adapter_version<>i.adapter_version"
      ),
      queryHasNoRows(
        database,
        "SELECT a.anchor_id FROM receipt_preservation_anchor a LEFT JOIN receipt_preservation_membership m ON m.idempotency_key=a.idempotency_key AND m.anchor_id=a.anchor_id AND m.source_subject_id=a.source_subject_id AND m.payload_id IS NULL GROUP BY a.anchor_id HAVING count(m.idempotency_key)<>1"
      ),
      queryHasNoRows(
        database,
        "SELECT x.payload_id FROM receipt_preservation_payload x LEFT JOIN receipt_preservation_membership m ON m.idempotency_key=x.idempotency_key AND m.payload_id=x.payload_id AND m.source_subject_id=x.source_subject_id GROUP BY x.payload_id HAVING count(m.idempotency_key)<>1"
      ),
      queryHasNoRows(
        database,
        "SELECT provenance_id FROM provenance_reference EXCEPT SELECT provenance_id FROM event_source_binding WHERE provenance_id IS NOT NULL EXCEPT SELECT provenance_id FROM sidecar_reference WHERE provenance_id IS NOT NULL EXCEPT SELECT provenance_id FROM receipt_preservation_payload WHERE provenance_id IS NOT NULL"
      ),
      // CanonicalLedgerHealth owns persisted digest recomputation. Retain this importer-only
      // semantic replay until those typed receipt models are shared without a dependency cycle.
      try allReceiptsAreHealthy(database),
      try canonicalEventsAreHealthy(database),
      CanonicalLedgerHealth.isHealthy(database, trustKey: trustKey)
    else { return false }
    return true
  }

  private func allReceiptsAreHealthy(_ database: OpaquePointer) throws -> Bool {
    do {
      return try allReceiptsAreHealthyUnchecked(database)
    } catch CanonicalCommitError.canonicalReadFailed {
      return false
    }
  }

  private func allReceiptsAreHealthyUnchecked(_ database: OpaquePointer) throws -> Bool {
    var statement: OpaquePointer?
    let sql =
      "SELECT idempotency_key, event_set_hash, reconciliation_hash, event_count FROM import_receipt ORDER BY idempotency_key"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return true }
      guard result == SQLITE_ROW,
        let receipt = columnText(statement, 0), CanonicalIdentifier.isValid(receipt),
        let storedHash = columnText(statement, 1), CanonicalIdentifier.isValid(storedHash),
        let storedIntegrityHash = columnText(statement, 2),
        CanonicalIdentifier.isValid(storedIntegrityHash),
        sqlite3_column_type(statement, 3) == SQLITE_INTEGER,
        sqlite3_column_int64(statement, 3) >= 0,
        try countRows(
          database, sql: "SELECT count(*) FROM receipt_event WHERE idempotency_key=?",
          values: [.text(receipt)]) == Int(sqlite3_column_int64(statement, 3)),
        try
          (sqlite3_column_int64(statement, 3) > 0
          || countRows(
            database,
            sql: "SELECT count(*) FROM receipt_preservation_membership WHERE idempotency_key=?",
            values: [.text(receipt)]) > 0),
        try canonicalEventSetHash(database, receipt: receipt) == storedHash,
        try canonicalReceiptIntegrityHash(database, receipt: receipt) == storedIntegrityHash
      else { return false }
    }
  }

  func canonicalReceiptIntegrityHash(
    _ database: OpaquePointer, receipt: String
  ) throws -> String {
    var statement: OpaquePointer?
    let sql = """
      SELECT idempotency_key, staging_digest, artifact_sha256, profile_id,
             adapter_version, event_set_hash, event_count, schema_version
      FROM import_receipt WHERE idempotency_key=?
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(receipt), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
      let idempotencyKey = columnText(statement, 0),
      let stagingDigest = columnText(statement, 1),
      let artifactSHA256 = columnText(statement, 2),
      let profileID = columnText(statement, 3),
      let adapterVersion = columnText(statement, 4),
      let eventSetHash = columnText(statement, 5),
      sqlite3_column_type(statement, 6) == SQLITE_INTEGER,
      sqlite3_column_type(statement, 7) == SQLITE_INTEGER
    else { throw CanonicalCommitError.canonicalReadFailed }
    let eventCount = String(sqlite3_column_int64(statement, 6))
    let schemaVersion = String(sqlite3_column_int64(statement, 7))
    let canonicalEvents = try canonicalEventSetHash(database, receipt: receipt)
    let canonicalPreservation = try canonicalPreservationSetHash(database, receipt: receipt)
    let envelope = [
      idempotencyKey, stagingDigest, artifactSHA256, profileID, adapterVersion, eventSetHash,
      eventCount, schemaVersion,
    ]
    guard MoneyManagerV19Vocabulary.admittedProfileIDs.contains(profileID) else {
      return MoneyManagerV19Vocabulary.receiptIntegrityHash(
        envelope: envelope, eventSetHash: canonicalEvents, preservationHash: canonicalPreservation,
        generation: .legacy)
    }
    let generation = try persistedV19ReceiptGeneration(database, receipt: receipt)
    return MoneyManagerV19Vocabulary.receiptIntegrityHash(
      envelope: envelope, eventSetHash: canonicalEvents, preservationHash: canonicalPreservation,
      generation: generation)
  }

  private func persistedV19ReceiptGeneration(
    _ database: OpaquePointer, receipt: String
  ) throws -> MoneyManagerV19Vocabulary.ReceiptGeneration {
    // Ledgers older than v12 have no transfer table and no paired legs.
    let transactionOfEvent =
      scalarText(
        database,
        "SELECT name FROM sqlite_master WHERE type='table' AND name='economic_event_transfer'"
      ) == nil
      ? "r.event_id"
      : "COALESCE((SELECT t.transfer_id FROM economic_event_transfer t WHERE t.debit_event_id=r.event_id OR t.credit_event_id=r.event_id), r.event_id)"
    let current =
      scalarText(
        database,
        "SELECT 1 FROM ledger_transaction_source_literal l JOIN ledger_transaction_revision v ON v.revision_id=l.revision_id JOIN receipt_event r ON v.transaction_id=\(transactionOfEvent) WHERE r.idempotency_key='\(receipt)' AND l.field IN ('\(MoneyManagerV19Vocabulary.receiptGenerationField)', '\(MoneyManagerV19Vocabulary.receiptGenerationField).debit', '\(MoneyManagerV19Vocabulary.receiptGenerationField).credit') AND l.literal='\(MoneyManagerV19Vocabulary.currentReceiptGenerationLiteral)' LIMIT 1"
      ) != nil
    let legacy =
      scalarText(
        database,
        "SELECT 1 FROM ledger_transaction_source_literal l JOIN ledger_transaction_revision v ON v.revision_id=l.revision_id JOIN receipt_event r ON v.transaction_id=\(transactionOfEvent) WHERE r.idempotency_key='\(receipt)' AND l.field IN ('\(MoneyManagerV19Vocabulary.receiptGenerationField)', '\(MoneyManagerV19Vocabulary.receiptGenerationField).debit', '\(MoneyManagerV19Vocabulary.receiptGenerationField).credit') AND l.literal='\(MoneyManagerV19Vocabulary.legacyReceiptGenerationLiteral)' LIMIT 1"
      ) != nil
    guard !(current && legacy) else { throw CanonicalCommitError.canonicalReadFailed }
    return current || !legacy ? .current : .legacy
  }

  private func canonicalPreservationSetHash(
    _ database: OpaquePointer, receipt: String
  ) throws -> String {
    let preservation = try readReceiptOwnedPreservation(database, receipt: receipt)
    var components = ["ledger-atlas/receipt-owned-preservation-set/v4"]
    var membershipStatement: OpaquePointer?
    let membershipSQL = """
      SELECT idempotency_key, source_subject_id, subject_kind, anchor_id, anchor_subject_id,
             anchor_subject_kind, payload_id
      FROM receipt_preservation_membership
      WHERE idempotency_key=? ORDER BY source_subject_id
      """
    guard sqlite3_prepare_v2(database, membershipSQL, -1, &membershipStatement, nil) == SQLITE_OK,
      let membershipStatement, bind(.text(receipt), to: membershipStatement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(membershipStatement) }
    while true {
      let result = sqlite3_step(membershipStatement)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW, columnText(membershipStatement, 0) == receipt,
        let subject = columnText(membershipStatement, 1),
        let kind = columnText(membershipStatement, 2),
        let anchor = columnText(membershipStatement, 3),
        let anchorSubject = columnText(membershipStatement, 4),
        let anchorKind = columnText(membershipStatement, 5)
      else { throw CanonicalCommitError.canonicalReadFailed }
      components.append(contentsOf: [receipt, subject, kind, anchor, anchorSubject, anchorKind])
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(
          columnOptionalText(membershipStatement, 6)))
    }
    for anchor in preservation.anchors {
      components.append(contentsOf: [
        anchor.anchorID, anchor.receiptID, anchor.sourceSubjectID, anchor.subjectKind.rawValue,
        anchor.artifactSHA256, anchor.profileID, anchor.adapterVersion,
      ])
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(anchor.containerMember))
      components.append(anchor.sourceTable)
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(anchor.sourceRecordKey))
    }
    for payload in preservation.payloads {
      let locator = payload.provenance.locator
      let payloadHash = CanonicalReceiptDigest.hex(SHA256.hash(data: payload.payload))
      components.append(contentsOf: [
        payload.payloadID, payload.receiptID, payload.anchorID, payload.sourceSubjectID,
        String(payload.formatVersion),
      ])
      components.append(contentsOf: CanonicalCommitDigest.optionalComponents(payload.declaredType))
      components.append(contentsOf: [
        payload.storageClass.rawValue, payloadHash,
        payload.provenance.artifactSHA256, payload.provenance.profileID,
        payload.provenance.adapterVersion,
      ])
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(locator.containerMember))
      components.append(contentsOf: [locator.table, locator.recordKey])
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(
          locator.columnOrdinal.map(String.init)))
      components.append(contentsOf: CanonicalCommitDigest.optionalComponents(locator.columnName))
      components.append(payload.provenance.deterministicID)
    }
    return CanonicalCommitDigest.hash(components)
  }

  func canonicalEventSetHash(_ database: OpaquePointer, receipt: String) throws -> String {
    var components = [CanonicalCommitDigest.eventSetPrefix]
    var statement: OpaquePointer?
    let sql = """
      SELECT e.event_id, e.account_id, e.event_kind, e.amount_literal, e.currency_unit,
             e.instant_milliseconds, e.local_year, e.local_month, e.local_day,
             e.local_hour, e.local_minute, e.local_second, e.local_millisecond,
             e.timezone_kind, e.timezone_value, e.temporal_precision,
             e.resolved_offset_seconds, e.source_record_id, e.provenance_id
      FROM receipt_event r JOIN economic_event e ON e.event_id=r.event_id
      WHERE r.idempotency_key=? ORDER BY e.event_id
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(receipt), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    var eventCount = 0
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE {
        return CanonicalCommitDigest.hash(components)
      }
      guard result == SQLITE_ROW else { throw CanonicalCommitError.canonicalReadFailed }
      guard let eventID = columnText(statement, 0), let accountID = columnText(statement, 1),
        let kind = columnText(statement, 2), let amount = columnText(statement, 3),
        let currency = columnText(statement, 4), let zoneKind = columnText(statement, 13),
        let zoneValue = columnText(statement, 14), let precision = columnText(statement, 15),
        let sourceRecordID = columnText(statement, 17),
        let provenanceID = columnText(statement, 18)
      else { throw CanonicalCommitError.canonicalReadFailed }
      let dateAndTime = (5...12).map { String(sqlite3_column_int64(statement, Int32($0))) }
      components.append(
        contentsOf: [
          eventID, accountID, kind, amount, currency,
        ] + dateAndTime + [
          zoneKind, zoneValue, precision, String(sqlite3_column_int64(statement, 16)),
          sourceRecordID, provenanceID,
        ])
      try appendEventSetBindings(
        database, eventID: eventID, into: &components)
      try appendEventSetSidecars(
        database, eventID: eventID, into: &components)
      eventCount += 1
    }
  }

  private func appendEventSetBindings(
    _ database: OpaquePointer, eventID: String, into components: inout [String]
  ) throws {
    var statement: OpaquePointer?
    let sql =
      "SELECT semantic, provenance_id, declared_type, storage_class FROM event_source_binding WHERE event_id=? ORDER BY semantic"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(eventID), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return }
      guard result == SQLITE_ROW, let semantic = columnText(statement, 0),
        let provenance = columnText(statement, 1), let storage = columnText(statement, 3)
      else { throw CanonicalCommitError.canonicalReadFailed }
      components.append(contentsOf: [semantic, provenance])
      components.append(
        contentsOf: CanonicalCommitDigest.optionalComponents(columnOptionalText(statement, 2)))
      components.append(storage)
    }
  }

  private func appendEventSetSidecars(
    _ database: OpaquePointer, eventID: String, into components: inout [String]
  ) throws {
    var statement: OpaquePointer?
    let sql = """
      SELECT s.sidecar_id, s.provenance_id, s.format_version, s.declared_type,
             s.storage_class, s.payload, p.artifact_sha256, p.profile_id,
             p.adapter_version, p.container_member, p.source_table,
             p.source_record_key, p.source_column_ordinal, p.source_column_name
      FROM sidecar_reference s
      JOIN provenance_reference p ON p.provenance_id=s.provenance_id
      WHERE s.event_id=? ORDER BY s.sidecar_id
      """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
      let statement, bind(.text(eventID), to: statement, at: 1)
    else { throw CanonicalCommitError.canonicalReadFailed }
    defer { sqlite3_finalize(statement) }
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return }
      guard result == SQLITE_ROW, let sidecarID = columnText(statement, 0),
        let provenanceID = columnText(statement, 1),
        sqlite3_column_type(statement, 2) == SQLITE_INTEGER,
        let storageLiteral = columnText(statement, 4),
        let storageClass = CanonicalFieldStorageClass(rawValue: storageLiteral),
        let payload = columnBlob(statement, 5), let artifact = columnText(statement, 6),
        let profile = columnText(statement, 7), let adapter = columnText(statement, 8),
        let table = columnText(statement, 10), let recordKey = columnText(statement, 11)
      else { throw CanonicalCommitError.canonicalReadFailed }
      let provenance = FieldProvenance(
        artifactSHA256: artifact, profileID: profile, adapterVersion: adapter,
        locator: SourceLocator(
          containerMember: columnOptionalText(statement, 9), table: table,
          recordKey: recordKey, columnOrdinal: columnOptionalInt(statement, 12),
          columnName: columnOptionalText(statement, 13)), deterministicID: provenanceID)
      do {
        let sidecar = try CanonicalPersistedSidecar(
          sidecarID: sidecarID, eventID: eventID,
          formatVersion: Int(sqlite3_column_int64(statement, 2)),
          declaredType: columnOptionalText(statement, 3), storageClass: storageClass,
          payload: payload, provenance: provenance,
          maximumBytes: CanonicalCommitDigest.maximumSidecarBytes)
        components.append(contentsOf: CanonicalCommitDigest.sidecarComponents(sidecar))
      } catch { throw CanonicalCommitError.canonicalReadFailed }
    }
  }
}
