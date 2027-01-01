import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

struct AccountsView: View {
  @Environment(\.ledgerFormatter) private var formatter
  let state: LedgerSession.State
  let rows: [LedgerJourney.SurfaceRow]
  let accounts: [LedgerAccount]
  let groups: [LedgerAccountGroup]
  let transactions: [LedgerTransactionSnapshot]
  /// Balances are as of this day: an entry dated later isn't counted until then (#264).
  let today: SourceLocalDate
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  let saveAccount: (LedgerAccount) -> Void
  let setBalance: (LedgerAccount, ExactDecimal) -> Void
  let saveGroup: (LedgerAccountGroup) -> Void
  let createAccount: (LedgerAccount, OpeningBalance?) -> Void
  let createGroup: (LedgerAccountGroup) -> Void
  /// Card statement days and what they can do (#174).
  var cards = CardStatementActions()
  let open: () -> Void
  @State private var showingAccountForm = false
  @State private var showingGroupForm = false
  @State private var editingAccount: LedgerAccount?
  @State private var renamingGroup: LedgerAccountGroup?
  /// New account was pressed on the empty screen: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false
  @State private var settingBalance: AccountWithBalance?
  @State private var closing: AccountWithBalance?
  @State private var cardSheet: CardStatementSheet?

  /// An account and what it holds today, for the forms that need both.
  struct AccountWithBalance: Identifiable {
    let account: LedgerAccount
    let balance: CurrencyAmount
    var id: String { account.id }
  }

  var body: some View {
    let sheet = try? LedgerAccountBalanceSheet(
      accounts: accounts, transactions: transactions, through: today)
    let orderedGroups = Self.sortedGroups(groups)
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      if !accounts.isEmpty {
        if let sheet {
          AccountTotalsSummary(sheet: sheet)
            .padding(.horizontal, LedgerTheme.Space.xxl)
        }
        List {
          ForEach(Array(orderedGroups.enumerated()), id: \.element.id) { index, group in
            let members = Self.sortedAccounts(accounts.filter { $0.groupID == group.id })
            Section {
              ForEach(Array(members.enumerated()), id: \.element.id) { position, account in
                accountRow(account, balance: sheet?.balances[account.id], in: members, at: position)
              }
              if members.isEmpty {
                Text(isEditing ? "No accounts yet. Edit an account to move it here." : "No accounts yet")
                  .font(LedgerTheme.Typeface.secondary)
                  .foregroundStyle(LedgerTheme.inkTertiary)
              }
            } header: {
              AccountGroupHeader(
                group: group, subtotal: sheet?.groupTotals[group.id] ?? [:],
                isEditing: isEditing, save: saveGroup,
                rename: { renamingGroup = group },
                moveUp: index > 0 ? { move(group, in: orderedGroups, by: -1) } : nil,
                moveDown: index < orderedGroups.count - 1
                  ? { move(group, in: orderedGroups, by: 1) } : nil)
                .ledgerPinnedHeader()
            }
          }
          let ungrouped = Self.sortedAccounts(accounts.filter { $0.groupID == nil })
          if !ungrouped.isEmpty {
            Section {
              ForEach(Array(ungrouped.enumerated()), id: \.element.id) { position, account in
                accountRow(account, balance: sheet?.balances[account.id], in: ungrouped, at: position)
              }
            } header: {
              // Without groups there is nothing for these to be outside of.
              if !orderedGroups.isEmpty {
                HStack {
                  Text("Not in a group")
                  Spacer()
                  Text(AccountAmountText.subtotal(sheet?.groupTotals[nil] ?? [:], formatter))
                    .monospacedDigit()
                }
                .foregroundStyle(LedgerTheme.inkSecondary)
                .ledgerPinnedHeader()
                .accessibilityElement(children: .combine)
              }
            }
          }
        }
      } else if !rows.isEmpty {
        LedgerSurfaceRowList(rows: rows)
      } else {
        emptyContent
      }
      if showsActionBar {
        LedgerActionBar {
          if isEditing, hasContent {
            Button("New account") { showingAccountForm = true }
              .buttonStyle(LedgerPrimaryButtonStyle())
            Button("New group") { showingGroupForm = true }
              .buttonStyle(LedgerSecondaryButtonStyle())
              .accessibilityLabel("New account group")
          }
          LedgerStatusLine(failure: lastFailure)
        }
      }
    }
    .ledgerEditToolbar(
      "accounts", isShown: !isEditing && hasContent, begin: beginEditing)
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { showingAccountForm = true }
    .navigationTitle("Accounts")
    .sheet(isPresented: $showingAccountForm) {
      AccountForm(accounts: accounts, groups: groups, onSave: { account, opening in
        createAccount(account, opening)
        showingAccountForm = false
      })
    }
    .modifier(
      AccountBalanceSheets(
        settingBalance: $settingBalance, closing: $closing, setBalance: setBalance,
        saveAccount: saveAccount))
    .modifier(CardStatementSheets(sheet: $cardSheet, accounts: accounts, cards: cards))
    .sheet(isPresented: $showingGroupForm) {
      AccountGroupForm(onSave: { group in
        createGroup(group)
        showingGroupForm = false
      })
    }
    .sheet(isPresented: Binding(
      get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
      if let renamingGroup {
        AccountGroupForm(group: renamingGroup, onSave: { revised in
          saveGroup(revised)
          self.renamingGroup = nil
        })
      }
    }
    .sheet(isPresented: Binding(
      get: { editingAccount != nil }, set: { if !$0 { editingAccount = nil } })) {
      if let editingAccount {
        AccountEditForm(account: editingAccount, groups: groups) { revised in
          saveAccount(revised)
          self.editingAccount = nil
        }
      }
    }
  }

