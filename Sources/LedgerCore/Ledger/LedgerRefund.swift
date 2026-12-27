import Foundation

/// Money that came back from something bought: a return, a cancelled booking, a friend's half of
/// a dinner.
///
/// It is stored as an adjustment that raises an account, with the category it takes spending
/// back from in a literal. The account's balance goes up and, everywhere totals are made, the
/// category's spending goes down. It is never income. Older versions of the app read it as an
/// ordinary balance adjustment, so no ledger upgrade is needed.
extension LedgerTransactionDraft {
  package static let refundCategoryField = "refund.categoryID"
  /// The expense it pays back, when it was made from one.
  package static let refundOfField = "refund.of"
  /// Stands for "no category": a literal is never empty.
  static let refundUncategorized = "uncategorized"

  private func literal(_ field: String) -> String? {
    sourceLiterals.first { $0.field == field }?.literal
  }

  public var isRefund: Bool {
    kind == .adjustment && literal(Self.refundCategoryField) != nil
  }

  /// The transaction this pays back, or nil when it wasn't made from one.
  public var refundedTransactionID: String? { isRefund ? literal(Self.refundOfField) : nil }

  /// What totals count this as: a refund is spending taken back, everything else is itself.
  public var reportKind: LedgerTransactionKind { isRefund ? .expense : kind }

  /// The category totals count this under.
  public var reportCategoryID: String? {
    guard isRefund else { return categoryID }
    let stored = literal(Self.refundCategoryField)
    return stored == Self.refundUncategorized ? nil : stored
  }

  /// The kind in words, for lists and search.
  public var kindName: String { isRefund ? "refund" : kind.rawValue }

  /// A refund of `amount` into `accountID`.
  public static func refund(
    _ amount: CurrencyAmount, into accountID: String, categoryID: String?,
    of transactionID: String? = nil, occurredAt: SourceTemporal, note: String? = nil,
    origin: LedgerOrigin
  ) throws -> LedgerTransactionDraft {
    var literals = [try refundLiteral(categoryID: categoryID)]
    if let transactionID {
      literals.append(try LedgerSourceLiteral(field: refundOfField, literal: transactionID))
    }
    return try LedgerTransactionDraft(
      effects: [
        try LedgerTransactionEffect(accountID: accountID, direction: .increase, amount: amount)
      ], categoryID: nil, kind: .adjustment, occurredAt: occurredAt, note: note,
      sourceLiterals: literals, origin: origin)
  }

  static func refundLiteral(categoryID: String?) throws -> LedgerSourceLiteral {
    try LedgerSourceLiteral(field: refundCategoryField, literal: categoryID ?? refundUncategorized)
  }

  /// These literals with the refund filed under another category.
  package static func refundLiterals(
    _ literals: [LedgerSourceLiteral], categoryID: String?
  ) throws -> [LedgerSourceLiteral] {
    try literals.map {
      $0.field == refundCategoryField
        ? try LedgerSourceLiteral(
          field: $0.field, literal: categoryID ?? refundUncategorized,
          provenanceID: $0.provenanceID) : $0
    }
  }
}

extension LedgerCategoryKind {
  /// Whether an entry with this draft can be filed under a category of this kind. A refund goes
  /// back to the kind of category the money was spent from.
  public func accepts(_ draft: LedgerTransactionDraft) -> Bool {
    draft.isRefund ? self == .expense : accepts(draft.kind)
  }
}

/// Reads what is left to refund of an expense.
public enum LedgerRefunds {
  /// What the expense cost less every live refund made from it, or nil when the entry isn't a
  /// live expense. Refunds in another currency aren't counted, nor is `excluded`, the refund
  /// being corrected.
  public static func remaining(
    of transactionID: String, in transactions: [LedgerTransactionSnapshot],
    excluding excludedID: String? = nil
  ) throws -> CurrencyAmount? {
    guard
      let expense = transactions.first(where: { $0.id == transactionID })?.currentRevision,
      expense.lifecycle == .active, expense.draft.kind == .expense,
      let paid = expense.draft.effects.first?.amount
    else { return nil }
    var left = paid.amount
    for transaction in transactions
    where transaction.id != excludedID && transaction.currentRevision.lifecycle == .active
      && transaction.currentRevision.draft.refundedTransactionID == transactionID
    {
      for effect in transaction.currentRevision.draft.effects
      where effect.amount.unitCode == paid.unitCode {
        left = try left.subtracting(effect.amount.amount)
      }
    }
    let zero = try ExactDecimal("0")
    return try CurrencyAmount(unitCode: paid.unitCode, amount: max(left, zero))
  }
}
