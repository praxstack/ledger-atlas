import Foundation
import LedgerCore
import LedgerStore

/// What the Refund form asks for.
struct EntryRefundRequest: Equatable {
  /// Fixed for one form, so a repeated Save is the same refund.
  let submissionID: String
  /// The expense being paid back.
  let transactionID: String
  let accountID: String
  /// Nil refunds all that is left.
  let amount: ExactDecimal?
  let day: SourceLocalDate
  let note: String?
}

/// The accounts an entry form offers: open ones that aren't hidden, and any it already has.
/// With every open account hidden, all of them, so there is always one to choose.
enum EntryAccounts {
  static func choices(_ accounts: [LedgerAccount], keeping kept: Set<String> = [])
    -> [LedgerAccount]
  {
    let open = accounts.filter { $0.lifecycle == .active }
    let visible = open.contains { !$0.hidden } ? open.filter { !$0.hidden } : open
    let ids = Set(visible.map(\.id))
    return visible + accounts.filter { kept.contains($0.id) && !ids.contains($0.id) }
  }

  /// "Bank (INR)", and says when the account the entry has is closed.
  static func label(_ account: LedgerAccount) -> String {
    account.lifecycle == .active
      ? "\(account.name) (\(account.currencyUnit))"
      : "\(account.name) (\(account.currencyUnit), closed)"
  }
}

/// What the edit form holds as typed.
struct EntryEditFields: Equatable {
  var type: LedgerEntryType
  var amount: String
  var accountID: String
  var counterAccountID: String
  var received: String
  var categoryID: String?
  var day: SourceLocalDate
  var note: String

  /// The entry as it is. With amounts hidden the fields start empty, and an empty one keeps
  /// what the entry has.
  init(_ edit: LedgerEntryEdit, hidesAmounts: Bool) {
    type = edit.type
    amount = hidesAmounts ? "" : EntryAmount.text(edit.amount)
    accountID = edit.accountID
    counterAccountID = edit.counterAccountID ?? ""
    received = hidesAmounts ? "" : edit.received.map(EntryAmount.text) ?? ""
    categoryID = edit.categoryID
    day = edit.day
    note = edit.note ?? ""
  }

  enum Reading: Equatable {
    case edit(LedgerEntryEdit)
    case problem(String)
  }

  /// `original` with what was typed, or what is wrong with it.
  func reading(from original: LedgerEntryEdit, needsReceived: Bool, hidesAmounts: Bool) -> Reading {
    var edit = original
    edit.type = type
    edit.accountID = accountID
    edit.categoryID = categoryID
    edit.day = day
    // An untouched note is kept as it was, spaces and all.
    if note != original.note ?? "" {
      let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
      edit.note = trimmed.isEmpty ? nil : trimmed
    }
    if !(hidesAmounts && amount.isEmpty) {
      guard let value = EntryAmount.value(amount, unlessStill: original.amount) else { return .problem(EntryAmount.problem) }
      edit.amount = value
    }
    guard type == .transfer else { return .edit(edit) }
    edit.counterAccountID = counterAccountID
    guard needsReceived else {
      edit.received = nil
      return .edit(edit)
    }
    if hidesAmounts, received.isEmpty, original.received != nil { return .edit(edit) }
    guard let value = EntryAmount.value(received, unlessStill: original.received) else {
      return .problem(
        received.isEmpty
          ? "These accounts use different currencies. Enter the amount received too."
          : EntryAmount.problem)
    }
    edit.received = value
    return .edit(edit)
  }
}

/// Reads a typed amount for an entry.
enum EntryAmount {
  static let problem = "Write the amount as a number above zero, like 1,250 or 1250.50."

  /// How a field starts: a stored amount without a phone's binary tail. An amount smaller than
  /// any tail shows in full, since a field that says 0 could never be saved.
  static func text(_ stored: ExactDecimal) -> String {
    let shown = stored.withoutBinaryNoise
    return (shown.isPositive ? shown : stored).rawLiteral
  }

  /// What was typed, or `stored` exactly when the field still holds its text. Editing only a
  /// note must not change the amount, and refunding all that is left must not be a hair over it.
  static func value(_ text: String, unlessStill stored: ExactDecimal?) -> ExactDecimal? {
    if let stored, text == Self.text(stored) { return stored }
    return value(text)
  }

  static func value(_ text: String) -> ExactDecimal? {
    guard let literal = AmountInput.literal(text), let value = try? ExactDecimal(literal),
      value.isPositive
    else { return nil }
    return value
  }
}

/// What a form with this entry open can change, and what it says when it can't. Nothing is
/// written unless everything is right, so the form stays open with what was typed (#271).
extension LedgerJourney {
  nonisolated static let editSplitInstead =
    "This is one line of a split. Edit the split purchase instead, so its lines still add up."