  private var hasContent: Bool { !accounts.isEmpty || !rows.isEmpty }

  /// The empty screen has its own New account button, and says itself why there is no ledger.
  private var showsActionBar: Bool {
    if hasContent { return isEditing || lastFailure != nil }
    if case .loaded = state { return lastFailure != nil }
    return false
  }

  @ViewBuilder
  private var emptyContent: some View {
    if case .loaded = state {
      LedgerEmptyState(
        "No accounts yet", systemImage: "building.columns",
        message: "Add your bank accounts, cards and cash. Each one keeps its own balance."
      ) {
        Button("New account") {
          if isEditing {
            showingAccountForm = true
          } else {
            opensFormWhenEditing = true
            beginEditing()
          }
        }
        .buttonStyle(LedgerPrimaryButtonStyle())
      }
    } else {
      LedgerSessionEmptyState(
        state: state, title: "No accounts yet", systemImage: "building.columns", message: "",
        failure: lastFailure, open: open)
    }
  }

  /// The same colours the sidebar gives its accounts (active, shown ones), so a tile matches
  /// its sidebar dot. Hidden and closed accounts aren't in the sidebar and keep a hashed colour.
  private var tileSwatches: [String: LedgerTheme.Swatch] {
    LedgerTheme.accountSwatches(
      for: accounts.filter { $0.lifecycle == .active && !$0.hidden }.map(\.name))
  }

  private func accountRow(
    _ account: LedgerAccount, balance: CurrencyAmount?, in members: [LedgerAccount], at position: Int
  ) -> some View {
    AccountRow(
      account: account, balance: balance,
      swatch: tileSwatches[account.name] ?? LedgerTheme.swatch(for: account.name),
      isEditing: isEditing, save: saveAccount,
      edit: { editingAccount = $0 },
      setBalance: balance.map { balance in
        { settingBalance = AccountWithBalance(account: account, balance: balance) }
      },
      close: { close(account, balance: balance) },
      card: cardLine(account),
      moveUp: position > 0 ? { move(account, in: members, by: -1) } : nil,
      moveDown: position < members.count - 1 ? { move(account, in: members, by: 1) } : nil)
  }

  private func cardLine(_ account: LedgerAccount) -> CardStatementLine? {
    let statement = cards.statements.first { $0.accountID == account.id }
    guard CardStatementText.isOffered(for: account, statement: statement) else { return nil }
    let status = try? statement?.status(on: today, account: account, transactions: transactions)
    return CardStatementLine(
      status: status, hasStatement: statement != nil,
      edit: { cardSheet = .days(account, statement) },
      pay: status.map { status in { cardSheet = .payment(account, statement, status) } })
  }

  /// Closing takes an account out of net worth, so one that still holds or owes money asks
  /// first (#267). An empty account closes at once.
  private func close(_ account: LedgerAccount, balance: CurrencyAmount?) {
    if let balance, balance.amount.isPositive || balance.amount.isNegative {
      closing = AccountWithBalance(account: account, balance: balance)
    } else if let closed = account.changing(lifecycle: .tombstoned) {
      saveAccount(closed)
    }
  }

