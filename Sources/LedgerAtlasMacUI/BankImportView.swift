import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

extension LedgerAtlasRootView {
  /// File › Import Bank File…
  public static let importBankFileRequested = Notification.Name(
    "LedgerAtlas.importBankFileRequested")
}

/// Takes a bank file from the open panel to the review sheet and into the ledger (#174).
struct BankImportFlow: ViewModifier {
  let journey: LedgerJourney
  let isLocked: Bool
  /// The account shown on the Accounts screen, offered first.
  let focusedAccountID: String?
  let finished: (String) -> Void
  @State private var pending: Pending?

  private struct Pending: Identifiable {
    let id = UUID()
    let bankImport: BankImport
  }

  func body(content: Content) -> some View {
    content
      .onReceive(
        NotificationCenter.default.publisher(for: LedgerAtlasRootView.importBankFileRequested)
      ) { _ in choose() }
      .sheet(item: $pending) { pending in
        BankImportSheet(
          bankImport: pending.bankImport, transactions: journey.snapshot?.transactions ?? [],
          save: save)
      }
      // The sheet lists entries, so it must not stay above the lock screen.
      .onChange(of: isLocked) { _, locked in if locked { pending = nil } }
  }

  private func choose() {
    guard !isLocked, journey.backgroundWork == nil else { return }
    guard journey.snapshot != nil else {
      journey.recordFailure("Open a ledger before importing a bank file.")
      return
    }
    let panel = NSOpenPanel()
    panel.title = "Import a bank file"
    panel.prompt = "Continue"
    panel.message = "Choose a statement you downloaded from your bank or card: CSV, QIF, OFX or QFX."
    panel.allowedContentTypes =
      [.commaSeparatedText, .tabSeparatedText, .plainText]
      + ["qif", "ofx", "qfx"].compactMap { UTType(filenameExtension: $0) }
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { await read(url) }
  }

  private func read(_ url: URL) async {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      guard let file = try await journey.readBankFileInBackground(from: url),
        !isLocked, let snapshot = journey.snapshot
      else { return }
      pending = Pending(
        bankImport: BankImport(
          fileName: url.lastPathComponent, file: file, accounts: snapshot.accounts,
          categories: snapshot.categories, accountID: focusedAccountID))
    } catch {
      journey.recordFailure(BankImport.failure(error))
    }
  }

  private func save(_ plan: LedgerXLSXImportPlan, into account: LedgerAccount) {
    pending = nil
    Task {
      do {
        if !journey.isEditing { try journey.performBeginEditing() }
        try await journey.applyXLSXImportInBackground(
          plan, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
          named: "Importing the bank file…")
        guard journey.snapshot != nil else { return }
        finished(BankImport.done(plan.transactions.count, account: account.name))
      } catch {
        journey.recordFailure(
          LedgerJourney.failureMessage(
            for: error, otherwise: "The bank file was not imported and the ledger is unchanged."))
      }
    }
  }
}

/// Shows what a bank file adds before it does: which account, how the columns are read, and every
/// entry with its category.
struct BankImportSheet: View {
  @State private var bankImport: BankImport
  let transactions: [LedgerTransactionSnapshot]
  let save: (LedgerXLSXImportPlan, LedgerAccount) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var plan: LedgerBankImportPlan?
  /// Worked out once: every row shows one of these lists.
  private let expenseCategories: [(id: String, label: String)]
  private let incomeCategories: [(id: String, label: String)]
  @State private var statement: LedgerBankFile.Statement?

