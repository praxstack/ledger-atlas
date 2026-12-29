import LedgerCore

/// Why one category can't be merged into another. Nothing is written when one is thrown.
public enum LedgerCategoryMergeRefusal: Error, Equatable, Sendable {
  /// Income goes into income and spending into spending.
  case differentKinds
  /// The category to merge into is closed, hidden or gone.
  case targetUnavailable
  /// Its open subcategories have to be merged or moved first.
  case hasSubcategories
  /// Both have a budget, and which limit counts is the person's choice.
  case bothHaveBudgets
}

/// What a merge will do, for the confirm sheet.
public struct LedgerCategoryMergePlan: Equatable, Sendable {
  public let sourceID: String
  public let targetID: String
  /// Entries that get the new category, those on closed accounts too.
  public let entryCount: Int
  public let ruleCount: Int
  public let templateCount: Int
  public let budgetCount: Int
  public let installmentPlanCount: Int

  public static func make(
    merging sourceID: String, into targetID: String, in snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> LedgerCategoryMergePlan {
    guard let source = snapshot.categories.first(where: { $0.id == sourceID }),
      let target = snapshot.categories.first(where: { $0.id == targetID }), sourceID != targetID,
      target.lifecycle == .active, !target.hidden
    else { throw LedgerCategoryMergeRefusal.targetUnavailable }
    guard source.kind == target.kind else { throw LedgerCategoryMergeRefusal.differentKinds }
    guard !snapshot.categories.contains(where: { $0.parentID == sourceID && $0.lifecycle == .active })
    else { throw LedgerCategoryMergeRefusal.hasSubcategories }
    let budgets = snapshot.budgets.filter { $0.lifecycle == .active }
    if budgets.contains(where: { $0.categoryID == sourceID }),
      budgets.contains(where: { $0.categoryID == targetID })
    {
      throw LedgerCategoryMergeRefusal.bothHaveBudgets
    }
    return LedgerCategoryMergePlan(
      sourceID: sourceID, targetID: targetID,
      entryCount: entries(in: sourceID, of: snapshot).count,
      ruleCount: snapshot.recurrenceRules.filter { $0.categoryID == sourceID }.count,
      templateCount: snapshot.transactionTemplates.filter { $0.categoryID == sourceID }.count,
      budgetCount: snapshot.budgets.filter { $0.categoryID == sourceID }.count,
      installmentPlanCount: snapshot.installmentPlans.filter { $0.categoryID == sourceID }.count)
  }

  static func entries(in categoryID: String, of snapshot: LedgerStore.LedgerReadSnapshot)
    -> [LedgerTransactionRevision]
  {
    snapshot.transactions.map(\.currentRevision).filter {
      $0.lifecycle == .active && $0.draft.reportCategoryID == categoryID
    }
  }
}

extension LedgerStore {
  /// Files everything in one category under another and closes the first, in one database
  /// transaction. Every entry gets a new revision, so its history still says where it was.
  ///
  /// The closed category is kept inside the one it went into, and hidden. That is what remembers
  /// the merge (`LedgerCategory.isMergedAway`): an entry restored later goes to the new one, and
  /// a newer phone backup that still uses the old category lands in the new one (ADR 0018).
  public func mergeCategory(_ sourceID: String, into targetID: String, createdAt: UTCInstant)
    throws
  {
    // Asked first, because a write answers any refusal of another type with a general one.
    _ = try LedgerCategoryMergePlan.make(merging: sourceID, into: targetID, in: readSnapshot())
    _ = try mutate { _ in
      // Read again under the write lock, with budgets, rules and templates.
      let snapshot = try readSnapshotContents(includingPreservedSource: false)
      _ = try LedgerCategoryMergePlan.make(merging: sourceID, into: targetID, in: snapshot)
      guard let source = snapshot.categories.first(where: { $0.id == sourceID }) else {
        throw Error.incompatibleCanonicalStore
      }
      let lookup = try revisionLookup(in: snapshot)
      let results = try LedgerCategoryMergePlan.entries(in: sourceID, of: snapshot).map {
        try applyCorrection(
          .init(
            transactionID: $0.transactionID, expectedCurrentRevisionID: $0.id,
            draft: LedgerBulkEditPlan.correctedDraft($0.draft, categoryID: targetID),
            createdAt: createdAt),
          in: snapshot, lookup: lookup, onClosedAccounts: true)
      }
      try settleRefunds(after: results, in: snapshot)
      for table in [
        "ledger_recurrence_rule", "ledger_budget", "ledger_installment_plan",
        "ledger_transaction_template",
      ] {
        try Self.run(
          "UPDATE main.\(table) SET category_id=? WHERE category_id=?",
          values: [.text(targetID), .text(sourceID)], on: database)
      }
      let closed = try LedgerCategory(
        id: source.id, name: source.name, kind: source.kind, origin: source.origin,
        lifecycle: .tombstoned, parentID: targetID,
        displayOrder: (snapshot.categories.filter { $0.parentID == targetID }
          .map(\.displayOrder).max() ?? -1) + 1, hidden: true)
      try Self.run(
        "UPDATE main.ledger_category SET lifecycle=? WHERE category_id=?",
        values: [.text(closed.lifecycle.rawValue), .text(closed.id)], on: database)
      try Self.writeCategoryTree(closed, on: database)
      return try results.first ?? Self.placeholderResult(origin: source.origin)
    }
  }
}

extension LedgerApplication {
  /// Files everything in one category under another and closes the first
  /// (`LedgerStore.mergeCategory`).
  public func mergeCategory(_ sourceID: String, into targetID: String, createdAt: UTCInstant)
    throws
  {
    try store.mergeCategory(sourceID, into: targetID, createdAt: createdAt)
  }
}