  nonisolated static func closingMessage(
    account: LedgerAccount, balance: CurrencyAmount, _ formatter: LedgerDisplayFormatter
  ) -> String {
    let amount = formatter.parts(balance, sign: .never).text
    // With amounts hidden, not even which side of zero it is on.
    let state =
      formatter.hidesAmounts
      ? "isn't at zero" : balance.amount.isNegative ? "still owes \(amount)" : "still holds \(amount)"
    return
      "\(account.name) \(state). Closing it takes that out of net worth. If the money moved, record the transfer first. Its past entries still count in reports, and you can restore it later."
  }

  /// Moves one account within its section and saves every account whose order changed.
  private func move(_ account: LedgerAccount, in members: [LedgerAccount], by offset: Int) {
    for revised in Self.reordered(members, moving: account.id, by: offset) {
      saveAccount(revised)
    }
  }

  private func move(_ group: LedgerAccountGroup, in ordered: [LedgerAccountGroup], by offset: Int) {
    for revised in Self.reordered(ordered, moving: group.id, by: offset) {
      saveGroup(revised)
    }
  }

  /// Swaps one account with its neighbour, then numbers the section 0, 1, 2… so equal display
  /// orders (the default) still move. Returns only accounts whose order changed.
  nonisolated static func reordered(_ members: [LedgerAccount], moving id: String, by offset: Int)
    -> [LedgerAccount]
  {
    var ids = members.map(\.id)
    guard let from = ids.firstIndex(of: id), ids.indices.contains(from + offset) else { return [] }
    ids.swapAt(from, from + offset)
    return members.compactMap { account in
      guard let order = ids.firstIndex(of: account.id), order != account.displayOrder else {
        return nil
      }
      return try? LedgerAccount(
        id: account.id, name: account.name, currencyUnit: account.currencyUnit,
        origin: account.origin, lifecycle: account.lifecycle, groupID: account.groupID,
        displayOrder: order, hidden: account.hidden, includeInTotals: account.includeInTotals,
        variant: account.variant)
    }
  }

  nonisolated static func reordered(_ groups: [LedgerAccountGroup], moving id: String, by offset: Int)
    -> [LedgerAccountGroup]
  {
    var ids = groups.map(\.id)
    guard let from = ids.firstIndex(of: id), ids.indices.contains(from + offset) else { return [] }
    ids.swapAt(from, from + offset)
    return groups.compactMap { group in
      guard let order = ids.firstIndex(of: group.id), order != group.displayOrder else {
        return nil
      }
      return try? LedgerAccountGroup(
        id: group.id, name: group.name, displayOrder: order, lifecycle: group.lifecycle)
    }
  }

  nonisolated static func sortedGroups(_ groups: [LedgerAccountGroup]) -> [LedgerAccountGroup] {
    groups.sorted {
      $0.displayOrder == $1.displayOrder ? ($0.name, $0.id) < ($1.name, $1.id) : $0.displayOrder < $1.displayOrder
    }
  }

  nonisolated static func sortedAccounts(_ accounts: [LedgerAccount]) -> [LedgerAccount] {
    accounts.sorted {
      $0.displayOrder == $1.displayOrder ? ($0.name, $0.id) < ($1.name, $1.id) : $0.displayOrder < $1.displayOrder
    }
  }
}

/// Text amounts for the accounts screen, in the display formatter's style ("₹4,83,676.30").
/// The formatter keeps every stored decimal place, so nothing is rounded for display.
enum AccountAmountText {
  static func amount(_ value: CurrencyAmount, _ formatter: LedgerDisplayFormatter) -> String {
    formatter.parts(value).text
  }

  static func subtotal(_ byUnit: [String: ExactDecimal], _ formatter: LedgerDisplayFormatter) -> String {
    byUnit.sorted { $0.key < $1.key }.compactMap { unit, value in
      (try? CurrencyAmount(unitCode: unit, amount: value)).map { formatter.parts($0).text }
    }
    .joined(separator: " · ")
  }
}

