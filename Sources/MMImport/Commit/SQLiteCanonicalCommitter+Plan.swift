import CSQLite
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore

/// What an import is allowed to write, worked out from the authenticated staging copy.
extension SQLiteCanonicalCommitter {
  func trustedPlan(
    for request: CanonicalCommitRequest, graph: StagingGraph
  ) throws -> TrustedCommitPlan {
    let eventsByRecord = Dictionary(grouping: request.events, by: \.sourceRecordID)
    let eventsByProvenance = Dictionary(
      grouping:
        request.events.flatMap { event in
          event.sourceBindings.map { ($0.provenance.deterministicID, event) }
        },
      by: \.0
    ).mapValues { $0.map(\.1) }
    var sidecarsByField: [String: [(CanonicalEconomicEvent, CanonicalSidecarReference)]] = [:]
    var persistedSidecarsByEvent: [String: [CanonicalPersistedSidecar]] = [:]
    var supportedTables: [String: [CanonicalEconomicEvent]] = [:]
    var totalSidecarBytes = 0

    for event in request.events {
      guard let record = graph.records[event.sourceRecordID]
      else { throw CanonicalCommitError.unsafeMapping }
      for binding in event.sourceBindings {
        guard let field = graph.fields[binding.provenance.deterministicID],
          let bindingRecord = graph.records[field.recordID],
          let bindingTable = graph.tables[bindingRecord.tableID],
          stagedField(
            field, matches: binding, event: event, manifest: request.expectedManifest,
            record: bindingRecord, table: bindingTable,
            observedV19Authorized: request.isObservedV19AdapterAuthorized)
        else { throw CanonicalCommitError.unsafeMapping }
      }
      supportedTables[record.tableID, default: []].append(event)
      for sidecar in event.sidecarReferences {
        guard let stagedField = graph.fields[sidecar.sidecarID],
          stagedField.recordID == event.sourceRecordID,
          sidecar.provenanceID == sidecar.sidecarID
        else { throw CanonicalCommitError.unsafeMapping }
        guard let sidecarRecord = graph.records[stagedField.recordID],
          let sidecarTable = graph.tables[sidecarRecord.tableID]
        else { throw CanonicalCommitError.unsafeMapping }
        let provenance = FieldProvenance(
          artifactSHA256: request.expectedManifest.artifactSHA256,
          profileID: request.expectedManifest.profileID,
          adapterVersion: request.expectedManifest.adapterVersion,
          locator: SourceLocator(
            containerMember: stagedField.containerMember, table: sidecarTable.name,
            recordKey: sidecarRecord.recordKey, columnOrdinal: stagedField.ordinal,
            columnName: stagedField.columnName), deterministicID: sidecar.sidecarID)
        guard let storageClass = CanonicalFieldStorageClass(rawValue: stagedField.storageClass)
        else { throw CanonicalCommitError.unsafeMapping }
        let persisted = try CanonicalPersistedSidecar(
          sidecarID: sidecar.sidecarID, eventID: event.eventID,
          formatVersion: stagedField.sidecarVersion, declaredType: stagedField.declaredType,
          storageClass: storageClass, payload: stagedField.payload, provenance: provenance,
          maximumBytes: CanonicalCommitDigest.maximumSidecarBytes)
        let (newTotal, overflow) = totalSidecarBytes.addingReportingOverflow(
          persisted.payload.count)
        guard !overflow, newTotal <= CanonicalCommitDigest.maximumTotalSidecarBytes else {
          throw CanonicalCommitError.unsafeMapping
        }
        totalSidecarBytes = newTotal
        persistedSidecarsByEvent[event.eventID, default: []].append(persisted)
        sidecarsByField[sidecar.sidecarID, default: []].append((event, sidecar))
      }
    }

    var receiptOwnedAnchors: [CanonicalReceiptOwnedAnchor] = []
    var receiptOwnedPayloads: [CanonicalReceiptOwnedPayload] = []
    var receiptOwnedAnchorsBySubject: [String: CanonicalReceiptOwnedAnchor] = [:]
    var receiptOwnedPayloadsBySubject: [String: CanonicalReceiptOwnedPayload] = [:]
    if let authorizedSubjects = request.observedV19ReceiptOwnedSubjectIDs {
      for (tableID, table) in graph.tables where authorizedSubjects.contains(tableID) {
        let anchor = try CanonicalReceiptOwnedAnchor(
          anchorID: StableCanonicalID.preservationAnchor(
            stagingID: request.expectedManifest.stagingID, sourceSubjectID: tableID, kind: .table),
          receiptID: request.expectedManifest.stagingID,
          sourceSubjectID: tableID, subjectKind: .table,
          artifactSHA256: request.expectedManifest.artifactSHA256,
          profileID: request.expectedManifest.profileID,
          adapterVersion: request.expectedManifest.adapterVersion,
          containerMember: nil, sourceTable: table.name, sourceRecordKey: nil)
        receiptOwnedAnchors.append(anchor)
        receiptOwnedAnchorsBySubject[tableID] = anchor
      }
      for (recordID, record) in graph.records where authorizedSubjects.contains(recordID) {
        guard let table = graph.tables[record.tableID] else {
          throw CanonicalCommitError.unsafeMapping
        }
        let anchor = try CanonicalReceiptOwnedAnchor(
          anchorID: StableCanonicalID.preservationAnchor(
            stagingID: request.expectedManifest.stagingID, sourceSubjectID: recordID,
            kind: .record),
          receiptID: request.expectedManifest.stagingID,
          sourceSubjectID: recordID, subjectKind: .record,
          artifactSHA256: request.expectedManifest.artifactSHA256,
          profileID: request.expectedManifest.profileID,
          adapterVersion: request.expectedManifest.adapterVersion,
          containerMember: nil, sourceTable: table.name, sourceRecordKey: record.recordKey)
        receiptOwnedAnchors.append(anchor)
        receiptOwnedAnchorsBySubject[recordID] = anchor
      }
      for (fieldID, field) in graph.fields where authorizedSubjects.contains(fieldID) {
        guard let recordAnchor = receiptOwnedAnchorsBySubject[field.recordID],
          recordAnchor.subjectKind == .record,
          let record = graph.records[field.recordID], let table = graph.tables[record.tableID],
          let storageClass = CanonicalFieldStorageClass(rawValue: field.storageClass)
        else { throw CanonicalCommitError.unsafeMapping }
        let provenance = FieldProvenance(
          artifactSHA256: request.expectedManifest.artifactSHA256,
          profileID: request.expectedManifest.profileID,
          adapterVersion: request.expectedManifest.adapterVersion,
          locator: SourceLocator(
            containerMember: field.containerMember, table: table.name,
            recordKey: record.recordKey, columnOrdinal: field.ordinal,
            columnName: field.columnName), deterministicID: fieldID)
        let payload = try CanonicalReceiptOwnedPayload(
          payloadID: StableCanonicalID.preservationPayload(
            receiptID: request.expectedManifest.stagingID,
            anchorID: recordAnchor.anchorID, sourceSubjectID: fieldID,
            formatVersion: field.sidecarVersion, declaredType: field.declaredType,
            storageClass: storageClass, payload: field.payload),
          receiptID: request.expectedManifest.stagingID,
          anchorID: recordAnchor.anchorID, sourceSubjectID: fieldID,
          formatVersion: field.sidecarVersion, declaredType: field.declaredType,
          storageClass: storageClass, payload: field.payload, provenance: provenance,
          maximumBytes: CanonicalCommitDigest.maximumSidecarBytes)
        let (newTotal, overflow) = totalSidecarBytes.addingReportingOverflow(payload.payload.count)
        guard !overflow, newTotal <= CanonicalCommitDigest.maximumTotalSidecarBytes else {
          throw CanonicalCommitError.unsafeMapping
        }
        totalSidecarBytes = newTotal
        receiptOwnedPayloads.append(payload)
        receiptOwnedPayloadsBySubject[fieldID] = payload
      }
      guard
        Set(receiptOwnedAnchorsBySubject.keys).union(receiptOwnedPayloadsBySubject.keys)
          == authorizedSubjects
      else { throw CanonicalCommitError.unsafeMapping }

      // Preserve opaque transaction fields twice: the sidecar is the event representation and
      // this receipt-owned copy is the source-completeness commitment. It lets health reject a
      // rehashed sidecar deletion without changing the frozen v10 schema.
      for (sourceRecordID, effects) in Dictionary(grouping: request.events, by: \.sourceRecordID) {
        guard let record = graph.records[sourceRecordID],
          let table = graph.tables[record.tableID]
        else { throw CanonicalCommitError.unsafeMapping }
        let anchor: CanonicalReceiptOwnedAnchor
        if let existing = receiptOwnedAnchorsBySubject[sourceRecordID] {
          anchor = existing
        } else {
          anchor = try CanonicalReceiptOwnedAnchor(
            anchorID: StableCanonicalID.preservationAnchor(
              stagingID: request.expectedManifest.stagingID, sourceSubjectID: sourceRecordID,
              kind: .record),
            receiptID: request.expectedManifest.stagingID, sourceSubjectID: sourceRecordID,
            subjectKind: .record, artifactSHA256: request.expectedManifest.artifactSHA256,
            profileID: request.expectedManifest.profileID,
            adapterVersion: request.expectedManifest.adapterVersion,
            containerMember: nil, sourceTable: table.name, sourceRecordKey: record.recordKey)
          receiptOwnedAnchors.append(anchor)
          receiptOwnedAnchorsBySubject[sourceRecordID] = anchor
        }
        let boundIDs = Set(effects.flatMap { $0.sourceBindings.map(\.provenance.deterministicID) })
        var opaqueSidecars: [String: CanonicalPersistedSidecar] = [:]
        for sidecar in effects.flatMap({ persistedSidecarsByEvent[$0.eventID, default: []] })
        where !boundIDs.contains(sidecar.provenance.deterministicID) {
          if let existing = opaqueSidecars[sidecar.provenance.deterministicID] {
            guard existing.formatVersion == sidecar.formatVersion,
              existing.declaredType == sidecar.declaredType,
              existing.storageClass == sidecar.storageClass,
              existing.payload == sidecar.payload,
              existing.provenance == sidecar.provenance
            else { throw CanonicalCommitError.unsafeMapping }
            continue
          }
          opaqueSidecars[sidecar.provenance.deterministicID] = sidecar
        }
        for sidecar in opaqueSidecars.values.sorted(by: { $0.sidecarID < $1.sidecarID }) {
          let payload = try CanonicalReceiptOwnedPayload(
            payloadID: StableCanonicalID.preservationPayload(
              receiptID: request.expectedManifest.stagingID, anchorID: anchor.anchorID,
              sourceSubjectID: sidecar.provenance.deterministicID,
              formatVersion: sidecar.formatVersion, declaredType: sidecar.declaredType,
              storageClass: sidecar.storageClass, payload: sidecar.payload),
            receiptID: request.expectedManifest.stagingID, anchorID: anchor.anchorID,
            sourceSubjectID: sidecar.provenance.deterministicID,
            formatVersion: sidecar.formatVersion, declaredType: sidecar.declaredType,
            storageClass: sidecar.storageClass, payload: sidecar.payload,
            provenance: sidecar.provenance,
            maximumBytes: CanonicalCommitDigest.maximumSidecarBytes)
          let (newTotal, overflow) = totalSidecarBytes.addingReportingOverflow(
            payload.payload.count)
          guard !overflow, newTotal <= CanonicalCommitDigest.maximumTotalSidecarBytes else {
            throw CanonicalCommitError.unsafeMapping
          }
          totalSidecarBytes = newTotal
          receiptOwnedPayloads.append(payload)
          receiptOwnedPayloadsBySubject[sidecar.provenance.deterministicID] = payload
        }
      }
    }

    let decisions = try request.mappingDecisions.map { decision in
      let targetComponents: [String]
      switch (decision.kind, decision.disposition, decision.reasonCode) {
      case (.artifact, .preserved, .immutableSourceProvenance)
      where decision.subjectID == request.expectedManifest.stagingID:
        targetComponents = [
          "receipt", request.expectedManifest.stagingID,
          request.expectedManifest.artifactSHA256,
        ]
      case (.table, .mapped, .knownTableAdapter):
        guard let events = supportedTables[decision.subjectID], !events.isEmpty else {
          throw CanonicalCommitError.unsafeMapping
        }
        targetComponents = events.flatMap { [$0.eventID, $0.amountProvenance.deterministicID] }
      case (.record, .mapped, .knownRecordAdapter):
        guard let events = eventsByRecord[decision.subjectID], !events.isEmpty else {
          throw CanonicalCommitError.unsafeMapping
        }
        targetComponents = events.flatMap { [$0.eventID, $0.amountProvenance.deterministicID] }
      case (.field, .mapped, .mappedByAdapter), (.field, .mapped, .knownFieldAdapter):
        guard let events = eventsByProvenance[decision.subjectID], !events.isEmpty else {
          throw CanonicalCommitError.unsafeMapping
        }
        targetComponents = events.flatMap { [$0.eventID, $0.amountProvenance.deterministicID] }
      case (.field, .preserved, .opaqueSidecarPreserved),
        (.field, .preserved, .tombstonePreserved),
        (.field, .preserved, .unresolvedTransactionType),
        (.field, .preserved, .transferDirectionUnproven),
        (.field, .preserved, .unresolvedCategory),
        (.field, .preserved, .unresolvedSourceBinding):
        if let payload = receiptOwnedPayloadsBySubject[decision.subjectID] {
          targetComponents = [
            payload.anchorID, payload.payloadID, payload.provenance.deterministicID,
          ]
          break
        }
        guard let targets = sidecarsByField[decision.subjectID], !targets.isEmpty else {
          throw CanonicalCommitError.unsafeMapping
        }
        targetComponents = targets.flatMap { [$0.0.eventID, $0.1.sidecarID, $0.1.provenanceID] }
      case (.record, .preserved, .opaqueSidecarPreserved),
        (.record, .preserved, .unresolvedTransactionType),
        (.record, .preserved, .transferDirectionUnproven),
        (.record, .preserved, .unresolvedCategory),
        (.record, .preserved, .unresolvedSourceBinding)
      where request.isObservedV19AdapterAuthorized:
        guard let anchor = receiptOwnedAnchorsBySubject[decision.subjectID],
          anchor.subjectKind == .record
        else { throw CanonicalCommitError.unsafeMapping }
        targetComponents = [anchor.anchorID, anchor.sourceSubjectID]
      case (.table, .preserved, .opaqueSidecarPreserved)
      where request.isObservedV19AdapterAuthorized:
        guard let anchor = receiptOwnedAnchorsBySubject[decision.subjectID],
          anchor.subjectKind == .table
        else { throw CanonicalCommitError.unsafeMapping }
        targetComponents = [anchor.anchorID, anchor.sourceSubjectID]
      default:
        throw CanonicalCommitError.unsafeMapping
      }

      let proof = TargetBoundReconciliationProof(
        stageDigest: request.expectedStagingDigest,
        subjectID: decision.subjectID,
        kind: decision.kind,
        disposition: decision.disposition,
        targetComponents: targetComponents)
      let evidence: ReconciliationEvidence?
      switch decision.disposition {
      case .mapped:
        evidence = .canonicalMapping(proof)
      case .preserved:
        evidence = .opaquePreservation(proof)
      case .excluded, .blocked:
        throw CanonicalCommitError.unsafeMapping
      }
      guard let evidence else { throw CanonicalCommitError.unsafeMapping }
      return ReconciliationDecision(
        subjectID: decision.subjectID, kind: decision.kind,
        disposition: decision.disposition, reasonCode: decision.reasonCode,
        evidence: evidence)
    }
    return TrustedCommitPlan(
      decisions: decisions, sidecarsByEvent: persistedSidecarsByEvent,
      receiptOwnedAnchors: receiptOwnedAnchors.sorted { $0.anchorID < $1.anchorID },
      receiptOwnedPayloads: receiptOwnedPayloads.sorted { $0.payloadID < $1.payloadID })
  }

