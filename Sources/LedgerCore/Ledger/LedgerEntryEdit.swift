import Foundation

/// What an entry form calls an entry. A refund is stored as an adjustment (see `LedgerRefund`),
/// so the stored kind alone can't name it.
public enum LedgerEntryType: String, CaseIterable, Sendable {
  case expense, income, refund, transfer, adjustment

  public init(_ draft: LedgerTransactionDraft) {
    switch draft.kind {
    case .income: self = .income
    case .expense: self = .expense
    case .transfer: self = .transfer
    case .adjustment: self = draft.isRefund ? .refund : .adjustment
    }
  }

  public var title: String { rawValue.capitalized }

  /// The stored kind.
  public var kind: LedgerTransactionKind {
    switch self {
    case .expense: .expense
    case .income: .income
    case .refund, .adjustment: .adjustment
    case .transfer: .transfer
    }
  }

  /// The kind of category an entry of this type is filed under; nil for a transfer.
  public var categoryKind: LedgerCategoryKind? {
    switch self {
    case .expense, .refund: .expense
    case .income: .income
    case .adjustment: .neutral
    case .transfer: nil
    }
  }
}

public enum LedgerEntryEditError: Error, Equatable, Sendable {
  case unknownAccount
  case sameAccount
  case amountNotPositive
  /// A transfer between two currencies needs both amounts.
  case receivedAmountMissing
  /// A transfer stays a transfer, and an adjustment an adjustment.
  case typeCannotChange
}

/// Everything about an entry a person can correct, changed together as one revision (#271).
public struct LedgerEntryEdit: Equatable, Sendable {
  public var type: LedgerEntryType
  /// For a transfer, the account the money left.
  public var accountID: String
  /// In the account's currency; for a transfer, what left.
  public var amount: ExactDecimal
  /// The account a transfer reached.
  public var counterAccountID: String?
  /// What arrived, when a transfer's accounts use different currencies.
  public var received: ExactDecimal?
  public var categoryID: String?
  public var day: SourceLocalDate
  public var note: String?

  /// The entry as it is now.
  public init(_ draft: LedgerTransactionDraft) {
    let movement = draft.movement
    type = LedgerEntryType(draft)
    accountID = movement[0].accountID
    amount = movement[0].amount.amount
    let arrived = movement.count > 1 ? movement[1] : nil
    counterAccountID = arrived?.accountID
    received = arrived.flatMap {
      $0.amount.unitCode == movement[0].amount.unitCode ? nil : $0.amount.amount
    }
    categoryID = draft.reportCategoryID
    day = draft.occurredAt.localDay
    note = draft.note
  }

  /// Whether an entry's type can change. Transfers and adjustments are recorded differently, an
  /// installment payment is always spending, and so is a transfer's fee.
  public static func allowsTypeChange(_ entry: LedgerTransactionSnapshot) -> Bool {
    let draft = entry.currentRevision.draft
    let type = LedgerEntryType(draft)
    return type != .transfer && type != .adjustment
      && !draft.sourceLiterals.contains { $0.field.hasPrefix("installment.") }
      && !isSplitLine(entry)
      && !entry.links.contains { $0.kind != .recurring && $0.kind != .split }
  }

  /// A split's lines are corrected together, in the split's own form.
  public static func isSplitLine(_ entry: LedgerTransactionSnapshot) -> Bool {
    entry.links.contains { $0.kind == .split } && !entry.currentRevision.draft.isWholeAgain
  }