struct AccountTotalsSummary: View {
  let sheet: LedgerAccountBalanceSheet
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      // One card however many currencies there are. The one most accounts use leads; the
      // others are quieter lines under it, never added to it.
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        ForEach(Array(Self.ordered(sheet.summaries).enumerated()), id: \.element.unitCode) { index, summary in
          if index > 0 { LedgerRowDivider() }
          // Figures of different sizes share one baseline, and so do their labels.
          HStack(alignment: .lastTextBaseline, spacing: LedgerTheme.Space.xxl) {
            figure(
              "Net worth", summary.unitCode, summary.net, size: index == 0 ? .figure : .row, alert: true)
            figure("Assets", summary.unitCode, summary.assets, size: .row, alert: false)
            figure("Liabilities", summary.unitCode, summary.liabilities, size: .row, alert: false)
            Spacer(minLength: 0)
            Text(ledgerCount(summary.accountCount, "account", "accounts"))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            "\(summary.unitCode): assets \(text(summary.unitCode, summary.assets)), liabilities \(text(summary.unitCode, summary.liabilities)), net \(text(summary.unitCode, summary.net)), \(ledgerCount(summary.accountCount, "account", "accounts")) counted")
        }
      }
      .ledgerCard()
      if sheet.foreignCurrencyEffectCount > 0 {
        Label(
          "\(sheet.foreignCurrencyEffectCount) entries use a currency different from their account and are not in these balances.",
          systemImage: "exclamationmark.triangle")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.warning)
      }
      if !sheet.laterChanges.isEmpty {
        Text("Entries dated after today aren't counted yet.")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      Text("Totals count open, visible accounts that are included in totals.")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
    }
  }

  /// Currencies by how many accounts use them, then by code.
  nonisolated static func ordered(_ summaries: [LedgerBalanceSummary]) -> [LedgerBalanceSummary] {
    summaries.sorted {
      $0.accountCount == $1.accountCount
        ? $0.unitCode < $1.unitCode : $0.accountCount > $1.accountCount
    }
  }

  private func text(_ unit: String, _ value: ExactDecimal) -> String {
    (try? CurrencyAmount(unitCode: unit, amount: value)).map { formatter.parts($0).text }
      ?? formatter.figure(value.description)
  }

  @ViewBuilder
  private func figure(
    _ title: String, _ unit: String, _ value: ExactDecimal, size: MoneyText.Size, alert: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text(title).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
      if let amount = try? CurrencyAmount(unitCode: unit, amount: value) {
        MoneyText(amount, size: size, negativeIsAlert: alert)
      } else {
        Text(formatter.figure(value.description)).monospacedDigit()
      }
    }
  }
}