  /// Saves an edit of a whole entry. Nil when it is saved, or why it isn't, in words.
  package func saveEdit(
    _ edit: LedgerEntryEdit, transactionID: String, expectedRevisionID: String,
    createdAt: UTCInstant, hidesAmounts: Bool = false
  ) -> String? {
    guard let snapshot, let entry = snapshot.transactions.first(where: { $0.id == transactionID })
    else { return "This transaction is no longer in the ledger." }
    guard !LedgerEntryEdit.isSplitLine(entry) else { return Self.editSplitInstead }
    let accounts = [edit.accountID, edit.type == .transfer ? edit.counterAccountID : nil]
      .compactMap { $0 }
    if let closed = Self.closedAccount(among: accounts, in: snapshot.accounts) { return closed }
    // A refund made from an expense pays back no more than it cost.
    if edit.type == .refund, let paidFor = entry.currentRevision.draft.refundedTransactionID,
      let problem = Self.refundProblem(
        edit.amount, accountID: edit.accountID, of: paidFor, excluding: transactionID,
        in: snapshot, hidesAmounts: hidesAmounts)
    {
      return problem
    }
    do {
      try editEntry(
        transactionID: transactionID, expectedRevisionID: expectedRevisionID, to: edit,
        createdAt: createdAt)
      return nil
    } catch {
      return Self.entryEditMessage(for: error)
    }
  }

  /// Records money back from an expense, filed under the same category with the same tags. Nil
  /// when it is saved, or why it isn't.
  func saveRefund(
    _ request: EntryRefundRequest, createdAt: UTCInstant, hidesAmounts: Bool = false
  ) -> String? {
    guard let snapshot,
      let expense = snapshot.transactions.first(where: { $0.id == request.transactionID })?
        .currentRevision,
      let left = try? LedgerRefunds.remaining(
        of: request.transactionID, in: snapshot.transactions)
    else { return "Only an open expense can be refunded." }
    if let closed = Self.closedAccount(among: [request.accountID], in: snapshot.accounts) {
      return closed
    }
    let amount = request.amount ?? left.amount
    if let problem = Self.refundProblem(
      amount, accountID: request.accountID, of: request.transactionID, excluding: nil,
      in: snapshot, hidesAmounts: hidesAmounts)
    {
      return problem
    }
    guard let account = snapshot.accounts.first(where: { $0.id == request.accountID }) else {
      return "Choose an account."
    }
    if request.amount == nil, account.currencyUnit != left.unitCode {
      return "\(account.name) uses \(account.currencyUnit). Enter the amount that came back in \(account.currencyUnit)."
    }
    do {
      _ = try createRefund(
        amount, into: account, categoryID: expense.draft.reportCategoryID,
        of: request.transactionID, note: request.note, day: request.day, createdAt: createdAt,
        submissionID: request.submissionID, tags: snapshot.tags(forRevision: expense.id))
      return nil
    } catch {
      return Self.entryEditMessage(for: error)
    }
  }

  @discardableResult
  package func createRefund(
    _ amount: ExactDecimal, into account: LedgerAccount, categoryID: String?,
    of transactionID: String? = nil, note: String?, day: SourceLocalDate, createdAt: UTCInstant,
    submissionID: String, tags: LedgerTagLinks = .empty
  ) throws -> LedgerTransactionRevision {
    try createTransaction(
      idempotencyKey: Self.nativeSubmissionKey(submissionID),
      draft: .refund(
        CurrencyAmount(unitCode: account.currencyUnit, amount: amount), into: account.id,
        categoryID: categoryID, of: transactionID, occurredAt: Self.nativeTemporal(on: day),
        note: note, origin: LedgerOrigin.macNative()),
      createdAt: createdAt, tags: tags)
  }

  private static func closedAccount(among ids: [String], in accounts: [LedgerAccount]) -> String? {
    guard let closed = accounts.first(where: { ids.contains($0.id) && $0.lifecycle != .active })
    else { return nil }
    return "\(closed.name) is closed. Choose an open account, or restore it in Accounts first."
  }

  /// Why `amount` is too much to pay back, or nil. Money that comes back in another currency
  /// can't be compared, so it is taken as typed.
  private static func refundProblem(
    _ amount: ExactDecimal, accountID: String, of expenseID: String, excluding ownID: String?,
    in snapshot: LedgerStore.LedgerReadSnapshot, hidesAmounts: Bool
  ) -> String? {
    guard
      let left = try? LedgerRefunds.remaining(
        of: expenseID, in: snapshot.transactions, excluding: ownID),
      snapshot.accounts.first(where: { $0.id == accountID })?.currencyUnit == left.unitCode,
      amount > left.amount
    else { return nil }
    guard left.amount.isPositive else { return "This expense is already refunded in full." }
    return hidesAmounts
      ? "That is more than is left to refund."
      : "Only \(LedgerDisplayFormatter(locale: .current).amount(left)) is left to refund."
  }

  nonisolated static func entryEditMessage(for error: any Error) -> String {
    switch error {
    case LedgerEntryEditError.sameAccount: "Choose two different accounts."
    case LedgerEntryEditError.unknownAccount: "Choose an account."
    case LedgerEntryEditError.amountNotPositive: "The amount must be more than zero."
    case LedgerEntryEditError.receivedAmountMissing:
      "These accounts use different currencies. Enter the amount received too."
    case LedgerStore.Error.revisionConflict:
      "This transaction changed since you opened it. Close this form and edit it again."
    default: FormText.notSaved(for: error)
    }
  }
}
