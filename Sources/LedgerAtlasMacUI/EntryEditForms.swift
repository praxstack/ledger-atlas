import LedgerCore
import LedgerStore
import SwiftUI

struct EntryAccountPicker: View {
  let title: String
  let accounts: [LedgerAccount]
  @Binding var selection: String

  var body: some View {
    Picker(title, selection: $selection) {
      ForEach(accounts, id: \.id) { account in
        Text(EntryAccounts.label(account)).tag(account.id)
      }
    }
  }
}

/// The categories of the right kind, and the one the entry has even when it was closed since.
struct EntryCategoryPicker: View {
  let categories: [LedgerCategory]
  let kind: LedgerCategoryKind
  /// The category the entry has now.
  var kept: String? = nil
  @Binding var selection: String?

  static func choices(_ categories: [LedgerCategory], kind: LedgerCategoryKind, keeping kept: String?)
    -> [LedgerCategory]
  {
    categories.filter {
      $0.kind == kind && (($0.lifecycle == .active && !$0.hidden) || $0.id == kept)
    }.sorted { $0.name < $1.name }
  }

  var body: some View {
    Picker("Category", selection: $selection) {
      Text("No category").tag(String?.none)
      ForEach(Self.choices(categories, kind: kind, keeping: kept), id: \.id) { category in
        Text(CategoryPresentation.label(category, in: categories)).tag(Optional(category.id))
      }
    }
  }
}

/// Corrects everything about an entry in one place (#271).
struct EditEntryForm: View {
  let entry: LedgerTransactionSnapshot
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  /// What moves with the entry's date, in words.
  let companion: String?
  /// Nil once saved, or why it wasn't.
  /// Gets the revision the form was opened on, so a change made meanwhile is never undone.
  let onSave: (String, LedgerEntryEdit) -> String?
  private let original: LedgerEntryEdit
  private let allowsTypeChange: Bool
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var fields: EntryEditFields
  @State private var openedRevisionID: String
  @State private var problem: String?

  init(
    entry: LedgerTransactionSnapshot, accounts: [LedgerAccount], categories: [LedgerCategory],
    transactions: [LedgerTransactionSnapshot], hidesAmounts: Bool,
    onSave: @escaping (String, LedgerEntryEdit) -> String?
  ) {
    self.entry = entry
    self.accounts = accounts
    self.categories = categories
    self.onSave = onSave
    companion = ChangeDateForm.companion(of: entry, in: transactions)
    let original = LedgerEntryEdit(entry.currentRevision.draft)
    self.original = original
    allowsTypeChange = LedgerEntryEdit.allowsTypeChange(entry)
    _fields = State(initialValue: EntryEditFields(original, hidesAmounts: hidesAmounts))
    _openedRevisionID = State(initialValue: entry.currentRevision.id)
  }

  private var accountChoices: [LedgerAccount] {
    EntryAccounts.choices(
      accounts, keeping: [original.accountID, original.counterAccountID ?? original.accountID])
  }

  private func unit(_ id: String) -> String? { accounts.first { $0.id == id }?.currencyUnit }

  private var needsReceived: Bool {
    fields.type == .transfer && unit(fields.accountID) != unit(fields.counterAccountID)
  }

  var body: some View {
    LedgerFormSheet(
      "Edit \(original.type.rawValue)", width: 460, problem: problem, save: save
    ) {
      if allowsTypeChange {
        Picker("Type", selection: $fields.type) {
          ForEach([LedgerEntryType.expense, .income, .refund], id: \.self) {
            Text($0.title).tag($0)
          }
        }
      }
      if fields.type == .transfer {
        transferFields
      } else {
        amountField("Amount", $fields.amount)
        EntryAccountPicker(
          title: "Account", accounts: accountChoices, selection: $fields.accountID)
        if let kind = fields.type.categoryKind {
          EntryCategoryPicker(
            categories: categories, kind: kind, kept: original.categoryID,
            selection: $fields.categoryID)
        }
      }
      EntryDateField(day: $fields.day)
      if let companion, fields.day != original.day { LedgerFormNote(companion) }
      TextField("Note (optional)", text: $fields.note)
      LedgerFormNote("The earlier version stays in the entry's history.")
    }
    .onChange(of: fields.type) { _, type in dropCategoryThatNoLongerFits(type) }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var transferFields: some View {
    EntryAccountPicker(
      title: "From account", accounts: accountChoices, selection: $fields.accountID)
    EntryAccountPicker(
      title: "To account", accounts: accountChoices, selection: $fields.counterAccountID)
    amountField("Amount sent", $fields.amount)
    if needsReceived { amountField("Amount received", $fields.received) }
  }

  private func amountField(_ title: String, _ text: Binding<String>) -> some View {
    TextField(
      title, text: text,
      prompt: formatter.hidesAmounts ? Text("Leave empty to keep the amount") : nil)
  }

  private func dropCategoryThatNoLongerFits(_ type: LedgerEntryType) {
    guard let kind = type.categoryKind, let id = fields.categoryID,
      categories.first(where: { $0.id == id })?.kind != kind
    else { return }
    fields.categoryID = nil
  }

  private func save() {
    switch fields.reading(
      from: original, needsReceived: needsReceived, hidesAmounts: formatter.hidesAmounts)
    {
    case .problem(let text): problem = text
    case .edit(let edit):
      problem = onSave(openedRevisionID, edit)
      if problem == nil { dismiss() }
    }
  }
}

/// Money back from an expense (#269).
struct RefundForm: View {
  let accounts: [LedgerAccount]
  /// What the expense was, in words.
  let title: String
  let left: CurrencyAmount
  let onSave: (EntryRefundRequest) -> String?
  private let transactionID: String
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var submissionID = UUID().uuidString
  @State private var amount: String
  @State private var accountID: String
  @State private var day = EntryDateField.today()
  @State private var note = ""
  @State private var problem: String?