struct AccountRow: View {
  let account: LedgerAccount
  var balance: CurrencyAmount? = nil
  var swatch: LedgerTheme.Swatch? = nil
  let isEditing: Bool
  let save: (LedgerAccount) -> Void
  let edit: (LedgerAccount) -> Void
  /// Nil when the balance isn't known, so there is nothing to correct.
  var setBalance: (() -> Void)? = nil
  let close: () -> Void
  var card: CardStatementLine? = nil
  var moveUp: (() -> Void)? = nil
  var moveDown: (() -> Void)? = nil

  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      LedgerEntriesLink(
        request: LedgerEntriesRequest(accountID: account.id),
        hint: "Shows this account's entries on the Transactions screen."
      ) {
        HStack(spacing: LedgerTheme.Space.m) {
          LedgerIconTile(
            .symbol(Self.symbol(for: account)), swatch: swatch ?? LedgerTheme.swatch(for: account.name))
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
            Text(account.name)
              .font(LedgerTheme.Typeface.body)
              .foregroundStyle(LedgerTheme.ink)
            Text(Self.detail(for: account))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
            if let status = card?.status {
              Text(cardText(status))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(status.isOverdue ? LedgerTheme.negative : LedgerTheme.inkSecondary)
            }
          }
          Spacer()
          if account.hidden { LedgerBadge("Hidden", systemImage: "eye.slash") }
          if !account.includeInTotals { LedgerBadge("Excluded from totals", systemImage: "minus.circle") }
          if account.lifecycle == .tombstoned { LedgerBadge("Closed", systemImage: "archivebox") }
          if let balance {
            MoneyText(
              balance, size: .row, tone: account.countsInTotals ? .automatic : .secondary,
              negativeIsAlert: account.accountClass == .asset)
          }
        }
      }
      Menu {
        Button("Edit account") { edit(account) }
        if account.lifecycle == .active, let setBalance {
          Button("Set balance…", action: setBalance)
        }
        if let card {
          if let pay = card.pay { Button("Record card payment…", action: pay) }
          Button(card.hasStatement ? "Edit statement days…" : "Set statement days…", action: card.edit)
        }
        if let moveUp { Button("Move up", action: moveUp) }
        if let moveDown { Button("Move down", action: moveDown) }
        Button(account.hidden ? "Show account" : "Hide account") {
          update(hidden: !account.hidden)
        }
        Button(account.includeInTotals ? "Exclude from totals" : "Include in totals") {
          update(includeInTotals: !account.includeInTotals)
        }
        Button(account.lifecycle == .active ? "Close account" : "Restore account") {
          if account.lifecycle == .active { close() } else { update(lifecycle: .active) }
        }
      } label: {
        LedgerRowActionsLabel()
      }
      .ledgerRowActionsMenu()
      .shownWhileEditing(isEditing)
      .accessibilityLabel("Actions for \(account.name)")
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(accessibilityText)
  }

  /// "Pay ₹12,000.00 by 5 Jan 2027 · ₹3,000.00 more goes on the next statement".
  private func cardText(_ status: LedgerStatementStatus) -> String {
    [
      CardStatementText.headline(status, formatter: formatter),
      CardStatementText.unbilled(status, formatter: formatter),
    ].compactMap { $0 }.joined(separator: " · ")
  }

  private var accessibilityText: String {
    var parts = [account.name, Self.kindLabel(account.variant)]
    if account.lifecycle != .active { parts.append("closed") }
    if let balance { parts.insert("balance \(AccountAmountText.amount(balance, formatter))", at: 1) }
    if let status = card?.status { parts.append(cardText(status)) }
    if account.hidden { parts.append("hidden") }
    if !account.includeInTotals { parts.append("excluded from totals") }
    return parts.joined(separator: ", ")
  }

  /// What kind of account it is, in words a person uses.
  static func kindLabel(_ variant: LedgerAccountVariant) -> String {
    switch variant {
    case .standard: "Everyday account"
    case .investment: "Investment"
    case .loan: "Loan"
    case .overdraft: "Credit or overdraft"
    }
  }

  /// The line under the name. An everyday account is only its currency: saying "account" under
  /// every account told nobody anything.
  static func detail(for account: LedgerAccount) -> String {
    account.variant == .standard
      ? account.currencyUnit : "\(kindLabel(account.variant)) · \(account.currencyUnit)"
  }

  /// A symbol for the account's type: one icon language with the category tiles, instead of
  /// initials that read like contact avatars.
  static func symbol(for account: LedgerAccount) -> String {
    switch account.variant {
    case .investment: return "chart.line.uptrend.xyaxis"
    case .loan: return "building.columns"
    case .overdraft: return "creditcard"
    case .standard:
      let name = account.name.lowercased()
      if name.contains("card") { return "creditcard" }
      if name.contains("cash") { return "banknote" }
      if name.contains("wallet") { return "wallet.pass" }
      if name.contains("saving") || name.contains("emergency") || name.contains("deposit") {
        return "lock.shield"
      }
      return "building.columns"
    }
  }

  static func initials(_ name: String) -> String {
    let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2)
    let letters = words.compactMap(\.first).map { String($0).uppercased() }.joined()
    return letters.isEmpty ? "·" : letters
  }

  private func update(
    lifecycle: LedgerLifecycleState? = nil, hidden: Bool? = nil, includeInTotals: Bool? = nil
  ) {
    guard
      let revised = account.changing(
        lifecycle: lifecycle, hidden: hidden, includeInTotals: includeInTotals)
    else { return }
    save(revised)
  }
}

struct AccountEditForm: View {
  let account: LedgerAccount
  let groups: [LedgerAccountGroup]
  let onSave: (LedgerAccount) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var groupID: String?
  @State private var hidden: Bool
  @State private var includeInTotals: Bool
  @State private var variant: LedgerAccountVariant

