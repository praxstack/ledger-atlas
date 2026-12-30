import CSQLite
import Foundation
import LedgerCore

/// Creating, correcting, deleting and restoring entries.
extension LedgerStore {
  public func createTransaction(_ request: CreateTransactionRequest) throws -> MutationResult {
    let revision = try preparedRevision(for: request)
    return try mutate { snapshot in
      let result = try Self.insertNew(
        revision, tags: request.tags, in: snapshot, on: database)
      try mutationTestHook?(.afterInsertingTransaction)
      try settleRefunds(after: [result], in: snapshot)
      return result
    }
  }

  public func createTransfer(
    transfer: CreateTransactionRequest, fee: CreateTransactionRequest?
  ) throws -> (transfer: MutationResult, fee: MutationResult?) {
    let transferRevision = try preparedRevision(for: transfer)
    let feeRevision = try fee.map { try preparedRevision(for: $0) }
    var feeResult: MutationResult?
    let transferResult = try mutate { snapshot in
      let transferResult = try Self.insertNew(
        transferRevision, tags: transfer.tags, in: snapshot, on: database)
      if let feeRevision, let fee {
        feeResult = try Self.insertNew(feeRevision, tags: fee.tags, in: snapshot, on: database)
        let link = try LedgerTransactionLink(
          id: StableLedgerID.link(
            fromTransactionID: transferRevision.transactionID,
            toTransactionID: feeRevision.transactionID, kind: .related),
          fromTransactionID: transferRevision.transactionID,
          toTransactionID: feeRevision.transactionID, kind: .related)
        try Self.run(
          "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
          values: [
            .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
            .text(link.kind.rawValue),
          ], on: database)
      }
      return transferResult
    }
    return (transferResult, feeResult)
  }

