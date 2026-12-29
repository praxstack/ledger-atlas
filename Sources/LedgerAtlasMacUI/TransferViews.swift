import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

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
  /// Saves a transfer, or says why it can't be saved.
  let createTransfer: (NativeTransferEntry) -> String?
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
          let problem = createTransfer(transfer)
          if problem == nil, intentRequest?.kind == .addTransfer { consumeIntent() }
          return problem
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
  /// Nil once saved, or why it wasn't.
  let onSave: (NativeTransferEntry) -> String?
  @Environment(\.dismiss) private var dismiss
  @State private var submissionID = UUID().uuidString
  @State private var fields: TransferFields
  @State private var problem: String?
  private let title: String

  init(
    title: String = "New transfer", accounts: [LedgerAccount], categories: [LedgerCategory],
    intent: LedgerIntentRequest? = nil, prefilled: TransferFields? = nil,
    onSave: @escaping (NativeTransferEntry) -> String?
  ) {
    self.title = title
    self.accounts = accounts
    self.categories = categories
    self.onSave = onSave
    if let prefilled {
      _fields = State(initialValue: prefilled)
      return
    }
    var fields = TransferFields(day: EntryDateField.today())
    let choices = Self.choices(accounts)
    fields.sourceAccountID = choices.first?.id ?? ""
    fields.destinationAccountID = choices.dropFirst().first?.id ?? ""
    if intent?.kind == .addTransfer { fields.sent = intent?.amountLiteral ?? "" }
    _fields = State(initialValue: fields)
  }

  /// Open accounts, visible ones first. Hidden ones stay choosable: money still moves to them.
  private static func choices(_ accounts: [LedgerAccount]) -> [LedgerAccount] {
    accounts.filter { $0.lifecycle == .active }.sorted {
      $0.hidden == $1.hidden ? $0.name < $1.name : !$0.hidden
    }
  }

  private var feeCategories: [LedgerCategory] {
    EntryCategoryPicker.choices(categories, kind: .expense, keeping: nil)
  }

  private func unit(_ id: String) -> String? { accounts.first { $0.id == id }?.currencyUnit }

  var body: some View {
    let choices = Self.choices(accounts)
    Group {
      if choices.count < 2 {
        LedgerEmptyState(
          "Two accounts are needed", systemImage: "arrow.left.arrow.right",
          message: "Create a second account before recording a transfer."
        ) {
          Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(LedgerTheme.Space.xl)
        .frame(width: 480)
      } else {
        LedgerFormSheet(title, width: 480, problem: problem, save: save) {
          EntryAccountPicker(
            title: "From account", accounts: choices, selection: $fields.sourceAccountID)
          EntryAccountPicker(
            title: "To account", accounts: choices, selection: $fields.destinationAccountID)
          TextField("Amount sent", text: $fields.sent)
            .accessibilityLabel("Transfer amount sent")
          if fields.needsConversion(accounts) {
            TextField("Amount received", text: $fields.received)
              .accessibilityLabel("Transfer amount received")
            conversionNote
          }
          EntryDateField(day: $fields.day)
          fee(choices)
        }
      }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var conversionNote: some View {
    if let from = unit(fields.sourceAccountID), let to = unit(fields.destinationAccountID),
      let preview = LedgerJourney.conversionPreview(
        sourceLiteral: fields.sent, sourceUnit: from, destinationLiteral: fields.received,
        destinationUnit: to)
    {
      LedgerFormNote("Rate: \(preview)")
        .accessibilityLabel("Exchange rate \(preview)")
    } else {
      LedgerFormNote("The exchange rate is worked out from the two amounts.")
    }
  }

  @ViewBuilder private func fee(_ choices: [LedgerAccount]) -> some View {
    TextField("Fee (optional)", text: $fields.fee)
      .accessibilityLabel("Transfer fee")
    if fields.hasFee {
      Picker("Fee paid from", selection: $fields.feeAccountID) {
        Text("The account the money left").tag(String?.none)
        ForEach(choices, id: \.id) { account in
          Text(EntryAccounts.label(account)).tag(Optional(account.id))
        }
      }
      EntryCategoryPicker(
        categories: categories, kind: .expense, selection: $fields.feeCategoryID)
      LedgerFormNote(
        feeCategories.isEmpty
          ? "A fee counts as spending, so it needs an expense category. Create one in Categories first."
          : "The fee counts as spending in its category.")
    }
  }

  private func save() {
    switch fields.reading(submissionID: submissionID, accounts: accounts) {
    case .problem(let text): problem = text
    case .value(let transfer):
      problem = onSave(transfer)
      if problem == nil { dismiss() }
    }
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
