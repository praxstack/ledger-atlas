import Foundation
import LedgerCore

/// What a change to the ledger must leave true about refunds made from an expense, whichever
/// form, bulk change or plan made the change. It looks only at entries the change touched, and
/// only refuses what makes things worse, so a ledger that is already over a limit can still be
/// corrected.
enum LedgerRefundRules {
  /// A refund to file under another category, because its expense was.
  struct Refiling {
    let refund: LedgerTransactionRevision
    let categoryID: String?
    let createdAt: UTCInstant
  }

  /// Checks `changed`, the revisions a change just wrote, against the ledger `before` it. Throws
  /// when a refund would pay back more than its expense cost, or lose its expense.
  static func check(
    _ changed: [LedgerTransactionRevision], before: [LedgerTransactionSnapshot]
  ) throws -> [Refiling] {
    let written = Dictionary(
      changed.map { ($0.transactionID, $0) }, uniquingKeysWith: { _, last in last })
    guard !written.isEmpty else { return [] }

    // Refunds by the expense they pay back, before and after.
    var refundsBefore: [String: [LedgerTransactionRevision]] = [:]
    var refundsAfter: [String: [LedgerTransactionRevision]] = [:]
    var replaced: [String: LedgerTransactionRevision] = [:]
    for transaction in before {
      let current = transaction.currentRevision
      let next = written[transaction.id]
      if next != nil { replaced[transaction.id] = current }
      guard let expenseID = expenseID(paidBackBy: current) else { continue }
      refundsBefore[expenseID, default: []].append(current)
      if next == nil { refundsAfter[expenseID, default: []].append(current) }
    }
    var touched = Set(written.keys)
    for revision in changed {
      if let previous = replaced[revision.transactionID],
        let expenseID = expenseID(paidBackBy: previous)
      {
        touched.insert(expenseID)
      }
      guard let expenseID = expenseID(paidBackBy: revision) else { continue }
      refundsAfter[expenseID, default: []].append(revision)
      touched.insert(expenseID)
    }
    touched.formIntersection(refundsAfter.keys)
    guard !touched.isEmpty else { return [] }
    let untouched = Dictionary(
      before.filter { touched.contains($0.id) }.map { ($0.id, $0.currentRevision) },
      uniquingKeysWith: { first, _ in first })

    var refilings: [Refiling] = []
    for id in touched.sorted() {
      let refunds = refundsAfter[id] ?? []
      let was = untouched[id].flatMap { isLiveExpense($0) ? $0 : nil }
      let next = (written[id] ?? untouched[id]).flatMap { isLiveExpense($0) ? $0 : nil }
      guard let next, let paid = next.draft.effects.first?.amount else {
        if was != nil { throw LedgerStore.Error.expenseHasRefund }
        // Nothing can be paid back from an entry that isn't an open expense.
        let more = try total(refunds, in: nil) > total(refundsBefore[id] ?? [], in: nil)
        if more { throw LedgerStore.Error.refundOverLimit }
        continue
      }
      let wasPaid = was?.draft.effects.first?.amount
      if let wasPaid, wasPaid.unitCode != paid.unitCode,
        refunds.contains(where: { $0.draft.effects.contains { $0.amount.unitCode != paid.unitCode } })
      {
        throw LedgerStore.Error.refundedMoreThanCost
      }
      let over = try total(refunds, in: paid.unitCode).subtracting(paid.amount)
      if over.isPositive {
        let before = refundsBefore[id] ?? []
        let overBefore = try wasPaid.map {
          try total(before, in: $0.unitCode).subtracting($0.amount)
        }
        if overBefore.map({ over > $0 }) ?? true {
          throw wasPaid.map { paid.amount < $0.amount } == true
            ? LedgerStore.Error.refundedMoreThanCost : LedgerStore.Error.refundOverLimit
        }
      }
      guard let was, written[id] != nil, was.draft.categoryID != next.draft.categoryID else {
        continue
      }
      refilings += refunds.filter {
        written[$0.transactionID] == nil && $0.draft.reportCategoryID == was.draft.categoryID
      }.map { Refiling(refund: $0, categoryID: next.draft.categoryID, createdAt: next.createdAt) }
    }
    return refilings
  }

  private static func isLiveExpense(_ revision: LedgerTransactionRevision) -> Bool {
    revision.lifecycle == .active && revision.draft.kind == .expense
  }

  private static func expenseID(paidBackBy revision: LedgerTransactionRevision) -> String? {
    revision.lifecycle == .active ? revision.draft.refundedTransactionID : nil
  }

  /// What the refunds add up to in one currency; in any currency when `unit` is nil, which is
  /// only good for telling whether more came back than before.
  private static func total(_ refunds: [LedgerTransactionRevision], in unit: String?) throws
    -> ExactDecimal
  {
    try refunds.flatMap(\.draft.effects).reduce(ExactDecimal("0")) { sum, effect in
      unit == nil || effect.amount.unitCode == unit ? try sum.adding(effect.amount.amount) : sum
    }
  }
}