  init(account: LedgerAccount, groups: [LedgerAccountGroup], onSave: @escaping (LedgerAccount) -> Void) {
    self.account = account
    self.groups = groups
    self.onSave = onSave
    _name = State(initialValue: account.name)
    _groupID = State(initialValue: account.groupID)
    _hidden = State(initialValue: account.hidden)
    _includeInTotals = State(initialValue: account.includeInTotals)
    _variant = State(initialValue: account.variant)
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    LedgerFormSheet("Edit account", canConfirm: !trimmedName.isEmpty, save: save) {
      TextField("Account name", text: $name)
      LabeledContent("Currency", value: account.currencyUnit)
      Picker("Group", selection: $groupID) {
        Text("No group").tag(String?.none)
        // The group it is in stays in the list even if that group is closed.
        ForEach(groups.filter { $0.lifecycle == .active || $0.id == account.groupID }, id: \.id) {
          Text($0.name).tag(Optional($0.id))
        }
      }
      Picker("Account type", selection: $variant) {
        ForEach(LedgerAccountVariant.allCases, id: \.self) { Text(AccountRow.kindLabel($0)).tag($0) }
      }
      Toggle("Count in totals and net worth", isOn: $includeInTotals)
      Toggle("Hide this account", isOn: $hidden)
      LedgerFormNote("A hidden account leaves the sidebar and your totals. Its entries still count in spending and income.")
    }
  }

  private func save() {
    guard let revised = try? LedgerAccount(
        id: account.id, name: trimmedName,
        currencyUnit: account.currencyUnit, origin: account.origin, lifecycle: account.lifecycle,
        groupID: groupID, displayOrder: account.displayOrder, hidden: hidden,
        includeInTotals: includeInTotals, variant: variant)
    else { return }
    onSave(revised)
    dismiss()
  }
}

struct AccountGroupHeader: View {
  @Environment(\.ledgerFormatter) private var formatter
  let group: LedgerAccountGroup
  var subtotal: [String: ExactDecimal] = [:]
  let isEditing: Bool
  let save: (LedgerAccountGroup) -> Void
  var rename: (() -> Void)? = nil
  var moveUp: (() -> Void)? = nil
  var moveDown: (() -> Void)? = nil

  var body: some View {
    HStack {
      Text(group.name).foregroundStyle(LedgerTheme.inkSecondary)
      if group.lifecycle == .tombstoned {
        Text("Closed").font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Spacer()
      if !subtotal.isEmpty {
        Text(AccountAmountText.subtotal(subtotal, formatter))
          .monospacedDigit()
          .foregroundStyle(LedgerTheme.inkSecondary)
          .accessibilityLabel("Group total \(AccountAmountText.subtotal(subtotal, formatter))")
      }
      if isEditing {
        Menu {
          if let rename { Button("Rename group", action: rename) }
          if let moveUp { Button("Move up", action: moveUp) }
          if let moveDown { Button("Move down", action: moveDown) }
          Button(group.lifecycle == .active ? "Close group" : "Restore group") {
            guard let revised = try? LedgerAccountGroup(
              id: group.id, name: group.name, displayOrder: group.displayOrder,
              lifecycle: group.lifecycle == .active ? .tombstoned : .active)
            else { return }
            save(revised)
          }
        } label: {
          LedgerRowActionsLabel()
        }
        .ledgerRowActionsMenu()
        .accessibilityLabel("Actions for account group \(group.name)")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Account group \(group.name)\(group.lifecycle == .active ? "" : ", closed")")
  }
}

struct AccountGroupForm: View {
  /// Nil creates a new group; a group renames that group and keeps its order and state.
  var group: LedgerAccountGroup? = nil
  let onSave: (LedgerAccountGroup) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    LedgerFormSheet(
      group == nil ? "New group" : "Rename group", confirm: group == nil ? "Create group" : "Save",
      canConfirm: !trimmedName.isEmpty, width: 360, save: create
    ) {
      TextField("Group name", text: $name)
    }
    .onAppear { if let group, name.isEmpty { name = group.name } }
  }

  private func create() {
    let saved: LedgerAccountGroup?
    if let group {
      saved = try? LedgerAccountGroup(
        id: group.id, name: trimmedName, displayOrder: group.displayOrder,
        lifecycle: group.lifecycle)
    } else if let id = Self.generatedID() {
      saved = try? LedgerAccountGroup(id: id, name: trimmedName)
    } else {
      saved = nil
    }
    guard let saved else { return }
    onSave(saved)
    dismiss()
  }

  private static func generatedID() -> String? {
    let value = SHA256.hash(data: Data("ledger-atlas/account-group/\(UUID().uuidString)".utf8)).map { String(format: "%02x", $0) }.joined()
    return CanonicalIdentifier.isValid(value) ? value : nil
  }
}