  /// Nil when the entry isn't an open expense with something left to refund.
  init?(
    entry: LedgerTransactionSnapshot, accounts: [LedgerAccount], categories: [LedgerCategory],
    transactions: [LedgerTransactionSnapshot], hidesAmounts: Bool,
    onSave: @escaping (EntryRefundRequest) -> String?
  ) {
    guard let left = try? LedgerRefunds.remaining(of: entry.id, in: transactions),
      let paidFrom = entry.currentRevision.draft.effects.first?.accountID
    else { return nil }
    let draft = entry.currentRevision.draft
    self.accounts = accounts
    self.left = left
    self.onSave = onSave
    transactionID = entry.id
    let category = draft.categoryID.flatMap { id in categories.first { $0.id == id }?.name }
    title = [category, draft.note].compactMap { $0 }.joined(separator: ", ")
    _amount = State(
      initialValue: hidesAmounts || !left.amount.isPositive ? "" : EntryAmount.text(left.amount))
    let choices = EntryAccounts.choices(accounts)
    _accountID = State(
      initialValue: (choices.first { $0.id == paidFrom } ?? choices.first)?.id ?? "")
  }

  var body: some View {
    LedgerFormSheet(
      "Refund", confirm: "Save Refund", canConfirm: !accountID.isEmpty, problem: problem, save: save
    ) {
      if !title.isEmpty { LedgerFormNote("For \(title)") }
      TextField(
        "Amount", text: $amount,
        prompt: formatter.hidesAmounts ? Text("Leave empty for all that is left") : nil)
      EntryAccountPicker(
        title: "Into account", accounts: EntryAccounts.choices(accounts), selection: $accountID)
      EntryDateField(day: $day)
      TextField("Note (optional)", text: $note)
      LedgerFormNote("Takes this off what you spent in its category. It isn't counted as income.")
    }
    .accessibilityElement(children: .contain)
  }

  private func save() {
    var value: ExactDecimal?
    if !(formatter.hidesAmounts && amount.isEmpty) {
      value = EntryAmount.value(amount, unlessStill: left.amount)
      guard value != nil else {
        problem = EntryAmount.problem
        return
      }
    }
    let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
    problem = onSave(
      EntryRefundRequest(
        submissionID: submissionID, transactionID: transactionID, accountID: accountID,
        amount: value, day: day, note: trimmed.isEmpty ? nil : trimmed))
    if problem == nil { dismiss() }
  }
}

/// Which form is open on which entry.
enum EntrySheet: Identifiable, Equatable {
  case edit(String)
  case refund(String)
  case split(String)

  var id: String {
    switch self {
    case .edit(let id): "edit-\(id)"
    case .refund(let id): "refund-\(id)"
    case .split(let id): "split-\(id)"
    }
  }
}

/// The edit and refund forms over the entry list.
struct EntrySheets: ViewModifier {
  @Binding var sheet: EntrySheet?
  let transactions: [LedgerTransactionSnapshot]
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  /// (transaction ID, revision the form was opened on, the edit).
  let saveEdit: (String, String, LedgerEntryEdit) -> String?
  let saveRefund: (EntryRefundRequest) -> String?
  let saveSplit: (LedgerTransactionRevision, LedgerSplitDraft) -> String?
  @Environment(\.ledgerFormatter) private var formatter

  func body(content: Content) -> some View {
    content.sheet(item: $sheet) { sheet in
      switch sheet {
      case .edit(let id):
        if let entry = transactions.first(where: { $0.id == id }) {
          EditEntryForm(
            entry: entry, accounts: accounts, categories: categories, transactions: transactions,
            hidesAmounts: formatter.hidesAmounts, onSave: { saveEdit(id, $0, $1) })
        }
      case .refund(let id):
        if let entry = transactions.first(where: { $0.id == id }) {
          RefundForm(
            entry: entry, accounts: accounts, categories: categories, transactions: transactions,
            hidesAmounts: formatter.hidesAmounts, onSave: saveRefund)
        }
      case .split(let id):
        if let entry = transactions.first(where: { $0.id == id })?.currentRevision {
          SplitPurchaseForm(
            accounts: accounts, categories: categories, splitting: entry,
            onSave: { saveSplit(entry, $0) })
        }
      }
    }
  }
}
