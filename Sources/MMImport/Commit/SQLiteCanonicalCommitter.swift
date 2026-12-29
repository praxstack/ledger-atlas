import CSQLite
import CryptoKit
import Darwin
import Foundation
import LedgerCore
import LedgerStore

enum CanonicalReadPhase: Sendable {
  case afterDescriptorOpen
  case afterSQLiteOpen
}

enum CanonicalDestinationExpectation: Sendable {
  case absent
  case checksum(String)
}

public struct SQLiteCanonicalCommitter: Sendable {
  private let failAfterEventInserts: Int?
  private let failAfterPreservationInserts: Int?
  private let testingBeforeCanonicalOpen: (@Sendable () -> Void)?
  private let testingAfterCanonicalOpen: (@Sendable () -> Void)?
  let testingAfterCanonicalCreate: (@Sendable () -> Void)?
  private let testingBeforeCommit: (@Sendable () -> Void)?
  private let testingAfterCommit: (@Sendable () -> Void)?
  let testingDuringCanonicalRead: (@Sendable (CanonicalReadPhase) -> Void)?

  public init() {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingFailAfterEventInserts: Int) {
    failAfterEventInserts = testingFailAfterEventInserts
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingBeforeCanonicalOpen: @escaping @Sendable () -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    self.testingBeforeCanonicalOpen = testingBeforeCanonicalOpen
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingAfterCanonicalOpen: @escaping @Sendable () -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    self.testingAfterCanonicalOpen = testingAfterCanonicalOpen
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingAfterCanonicalCreate: @escaping @Sendable () -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    self.testingAfterCanonicalCreate = testingAfterCanonicalCreate
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingBeforeCommit: @escaping @Sendable () -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    self.testingBeforeCommit = testingBeforeCommit
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingAfterCommit: @escaping @Sendable () -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    self.testingAfterCommit = testingAfterCommit
    testingDuringCanonicalRead = nil
  }

