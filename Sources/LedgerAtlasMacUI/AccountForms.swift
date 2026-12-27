import CryptoKit
import LedgerCore
import SwiftUI

/// The title every small form starts with, so a sheet says what it is about to do.
struct LedgerFormTitle: View {
  let text: String
  init(_ text: String) { self.text = text }

  var body: some View {
    Text(text)
      .font(LedgerTheme.Typeface.cardTitle)
      .foregroundStyle(LedgerTheme.ink)
      .accessibilityAddTraits(.isHeader)
  }
}

/// A line under a form's fields: what a value means, or why the form can't be saved yet.
struct LedgerFormNote: View {
  let text: String
  let isProblem: Bool
  init(_ text: String, isProblem: Bool = false) {
    self.text = text
    self.isProblem = isProblem
  }

  var body: some View {
    Text(text)
      .font(LedgerTheme.Typeface.caption)
      .foregroundStyle(isProblem ? LedgerTheme.negative : LedgerTheme.inkSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// What an account starts with: the money in it, or owed on it, on a day.
struct OpeningBalance: Equatable {
  let amount: ExactDecimal
  let day: SourceLocalDate
}

struct AccountForm: View {
  let accounts: [LedgerAccount]
  let groups: [LedgerAccountGroup]
  let onSave: (LedgerAccount, OpeningBalance?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var currency: String
  @State private var groupID: String?
  @State private var variant: LedgerAccountVariant = .standard
  @State private var includeInTotals = true
  @State private var balance = ""
  @State private var side = AccountBalanceSide.holds
  @State private var sideChosen = false
  @State private var day = EntryDateField.today()

  init(
    accounts: [LedgerAccount], groups: [LedgerAccountGroup],
    onSave: @escaping (LedgerAccount, OpeningBalance?) -> Void
  ) {
    self.accounts = accounts
    self.groups = groups
    self.onSave = onSave
    _currency = State(initialValue: NewAccountDefaults.currency(accounts: accounts))
  }

  var body: some View {
    Form {
      LedgerFormTitle("New account")
      TextField("Account name", text: $name)
      TextField("Currency code", text: $currency)
      if let problem = currencyProblem { LedgerFormNote(problem, isProblem: true) }
      Picker("Group", selection: $groupID) {
        Text("No group").tag(String?.none)
        ForEach(groups.filter { $0.lifecycle == .active }, id: \.id) { group in
          Text(group.name).tag(Optional(group.id))
        }
      }
      Picker("Account type", selection: $variant) {
        ForEach(LedgerAccountVariant.allCases, id: \.self) {
          Text(AccountRow.kindLabel($0)).tag($0)
        }
      }
      balanceFields
      Toggle("Include in totals", isOn: $includeInTotals)
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Create") { create() }
          .keyboardShortcut(.defaultAction)
          .disabled(trimmedName.isEmpty || currencyProblem != nil || balanceProblem != nil)
      }
    }
    .padding(20)
    .frame(width: 420)
    .onChange(of: variant) { _, new in
      if !sideChosen { side = AccountBalanceSide.usual(for: new) }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var balanceFields: some View {
    TextField("Opening balance (optional)", text: $balance)
    if !balance.isEmpty {
      BalanceSidePicker(
        side: Binding(
          get: { side },
          set: {
            side = $0
            sideChosen = true
          }))
      EntryDateField("Balance on", day: $day)
    }
    if let problem = balanceProblem {
      LedgerFormNote(problem, isProblem: true)
    } else {
      LedgerFormNote("What the account held or owed before the first entry you add. It isn't income or spending.")
    }
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var unit: String {
    currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
  }
  private var currencyProblem: String? {
    guard !unit.isEmpty else { return "Enter a currency code, like INR or USD." }
    guard (try? CurrencyAmount(unitCode: unit, amount: ExactDecimal("0"))) != nil else {
      return "Use a currency code, like INR or USD."
    }
    return nil
  }
  private var balanceProblem: String? {
    let typed = balance.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !typed.isEmpty, side.balance(typed) == nil else { return nil }
    return BalanceSidePicker.notANumber
  }

  private func create() {
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.account(origin: origin, localKey: Self.generatedID()),
      let account = try? LedgerAccount(
        id: id, name: trimmedName, currencyUnit: unit, origin: origin,
        groupID: groupID, includeInTotals: includeInTotals, variant: variant)
    else { return }
    // Trimmed the way `balanceProblem` reads it, so a pasted space can't drop the balance.
    let typed = balance.trimmingCharacters(in: .whitespacesAndNewlines)
    onSave(account, side.balance(typed).map { OpeningBalance(amount: $0, day: day) })
    dismiss()
  }

  private static func generatedID() -> String {
    SHA256.hash(data: Data("ledger-atlas/account/\(UUID().uuidString)".utf8))
      .map { String(format: "%02x", $0) }.joined()
  }
}

struct BalanceSidePicker: View {
  static let notANumber = "Write the balance as a number, like 1250 or 1,250.50."
  @Binding var side: AccountBalanceSide

  var body: some View {
    Picker("This is", selection: $side) {
      Text("Money in the account").tag(AccountBalanceSide.holds)
      Text("Money owed").tag(AccountBalanceSide.owes)
    }
  }
}

/// Makes an account match what the bank says, by recording the difference.
struct SetBalanceForm: View {
  let account: LedgerAccount
  /// The balance as of today, which the Accounts screen shows.
  let current: CurrencyAmount
  let onSave: (ExactDecimal) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var balance = ""
  @State private var side: AccountBalanceSide

  init(account: LedgerAccount, current: CurrencyAmount, onSave: @escaping (ExactDecimal) -> Void) {
    self.account = account
    self.current = current
    self.onSave = onSave
    let usual = AccountBalanceSide.usual(for: account.variant)
    _side = State(
      initialValue: current.amount.isNegative ? .owes : current.amount.isPositive ? .holds : usual)
  }

  var body: some View {
    Form {
      LedgerFormTitle("Set balance of \(account.name)")
      LabeledContent("Balance now", value: formatter.parts(current).text)
      TextField("Correct balance", text: $balance)
      BalanceSidePicker(side: $side)
      note
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Save") {
          if let target { onSave(target) }
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(difference == nil)
      }
    }
    .padding(20)
    .frame(width: 420)
    .accessibilityElement(children: .contain)
  }

  private var target: ExactDecimal? { side.balance(balance) }

  /// Nil when there is nothing to record: no amount yet, or the balance is right already.
  private var difference: CurrencyAmount? {
    guard let target, let change = try? target.subtracting(current.amount),
      change.isPositive || change.isNegative
    else { return nil }
    return try? CurrencyAmount(unitCode: account.currencyUnit, amount: change)
  }

  @ViewBuilder private var note: some View {
    if let difference {
      LedgerFormNote(
        "Adds a correction of \(formatter.parts(difference, sign: .always).text) dated today. It isn't income or spending.")
    } else if target != nil {
      LedgerFormNote("The balance is already this amount.")
    } else if balance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      LedgerFormNote("Entries already in the account stay as they are.")
    } else {
      LedgerFormNote(BalanceSidePicker.notANumber, isProblem: true)
    }
  }
}

/// The Accounts screen's Set Balance form and its question before closing an account that still
/// holds or owes money. A modifier of its own keeps the screen's body quick to type-check.
struct AccountBalanceSheets: ViewModifier {
  @Binding var settingBalance: AccountsView.AccountWithBalance?
  @Binding var closing: AccountsView.AccountWithBalance?
  let setBalance: (LedgerAccount, ExactDecimal) -> Void
  let saveAccount: (LedgerAccount) -> Void
  @Environment(\.ledgerFormatter) private var formatter

  func body(content: Content) -> some View {
    content
      .sheet(item: $settingBalance) { item in
        SetBalanceForm(account: item.account, current: item.balance) {
          setBalance(item.account, $0)
        }
      }
      .confirmationDialog(
        "Close an account that isn't empty?",
        isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
        presenting: closing
      ) { item in
        Button("Close \(item.account.name)") {
          if let closed = item.account.changing(lifecycle: .tombstoned) { saveAccount(closed) }
          closing = nil
        }
        Button("Cancel", role: .cancel) { closing = nil }
      } message: { item in
        Text(
          AccountsView.closingMessage(
            account: item.account, balance: item.balance, formatter))
      }
  }
}
