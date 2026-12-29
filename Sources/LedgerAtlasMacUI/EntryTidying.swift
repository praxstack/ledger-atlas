import LedgerCore
import LedgerStore

/// Splitting an entry that is already in the ledger, in words.
extension LedgerJourney {
  /// Why this entry can't be split, or nil when the form can open.
  nonisolated static func splitProblem(for entry: LedgerTransactionSnapshot) -> String? {
    LedgerApplication.splitRefusal(for: entry).map(splitMessage)
  }

  /// Splits an entry over the lines of `split`. Nil when it is saved, or why it isn't.
  func saveSplit(
    of entry: LedgerTransactionRevision, as split: LedgerSplitDraft, createdAt: UTCInstant
  ) -> String? {
    closedReference(
      accountIDs: entry.draft.effects.map(\.accountID),
      // The entry may stay in a category that was closed since; the other lines are new.
      categoryIDs: split.lines.map(\.categoryID).filter { $0 != entry.draft.categoryID })
      ?? saving {
        do { try splitEntry(entry, as: split, createdAt: createdAt) } catch
          let refusal as LedgerSplitEntryRefusal
        { throw FormRefusal(message: Self.splitMessage(refusal)) }
      }
  }

  nonisolated static func splitMessage(_ refusal: LedgerSplitEntryRefusal) -> String {
    switch refusal {
    case .notAnExpense:
      "Only an expense can be split. Income, refunds, transfers and adjustments can't."
    case .partOfSomethingElse:
      "This belongs to a split, a transfer or an installment plan, so it can't be split by itself."
    case .tooFewLines: "A split needs at least two lines."
    case .linesDoNotAddUp: "The lines have to add up to exactly what was paid."
    }
  }
}

/// A refusal that already says what is wrong in words.
struct FormRefusal: Error { let message: String }

/// What merging one category into another would do, or why it can't be done.
enum CategoryMerging {
  static func reading(
    _ sourceID: String, into targetID: String, in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> (plan: LedgerCategoryMergePlan?, message: String) {
    guard !targetID.isEmpty else {
      return (nil, "Every entry moves to the category you choose, and this one is closed.")
    }
    do {
      let plan = try LedgerCategoryMergePlan.make(
        merging: sourceID, into: targetID, in: snapshot)
      return (plan, summary(plan))
    } catch { return (nil, message(for: error)) }
  }

  static func summary(_ plan: LedgerCategoryMergePlan) -> String {
    var moving = [ledgerCount(plan.entryCount, "entry", "entries")]
    if plan.ruleCount > 0 { moving.append(ledgerCount(plan.ruleCount, "repeat", "repeats")) }
    if plan.templateCount > 0 {
      moving.append(ledgerCount(plan.templateCount, "template", "templates"))
    }
    if plan.budgetCount > 0 { moving.append(ledgerCount(plan.budgetCount, "budget", "budgets")) }
    if plan.installmentPlanCount > 0 {
      moving.append(ledgerCount(plan.installmentPlanCount, "installment plan", "installment plans"))
    }
    let last = moving.removeLast()
    let list = moving.isEmpty ? last : moving.joined(separator: ", ") + " and " + last
    return "Moves \(list), then closes this category. Newer phone backups follow the merge. "
      + "Edit › Undo can't take a merge back."
  }

  static func message(for error: any Error) -> String {
    switch error {
    case LedgerCategoryMergeRefusal.differentKinds:
      "Income can only go into income, and spending into spending."
    case LedgerCategoryMergeRefusal.targetUnavailable:
      "That category is closed or hidden. Choose another one."
    case LedgerCategoryMergeRefusal.hasSubcategories:
      "Merge or move its open subcategories first."
    case LedgerCategoryMergeRefusal.bothHaveBudgets:
      "Both categories have a budget. Delete one of the budgets first."
    default: LedgerJourney.failureMessage(for: error, otherwise: "The categories weren't merged.")
    }
  }
}