  /// `current` with this edit made. Everything the edit doesn't name is kept: what ties the entry
  /// to a recurring rule, an installment plan or the expense it refunds, and tags kept as
  /// literals. Import receipt markers stay on the imported revision, as for any correction.
  /// The date is left to the caller, because other entries can move with it.
  package func draft(
    correcting current: LedgerTransactionDraft, accounts: [LedgerAccount]
  ) throws -> LedgerTransactionDraft {
    let before = LedgerEntryType(current)
    let fixed: Set<LedgerEntryType> = [.transfer, .adjustment]
    guard before == type || (!fixed.contains(before) && !fixed.contains(type)) else {
      throw LedgerEntryEditError.typeCannotChange
    }
    func unit(_ id: String?) throws -> String {
      guard let account = accounts.first(where: { $0.id == id }) else {
        throw LedgerEntryEditError.unknownAccount
      }
      return account.currencyUnit
    }
    let zero = try ExactDecimal("0")
    guard amount > zero else { throw LedgerEntryEditError.amountNotPositive }
    let sent = try CurrencyAmount(unitCode: unit(accountID), amount: amount)
    var literals = current.sourceLiterals.filter { !$0.field.hasPrefix("import.") }
    if categoryID != current.categoryID || type == .refund {
      literals.removeAll { $0.field == LedgerTransactionDraft.mergeDestinationField }
    }
    var rounding = current.roundingPolicy
    var effects: [LedgerTransactionEffect]

    if type == .transfer {
      guard let counterAccountID else { throw LedgerEntryEditError.unknownAccount }
      guard counterAccountID != accountID else { throw LedgerEntryEditError.sameAccount }
      let counterUnit = try unit(counterAccountID)
      let arrived: CurrencyAmount
      if counterUnit == sent.unitCode {
        arrived = sent
      } else {
        guard let received else { throw LedgerEntryEditError.receivedAmountMissing }
        guard received > zero else { throw LedgerEntryEditError.amountNotPositive }
        arrived = try CurrencyAmount(unitCode: counterUnit, amount: received)
      }
      effects = [
        try .init(accountID: accountID, direction: .decrease, amount: sent),
        try .init(accountID: counterAccountID, direction: .increase, amount: arrived),
      ]
      // The recorded rate describes these two amounts, so it lasts as long as they do.
      if current.movement.map(\.amount) != [sent, arrived] {
        literals.removeAll { $0.field.hasPrefix("conversion.") }
        if arrived.unitCode != sent.unitCode {
          let scale = 10
          let conversion = try LedgerConversion(
            sourceAmount: sent, convertedAmount: arrived,
            rate: LedgerConversion.impliedRate(
              sourceAmount: sent, convertedAmount: arrived, scale: scale),
            rateScale: scale, rounding: .halfEven)
          literals += try conversion.literals
          rounding = conversion.rounding
        }
      }
    } else {
      let direction: LedgerEffectDirection =
        switch type {
        case .income, .refund: .increase
        case .adjustment: current.effects[0].direction
        case .expense, .transfer: .decrease
        }
      effects = [try .init(accountID: accountID, direction: direction, amount: sent)]
    }

    if type == .refund {
      literals =
        before == .refund
        ? try LedgerTransactionDraft.refundLiterals(literals, categoryID: categoryID)
        : literals + [try LedgerTransactionDraft.refundLiteral(categoryID: categoryID)]
    } else {
      literals.removeAll { $0.field.hasPrefix("refund.") }
    }
    return try LedgerTransactionDraft(
      effects: effects, categoryID: type == .refund || type == .transfer ? nil : categoryID,
      kind: type.kind, occurredAt: current.occurredAt, note: note, roundingPolicy: rounding,
      sourceLiterals: literals, origin: current.origin)
  }
}

extension LedgerTransactionDraft {
  /// The category an imported entry followed automatically during a merge.
  package static let mergeDestinationField = "category.mergedInto"

  /// Marks an entry whose split was undone. Its links to the closed lines stay in the ledger, as
  /// all links do, so the entry itself says that it no longer belongs to a split.
  package static let wholeAgainField = "split.undone"

  package var isWholeAgain: Bool {
    sourceLiterals.contains { $0.field == Self.wholeAgainField }
  }

  package var isSplitLineDraft: Bool { splitPurchaseID != nil }

  /// The split purchase this entry is a line of.
  package var splitPurchaseID: String? {
    sourceLiterals.first { $0.field == "split.purchaseID" }?.literal
  }

  /// The draft with the mark, or without it.
  package func markedWholeAgain(_ whole: Bool) throws -> LedgerTransactionDraft {
    guard whole != isWholeAgain else { return self }
    var literals = sourceLiterals.filter { $0.field != Self.wholeAgainField }
    if whole { literals.append(try LedgerSourceLiteral(field: Self.wholeAgainField, literal: "1")) }
    return try LedgerTransactionDraft(
      effects: effects, categoryID: categoryID, kind: kind, occurredAt: occurredAt, note: note,
      roundingPolicy: roundingPolicy, sourceLiterals: literals, origin: origin)
  }
}
