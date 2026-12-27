import LedgerCore
import SwiftUI

/// What the Accounts screen needs for cards that are paid once a month (#174).
struct CardStatementActions {
  var statements: [LedgerAccountStatement] = []
  var categories: [LedgerCategory] = []
  var today = EntryDateField.today()
  /// Saves an account's statement days, or takes them away for nil. Answers why it couldn't.
  var save: (LedgerAccountStatement?, String) -> String? = { _, _ in FormText.notSaved }
  /// Records a payment as a transfer, or says why it can't be saved.
  var pay: (NativeTransferEntry) -> String? = { _ in FormText.notSaved }
}

/// What an account's row says and offers about its card statement.
struct CardStatementLine {
  let status: LedgerStatementStatus?
  let hasStatement: Bool
  let edit: () -> Void
  let pay: (() -> Void)?
}

enum CardStatementSheet: Identifiable {
  case days(LedgerAccount, LedgerAccountStatement?)
  case payment(LedgerAccount, LedgerAccountStatement?, LedgerStatementStatus)

  var id: String {
    switch self {
    case .days(let account, _): "days:\(account.id)"
    case .payment(let account, _, _): "payment:\(account.id)"
    }
  }
}

struct CardStatementSheets: ViewModifier {
  @Binding var sheet: CardStatementSheet?
  let accounts: [LedgerAccount]
  let cards: CardStatementActions
  @Environment(\.ledgerFormatter) private var formatter

  func body(content: Content) -> some View {
    content.sheet(item: $sheet) { sheet in
      switch sheet {
      case .days(let account, let statement):
        CardStatementForm(
          account: account, statement: statement, accounts: accounts,
          onSave: { cards.save($0, account.id) })
      case .payment(let account, let statement, let status):
        NativeTransferForm(
          title: "Pay \(account.name)", accounts: accounts, categories: cards.categories,
          prefilled: .payment(
            of: status, from: statement?.paymentAccountID, accounts: accounts, day: cards.today,
            hidesAmounts: formatter.hidesAmounts),
          onSave: cards.pay)
      }
    }
  }
}

/// When a card's statement closes and when it is due.
private struct CardStatementForm: View {
  let account: LedgerAccount
  let accounts: [LedgerAccount]
  let hasStatement: Bool
  /// Nil once saved, or why it wasn't.
  let onSave: (LedgerAccountStatement?) -> String?
  @Environment(\.dismiss) private var dismiss
  @State private var fields: CardStatementFields
  @State private var problem: String?

  init(
    account: LedgerAccount, statement: LedgerAccountStatement?, accounts: [LedgerAccount],
    onSave: @escaping (LedgerAccountStatement?) -> String?
  ) {
    self.account = account
    self.accounts = accounts
    self.onSave = onSave
    hasStatement = statement != nil
    _fields = State(initialValue: statement.map(CardStatementFields.init) ?? CardStatementFields())
  }

  private var payers: [LedgerAccount] {
    EntryAccounts.choices(accounts, keeping: Set([fields.paymentAccountID]))
      .filter { $0.id != account.id }
  }

  var body: some View {
    LedgerFormSheet("Statement of \(account.name)", width: 440, problem: problem, save: save) {
      dayPicker("Closes on day", selection: $fields.closingDay)
      dayPicker("Payment due on day", selection: $fields.dueDay)
      Picker("Paid from", selection: $fields.paymentAccountID) {
        Text("Ask each time").tag("")
        ForEach(payers, id: \.id) { Text(EntryAccounts.label($0)).tag($0.id) }
      }
      LedgerFormNote(
        "Both days are on the card's statement. In a shorter month, day 29, 30 or 31 means its last day."
      )
      if hasStatement {
        Button("Remove statement days", role: .destructive) { finish(onSave(nil)) }
          .buttonStyle(LedgerDestructiveButtonStyle())
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func dayPicker(_ title: String, selection: Binding<Int>) -> some View {
    Picker(title, selection: selection) {
      ForEach(1...31, id: \.self) { Text(String($0)).tag($0) }
    }
  }

  private func save() {
    switch fields.reading(accountID: account.id) {
    case .problem(let text): problem = text
    case .value(let statement): finish(onSave(statement))
    }
  }

  private func finish(_ failure: String?) {
    problem = failure
    if failure == nil { dismiss() }
  }
}
