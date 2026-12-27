import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

/// What the transfer form says, as typed.
struct NativeTransferEntry {
  struct Fee {
    let amount: String
    let accountID: String
    let categoryID: String
  }

  /// Fixed for one form, so a repeated Save is the same transfer.
  let submissionID: String
  let sourceAccountID: String
  let destinationAccountID: String
  let sourceAmount: String
  /// Only when the two accounts use different currencies.
  let destinationAmount: String?
  let fee: Fee?
  let day: SourceLocalDate
}

struct TransferSurface: View {
  let rows: [LedgerJourney.SurfaceRow]
  /// The ledger's transfers, newest first, shown as money rows (from → to, amount).
  var transfers: [LedgerTransactionSnapshot] = []
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let intentRequest: LedgerIntentRequest?
  let consumeIntent: () -> Void
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  let createTransfer: (NativeTransferEntry) -> Void
  @State private var showingForm = false
  /// New transfer was pressed while read-only: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let canTransfer = accounts.filter { $0.lifecycle == .active }.count >= 2
    let isEmpty = rows.isEmpty && transfers.isEmpty
    VStack(alignment: .leading, spacing: 0) {
      if isEmpty {
        LedgerEmptyState(
          "No transfers yet", systemImage: "arrow.left.arrow.right",
          message: canTransfer
            ? "Record money you move between your own accounts, such as a card payment or a cash withdrawal. It never counts as spending."
            : "A transfer moves money between two of your own accounts, so add a second account first."
        ) {
          Button("New transfer") {
            if isEditing {
              showingForm = true
            } else {
              opensFormWhenEditing = true
              beginEditing()
            }
          }
          .buttonStyle(LedgerPrimaryButtonStyle())
          .disabled(!canTransfer)
        }
      } else {
        transferList
      }
      if lastFailure != nil || (isEditing && !isEmpty) {
        LedgerActionBar {
          if isEditing, !isEmpty {
            Button("New transfer") { showingForm = true }
              .buttonStyle(LedgerPrimaryButtonStyle())
              .disabled(!canTransfer)
          }
          LedgerStatusLine(
            failure: lastFailure,
            status: isEditing && !isEmpty && !canTransfer ? "A transfer needs two open accounts." : nil)
        }
      }
    }
    .ledgerEditToolbar("transfers", isShown: !isEditing && !isEmpty, begin: beginEditing)
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { showingForm = true }
    .ledgerCanvas()
    .navigationTitle("Transfers")
    .sheet(isPresented: $showingForm) {
      NativeTransferForm(
        accounts: accounts, categories: categories, intent: intentRequest,
        onSave: { transfer in
          createTransfer(transfer)
          if intentRequest?.kind == .addTransfer { consumeIntent() }
        })
    }
    .onAppear { presentIntentIfNeeded() }
    .onChange(of: intentRequest) { _, _ in presentIntentIfNeeded() }
    .onChange(of: accounts.count) { _, _ in presentIntentIfNeeded() }
  }

  private func presentIntentIfNeeded() {
    guard intentRequest?.kind == .addTransfer, !showingForm, accounts.count >= 2 else { return }
    showingForm = true
  }

  /// Transfers as money rows grouped by month, newest first; source records kept from a
  /// backup follow as plain rows.
  private var transferList: some View {
    let names = Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    // The same colours the sidebar and Accounts give each account.
    let swatches = LedgerTheme.accountSwatches(
      for: accounts.filter { $0.lifecycle == .active && !$0.hidden }.map(\.name))
    let transferIDs = Set(transfers.map(\.id))
    return List {
      ForEach(Self.months(transfers), id: \.month) { group in
        Section {
          ForEach(group.transfers, id: \.id) { transfer in
            TransferMoneyRow(transfer: transfer, accountNames: names, swatches: swatches)
          }
        } header: {
          HStack(alignment: .firstTextBaseline) {
            Text(formatter.monthTitle(group.month))
              .font(LedgerTheme.Typeface.captionEmphasis)
              .foregroundStyle(LedgerTheme.inkSecondary)
            Spacer(minLength: LedgerTheme.Space.s)
            Text(ledgerCount(group.transfers.count, "transfer", "transfers"))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
          .ledgerPinnedHeader()
          .accessibilityElement(children: .combine)
          .accessibilityAddTraits(.isHeader)
        }
      }
      // Rows for transfer transactions carry the transfer kind as detail; only the source
      // records kept from a backup remain.
      ForEach(
        rows.filter {
          !transferIDs.contains($0.id) && $0.detail != LedgerTransactionKind.transfer.rawValue
        }
      ) { row in
        LedgerRow(row.title, detail: row.detail)
          .accessibilityElement(children: .combine)
          .accessibilityLabel("\(row.title), \(row.detail)")
      }
    }
    .scrollContentBackground(.hidden)
    .ledgerCanvas()
  }

  /// Transfers by the month they happened in, newest month first; the order inside a month is
  /// kept.
  static func months(_ transfers: [LedgerTransactionSnapshot])
    -> [(month: SourceLocalDate, transfers: [LedgerTransactionSnapshot])]
  {
    var order: [SourceLocalDate] = []
    var groups: [SourceLocalDate: [LedgerTransactionSnapshot]] = [:]
    for transfer in transfers {
      let day = transfer.currentRevision.draft.occurredAt.localDay
      guard let month = try? SourceLocalDate(year: day.year, month: day.month, day: 1) else { continue }
      if groups[month] == nil { order.append(month) }
      groups[month, default: []].append(transfer)
    }
    return order.sorted(by: >).map { ($0, groups[$0] ?? []) }
  }
}

