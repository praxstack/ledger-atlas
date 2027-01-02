import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

struct LedgerView: View {
  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerStartsEntry) private var startsEntry
  let state: LedgerSession.State
  let isEditing: Bool
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let transactions: [LedgerTransactionSnapshot]
  let splitPurchases: [LedgerSplitPurchase]
  let splitTransactionIDs: Set<String>
  let splitNotice: String?
  let intentRequest: LedgerIntentRequest?
  let consumeIntent: () -> Void
  let open: () -> Void
  /// Starts a Money Manager import; offered wherever the ledger is empty or missing.
  var importBackup: (() -> Void)? = nil
  let lifecycleMessage: String?
  let lastFailure: String?
  let beginEditing: () -> Void
  let saveAmount: (String, String) -> Void
  /// (transaction ID, new day).
  let saveDate: (String, SourceLocalDate) -> Void
  let tombstone: (String) -> Void
  /// Brings deleted entries back (#236).
  var reopen: (([String]) -> Void)?
  /// Saves an edited entry (transaction ID, the revision it was made on, the edit), or says why
  /// not. Nil hides the action, as does `saveRefund`.
  var saveEdit: ((String, String, LedgerEntryEdit) -> String?)? = nil
  var saveRefund: ((EntryRefundRequest) -> String?)? = nil
  /// Splits an entry into the draft's lines, or says why not.
  var saveSplit: ((LedgerTransactionRevision, LedgerSplitDraft) -> String?)? = nil
  let copy: (String) -> Void
  let addMacTransaction: (String) -> Void
  /// Answers what the entry form's Save did.
  let createTransaction:
    (
      String, String, LedgerEntryType, String, String?, String?, SourceLocalDate,
      LedgerTagLinks
    ) -> NativeEntrySaveResult
  /// Saves a split purchase, or says why it can't be saved. So does `editSplit`.
  let createSplit: (LedgerSplitDraft) -> String?
  var tags: [LedgerTag] = []
  var revisionTags: [String: LedgerTagLinks] = [:]
  /// (transaction ID, new tags).
  var saveTags: ((String, LedgerTagLinks) -> Void)?
  /// (transaction ID, template name).
  var saveAsTemplate: ((String, String) -> Void)?
  var editSplit: ((LedgerSplitDraft) -> String?)?
  var closeSplit: ((String) -> Void)?
  /// What is due soon (#171); the entry form shows it beside itself when the request asks.
  var upcoming: LedgerUpcoming? = nil
  /// Bulk edit (#168), from the journey: plan, write, revert and dismiss. Nil while read-only.
  var planBulkEdit: ((LedgerBulkChange, [String]) -> BulkEditPrompt)?
  var applyBulkEdit: ((LedgerBulkEditPlan) -> Void)?
  var lastBulkEdit: LedgerBulkEditReceipt? = nil
  var revertBulkEdit: (() -> Void)?
  var forgetBulkEdit: (() -> Void)?
  /// What a bulk change being written off the main thread says, or nil when none is (#246).
  var bulkWork: String? = nil
  /// Entries the app added that wait for a look, marked in the list, and what takes them off.
  var waitingIDs: Set<String> = []
  var markReviewed: (([String]) -> Void)? = nil
  /// Every revision of the entries, for which of two look-alikes was written first.
  var revisionHistory: [LedgerTransactionRevision] = []
  /// Pairs of look-alike entries that are two payments, and what adds one.
  var distinctPairs: Set<String> = []
  var keepBoth: ((String, String) -> Void)? = nil
  /// To Review (#238): only the waiting entries show, under a bar that marks them reviewed.
  var review: LedgerReviewMode? = nil

  /// The one selected entry; nil when none or several are selected.
  private var selectedID: String? { selectedIDs.count == 1 ? selectedIDs.first : nil }
  @State private var editingSplit: LedgerSplitPurchase?
  /// The selected entries; several give the bulk bar (#168).
  @State private var selectedIDs: Set<String> = []
  @State private var bulkPrompt: BulkEditPrompt?
  @State private var taggingID: String?
  @State private var datingID: String?
  @State private var entrySheet: EntrySheet?
  @State private var templatingID: String?
  @State private var amountLiteral = ""
  @State private var macAmountLiteral = ""
  @State private var entryForm: EntryFormRequest?
  /// Upcoming as it was when the reminder opened the form; kept while the form stays open.
  @State private var showingSplitForm = false
  /// What was asked for while the ledger was read-only. It happens once editing has begun.
  @State private var pending: Pending?

  private enum Pending: Equatable {
    /// The entry form, on a day asked for in the calendar.
    case form(SourceLocalDate?)
    case edit(String)
    case file(String, categoryID: String?)
  }

  /// In To Review, every entry that isn't waiting is hidden. A line of a split purchase that
  /// waits is a row there, so it can be looked at and marked reviewed.
  private var hiddenIDs: Set<String> {
    guard let review else { return [] }
    return Set(transactions.lazy.map(\.id).filter { !review.waitingIDs.contains($0) })
  }

  private var reviewIsEmpty: Bool {
    guard let review, case .loaded = state else { return false }
    return review.waitingIDs.isEmpty
  }

  var body: some View {
    Group {
      if reviewIsEmpty {
        reviewEmpty
      } else if !transactions.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          if let splitNotice {
            Text(splitNotice)
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
              .padding(.horizontal, LedgerTheme.Space.l)
              .padding(.top, LedgerTheme.Space.s)
              .accessibilityLabel(splitNotice)
          }
          LedgerBrowseList(
            transactions: transactions, hiddenIDs: hiddenIDs,
            splitLineIDs: review == nil ? splitTransactionIDs : [],
            purchaseLineIDs: splitTransactionIDs, accounts: accounts,
            categories: categories, splitPurchases: review == nil ? splitPurchases : [],
            selectedIDs: $selectedIDs,
            copy: copy, tombstone: isEditing ? tombstone : nil,
            reopen: isEditing ? reopen : nil, tags: tags, revisionTags: revisionTags,
            editEntry: saveEdit != nil
              ? { (id: String) in whenEditing(.edit(id)) } : nil,
            refund: isEditing && saveRefund != nil
              ? { (id: String) in entrySheet = .refund(id) } : nil,
            splitEntry: isEditing && saveSplit != nil
              ? { (id: String) in openSplit(id) } : nil,
            changeDate: isEditing ? { (id: String) in datingID = id } : nil,
            editTags: isEditing && saveTags != nil ? { (id: String) in taggingID = id } : nil,
            saveAsTemplate: isEditing && saveAsTemplate != nil
              ? { (id: String) in templatingID = id } : nil,
            editSplit: isEditing && editSplit != nil
              ? { (purchase: LedgerSplitPurchase) in editingSplit = purchase } : nil,
            closeSplit: isEditing && closeSplit != nil
              ? { (purchase: LedgerSplitPurchase) in closeSplit?(purchase.id) } : nil,
            bulkEdit: isEditing && planBulkEdit != nil
              ? { (change: LedgerBulkChange, ids: [String]) in
                bulkPrompt = planBulkEdit?(change, ids)
              } : nil,
            addEntry: review == nil ? { (day: SourceLocalDate) in startEntry(on: day) } : nil,
            // Everything waiting for review is listed, whatever its date.
            listsUpToToday: review == nil, showsPeriod: review == nil,
            waitingIDs: waitingIDs, markReviewed: markReviewed,
            revisionHistory: revisionHistory, distinctPairs: distinctPairs,
            fileUnder: isEditing && planBulkEdit != nil
              ? { (id: String, categoryID: String) in file(id, under: categoryID) } : nil,
            setCategory: planBulkEdit != nil
              ? { (id: String, categoryID: String?) in
                whenEditing(.file(id, categoryID: categoryID))
              } : nil,
            keepBoth: keepBoth)
        if let lifecycleMessage {
          Text(lifecycleMessage)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .accessibilityLabel(lifecycleMessage)
            .padding(.horizontal, LedgerTheme.Space.l)
            .padding(.vertical, LedgerTheme.Space.xs)
        }
        if let lastFailure {
          Label(lastFailure, systemImage: "exclamationmark.triangle")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.negative)
            .accessibilityLabel(lastFailure)
            .padding(.horizontal, LedgerTheme.Space.l)
            .padding(.vertical, LedgerTheme.Space.xs)
        }
        if let review {
          reviewBar(review)
        }
        bulkStatus
        // Read-only, there is nothing to put in the bar: Begin Editing is in the toolbar.
        if isEditing {
          editBar
            .padding(.horizontal, LedgerTheme.Space.l)
            .padding(.vertical, LedgerTheme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LedgerTheme.recessed)
            .overlay(alignment: .top) { Divider().overlay(LedgerTheme.hairline) }
        }
        }
        .navigationTitle(review == nil ? "Transactions" : LedgerReviewMode.title)
        .toolbar {
          if !isEditing {
            ToolbarItem {
              // Title and icon: an icon alone did not say what it does (a lock read as App Lock).
              Button(action: beginEditing) {
                Label(Self.beginEditingTitle, systemImage: "pencil")
              }
              .labelStyle(.titleAndIcon)
              .help("Edit transactions. The ledger is read-only until you do.")
            }
          }
          if review == nil {
            ToolbarItem(placement: .primaryAction) {
              // The one primary action on the screen. Read-only, it begins editing first.
              Button(action: startEntry) {
                Label(Self.newTransactionTitle, systemImage: "plus")
                  .labelStyle(.titleAndIcon)
              }
              // The app's own primary style, so it is the teal accent like every other primary
              // action, not the system accent colour.
              .buttonStyle(LedgerPrimaryButtonStyle())
              .help("New transaction: add income or an expense")
            }
          }
        }
      } else {
        switch state {
        case .noLedger, .loading, .unavailable:
          LedgerSessionEmptyState(
            state: state, title: "", systemImage: "folder", message: "",
            failure: lifecycleMessage ?? lastFailure, open: open)
        case .loaded(let snapshot)
        where snapshot.transactions.isEmpty && snapshot.undisplayedImportedEventCount > 0:
          LedgerEmptyState.undisplayedImport
        case .loaded(let snapshot) where snapshot.transactions.isEmpty:
          noTransactions
        case .loaded(let snapshot):
          List {
            ForEach(snapshot.transactions) { transaction in
              VStack(alignment: .leading, spacing: 4) {
                Text(transaction.title)
                Text(transaction.detail(hidingAmounts: formatter.hidesAmounts))
                  .font(LedgerTheme.Typeface.caption)
                  .foregroundStyle(LedgerTheme.inkSecondary)
              }
            }
          }
          .navigationTitle("Transactions")
        }
      }
    }
    .modifier(
      EntrySheets(
        sheet: $entrySheet, transactions: transactions, accounts: accounts,
        categories: categories, saveEdit: { saveEdit?($0, $1, $2) },
        saveRefund: { saveRefund?($0) }, saveSplit: { saveSplit?($0, $1) }))
    .sheet(item: $entryForm) { request in
      EntryFormWithUpcoming(
        form: NativeTransactionForm(
          accounts: accounts, categories: categories, intent: intentRequest, tags: tags,
          entries: transactions, day: request.day,
          onSave: { submissionID, amount, kind, accountID, categoryID, note, day, links in
            let result = createTransaction(
              submissionID, amount, kind, accountID, categoryID, note, day, links)
            if case .notSaved = result {} else if intentRequest != nil { consumeIntent() }
            return result
          }),
        upcoming: request.upcoming, accounts: accounts, categories: categories)
    }
    .sheet(isPresented: $showingSplitForm) {
      SplitPurchaseForm(accounts: accounts, categories: categories, onSave: createSplit)
    }
    .sheet(
      isPresented: Binding(get: { editingSplit != nil }, set: { if !$0 { editingSplit = nil } })
    ) {
      if let purchase = editingSplit {
        SplitPurchaseForm(
          accounts: accounts, categories: categories, existing: purchase,
          hidesAmounts: formatter.hidesAmounts, onSave: { draft in editSplit?(draft) })
      }
    }
    .sheet(
      isPresented: Binding(get: { datingID != nil }, set: { if !$0 { datingID = nil } })
    ) {
      if let id = datingID, let entry = transactions.first(where: { $0.id == id }) {
        ChangeDateForm(entry: entry, transactions: transactions) { saveDate(id, $0) }
      }
    }
    .sheet(
      isPresented: Binding(get: { taggingID != nil }, set: { if !$0 { taggingID = nil } })
    ) {
      if let id = taggingID,
        let revisionID = transactions.first(where: { $0.id == id })?.currentRevision.id
      {
        TagPickerForm(tags: tags, selected: revisionTags[revisionID] ?? .empty) { links in
          saveTags?(id, links)
        }
      }
    }
    .sheet(
      isPresented: Binding(get: { templatingID != nil }, set: { if !$0 { templatingID = nil } })
    ) {
      if let id = templatingID {
        TagNameForm(
          title: "Save as template", initialName: "", fieldLabel: "Template name",
          isValid: {
            !$0.isEmpty && $0.utf8.count <= LedgerTransactionTemplate.maximumNameBytes
          }
        ) { name in
          saveAsTemplate?(id, name)
        }
      }
    }
    .sheet(item: $bulkPrompt) { prompt in
      switch prompt {
      case .confirm(let plan):
        BulkEditConfirmSheet(plan: plan, categories: categories, tags: tags) {
          applyBulkEdit?(plan)
        }
      case .refused(let message):
        BulkEditRefusedSheet(message: message)
      }
    }
    .onChange(of: selectedID) { startAmountEdit() }
    .onChange(of: formatter.hidesAmounts) { startAmountEdit() }
    .onChange(of: selectedAmount) { startAmountEdit() }
    .onChange(of: isEditing) { _, editing in
      guard editing, let asked = pending else { return }
      pending = nil
      perform(asked)
    }
    .onDisappear { pending = nil }
    .onAppear {
      presentIntentIfNeeded()
      startEntryIfAsked()
    }
    .onChange(of: startsEntry.wrappedValue) { _, _ in startEntryIfAsked() }
    .onChange(of: intentRequest) { _, _ in presentIntentIfNeeded() }
    .onChange(of: accounts.count) { _, _ in presentIntentIfNeeded() }
  }

  /// A ledger with nothing in it yet: the first entry is one click away, and so is the import.
  private var noTransactions: some View {
    VStack(spacing: 0) {
      LedgerEmptyState(
        "No transactions yet", systemImage: "list.bullet",
        message: accounts.isEmpty
          ? "Every entry belongs to an account, so add your first account under Accounts. Or bring over your Money Manager history."
          : "Add what you spend and earn as it happens, or bring over your Money Manager history."
      ) {
        if !accounts.isEmpty {
          Button("New transaction", action: startEntry)
            .buttonStyle(LedgerPrimaryButtonStyle())
            .accessibilityLabel("New income or expense")
        }
        if let importBackup {
          Button(LedgerAtlasRootView.importBackupActionTitle, action: importBackup)
            .buttonStyle(LedgerSecondaryButtonStyle())
        }
      }
      if lifecycleMessage != nil || lastFailure != nil {
        LedgerActionBar { LedgerStatusLine(failure: lastFailure, status: lifecycleMessage) }
      }
    }
    .ledgerCanvas()
    .navigationTitle("Transactions")
  }

  /// Opens the entry form. Read-only, it begins editing first.
  private func startEntry() { startEntry(on: nil) }

  private func startEntry(on day: SourceLocalDate?) { whenEditing(.form(day)) }

  /// File > New Transaction…. Without an account there is nothing to enter; the screen says so.
  private func startEntryIfAsked() {
    guard startsEntry.wrappedValue else { return }
    startsEntry.wrappedValue = false
    if !accounts.isEmpty, entryForm == nil { startEntry() }
  }

  private func perform(_ asked: Pending) {
    switch asked {
    case .form(let day): entryForm = EntryFormRequest(day: day)
    case .edit(let id): openEdit(id)
    case .file(let id, let categoryID): file(id, under: categoryID)
    }
  }

  /// Does it now, or read-only once editing has begun.
  private func whenEditing(_ asked: Pending) {
    if isEditing {
      perform(asked)
      return
    }
    pending = asked
    beginEditing()
    // If editing can't begin (ledger busy or locked), forget the request, so a later Edit
    // never pops the form up unasked.
    Task {
      try? await Task.sleep(for: .seconds(3))
      if pending == asked { pending = nil }
    }
  }

  /// Below the list: a bulk change being written, or the notice with Revert once it's done.
  @ViewBuilder private var bulkStatus: some View {
    if let bulkWork {
      BulkEditProgress(text: bulkWork)
    } else if let lastBulkEdit, let revertBulkEdit {
      BulkEditNotice(
        text: BulkEditWording.done(lastBulkEdit, categories: categories, tags: tags),
        isDelete: lastBulkEdit.change == .delete, revert: revertBulkEdit, dismiss: { forgetBulkEdit?() })
    }
  }

  /// To Review with nothing waiting: says what would.
  private var reviewEmpty: some View {
    LedgerEmptyState(
      LedgerReviewMode.emptyTitle, systemImage: "checkmark.circle",
      message: LedgerReviewMode.emptyText)
      .ledgerCanvas()
      .navigationTitle(LedgerReviewMode.title)
  }

  /// How many entries wait, and Mark Reviewed for the selected ones or for all. Marking writes
  /// nothing to the ledger; editing an entry with the bar below also takes it off the list.
  private func reviewBar(_ review: LedgerReviewMode) -> some View {
    let picked = selectedIDs.filter { review.waitingIDs.contains($0) }
    return HStack(spacing: LedgerTheme.Space.m) {
      Text(LedgerReviewMode.waitingText(review.waitingIDs.count))
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.ink)
        .fixedSize()
      Text("Added for you by recurring dates, installments or imports.")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: LedgerTheme.Space.s)
      Button(picked.count > 1 ? "Mark \(picked.count) Reviewed" : "Mark Reviewed") {
        review.markReviewed(Array(picked))
        selectedIDs.subtract(picked)
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .disabled(picked.isEmpty)
      .fixedSize()
      .help("Take the selected entries off To Review. The ledger doesn't change.")
      Button("Mark All Reviewed") {
        review.markAllReviewed()
        selectedIDs = []
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .fixedSize()
      .help("Take every entry off To Review. The ledger doesn't change.")
    }
    .padding(.horizontal, LedgerTheme.Space.l)
    .padding(.vertical, LedgerTheme.Space.s)
    .background(LedgerTheme.recessed)
    .overlay(alignment: .top) { Divider().overlay(LedgerTheme.hairline) }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("To Review actions")
  }

  /// Short, so the toolbar keeps the view switcher and the inspector toggle at 1,000 pt.
  static let newTransactionTitle = "New"
  /// The toolbar's way into editing, shown while the ledger is read-only. Short, like New.
  static let beginEditingTitle = "Edit"

  /// The actions under the list: new entries, then what to do with the selected one.
  @ViewBuilder private var editBar: some View {
    if isEditing {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: LedgerTheme.Space.s) {
          createButtons
          Divider().frame(height: 20)
          selectionActions
          Spacer(minLength: 0)
          quickAdd
        }
        VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
          HStack(spacing: LedgerTheme.Space.s) { createButtons }
          HStack(spacing: LedgerTheme.Space.s) { selectionActions }
          quickAdd
        }
      }
    }
  }

  @ViewBuilder private var createButtons: some View {
    Button {
      entryForm = EntryFormRequest()
    } label: {
      Label("New Transaction", systemImage: "plus")
    }
    .buttonStyle(LedgerPrimaryButtonStyle())
    .accessibilityLabel("New income or expense")
    Button("New Split…") { showingSplitForm = true }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .accessibilityLabel("New split purchase")
  }

  /// Watch only the amount so a note or date change leaves what the person typed alone.
  private var selectedAmount: CurrencyAmount? { selectedRevision?.draft.movement.first?.amount }

  /// Always replace the text so Save can't put back an old amount or one from another entry.
  private func startAmountEdit() {
    amountLiteral = Self.amountToCorrect(
      selectedID, in: transactions, hidesAmounts: formatter.hidesAmounts)
  }

  /// The selected entry's current amount, or nothing when no entry is selected or amounts are
  /// hidden (#173), because selecting an entry must not show its amount.
  nonisolated static func amountToCorrect(
    _ id: String?, in transactions: [LedgerTransactionSnapshot], hidesAmounts: Bool
  ) -> String {
    guard let id, !hidesAmounts else { return "" }
    let entry = transactions.first { $0.id == id }?.currentRevision.draft.movement.first
    return entry.map { EntryAmount.text($0.amount.amount) } ?? ""
  }

  private var selectionIsDeleted: Bool { selectedRevision?.lifecycle == .tombstoned }
  private var selectedRevision: LedgerTransactionRevision? {
    guard let selectedID else { return nil }
    return transactions.first { $0.id == selectedID }?.currentRevision
  }
  /// One line of a split opens the whole split, so its lines still add up.
  private func openSplit(_ id: String) {
    guard let entry = transactions.first(where: { $0.id == id }) else { return }
    if let problem = LedgerJourney.splitProblem(for: entry) {
      bulkPrompt = .refused(problem)
    } else {
      entrySheet = .split(id)
    }
  }

  /// Files one entry under a category. Pressing it is the answer, so nothing
  /// asks again; the notice under the list takes it back.
  private func file(_ id: String, under categoryID: String?) {
    switch planBulkEdit?(.category(categoryID), [id]) {
    case .confirm(let plan): applyBulkEdit?(plan)
    case let refused?: bulkPrompt = refused
    case nil: break
    }
  }

  private func openEdit(_ id: String) {
    let purchaseID = transactions.first { $0.id == id }?.currentRevision.draft.sourceLiterals
      .first { $0.field == "split.purchaseID" }?.literal
    if editSplit != nil, let purchase = splitPurchases.first(where: { $0.id == purchaseID }) {
      editingSplit = purchase
    } else {
      entrySheet = .edit(id)
    }
  }
  private var canEditSelected: Bool { selectedRevision?.lifecycle == .active }
  private var canRefundSelected: Bool {
    canEditSelected && selectedRevision?.draft.kind == .expense
  }

  @ViewBuilder private var selectionActions: some View {
    TextField("Amount", text: $amountLiteral)
      .textFieldStyle(.roundedBorder)
      .frame(width: 110)
      .disabled(selectedID == nil)
      .accessibilityLabel("Corrected amount for the selected transaction")
    Button("Save") {
      guard let selectedID, !amountLiteral.isEmpty else { return }
      saveAmount(selectedID, amountLiteral)
    }
    .buttonStyle(LedgerSecondaryButtonStyle())
    .disabled(selectedID == nil)
    .accessibilityLabel("Save amount")
    Menu("Selected") {
      if saveEdit != nil {
        Button("Edit…") { if let selectedID { openEdit(selectedID) } }
          .disabled(!canEditSelected)
      }
      if saveRefund != nil {
        Button("Refund…") { entrySheet = selectedID.map(EntrySheet.refund) }
          .disabled(!canRefundSelected)
      }
      Button("Duplicate") {
        guard let selectedID else { return }
        copy(selectedID)
      }
      Button("Change Date…") { datingID = selectedID }
        .disabled(selectionIsDeleted)
      if saveTags != nil {
        Button("Edit Tags…") { taggingID = selectedID }
      }
      if saveAsTemplate != nil {
        Button("Save as Template…") { templatingID = selectedID }
      }
      Divider()
      if selectionIsDeleted, let reopen {
        Button("Restore Transaction") {
          guard let selectedID else { return }
          reopen([selectedID])
        }
      } else if selectedID.map(splitTransactionIDs.contains) != true {
        // A line of a split goes with its purchase, which is deleted from its own row.
        Button("Delete Transaction", role: .destructive) {
          guard let selectedID else { return }
          tombstone(selectedID)
        }
      }
    }
    .fixedSize()
    .disabled(selectedID == nil)
    .accessibilityLabel("Actions for the selected transaction")
  }

  @ViewBuilder private var quickAdd: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      TextField("Quick add amount", text: $macAmountLiteral)
        .textFieldStyle(.roundedBorder)
        .frame(width: 130)
        .accessibilityLabel("Quick add amount")
      Button("Add") {
        guard !macAmountLiteral.isEmpty else { return }
        addMacTransaction(macAmountLiteral)
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .accessibilityLabel("Add Mac transaction")
    }
  }

  /// Opens the form for a Shortcuts request once the ledger's accounts have loaded, so the
  /// form never opens empty on a cold launch.
  private func presentIntentIfNeeded() {
    guard let intentRequest, entryForm == nil, !accounts.isEmpty else { return }
    guard intentRequest.kind == .addExpense || intentRequest.kind == .addIncome else { return }
    entryForm = EntryFormRequest(upcoming: intentRequest.showsUpcoming ? upcoming : nil)
  }
}