  public func createLinkedTransactions(
    _ requests: [CreateTransactionRequest], linkKind: LedgerTransactionLinkKind
  ) throws -> [MutationResult] {
    let revisions = try requests.map { try preparedRevision(for: $0) }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      results = []
      for (revision, request) in zip(revisions, requests) {
        results.append(
          try Self.insertNew(revision, tags: request.tags, in: snapshot, on: database))
      }
      if let parent = revisions.first, revisions.count > 1 {
        for child in revisions.dropFirst() {
          try Self.insertLink(
            from: parent.transactionID, to: child.transactionID, kind: linkKind, on: database)
        }
      }
      guard let first = results.first else { throw Error.incompatibleCanonicalStore }
      return first
    }
    return results
  }

  /// Changes a linked group in one database transaction: corrects some members, closes others
  /// and adds new ones linked from `parentID`, so the group never reads as half changed (#275).
  public func changeLinkedTransactions(
    correcting corrections: [CorrectTransactionRequest],
    closing: [TombstoneTransactionRequest], adding additions: [CreateTransactionRequest],
    linkedFrom parentID: String, linkKind: LedgerTransactionLinkKind
  ) throws {
    let touched = corrections.map(\.transactionID) + closing.map(\.transactionID)
    guard !touched.isEmpty || !additions.isEmpty, Set(touched).count == touched.count else {
      throw Error.incompatibleCanonicalStore
    }
    let revisions = try additions.map { try preparedRevision(for: $0) }
    _ = try mutate { snapshot in
      guard snapshot.transactions.contains(where: { $0.id == parentID }) else {
        throw Error.incompatibleCanonicalStore
      }
      let lookup = try revisionLookup(in: snapshot)
      // The tags a new line takes over from the entry it is split from, retired ones too.
      let parentTags = lookup.current[parentID].flatMap { lookup.tags[$0] } ?? .empty
      var results = try corrections.map { try applyCorrection($0, in: snapshot, lookup: lookup) }
      results += try closing.map {
        try applyLifecycle(.tombstoned, to: $0, in: snapshot, lookup: lookup)
      }
      for (revision, request) in zip(revisions, additions) {
        results.append(
          try Self.insertNew(
            revision, tags: request.tags, inheriting: parentTags, in: snapshot, on: database))
        try Self.insertLink(
          from: parentID, to: revision.transactionID, kind: linkKind, on: database)
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
  }

  private static func insertLink(
    from parentID: String, to childID: String, kind: LedgerTransactionLinkKind,
    on database: OpaquePointer
  ) throws {
    let link = try LedgerTransactionLink(
      id: StableLedgerID.link(fromTransactionID: parentID, toTransactionID: childID, kind: kind),
      fromTransactionID: parentID, toTransactionID: childID, kind: kind)
    try run(
      "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
      values: [
        .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
        .text(link.kind.rawValue),
      ], on: database)
  }

  func preparedRevision(for request: CreateTransactionRequest) throws
    -> LedgerTransactionRevision
  {
    let transactionID = try StableLedgerID.transaction(
      origin: request.draft.origin, localKey: request.idempotencyKey)
    return try makeRevision(
      transactionID: transactionID, number: 1, predecessorID: nil, draft: request.draft,
      lifecycle: .active, createdAt: request.createdAt)
  }

  static func insertNew(
    _ revision: LedgerTransactionRevision, tags: LedgerTagLinks = .empty,
    inheriting parentTags: LedgerTagLinks = .empty, newAccount: LedgerAccount? = nil, in snapshot: LedgerReadSnapshot,
    on database: OpaquePointer
  ) throws -> MutationResult {
    // A repeated submission (same idempotency key and content) returns what is stored, even
    // when it arrives later with a newer timestamp. Its tags must match too.
    if let existing = snapshot.revisionHistory.first(where: { $0.id == revision.id }) {
      guard sameSubmission(existing, revision),
        try loadRevisionTags(on: database)[revision.id] ?? .empty == tags
      else { throw Error.incompatibleCanonicalStore }
      return .init(status: .unchanged, revision: existing)
    }
    guard !snapshot.transactions.contains(where: { $0.id == revision.transactionID }) else {
      throw Error.incompatibleCanonicalStore
    }
    try Self.ensureOrigin(revision.draft.origin, on: database)
    try validateReferences(revision, newAccount: newAccount, in: snapshot, on: database)
    try run(
      "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
      values: [.text(revision.transactionID), .text(revision.id)], on: database)
    try insert(revision, on: database)
    try writeRevisionTags(tags, revisionID: revision.id, previous: parentTags, on: database)
    return .init(status: .committed, revision: revision)
  }

  /// Two revisions record the same submission when everything but the clock reading matches.
  private static func sameSubmission(
    _ lhs: LedgerTransactionRevision, _ rhs: LedgerTransactionRevision
  ) -> Bool {
    lhs.id == rhs.id && lhs.transactionID == rhs.transactionID && lhs.revision == rhs.revision
      && lhs.predecessorID == rhs.predecessorID && lhs.draft == rhs.draft
      && lhs.lifecycle == rhs.lifecycle
  }

  public func correctTransaction(_ request: CorrectTransactionRequest) throws -> MutationResult {
    try mutate { snapshot in
      let result = try applyCorrection(request, in: snapshot)
      try settleRefunds(after: [result], in: snapshot)
      return result
    }
  }

  /// Keeps refunds true to the expenses they were made from, in the same database transaction
  /// as the change: refuses one that pays back too much or loses its expense, and files refunds
  /// under their expense's new category, even those on an account closed since.
  func settleRefunds(after results: [MutationResult], in snapshot: LedgerReadSnapshot)
    throws
  {
    let changed = results.filter { $0.status == .committed }.map(\.revision)
    for refiling in try LedgerRefundRules.check(changed, before: snapshot.transactions) {
      _ = try applyCorrection(
        .init(
          transactionID: refiling.refund.transactionID,
          expectedCurrentRevisionID: refiling.refund.id,
          draft: try LedgerBulkEditPlan.correctedDraft(
            refiling.refund.draft, categoryID: refiling.categoryID),
          createdAt: refiling.createdAt),
        in: snapshot, onClosedAccounts: true)
    }
  }

  /// Corrects several transactions in one database transaction: all are written or none is.
  /// Used for groups such as a split purchase, whose lines must stay consistent.
  public func correctLinkedTransactions(_ requests: [CorrectTransactionRequest]) throws
    -> [MutationResult]
  {
    guard !requests.isEmpty,
      Set(requests.map(\.transactionID)).count == requests.count
    else { throw Error.incompatibleCanonicalStore }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      // A bulk change (#168) can correct thousands of entries: look revisions and tags up once.
      let lookup = try revisionLookup(in: snapshot)
      results = try requests.map { try applyCorrection($0, in: snapshot, lookup: lookup) }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
    return results
  }

  /// Lookups that a batch of changes shares. Each change in a batch is for another
  /// transaction, so what one writes never changes what another reads here.
  struct RevisionLookup {
    let history: [String: LedgerTransactionRevision]
    let current: [String: String]
    let tags: [String: LedgerTagLinks]
  }

  func revisionLookup(in snapshot: LedgerReadSnapshot) throws -> RevisionLookup {
    RevisionLookup(
      history: Dictionary(
        snapshot.revisionHistory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
      current: Dictionary(
        snapshot.transactions.map { ($0.id, $0.currentRevision.id) },
        uniquingKeysWith: { first, _ in first }),
      tags: try Self.loadRevisionTags(on: database))
  }

  func applyCorrection(
    _ request: CorrectTransactionRequest, in snapshot: LedgerReadSnapshot,
    lookup: RevisionLookup? = nil, toOwnClosedCategory: Bool = false,
    onClosedAccounts: Bool = false
  ) throws -> MutationResult {
    let predecessor: LedgerTransactionRevision
    if let lookup {
      guard let found = lookup.history[request.expectedCurrentRevisionID],
        found.transactionID == request.transactionID
      else { throw Error.incompatibleCanonicalStore }
      predecessor = found
    } else {
      predecessor = try Self.predecessor(
        transactionID: request.transactionID, revisionID: request.expectedCurrentRevisionID,
        in: snapshot)
    }
    guard predecessor.lifecycle == .active else {
      throw Error.incompatibleCanonicalStore
    }
    guard request.draft.origin == predecessor.draft.origin else {
      throw Error.incompatibleCanonicalStore
    }
    // The history below proves the original category. Undo files it at the merge destination.
    let draft = toOwnClosedCategory
      ? try Self.followingMerges(request.draft, in: snapshot) : request.draft
    let revision = try makeRevision(
      transactionID: request.transactionID, number: predecessor.revision + 1,
      predecessorID: predecessor.id,
      draft: draft, lifecycle: .active,
      createdAt: Self.creationTime(request.createdAt, after: predecessor))
    let storedTags = try lookup?.tags ?? Self.loadRevisionTags(on: database)
    let previousTags = storedTags[predecessor.id] ?? .empty
    let tags = previousTags.carriedForward(replacing: request.tags)
    let existing: LedgerTransactionRevision?
    let currentID: String?
    if let lookup {
      existing = lookup.history[revision.id]
      currentID = lookup.current[request.transactionID]
    } else {
      existing = snapshot.revisionHistory.first(where: { $0.id == revision.id })
      currentID =
        snapshot.transactions.first(where: { $0.id == request.transactionID })?.currentRevision.id
    }
    if let existing {
      guard Self.sameSubmission(existing, revision), storedTags[existing.id] ?? .empty == tags
      else { throw Error.revisionConflict }
      return .init(status: .unchanged, revision: existing)
    }
    guard currentID == predecessor.id else { throw Error.revisionConflict }
    try Self.validateReferences(
      revision, correcting: predecessor,
      hadCategoryBefore: toOwnClosedCategory
        && predecessor.draft.reportCategoryID != revision.draft.reportCategoryID
        && snapshot.categories.contains {
          $0.id == revision.draft.reportCategoryID && $0.lifecycle != .active
        }
        && snapshot.revisionHistory.contains {
          $0.transactionID == revision.transactionID
            && $0.draft.reportCategoryID == request.draft.reportCategoryID
        }, onClosedAccounts: onClosedAccounts, in: snapshot, on: database)
    try Self.insert(revision, on: database)
    try Self.writeRevisionTags(
      tags, revisionID: revision.id, previous: previousTags, on: database)
    try Self.run(
      "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=? AND current_revision_id=?",
      values: [.text(revision.id), .text(request.transactionID), .text(predecessor.id)],
      on: database)
    guard sqlite3_changes(database) == 1 else { throw Error.incompatibleCanonicalStore }
    return .init(status: .committed, revision: revision)
  }

  public func tombstoneTransaction(_ request: TombstoneTransactionRequest) throws -> MutationResult
  {
    try tombstoneLinkedTransactions([request])[0]
  }

  /// Closes several transactions in one database transaction: all are closed or none is.
  public func tombstoneLinkedTransactions(_ requests: [TombstoneTransactionRequest]) throws
    -> [MutationResult]
  {
    try setLifecycle(.tombstoned, of: requests)
  }

  /// Reopens closed transactions in one database transaction: all are reopened or none is. Each
  /// gets a new revision on top of its closing one, with the draft and tags it was closed with,
  /// so history keeps both steps (#236). An entry on an account or category closed since is
  /// reopened too: it was valid there before, and closing it never asked for them to be open.
  public func reopenLinkedTransactions(_ requests: [ReopenTransactionRequest]) throws
    -> [MutationResult]
  {
    try setLifecycle(.active, of: requests)
  }

  /// One entry's part in a change that corrects, closes and reopens entries together.
  enum EntryStep {
    case correct(CorrectTransactionRequest)
    case close(TombstoneTransactionRequest)
    case reopen(ReopenTransactionRequest)

    var transactionID: String {
      switch self {
      case .correct(let request): request.transactionID
      case .close(let request), .reopen(let request): request.transactionID
      }
    }
  }

  /// Writes every step in one database transaction, or none of them.
  func changeEntries(_ steps: [EntryStep]) throws {
    guard !steps.isEmpty, Set(steps.map(\.transactionID)).count == steps.count else {
      throw Error.incompatibleCanonicalStore
    }
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      let results = try steps.map { step -> MutationResult in
        switch step {
        case .correct(let request):
          // A refund refiled with its expense goes back with it, on an account closed since too.
          // An entry can go back to a category of its own that was closed since.
          return try applyCorrection(
            request, in: snapshot, lookup: lookup, toOwnClosedCategory: true,
            onClosedAccounts: request.draft.isRefund
              && lookup.history[request.expectedCurrentRevisionID]?.draft.effects
                == request.draft.effects)
        case .close(let request):
          return try applyLifecycle(.tombstoned, to: request, in: snapshot, lookup: lookup)
        case .reopen(let request):
          return try applyLifecycle(.active, to: request, in: snapshot, lookup: lookup)
        }
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
  }

  private func setLifecycle(
    _ lifecycle: LedgerLifecycleState, of requests: [TombstoneTransactionRequest]
  ) throws -> [MutationResult] {
    guard !requests.isEmpty,
      Set(requests.map(\.transactionID)).count == requests.count
    else { throw Error.incompatibleCanonicalStore }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      results = try requests.map {
        try applyLifecycle(lifecycle, to: $0, in: snapshot, lookup: lookup)
      }
      try settleRefunds(after: results, in: snapshot)
      return results[0]
    }
    return results
  }

  /// The draft, filed where its category was merged into, if it was.
  private static func followingMerges(
    _ draft: LedgerTransactionDraft, in snapshot: LedgerReadSnapshot
  ) throws -> LedgerTransactionDraft {
    guard let target = draft.reportCategoryID.flatMap(snapshot.categories.mergeDestination(of:))
    else { return draft }
    return try LedgerBulkEditPlan.correctedDraft(draft, categoryID: target.id)
  }

  func applyLifecycle(
    _ lifecycle: LedgerLifecycleState, to request: TombstoneTransactionRequest,
    in snapshot: LedgerReadSnapshot, lookup: RevisionLookup
  ) throws -> MutationResult {
    guard let predecessor = lookup.history[request.expectedCurrentRevisionID],
      predecessor.transactionID == request.transactionID, predecessor.lifecycle != lifecycle
    else { throw Error.incompatibleCanonicalStore }
    var draft = try Self.withoutImportMarkers(request.draft ?? predecessor.draft)
    // Its category was merged into another while the entry was closed: it goes where the rest went.
    if lifecycle == .active || request.draft != nil {
      draft = try Self.followingMerges(draft, in: snapshot)
    }
    let revision = try makeRevision(
      transactionID: request.transactionID, number: predecessor.revision + 1,
      predecessorID: predecessor.id, draft: draft, lifecycle: lifecycle,
      createdAt: Self.creationTime(request.createdAt, after: predecessor))
    if let existing = lookup.history[revision.id] {
      guard Self.sameSubmission(existing, revision) else { throw Error.revisionConflict }
      return .init(status: .unchanged, revision: existing)
    }
    guard lookup.current[request.transactionID] == predecessor.id else {
      throw Error.revisionConflict
    }
    try Self.insert(revision, on: database)
    // The new revision keeps the labels it had, so history reads the same either way.
    let previousTags = lookup.tags[predecessor.id] ?? .empty
    try Self.writeRevisionTags(
      previousTags, revisionID: revision.id, previous: previousTags, on: database)
    try Self.run(
      "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=? AND current_revision_id=?",
      values: [.text(revision.id), .text(request.transactionID), .text(predecessor.id)],
      on: database)
    guard sqlite3_changes(database) == 1 else { throw Error.incompatibleCanonicalStore }
    return .init(status: .committed, revision: revision)
  }

  /// Versions of an entry never go back in time, which the health check enforces. An imported
  /// entry's first version carries the entry's own date, so one dated next month, or a Mac clock
  /// set back, would otherwise refuse every edit until that day.
  private static func creationTime(
    _ requested: UTCInstant, after predecessor: LedgerTransactionRevision
  ) -> UTCInstant {
    max(requested, predecessor.createdAt)
  }

  /// The import's own markers prove where an entry came from and stay on its first version
  /// only; the health check refuses a second copy. Without this, deleting an imported entry
  /// nobody had edited yet always failed.
  static func withoutImportMarkers(_ draft: LedgerTransactionDraft) throws -> LedgerTransactionDraft
  {
    guard draft.sourceLiterals.contains(where: { $0.field.hasPrefix("import.") }) else {
      return draft
    }
    return try LedgerTransactionDraft(
      effects: draft.effects, categoryID: draft.categoryID, kind: draft.kind,
      occurredAt: draft.occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
      sourceLiterals: draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") },
      origin: draft.origin)
  }

  static func ensureOrigin(_ origin: LedgerOrigin, on database: OpaquePointer) throws {
    if originMatches(origin, on: database) { return }
    try run(
      """
      INSERT INTO main.ledger_origin(origin_id, label, provenance_id) VALUES (?, ?, ?)
      ON CONFLICT(origin_id) DO NOTHING
      """,
      values: [.text(origin.id), .text(origin.label), .optionalText(origin.provenanceID)],
      on: database)
    guard originMatches(origin, on: database) else { throw Error.incompatibleCanonicalStore }
  }

  static func placeholderResult(
    origin: LedgerOrigin, status: MutationStatus = .committed
  ) throws -> MutationResult {
    let accountID = String(repeating: "a", count: 64)
    let transactionID = try StableLedgerID.transaction(
      origin: origin, localKey: String(repeating: "e", count: 64))
    let draft = try LedgerTransactionDraft(
      effects: [
        try LedgerTransactionEffect(
          accountID: accountID, direction: .increase,
          amount: CurrencyAmount(unitCode: "USD", amount: ExactDecimal("1")))
      ], categoryID: nil, kind: .adjustment, occurredAt: accountPlaceholderTemporal(),
      origin: origin)
    return .init(
      status: status,
      revision: try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
        transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static func accountPlaceholderTemporal() throws -> SourceTemporal {
    try SourceTemporal(
      resolving: SourceLocalDateTime(date: SourceLocalDate(year: 1970, month: 1, day: 1)),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .day)
  }

  private func makeRevision(
    transactionID: String, number: Int, predecessorID: String?, draft: LedgerTransactionDraft,
    lifecycle: LedgerLifecycleState, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try .init(
      id: StableLedgerID.revision(transactionID: transactionID, revision: number),
      transactionID: transactionID, revision: number, predecessorID: predecessorID, draft: draft,
      lifecycle: lifecycle, createdAt: createdAt)
  }

  /// A new entry needs an open category. A correction may keep the category the entry already has
  /// after that category was closed: otherwise nothing about its old entries could be fixed
  /// (#271). A refund's category is the one it takes spending back from.
  private static func validateReferences(
    _ revision: LedgerTransactionRevision, correcting predecessor: LedgerTransactionRevision? = nil,
    newAccount: LedgerAccount? = nil, hadCategoryBefore: Bool = false,
    onClosedAccounts: Bool = false, in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws {
    let accounts = snapshot.accounts + (newAccount.map { [$0] } ?? [])
    guard
      revision.draft.effects.allSatisfy({ effect in
        accounts.contains {
          $0.id == effect.accountID && $0.currencyUnit == effect.amount.unitCode
            && ($0.lifecycle == .active || onClosedAccounts)
        }
      })
        && originMatches(revision.draft.origin, on: database)
        && categoryIsUsable(
          revision.draft.reportCategoryID, for: revision.draft.reportKind,
          evenIfClosed: onClosedAccounts || hadCategoryBefore
            || predecessor?.draft.reportCategoryID == revision.draft.reportCategoryID, on: database)
    else { throw Error.incompatibleCanonicalStore }
  }

  private static func originMatches(_ origin: LedgerOrigin, on database: OpaquePointer) -> Bool {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database, "SELECT label, provenance_id FROM main.ledger_origin WHERE origin_id=?", -1,
        &statement, nil
      ) == SQLITE_OK, let statement,
      bind(.text(origin.id), to: statement, at: 1), sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return false
    }
    defer { sqlite3_finalize(statement) }
    return text(statement, column: 0) == origin.label
      && optionalText(statement, column: 1) == origin.provenanceID
  }

  static func categoryIsActive(
    _ categoryID: String?, for kind: LedgerTransactionKind, on database: OpaquePointer
  ) -> Bool {
    categoryIsUsable(categoryID, for: kind, evenIfClosed: false, on: database)
  }

  private static func categoryIsUsable(
    _ categoryID: String?, for kind: LedgerTransactionKind, evenIfClosed: Bool, on database: OpaquePointer
  ) -> Bool {
    guard let categoryID else { return true }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database, "SELECT lifecycle, kind FROM main.ledger_category WHERE category_id=?", -1,
        &statement, nil
      ) == SQLITE_OK, let statement,
      bind(.text(categoryID), to: statement, at: 1), sqlite3_step(statement) == SQLITE_ROW
    else {
      if statement != nil { sqlite3_finalize(statement) }
      return false
    }
    defer { sqlite3_finalize(statement) }
    return (evenIfClosed || text(statement, column: 0) == LedgerLifecycleState.active.rawValue)
      && text(statement, column: 1).flatMap(LedgerCategoryKind.init(rawValue:))?.accepts(kind)
        == true
  }

  private static func predecessor(
    transactionID: String, revisionID: String, in snapshot: LedgerReadSnapshot
  ) throws -> LedgerTransactionRevision {
    guard let revision = snapshot.revisionHistory.first(where: { $0.id == revisionID }),
      revision.transactionID == transactionID
    else { throw Error.incompatibleCanonicalStore }
    return revision
  }

  package static func insert(
    _ revision: LedgerTransactionRevision, on database: OpaquePointer,
    includingSourceLiterals: Bool = true
  ) throws {
    let temporal = revision.draft.occurredAt
    let local = temporal.localDateTime
    let zone: (String, String)
    if let identifier = temporal.timeZone.ianaIdentifier {
      zone = ("iana", identifier)
    } else if let offset = temporal.timeZone.fixedOffsetSeconds {
      zone = ("fixed", String(offset))
    } else {
      throw Error.incompatibleCanonicalStore
    }
    try run(
      """
      INSERT INTO main.ledger_transaction_revision(
        revision_id, transaction_id, revision, predecessor_id, category_id, kind,
        instant_milliseconds, local_year, local_month, local_day, local_hour, local_minute,
        local_second, local_millisecond, timezone_kind, timezone_value, temporal_precision,
        resolved_offset_seconds, note, rounding_policy, origin_id, lifecycle, created_at_milliseconds
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      values: [
        .text(revision.id), .text(revision.transactionID), .int(revision.revision),
        .optionalText(revision.predecessorID), .optionalText(revision.draft.categoryID),
        .text(revision.draft.kind.rawValue), .int64(temporal.instant.epochMilliseconds),
        .int(local.date.year), .int(local.date.month), .int(local.date.day), .int(local.hour),
        .int(local.minute), .int(local.second), .int(local.millisecond), .text(zone.0),
        .text(zone.1), .text(temporal.precision.rawValue), .int(temporal.resolvedOffsetSeconds),
        .optionalText(revision.draft.note), .optionalText(revision.draft.roundingPolicy?.rawValue),
        .text(revision.draft.origin.id), .text(revision.lifecycle.rawValue),
        .int64(revision.createdAt.epochMilliseconds),
      ], on: database)
    for effect in revision.draft.effects {
      try run(
        "INSERT INTO main.ledger_transaction_effect(revision_id, account_id, direction, amount_literal, currency_unit) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(revision.id), .text(effect.accountID), .text(effect.direction.rawValue),
          .text(effect.amount.amount.rawLiteral), .text(effect.amount.unitCode),
        ], on: database)
    }
    for (ordinal, literal) in revision.draft.sourceLiterals.enumerated()
    where includingSourceLiterals {
      try run(
        "INSERT INTO main.ledger_transaction_source_literal(revision_id, ordinal, field, literal, provenance_id) VALUES (?, ?, ?, ?, ?)",
        values: [
          .text(revision.id), .int(ordinal), .text(literal.field), .text(literal.literal),
          .optionalText(literal.provenanceID),
        ], on: database)
    }
  }
}
