import CSQLite
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore

/// Writing the rows of an import.
extension SQLiteCanonicalCommitter {
  func insertMeta(_ database: OpaquePointer, key: String, value: String) throws {
    try run(
      database, sql: "INSERT INTO ledger_meta(key, value) VALUES(?, ?)",
      values: [.text(key), .text(value)])
  }

  func insertProvenance(_ value: FieldProvenance, into database: OpaquePointer) throws {
    try run(
      database,
      sql: """
        INSERT OR IGNORE INTO provenance_reference(
          provenance_id, artifact_sha256, profile_id, adapter_version, container_member,
          source_table, source_record_key, source_column_ordinal, source_column_name
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      values: [
        .text(value.deterministicID), .text(value.artifactSHA256), .text(value.profileID),
        .text(value.adapterVersion), .optionalText(value.locator.containerMember),
        .text(value.locator.table), .text(value.locator.recordKey),
        .optionalInt(value.locator.columnOrdinal), .optionalText(value.locator.columnName),
      ])
    guard try provenanceMatches(value, database: database) else {
      throw CanonicalCommitError.idempotencyConflict
    }
  }

  func insertEvent(_ event: CanonicalEconomicEvent, into database: OpaquePointer) throws {
    let zoneKind: String
    let zoneValue: String
    if let identifier = event.occurredAt.timeZone.ianaIdentifier {
      zoneKind = "iana"
      zoneValue = identifier
    } else if let offset = event.occurredAt.timeZone.fixedOffsetSeconds {
      zoneKind = "fixed"
      zoneValue = String(offset)
    } else {
      throw CanonicalCommitError.invalidRequest
    }
    try run(
      database,
      sql: """
        INSERT INTO economic_event(
          event_id, account_id, event_kind, amount_literal, currency_unit,
          instant_milliseconds, local_year, local_month, local_day, local_hour, local_minute,
          local_second, local_millisecond, timezone_kind, timezone_value,
          temporal_precision, resolved_offset_seconds, source_record_id, provenance_id
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      values: [
        .text(event.eventID), .text(event.accountID), .text(event.kind.rawValue),
        .text(event.amount.amount.rawLiteral), .text(event.amount.unitCode),
        .int64(event.occurredAt.instant.epochMilliseconds),
        .int(event.occurredAt.localDateTime.date.year),
        .int(event.occurredAt.localDateTime.date.month),
        .int(event.occurredAt.localDateTime.date.day), .int(event.occurredAt.localDateTime.hour),
        .int(event.occurredAt.localDateTime.minute), .int(event.occurredAt.localDateTime.second),
        .int(event.occurredAt.localDateTime.millisecond), .text(zoneKind), .text(zoneValue),
        .text(event.occurredAt.precision.rawValue), .int(event.occurredAt.resolvedOffsetSeconds),
        .text(event.sourceRecordID), .text(event.amountProvenance.deterministicID),
      ])
  }

  func insertSourceBinding(
    _ binding: CanonicalEventSourceBinding, eventID: String, into database: OpaquePointer
  ) throws {
    try run(
      database,
      sql:
        "INSERT INTO event_source_binding(event_id, semantic, provenance_id, declared_type, storage_class) VALUES(?, ?, ?, ?, ?)",
      values: [
        .text(eventID), .text(binding.semantic.rawValue),
        .text(binding.provenance.deterministicID), .optionalText(binding.declaredType),
        .text(binding.storageClass.rawValue),
      ])
  }

  func insertSidecar(
    _ sidecar: CanonicalPersistedSidecar, into database: OpaquePointer
  ) throws {
    try run(
      database,
      sql:
        "INSERT INTO sidecar_reference(sidecar_id, event_id, provenance_id, format_version, declared_type, storage_class, payload) VALUES(?, ?, ?, ?, ?, ?, ?)",
      values: [
        .text(sidecar.sidecarID), .text(sidecar.eventID),
        .text(sidecar.provenance.deterministicID), .int(sidecar.formatVersion),
        .optionalText(sidecar.declaredType), .text(sidecar.storageClass.rawValue),
        .blob(sidecar.payload),
      ])
  }

  func insertReceiptOwnedAnchor(
    _ anchor: CanonicalReceiptOwnedAnchor, into database: OpaquePointer
  ) throws {
    try run(
      database,
      sql: """
        INSERT INTO receipt_preservation_anchor(
          anchor_id, idempotency_key, source_subject_id, subject_kind, artifact_sha256, profile_id,
          adapter_version, container_member, source_table, source_record_key
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      values: [
        .text(anchor.anchorID), .text(anchor.receiptID), .text(anchor.sourceSubjectID),
        .text(anchor.subjectKind.rawValue),
        .text(anchor.artifactSHA256), .text(anchor.profileID), .text(anchor.adapterVersion),
        .optionalText(anchor.containerMember), .text(anchor.sourceTable),
        .optionalText(anchor.sourceRecordKey),
      ])
  }

  func insertReceiptOwnedPayload(
    _ payload: CanonicalReceiptOwnedPayload, into database: OpaquePointer
  ) throws {
    try run(
      database,
      sql: """
        INSERT INTO receipt_preservation_payload(
          payload_id, idempotency_key, anchor_id, source_subject_id, provenance_id, format_version,
          declared_type, storage_class, payload
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      values: [
        .text(payload.payloadID), .text(payload.receiptID), .text(payload.anchorID),
        .text(payload.sourceSubjectID),
        .text(payload.provenance.deterministicID), .int(payload.formatVersion),
        .optionalText(payload.declaredType), .text(payload.storageClass.rawValue),
        .blob(payload.payload),
      ])
  }

  func insertReceipt(
    request: CanonicalCommitRequest, integrityHash: String, eventSetHash: String,
    into database: OpaquePointer
  ) throws {
    try run(
      database,
      sql: """
        INSERT INTO import_receipt(
          idempotency_key, staging_digest, artifact_sha256, profile_id, adapter_version,
          reconciliation_hash, event_set_hash, event_count, schema_version
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
      values: [
        .text(request.expectedManifest.stagingID), .text(request.expectedStagingDigest),
        .text(request.expectedManifest.artifactSHA256), .text(request.expectedManifest.profileID),
        .text(request.expectedManifest.adapterVersion), .text(integrityHash), .text(eventSetHash),
        .int(request.events.count), .int(8),
      ])
  }

  func insertReceiptMembership(
    request: CanonicalCommitRequest, plan: TrustedCommitPlan, into database: OpaquePointer
  ) throws {
    let receipt = request.expectedManifest.stagingID
    for event in request.events {
      try run(
        database, sql: "INSERT INTO receipt_event(idempotency_key, event_id) VALUES(?, ?)",
        values: [.text(receipt), .text(event.eventID)])
      for binding in event.sourceBindings {
        try run(
          database,
          sql:
            "INSERT INTO receipt_binding(idempotency_key, event_id, semantic, provenance_id) VALUES(?, ?, ?, ?)",
          values: [
            .text(receipt), .text(event.eventID), .text(binding.semantic.rawValue),
            .text(binding.provenance.deterministicID),
          ])
      }
      for sidecar in plan.sidecarsByEvent[event.eventID] ?? [] {
        try run(
          database,
          sql:
            "INSERT INTO receipt_sidecar(idempotency_key, sidecar_id, event_id, provenance_id) VALUES(?, ?, ?, ?)",
          values: [
            .text(receipt), .text(sidecar.sidecarID), .text(event.eventID),
            .text(sidecar.provenance.deterministicID),
          ])
      }
    }
    for anchor in plan.receiptOwnedAnchors {
      try run(
        database,
        sql: """
          INSERT INTO receipt_preservation_membership(
            idempotency_key, source_subject_id, subject_kind, anchor_id,
            anchor_subject_id, anchor_subject_kind, payload_id
          ) VALUES(?, ?, ?, ?, ?, ?, NULL)
          """,
        values: [
          .text(receipt), .text(anchor.sourceSubjectID), .text(anchor.subjectKind.rawValue),
          .text(anchor.anchorID), .text(anchor.sourceSubjectID),
          .text(anchor.subjectKind.rawValue),
        ])
    }
    let anchorsByID: [String: CanonicalReceiptOwnedAnchor] = Dictionary(
      uniqueKeysWithValues: plan.receiptOwnedAnchors.map { ($0.anchorID, $0) })
    for payload in plan.receiptOwnedPayloads {
      guard let anchor = anchorsByID[payload.anchorID] else {
        throw CanonicalCommitError.unsafeMapping
      }
      try run(
        database,
        sql: """
          INSERT INTO receipt_preservation_membership(
            idempotency_key, source_subject_id, subject_kind, anchor_id,
            anchor_subject_id, anchor_subject_kind, payload_id
          ) VALUES(?, ?, 'field', ?, ?, ?, ?)
          """,
        values: [
          .text(receipt), .text(payload.sourceSubjectID), .text(payload.anchorID),
          .text(anchor.sourceSubjectID), .text(anchor.subjectKind.rawValue),
          .text(payload.payloadID),
        ])
    }
  }

  func insertObservedV19Commitments(
    request: CanonicalCommitRequest, plan: TrustedCommitPlan, into database: OpaquePointer
  ) throws {
    guard request.isObservedV19AdapterAuthorized else { return }
    let transactionIDs = transactionIDs(for: request)
    for event in request.events {
      // A paired transfer leg writes onto the shared transfer revision with leg-qualified
      // field names; every other event writes onto its own revision as before.
      let revisionID = try StableLedgerID.revision(
        transactionID: transactionIDs[event.eventID] ?? event.eventID, revision: 1)
      let base = MoneyManagerV19Vocabulary.commitmentOrdinalBase(kind: event.kind)
      let fieldIDs = plan.sidecarsByEvent[event.eventID, default: []].map(\.sidecarID)
      let commitments: [(String, String)] = [
        (
          MoneyManagerV19Vocabulary.temporalCommitmentField,
          MoneyManagerV19Vocabulary.temporalCommitment(event.occurredAt)
        ),
        (
          MoneyManagerV19Vocabulary.receiptGenerationField,
          MoneyManagerV19Vocabulary.currentReceiptGenerationLiteral
        ),
        (
          MoneyManagerV19Vocabulary.temporalAnchorField,
          MoneyManagerV19Vocabulary.temporalCommitment(event.occurredAt)
        ),
        (
          MoneyManagerV19Vocabulary.sourceSubjectSetField,
          MoneyManagerV19Vocabulary.sourceSubjectSetCommitment(
            sourceRecordID: event.sourceRecordID, fieldIDs: fieldIDs)
        ),
        (
          MoneyManagerV19Vocabulary.sourceTimeZoneField,
          MoneyManagerV19Vocabulary.sourceTimeZoneLiteral(event.occurredAt.timeZone)
        ),
      ]
      for (offset, commitment) in commitments.enumerated() {
        try run(
          database,
          sql:
            "INSERT INTO ledger_transaction_source_literal(revision_id, ordinal, field, literal, provenance_id) VALUES(?, ?, ?, ?, NULL)",
          values: [
            .text(revisionID), .int(base + offset),
            .text(MoneyManagerV19Vocabulary.commitmentField(commitment.0, kind: event.kind)),
            .text(commitment.1),
          ])
      }
    }
  }
}