  func readStagingGraph(
    _ snapshot: StagingSnapshot, request: CanonicalCommitRequest
  ) throws -> StagingGraph {
    let database = snapshot.database
    guard
      CanonicalStagingPreflight.validate(
        database: database, descriptorSize: snapshot.descriptorSize,
        expected: request.expectedManifest),
      (try? SQLiteStagingStore().contentDigest(database: database))
        == request.expectedStagingDigest
    else { throw CanonicalCommitError.unauthenticatedStaging }
    guard
      scalarText(database, "SELECT value FROM staging_meta WHERE key='content_digest'")
        == request.expectedStagingDigest
    else { throw CanonicalCommitError.unauthenticatedStaging }

    var graph = StagingGraph()
    // Text that repeats, such as the ID of a row in each of its fields, is kept once.
    var repeated: [String: String] = [:]
    func shared(_ value: String) -> String {
      if let kept = repeated[value] { return kept }
      repeated[value] = value
      return value
    }
    try readRows(
      database,
      sql: "SELECT table_id, table_name FROM staged_table ORDER BY table_id"
    ) { statement in
      guard let id = columnText(statement, 0), let name = columnText(statement, 1) else {
        throw CanonicalCommitError.unauthenticatedStaging
      }
      graph.tables[shared(id)] = StagedTableTarget(name: name)
    }
    try readRows(
      database,
      sql: "SELECT record_id, table_id, record_key FROM staged_record ORDER BY record_id"
    ) { statement in
      guard let id = columnText(statement, 0), let tableID = columnText(statement, 1),
        let recordKey = columnText(statement, 2)
      else { throw CanonicalCommitError.unauthenticatedStaging }
      graph.records[shared(id)] = StagedRecordTarget(
        tableID: shared(tableID), recordKey: recordKey)
    }
    try readRows(
      database,
      sql:
        "SELECT field_id, record_id, ordinal, column_name, declared_type, storage_class, payload, sidecar_version, container_member FROM staged_field ORDER BY field_id"
    ) { statement in
      guard let id = columnText(statement, 0), let recordID = columnText(statement, 1),
        sqlite3_column_type(statement, 2) == SQLITE_INTEGER,
        let columnName = columnText(statement, 3), let storageClass = columnText(statement, 5),
        let payload = columnBlob(statement, 6),
        sqlite3_column_type(statement, 7) == SQLITE_INTEGER
      else { throw CanonicalCommitError.unauthenticatedStaging }
      graph.fields[id] = StagedFieldTarget(
        recordID: shared(recordID), ordinal: Int(sqlite3_column_int64(statement, 2)),
        columnName: shared(columnName),
        declaredType: columnOptionalText(statement, 4).map(shared),
        storageClass: storageClass, payload: payload,
        sidecarVersion: Int(sqlite3_column_int64(statement, 7)),
        containerMember: columnOptionalText(statement, 8).map(shared))
    }
    guard
      graph.tables.allSatisfy({ tableID, table in
        tableID
          == StableStagingID.table(
            stagingID: request.expectedManifest.stagingID, table: table.name)
      }),
      graph.records.allSatisfy({ recordID, record in
        guard let table = graph.tables[record.tableID] else { return false }
        return recordID
          == StableStagingID.record(
            stagingID: request.expectedManifest.stagingID, table: table.name,
            recordKey: record.recordKey)
      }),
      graph.fields.allSatisfy({ fieldID, field in
        guard let record = graph.records[field.recordID], let table = graph.tables[record.tableID]
        else { return false }
        return fieldID
          == StableStagingID.field(
            stagingID: request.expectedManifest.stagingID,
            locator: SourceLocator(
              containerMember: field.containerMember, table: table.name,
              recordKey: record.recordKey, columnOrdinal: field.ordinal,
              columnName: field.columnName))
      })
    else { throw CanonicalCommitError.unauthenticatedStaging }
    return graph
  }