struct NativeTransferForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let intent: LedgerIntentRequest?
  let onSave: (NativeTransferEntry) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var submissionID = UUID().uuidString
  @State private var isSaving = false
  @State private var sourceAccountID = ""
  @State private var destinationAccountID = ""
  @State private var sourceAmount = ""
  @State private var destinationAmount = ""
  @State private var feeAmount = ""
  @State private var feeAccountID: String?
  @State private var feeCategoryID: String?
  @State private var day = EntryDateField.today()

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory], intent: LedgerIntentRequest? = nil,
    onSave: @escaping (NativeTransferEntry) -> Void
  ) {
    self.accounts = accounts
    self.categories = categories
    self.intent = intent
    self.onSave = onSave
    _sourceAmount = State(initialValue: intent?.kind == .addTransfer ? intent?.amountLiteral ?? "" : "")
  }

  private var activeAccounts: [LedgerAccount] {
    accounts.filter { $0.lifecycle == .active }.sorted { $0.name < $1.name }
  }

  private var feeCategories: [LedgerCategory] {
    categories.filter { $0.lifecycle == .active && !$0.hidden && $0.kind.accepts(.expense) }
      .sorted { $0.name < $1.name }
  }

  private var hasFee: Bool {
    !feeAmount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var sourceUnit: String? {
    activeAccounts.first(where: { $0.id == sourceAccountID })?.currencyUnit
  }

  private var destinationUnit: String? {
    activeAccounts.first(where: { $0.id == destinationAccountID })?.currencyUnit
  }

  private var needsConversion: Bool {
    sourceUnit != nil && destinationUnit != nil && sourceUnit != destinationUnit
  }

  var body: some View {
    Form {
      if activeAccounts.count < 2 {
        ContentUnavailableView(
          "Two active accounts required", systemImage: "arrow.left.arrow.right",
          description: Text("Create two active accounts before recording a transfer."))
      } else {
        Picker("From account", selection: $sourceAccountID) {
          ForEach(activeAccounts, id: \.id) { account in
            Text("\(account.name) (\(account.currencyUnit))").tag(account.id)
          }
        }
        Picker("To account", selection: $destinationAccountID) {
          ForEach(activeAccounts, id: \.id) { account in
            Text("\(account.name) (\(account.currencyUnit))").tag(account.id)
          }
        }
        TextField("Amount sent", text: $sourceAmount)
          .accessibilityLabel("Transfer amount sent")
        if needsConversion {
          TextField("Amount received", text: $destinationAmount)
            .accessibilityLabel("Transfer amount received")
          if let sourceUnit, let destinationUnit,
            let preview = LedgerJourney.conversionPreview(
              sourceLiteral: sourceAmount, sourceUnit: sourceUnit,
              destinationLiteral: destinationAmount, destinationUnit: destinationUnit)
          {
            Text("Rate: \(preview)")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
              .accessibilityLabel("Exchange rate \(preview)")
          } else {
            Text("The exchange rate is worked out from the two amounts.")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
          }
        } else {
          Text("Destination amount equals the amount sent.")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
        EntryDateField(day: $day)
        TextField("Fee (optional)", text: $feeAmount)
          .accessibilityLabel("Transfer fee")
        Picker("Fee account", selection: $feeAccountID) {
          Text("No fee account").tag(String?.none)
          ForEach(activeAccounts, id: \.id) { account in
            Text("\(account.name) (\(account.currencyUnit))").tag(Optional(account.id))
          }
        }
        Picker("Fee category", selection: $feeCategoryID) {
          Text("No fee category").tag(String?.none)
          ForEach(feeCategories, id: \.id) { category in
            Text(CategoryPresentation.label(category, in: categories)).tag(Optional(category.id))
          }
        }
        if hasFee {
          Text(
            feeCategories.isEmpty
              ? "A fee counts as spending, so it needs an expense category. Create one in Categories first."
              : "The fee counts as spending in its category.")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
        HStack {
          Button("Cancel", role: .cancel) { dismiss() }
          Spacer()
          Button("Save") { save() }
            .disabled(
              isSaving || sourceAccountID.isEmpty || destinationAccountID.isEmpty
                || sourceAccountID == destinationAccountID || sourceAmount.isEmpty
                || (needsConversion && destinationAmount.isEmpty)
                || (hasFee && (feeAccountID == nil || feeCategoryID == nil)))
        }
      }
    }
    .padding(20)
    .frame(width: 480)
    .onAppear {
      if sourceAccountID.isEmpty { sourceAccountID = activeAccounts.first?.id ?? "" }
      if destinationAccountID.isEmpty {
        destinationAccountID = activeAccounts.dropFirst().first?.id ?? ""
      }
    }
    .onChange(of: sourceAccountID) { _, _ in clearConversionIfSameUnit() }
    .onChange(of: destinationAccountID) { _, _ in clearConversionIfSameUnit() }
    .accessibilityElement(children: .contain)
  }

  private func clearConversionIfSameUnit() {
    guard !needsConversion else { return }
    destinationAmount = ""
  }

  private func save() {
    guard !isSaving else { return }
    var fee: NativeTransferEntry.Fee?
    if hasFee {
      guard let feeAccountID, let feeCategoryID else { return }
      fee = .init(amount: feeAmount, accountID: feeAccountID, categoryID: feeCategoryID)
    }
    isSaving = true
    onSave(
      NativeTransferEntry(
        submissionID: submissionID, sourceAccountID: sourceAccountID,
        destinationAccountID: destinationAccountID, sourceAmount: sourceAmount,
        destinationAmount: needsConversion ? destinationAmount : nil, fee: fee, day: day))
    dismiss()
  }
}

/// One transfer: an arrow tile, "From → To" with the date, and the amount sent.
struct TransferMoneyRow: View {
  let transfer: LedgerTransactionSnapshot
  let accountNames: [String: String]
  /// Account colours by name, as in the sidebar.
  var swatches: [String: LedgerTheme.Swatch] = [:]
  @Environment(\.ledgerFormatter) private var formatter

  private var draft: LedgerTransactionDraft { transfer.currentRevision.draft }
  private var sent: LedgerTransactionEffect? { draft.effects.first { $0.direction == .decrease } }
  private var received: LedgerTransactionEffect? {
    draft.effects.first { $0.direction == .increase && $0.accountID != sent?.accountID }
  }

  private var fromName: String { sent.flatMap { accountNames[$0.accountID] } ?? "Unknown account" }
  private var toName: String { received.flatMap { accountNames[$0.accountID] } ?? "Unknown account" }
  private var route: String { "\(fromName) → \(toName)" }

  private var detail: String {
    var parts = [formatter.date(draft.occurredAt.localDay)]
    if let sent, let received, sent.amount.unitCode != received.amount.unitCode {
      parts.append("received \(formatter.amount(received.amount))")
    }
    if let note = draft.note?.split(whereSeparator: \.isNewline).first, !note.isEmpty {
      parts.append(String(note))
    }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol("arrow.left.arrow.right"),
        swatch: LedgerTheme.Swatch(color: LedgerTheme.accent, soft: LedgerTheme.accentSoft))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        HStack(spacing: LedgerTheme.Space.xs) {
          account(fromName)
          Image(systemName: "arrow.right")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkTertiary)
          account(toName)
        }
        .lineLimit(1)
        Text(detail)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .lineLimit(1)
      }
      Spacer(minLength: LedgerTheme.Space.s)
      if let sent {
        MoneyText(sent.amount, size: .row, sign: .never, tone: .neutral)
      }
    }
    .padding(.vertical, LedgerTheme.Space.xxs)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      "Transfer, \(route), \(sent.map { formatter.amount($0.amount) } ?? ""), \(detail)")
  }

  /// An account name with its colour key, so the two ends of a transfer read at a glance.
  private func account(_ name: String) -> some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      if let swatch = swatches[name] { LedgerColorKey(swatch.color) }
      Text(name)
        .font(LedgerTheme.Typeface.bodyEmphasis)
        .foregroundStyle(LedgerTheme.ink)
    }
  }
}