  init(testingFailAfterPreservationInserts: Int) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = testingFailAfterPreservationInserts
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    testingDuringCanonicalRead = nil
  }

  init(testingDuringCanonicalRead: @escaping @Sendable (CanonicalReadPhase) -> Void) {
    failAfterEventInserts = nil
    failAfterPreservationInserts = nil
    testingBeforeCanonicalOpen = nil
    testingAfterCanonicalOpen = nil
    testingAfterCanonicalCreate = nil
    testingBeforeCommit = nil
    testingAfterCommit = nil
    self.testingDuringCanonicalRead = testingDuringCanonicalRead
  }

  func commit(_ request: CanonicalCommitRequest) throws -> CanonicalCommitResult {
    try commit(request, expecting: nil)
  }

  func commit(
    _ request: CanonicalCommitRequest, expecting destination: CanonicalDestinationExpectation
  ) throws -> CanonicalCommitResult {
    try commit(request, expecting: Optional(destination))
  }

  func commit(
    _ request: CanonicalCommitRequest, expecting destination: CanonicalDestinationExpectation?
  ) throws -> CanonicalCommitResult {
    var prepared = try prepareCommit(request)
    let snapshot = prepared.snapshot
    defer { snapshot.close() }
    guard prepared.report.blockingCount == 0 else { throw CanonicalCommitError.unsafeMapping }
    // A real backup has hundreds of thousands of fields, so each large part goes as soon as it has
    // been used (#204).
    let reportHash = prepared.report.reportHash
    var plan = prepared.plan
    prepared.report = ReconciliationReport(entries: [])
    prepared.plan = .init()

    let eventSetHash: String
    do {
      eventSetHash = try CanonicalCommitDigest.eventSet(
        request.events, sidecarsByEvent: plan.sidecarsByEvent)
    } catch {
      throw CanonicalCommitError.invalidRequest
    }
    let proofs = request.events.sorted { $0.eventID < $1.eventID }.map {
      CanonicalCommitProof(
        stageDigest: request.expectedStagingDigest,
        sourceSubjectID: $0.sourceRecordID,
        targetEventID: $0.eventID,
        provenanceID: $0.amountProvenance.deterministicID)
    }

    testingBeforeCanonicalOpen?()
    try snapshot.validatePathIdentity()
    // A pre-existing destination is evidence, not a blank canvas. Authenticate it through
    // the read-only descriptor we pinned before SQLite is ever allowed to open the pathname
    // read-write. In particular, opening a foreign SQLite file read-write can create or alter
    // its journal/WAL even when we later reject its schema.
    let existingIdentity = try authenticateExistingCanonical(
      at: request.canonicalDatabaseURL)
    let opened = try openWritable(
      at: request.canonicalDatabaseURL, expectedExistingIdentity: existingIdentity)
    let database = opened.database
    let requestedV19 = MoneyManagerV19Adapter.admittedProfileIDs.contains(
      request.expectedManifest.profileID)
    let trustKey = try LedgerReceiptTrust.key(
      for: request.canonicalDatabaseURL, create: requestedV19,
      stableIdentity: requestedV19 ? request.expectedManifest.stagingID : nil)
    var transactionOpen = true
    CommitStatementCache.begin(database)
    defer {
      CommitStatementCache.end(database)
      if transactionOpen { _ = execute(database, "ROLLBACK") }
      let isInitial = canonicalStateIsInitial(database)
      sqlite3_close(database)
      if let descriptor = opened.creationDescriptor { Darwin.close(descriptor) }
      if opened.created, isInitial {
        removeCreatedCanonicalIfStillPristine(
          at: request.canonicalDatabaseURL, pinned: opened.pinnedIdentity)
      }
    }
    if existingIdentity != nil {
      try validateNoSQLiteCompanions(at: request.canonicalDatabaseURL)
    }
    // A real backup writes about 800k rows into indexes keyed by hashes, so inserts land in
    // random pages. With the default 2 MB cache SQLite spills pages to disk mid-transaction;
    // 256 MB keeps the working set in memory. It is a per-connection cache limit, not a fixed
    // allocation, and a small ledger never fills it.
    guard execute(database, "PRAGMA foreign_keys=ON"),
      execute(database, "PRAGMA journal_mode=DELETE"),
      execute(database, "PRAGMA cache_size=-262144")
    else { throw CanonicalCommitError.canonicalWriteFailed }
    if existingIdentity != nil {
      try validateNoSQLiteCompanions(at: request.canonicalDatabaseURL)
    }
    guard execute(database, "BEGIN IMMEDIATE") else {
      throw LedgerStore.storageFailure(sqlite3_extended_errcode(database)) as (any Error)?
        ?? CanonicalCommitError.canonicalWriteFailed
    }
    testingAfterCanonicalOpen?()
    try validateOpenCanonicalIdentity(
      database, path: request.canonicalDatabaseURL, pinned: opened.pinnedIdentity,
      creationDescriptor: opened.creationDescriptor)
    if let destination {
      switch destination {
      case .absent:
        guard opened.created else { throw CanonicalCommitError.idempotencyConflict }
      case .checksum(let expected):
        guard !opened.created, try checksum(database) == expected else {
          throw CanonicalCommitError.idempotencyConflict
        }
      }
    }
    var schemaMigrated = false
    do {
      do {
        schemaMigrated = try ensureSchema(database)
      } catch CanonicalCommitError.incompatibleCanonicalStore {
        // A receipt-bearing ledger with broken membership foreign keys is a damaged retry
        // state, never a new compatible destination. Keep the retry failure fail-closed.
        if try readReceipt(database, idempotencyKey: request.expectedManifest.stagingID) != nil {
          throw CanonicalCommitError.idempotencyConflict
        }
        throw CanonicalCommitError.incompatibleCanonicalStore
      }
      guard try existingCanonicalStateIsHealthy(database, trustKey: trustKey) else {
        throw CanonicalCommitError.idempotencyConflict
      }
      if let receipt = try readReceipt(database, idempotencyKey: request.expectedManifest.stagingID)
      {
        guard receipt.stagingDigest == request.expectedStagingDigest,
          receipt.artifactSHA256 == request.expectedManifest.artifactSHA256,
          receipt.profileID == request.expectedManifest.profileID,
          receipt.adapterVersion == request.expectedManifest.adapterVersion,
          receipt.eventSetHash == eventSetHash,
          receipt.eventCount == request.events.count,
          try canonicalReceiptIntegrityHash(
            database, receipt: request.expectedManifest.stagingID) == receipt.integrityHash
        else { throw CanonicalCommitError.idempotencyConflict }
        guard
          try receiptBackedStateMatches(
            request: request, plan: plan, database: database
          )
        else { throw CanonicalCommitError.idempotencyConflict }
        let canonicalChecksum = try checksum(database)
        if schemaMigrated {
          testingBeforeCommit?()
          try snapshot.validatePathIdentity()
          try validateOpenCanonicalIdentity(
            database, path: request.canonicalDatabaseURL, pinned: opened.pinnedIdentity,
            creationDescriptor: opened.creationDescriptor)
        }
        guard execute(database, schemaMigrated ? "COMMIT" : "ROLLBACK") else {
          throw CanonicalCommitError.canonicalWriteFailed
        }
        transactionOpen = false
        return CanonicalCommitResult(
          status: .unchanged,
          eventCount: request.events.count,
          canonicalChecksum: canonicalChecksum,
          reconciliationHash: reportHash,
          proofs: proofs)
      }

      // A new backup has a new artifact/staging digest. Refuse an identical source row from
      // being inserted under a new event ID; callers must reconcile the snapshot explicitly.
      // This is fail-closed rather than a silent duplicate-import policy.
      guard
        try request.events.allSatisfy({
          try !sourceIdentityAlreadyBound($0, plan: plan, database: database)
        })
      else { throw CanonicalCommitError.idempotencyConflict }

      var insertedEventCount = 0
      for event in request.events.sorted(by: { $0.eventID < $1.eventID }) {
        for binding in event.sourceBindings {
          try insertProvenance(binding.provenance, into: database)
        }
        try insertEvent(event, into: database)
        insertedEventCount += 1
        for binding in event.sourceBindings {
          try insertSourceBinding(binding, eventID: event.eventID, into: database)
        }
        for sidecar in plan.sidecarsByEvent[event.eventID] ?? [] {
          try insertProvenance(sidecar.provenance, into: database)
          try insertSidecar(sidecar, into: database)
        }
        if let failAfterEventInserts, insertedEventCount >= failAfterEventInserts {
          throw CanonicalCommitError.injectedFailure
        }
      }
      for pair in request.transferPairs.sorted(by: { $0.transferID < $1.transferID }) {
        try insertTransferPair(pair, into: database)
      }
      try insertReceipt(
        request: request, integrityHash: String(repeating: "0", count: 64),
        eventSetHash: eventSetHash,
        into: database)
      var insertedPreservationCount = 0
      for anchor in plan.receiptOwnedAnchors {
        try insertReceiptOwnedAnchor(anchor, into: database)
        insertedPreservationCount += 1
        if let failAfterPreservationInserts,
          insertedPreservationCount >= failAfterPreservationInserts
        {
          throw CanonicalCommitError.injectedFailure
        }
      }
      for payload in plan.receiptOwnedPayloads {
        try insertProvenance(payload.provenance, into: database)
        try insertReceiptOwnedPayload(payload, into: database)
        insertedPreservationCount += 1
        if let failAfterPreservationInserts,
          insertedPreservationCount >= failAfterPreservationInserts
        {
          throw CanonicalCommitError.injectedFailure
        }
      }
      try insertReceiptMembership(request: request, plan: plan, into: database)
      do {
        let importedCategoryIDs = try materializeMoneyManagerV19Entities(
          graph: prepared.graph, request: request, database: database)
        prepared.graph = StagingGraph()
        try LedgerStore.materializeImportedEvents(
          on: database, categoryIDsByTransactionID: importedCategoryIDs)
        try LedgerStore.applyImportedAccountSettings(on: database)
      } catch {
        throw CanonicalCommitError.canonicalWriteFailed
      }
      try insertObservedV19Commitments(request: request, plan: plan, into: database)
      plan = .init()
      guard
        try canonicalEventSetHash(
          database, receipt: request.expectedManifest.stagingID) == eventSetHash
      else { throw CanonicalCommitError.unsafeMapping }
      let integrityHash = try canonicalReceiptIntegrityHash(
        database, receipt: request.expectedManifest.stagingID)
      try run(
        database,
        sql: "UPDATE import_receipt SET reconciliation_hash=? WHERE idempotency_key=?",
        values: [.text(integrityHash), .text(request.expectedManifest.stagingID)])
      if requestedV19 {
        guard let trustKey else { throw CanonicalCommitError.canonicalWriteFailed }
        let signature = LedgerReceiptTrust.signature(
          key: trustKey, receiptID: request.expectedManifest.stagingID,
          integrityHash: integrityHash)
        guard signature.count == 64 else { throw CanonicalCommitError.canonicalWriteFailed }
        try run(
          database,
          sql:
            "INSERT INTO ledger_receipt_trust_anchor(idempotency_key, algorithm, signature) VALUES(?, ?, ?)",
          values: [
            .text(request.expectedManifest.stagingID), .text(LedgerReceiptTrust.algorithm),
            .text(signature),
          ])
      }
      testingBeforeCommit?()
      // The staging descriptor is held for the whole commit. Revalidate after all writes and
      // immediately before COMMIT so a same-inode source mutation cannot be certified.
      try snapshot.validatePathIdentity()
      try validateOpenCanonicalIdentity(
        database, path: request.canonicalDatabaseURL, pinned: opened.pinnedIdentity,
        creationDescriptor: opened.creationDescriptor)
      let committedChecksum = try checksum(database)
      guard execute(database, "COMMIT") else { throw CanonicalCommitError.canonicalWriteFailed }
      transactionOpen = false
      testingAfterCommit?()
      // No fallible validation follows COMMIT. A durable commit is reported as committed even
      // if an external actor changes a pathname immediately afterward; callers can inspect the
      // returned checksum and the next operation will fail closed on identity mismatch.
      return CanonicalCommitResult(
        status: .committed,
        eventCount: request.events.count,
        canonicalChecksum: committedChecksum,
        reconciliationHash: reportHash,
        proofs: proofs)
    } catch {
      // A full or failing disk is something the person can act on (#190). SQLite's last code
      // tells it apart from a refused import; the ROLLBACK that replaces that code runs after this.
      if let failure = LedgerStore.storageFailure(sqlite3_extended_errcode(database)) {
        throw failure
      }
      throw error as? CanonicalCommitError ?? .canonicalWriteFailed
    }
  }

  /// Authenticates staging and derives target-bound reconciliation without opening or writing
  /// the canonical ledger. Blocked decisions are represented in the returned report.
  package func prepare(_ request: CanonicalCommitRequest) throws -> ReconciliationReport {
    let prepared = try prepareCommit(request)
    defer { prepared.snapshot.close() }
    return prepared.report
  }

  public func canonicalChecksum(at url: URL) throws -> String {
    let snapshot = try openReadOnly(at: url)
    defer { snapshot.close() }
    try validateSchema(snapshot.database)
    guard persistedPayloadSizesAreBounded(snapshot.database) else {
      throw CanonicalCommitError.canonicalReadFailed
    }
    let value = try checksum(snapshot.database)
    try snapshot.validatePathIdentity()
    return value
  }

  public func eventCount(at url: URL) throws -> Int {
    let snapshot = try openReadOnly(at: url)
    defer { snapshot.close() }
    try validateSchema(snapshot.database)
    guard let count = scalarInt(snapshot.database, "SELECT count(*) FROM economic_event") else {
      throw CanonicalCommitError.canonicalReadFailed
    }
    try snapshot.validatePathIdentity()
    return count
  }

  public func sidecars(at url: URL, eventID: String) throws -> [CanonicalPersistedSidecar] {
    guard CanonicalIdentifier.isValid(eventID) else { throw CanonicalCommitError.invalidRequest }
    let snapshot = try openReadOnly(at: url)
    defer { snapshot.close() }
    try validateSchema(snapshot.database)
    guard persistedPayloadSizesAreBounded(snapshot.database) else {
      throw CanonicalCommitError.canonicalReadFailed
    }
    let values = try readSidecars(snapshot.database, eventID: eventID)
    try snapshot.validatePathIdentity()
    return values
  }

  public func receiptOwnedPreservation(
    at url: URL, receiptID: String
  ) throws -> CanonicalReceiptOwnedPreservation {
    guard CanonicalIdentifier.isValid(receiptID) else {
      throw CanonicalCommitError.invalidRequest
    }
    let snapshot = try openReadOnly(at: url)
    defer { snapshot.close() }
    try validateSchema(snapshot.database)
    guard persistedPayloadSizesAreBounded(snapshot.database) else {
      throw CanonicalCommitError.canonicalReadFailed
    }
    let value = try readReceiptOwnedPreservation(snapshot.database, receipt: receiptID)
    try snapshot.validatePathIdentity()
    return value
  }

  func validate(_ request: CanonicalCommitRequest) throws {
    let manifest = request.expectedManifest
    let isMoneyManagerV19 = MoneyManagerV19Adapter.admittedProfileIDs.contains(manifest.profileID)
    guard request.canonicalDatabaseURL.isFileURL, request.stagingDatabaseURL.isFileURL,
      request.canonicalDatabaseURL.standardizedFileURL
        != request.stagingDatabaseURL.standardizedFileURL,
      !isMoneyManagerV19 || request.isObservedV19AdapterAuthorized,
      !request.hasAdapterAuthorization || isMoneyManagerV19,
      !isMoneyManagerV19 || manifest.adapterVersion == MoneyManagerV19Adapter.version,
      manifest.formatVersion == 1,
      CanonicalIdentifier.isValid(manifest.stagingID),
      CanonicalIdentifier.isValid(manifest.artifactSHA256),
      manifest.stagingID
        == StableStagingID.stage(
          artifactSHA256: manifest.artifactSHA256, profileID: manifest.profileID,
          adapterVersion: manifest.adapterVersion),
      CanonicalIdentifier.isValid(request.expectedStagingDigest),
      !request.events.isEmpty
        || (request.isObservedV19AdapterAuthorized
          && request.observedV19ReceiptOwnedSubjectIDs?.isEmpty == false),
      request.events.count <= 1_000_000,
      Set(request.events.map(\.eventID)).count == request.events.count,
      !request.mappingDecisions.contains(where: { $0.disposition == .blocked })
    else { throw CanonicalCommitError.invalidRequest }

    guard
      request.events.allSatisfy({ event in
        event.amountProvenance.artifactSHA256 == manifest.artifactSHA256
          && event.amountProvenance.profileID == manifest.profileID
          && event.amountProvenance.adapterVersion == manifest.adapterVersion
          && event.sidecarReferences.allSatisfy { $0.provenanceID == $0.sidecarID }
      })
        && (request.observedV19ReceiptOwnedSubjectIDs?.allSatisfy(CanonicalIdentifier.isValid)
          ?? true)
    else { throw CanonicalCommitError.unsafeMapping }
    try validateTransferPairs(request)
  }

  /// Every transfer leg is in exactly one pair, each pair joins one debit and one credit on
  /// different accounts, and the pair id is derived from its two legs.
  private func validateTransferPairs(_ request: CanonicalCommitRequest) throws {
    let eventsByID = Dictionary(uniqueKeysWithValues: request.events.map { ($0.eventID, $0) })
    let pairedIDs = request.transferPairs.flatMap { [$0.debitEventID, $0.creditEventID] }
    let transferLegCount = request.events.filter {
      $0.kind == .transferDebit || $0.kind == .transferCredit
    }.count
    guard
      request.transferPairs.allSatisfy({ pair in
        guard let debit = eventsByID[pair.debitEventID],
          let credit = eventsByID[pair.creditEventID]
        else { return false }
        return debit.kind == .transferDebit && credit.kind == .transferCredit
          && debit.accountID != credit.accountID
          && pair.transferID
            == MoneyManagerV19Vocabulary.transferID(
              debitEventID: pair.debitEventID, creditEventID: pair.creditEventID)
      }),
      Set(pairedIDs).count == pairedIDs.count,
      Set(request.transferPairs.map(\.transferID)).count == request.transferPairs.count,
      pairedIDs.count == transferLegCount
    else { throw CanonicalCommitError.unsafeMapping }
  }

  private func insertTransferPair(_ pair: CanonicalTransferPair, into database: OpaquePointer)
    throws
  {
    try run(
      database,
      sql:
        "INSERT INTO economic_event_transfer(transfer_id, debit_event_id, credit_event_id) VALUES(?, ?, ?)",
      values: [.text(pair.transferID), .text(pair.debitEventID), .text(pair.creditEventID)])
  }

  /// The ledger transaction that carries an event: its transfer for a paired leg, else itself.
  func transactionIDs(for request: CanonicalCommitRequest) -> [String: String] {
    var ids: [String: String] = [:]
    for pair in request.transferPairs {
      ids[pair.debitEventID] = pair.transferID
      ids[pair.creditEventID] = pair.transferID
    }
    return ids
  }

  private func prepareCommit(_ request: CanonicalCommitRequest) throws -> PreparedCommit {
    try validate(request)
    let snapshot = try StagingSnapshot.open(request.stagingDatabaseURL)
    do {
      let graph = try readStagingGraph(snapshot, request: request)
      if request.isObservedV19AdapterAuthorized {
        try MoneyManagerV19ObservedGraph.validate(request, graph: graph)
      }
      var plan = try trustedPlan(for: request, graph: graph)
      let report: ReconciliationReport
      do {
        report = try StagingReconciler().reconcile(
          stagingDatabaseURL: request.stagingDatabaseURL,
          expectedManifest: request.expectedManifest,
          expectedContentDigest: request.expectedStagingDigest,
          decisions: plan.decisions)
      } catch {
        throw CanonicalCommitError.unauthenticatedStaging
      }
      try snapshot.validatePathIdentity()
      plan.decisions = []
      return PreparedCommit(snapshot: snapshot, graph: graph, plan: plan, report: report)
    } catch {
      snapshot.close()
      throw error
    }
  }
}