  private func stagedField(
    _ field: StagedFieldTarget, matches binding: CanonicalEventSourceBinding,
    event: CanonicalEconomicEvent, manifest: StagingManifest,
    record: StagedRecordTarget, table: StagedTableTarget,
    observedV19Authorized: Bool = false
  ) -> Bool {
    let provenance = binding.provenance
    guard
      field.recordID == event.sourceRecordID
        || (observedV19Authorized && (binding.semantic == .currency || binding.semantic == .account)),
      provenance.artifactSHA256 == manifest.artifactSHA256,
      provenance.profileID == manifest.profileID,
      provenance.adapterVersion == manifest.adapterVersion,
      record.recordKey == provenance.locator.recordKey,
      table.name == provenance.locator.table,
      field.ordinal == provenance.locator.columnOrdinal,
      field.columnName == provenance.locator.columnName,
      field.containerMember == provenance.locator.containerMember,
      field.declaredType == binding.declaredType,
      field.storageClass == binding.storageClass.rawValue,
      // A field without a literal, such as an Android REAL copy of an amount, never binds.
      observedV19Authorized || binding.storageClass == .text,
      let literal = MoneyManagerV19Vocabulary.mappingLiteral(
        profileID: manifest.profileID, table: table.name, column: field.columnName,
        storageClass: field.storageClass, payload: field.payload)
    else { return false }
    let column = MoneyManagerV19Vocabulary.column(
      field.columnName, table: table.name, profileID: manifest.profileID)
    if observedV19Authorized {
      if binding.semantic == .currency {
        return literal == event.amount.unitCode
          && MoneyManagerV19Vocabulary.currencyTables.contains(provenance.locator.table)
          && MoneyManagerV19Vocabulary.isoAliases.contains(column)
      }
      // A debit card's entry binds the card's `cardAssetUid` (#207); the observed-graph check
      // proves which card and group.
      if binding.semantic == .account, field.recordID != event.sourceRecordID {
        return (try? StableCanonicalID.account(profileID: manifest.profileID, sourceAccountID: literal))
          == event.accountID
          && MoneyManagerV19Vocabulary.accountTables.contains(provenance.locator.table)
          && MoneyManagerV19Vocabulary.cardAssetAliases.contains(column)
      }
      return true
    }
    switch binding.semantic {
    case .amount:
      return literal == event.amount.amount.rawLiteral
    case .currency:
      return literal == event.amount.unitCode
    case .occurredAt:
      return literal == temporalBindingLiteral(event.occurredAt)
    case .account:
      return
        (try? StableCanonicalID.account(
          profileID: manifest.profileID, sourceAccountID: literal)) == event.accountID
    case .kind:
      return literal == event.kind.rawValue
    }
  }
}