  init(
    bankImport: BankImport, transactions: [LedgerTransactionSnapshot],
    save: @escaping (LedgerXLSXImportPlan, LedgerAccount) -> Void
  ) {
    _bankImport = State(initialValue: bankImport)
    self.transactions = transactions
    self.save = save
    expenseCategories = CategoryPresentation.choices(for: .expense, in: bankImport.categories)
    incomeCategories = CategoryPresentation.choices(for: .income, in: bankImport.categories)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
        Text("Import a bank file")
          .font(LedgerTheme.Typeface.screenTitle)
          .foregroundStyle(LedgerTheme.ink)
          .accessibilityAddTraits(.isHeader)
        Text(bankImport.fileName)
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Form { choices }
      if let problem = bankImport.problem(statement) {
        LedgerFormNote(problem, isProblem: true)
        Spacer(minLength: 0)
      } else if let plan {
        Text(
          BankImport.summary(
            plan, skipped: statement?.skipped ?? 0, splitEntries: statement?.splitEntries ?? 0))
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .fixedSize(horizontal: false, vertical: true)
        list(plan)
      } else {
        ProgressView("Comparing with the ledger…").frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      buttons
    }
    .padding(LedgerTheme.Space.xl)
    .frame(width: 720, height: 620)
    .task(id: bankImport.reading) { await compare() }
  }

  @ViewBuilder private var choices: some View {
    Picker("Into account", selection: $bankImport.accountID) {
      if bankImport.accountID == nil { Text("Choose…").tag(String?.none) }
      ForEach(bankImport.accounts, id: \.id) { account in
        Text("\(account.name) (\(account.currencyUnit))").tag(Optional(account.id))
      }
    }
    if case .table(let table) = bankImport.file, let mapping = bankImport.mapping {
      Picker("Amounts are in", selection: $bankImport.usesTwoAmountColumns) {
        Text("One column").tag(false)
        Text("Two columns, money out and money in").tag(true)
      }
      LabeledContent("Columns") {
        HStack(spacing: LedgerTheme.Space.s) {
          column("Date", \.date, table)
          column("Description", \.payee, table)
          if bankImport.usesTwoAmountColumns {
            column("Money out", \.moneyOut, table)
            column("Money in", \.moneyIn, table)
          } else {
            column("Amount", \.amount, table)
            // Without it, each amount keeps the sign the file gives it.
            column("Debit or credit", \.direction, table)
          }
        }
      }
      if bankImport.dateOrderIsAmbiguous { orderPicker(mapped: true) }
      if mapping.amount != nil, mapping.direction == nil {
        Picker("A plain amount is", selection: mapped(\.spendingIsPositive, otherwise: false)) {
          Text("Money out, as on a card statement").tag(true)
          Text("Money in").tag(false)
        }
        if statement?.goesBothWays == true { LedgerFormNote(BankImport.checkSigns) }
      }
    } else if bankImport.dateOrderIsAmbiguous {
      orderPicker(mapped: false)
    }
  }