/// One showing of the entry form. Upcoming travels with it, so the sheet never shows a value
/// from before it opened.
struct EntryFormRequest: Identifiable {
  let id = UUID()
  var upcoming: LedgerUpcoming? = nil
  /// The day the entry happened, when the calendar asked for one.
  var day: SourceLocalDate? = nil
}

/// The entry form, with Upcoming beside it when the daily reminder opened it (#171).
struct EntryFormWithUpcoming: View {
  let form: NativeTransactionForm
  let upcoming: LedgerUpcoming?
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]

  var body: some View {
    HStack(alignment: .top, spacing: 0) {
      form
      if let upcoming {
        Divider()
        UpcomingPanel(upcoming: upcoming, accounts: accounts, categories: categories)
          .frame(width: 300)
          .frame(minHeight: 380, maxHeight: 560)
      }
    }
  }
}

/// To Review (#238) as `LedgerView` shows it: the entries waiting and what marking does.
struct LedgerReviewMode {
  let waitingIDs: Set<String>
  let markReviewed: ([String]) -> Void
  let markAllReviewed: () -> Void

  static let title = "To Review"
  static let emptyTitle = "Nothing to review"
  static let emptyText =
    "Entries the app adds for you (recurring dates, installments, imports) wait here until you've checked them."

  static func waitingText(_ count: Int) -> String {
    "\(count) \(count == 1 ? "entry" : "entries") to review"
  }
}