  private func column(
    _ title: String, _ path: WritableKeyPath<LedgerBankFile.Table.Mapping, Int?>,
    _ table: LedgerBankFile.Table
  ) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text(title).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        .accessibilityHidden(true)
      Picker(title, selection: mapped(path, otherwise: nil)) {
        Text("None").tag(Int?.none)
        ForEach(Array(table.columns.enumerated()), id: \.offset) { index, name in
          Text(name).tag(Optional(index))
        }
      }
      .labelsHidden()
      .accessibilityLabel("\(title) column")
    }
  }

  private func orderPicker(mapped: Bool) -> some View {
    Picker(
      "Dates are written",
      selection: mapped
        ? self.mapped(\.dateOrder, otherwise: .dayMonthYear) : $bankImport.dateOrder
    ) {
      ForEach(LedgerBankFile.DateOrder.allCases, id: \.self) { Text(BankImport.title($0)).tag($0) }
    }
  }

  private func mapped<Value>(
    _ path: WritableKeyPath<LedgerBankFile.Table.Mapping, Value>, otherwise: Value
  ) -> Binding<Value> {
    Binding(
      get: { bankImport.mapping?[keyPath: path] ?? otherwise },
      set: { bankImport.mapping?[keyPath: path] = $0 })
  }

  private func list(_ plan: LedgerBankImportPlan) -> some View {
    List(plan.items) { item in
      row(item, in: plan)
        .listRowSeparator(.visible)
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .ledgerGroupBox()
    .frame(maxHeight: .infinity)
  }

  private func row(_ item: LedgerBankImportPlan.Item, in plan: LedgerBankImportPlan) -> some View {
    let isKnown = item.state == .alreadyImported
    let title = item.row.note.isEmpty ? "No description" : item.row.note
    return HStack(spacing: LedgerTheme.Space.m) {
      Toggle(
        title,
        isOn: Binding(
          get: { bankImport.isTicked(item) }, set: { bankImport.setTick($0, on: item) })
      )
      .labelsHidden()
      .toggleStyle(.checkbox)
      .disabled(isKnown)
      .accessibilityLabel("Import \(title), \(formatter.date(item.row.day))")
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(title)
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(isKnown ? LedgerTheme.inkSecondary : LedgerTheme.ink)
          .lineLimit(1)
          .help(title)
        Text([formatter.date(item.row.day), BankImport.note(item.state)].compactMap { $0 }.joined(separator: " · "))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      Spacer(minLength: LedgerTheme.Space.s)
      if !isKnown { category(item, in: plan) }
      Text(amount(item))
        .font(LedgerTheme.Typeface.body.monospacedDigit())
        .foregroundStyle(isKnown ? LedgerTheme.inkSecondary : LedgerTheme.ink)
        .frame(width: 130, alignment: .trailing)
    }
    .padding(.vertical, LedgerTheme.Space.xxs)
  }

  @ViewBuilder private func category(
    _ item: LedgerBankImportPlan.Item, in plan: LedgerBankImportPlan
  ) -> some View {
    if let other = item.transferAccountID.flatMap({ id in bankImport.accounts.first { $0.id == id } }) {
      Text("Transfer, \(other.name)")
        .font(LedgerTheme.Typeface.secondary)
        .foregroundStyle(LedgerTheme.inkSecondary)
        .frame(width: 180, alignment: .leading)
    } else {
      let kind: LedgerTransactionKind = item.row.amount.isPositive ? .income : .expense
      Picker(
        "Category",
        selection: Binding(
          get: { bankImport.categoryID(of: item) },
          set: { bankImport.setCategory($0, on: item, in: plan) })
      ) {
        Text("No category").tag(String?.none)
        ForEach(kind == .income ? incomeCategories : expenseCategories, id: \.id) { choice in
          Text(choice.label).tag(Optional(choice.id))
        }
      }
      .labelsHidden()
      .frame(width: 180)
      .accessibilityLabel("Category")
    }
  }

  private func amount(_ item: LedgerBankImportPlan.Item) -> String {
    guard let unit = bankImport.account?.currencyUnit,
      let amount = try? CurrencyAmount(unitCode: unit, amount: item.row.amount)
    else { return formatter.plain(item.row.amount) }
    return formatter.parts(amount).text
  }

  private var buttons: some View {
    let count = plan.map { bankImport.chosen(in: $0).count } ?? 0
    return HStack(spacing: LedgerTheme.Space.s) {
      if let plan, bankImport.problem(statement) == nil {
        Button("Select all") { bankImport.tickAll(true, in: plan) }
          .buttonStyle(LedgerSecondaryButtonStyle())
        Button("Select none") { bankImport.tickAll(false, in: plan) }
          .buttonStyle(LedgerSecondaryButtonStyle())
      }
      Spacer()
      Button("Cancel", role: .cancel) { dismiss() }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(LedgerSecondaryButtonStyle())
      Button(count == 0 ? "Import" : "Import \(BankImport.entries(count))") {
        guard let plan, let account = bankImport.account,
          let entries = try? bankImport.entries(of: plan)
        else { return }
        save(entries, account)
      }
      .keyboardShortcut(.defaultAction)
      .buttonStyle(LedgerPrimaryButtonStyle())
      .disabled(count == 0 || bankImport.problem(statement) != nil)
    }
  }

  private func compare() async {
    plan = nil
    let (bankImport, transactions) = (bankImport, transactions)
    let compared = await Task.detached(priority: .userInitiated) {
      try? bankImport.plan(transactions: transactions)
    }.value
    guard !Task.isCancelled else { return }
    statement = compared?.statement
    plan = compared?.plan
  }
}
