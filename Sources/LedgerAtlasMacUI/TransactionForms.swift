import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

struct NativeTransactionForm: View {
  /// The account the last entry used, so the next form starts there (#169).
  static let lastAccountKey = "LedgerAtlas.entry.lastAccountID"

  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let intent: LedgerIntentRequest?
  let tags: [LedgerTag]
  /// The open ledger's entries, searched for an earlier entry with the memo typed (#169).
  let entries: [LedgerTransactionSnapshot]
  /// (submission ID, amount literal, type, account ID, category ID, note, day, tags), answering what
  /// the Save did. The submission ID is fixed for one entry, so a repeated Save is the same
  /// submission, not a new entry.
  let onSave:
    (
      String, String, LedgerEntryType, String, String?, String?, SourceLocalDate,
      LedgerTagLinks
    )
      -> NativeEntrySaveResult
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @AppStorage(Self.lastAccountKey) private var lastAccountID = ""
  @State private var isSaving = false
  /// What this entry holds; a save that succeeds starts a fresh one.
  @State private var entry: NativeEntryFields
  @State private var kind: LedgerEntryType = .expense
  @State private var accountID = ""
  /// The day it happened. A day the person picks stays for the next entry, like the account, so
  /// a Saturday's receipts can be typed on Monday.
  @State private var day = EntryDateField.today()
  @State private var dayChosen = false
  /// The account a new entry starts on: the last one saved, so a suggestion can be taken back.
  @State private var defaultAccountID = ""
  /// The memo and kind the shown suggestion was looked up for.
  @State private var suggestedFor: SuggestionKey?
  @FocusState private var amountFocused: Bool

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory], intent: LedgerIntentRequest? = nil,
    tags: [LedgerTag] = [], entries: [LedgerTransactionSnapshot] = [],
    onSave: @escaping (
      String, String, LedgerEntryType, String, String?, String?, SourceLocalDate,
      LedgerTagLinks
    ) -> NativeEntrySaveResult
  ) {
    self.accounts = accounts
    self.categories = categories
    self.intent = intent
    self.tags = tags
    self.entries = entries
    self.onSave = onSave
    var entry = NativeEntryFields()
    entry.amount = intent?.amountLiteral ?? ""
    entry.note = intent?.note ?? ""
    _entry = State(initialValue: entry)
    _kind = State(initialValue: intent?.kind == .addIncome ? .income : .expense)
  }

  private var availableCategories: [LedgerCategory] {
    kind.categoryKind.map {
      EntryCategoryPicker.choices(categories, kind: $0, keeping: nil)
    } ?? []
  }

  /// Hidden accounts aren't offered, so a new entry never starts on one.
  private var activeAccounts: [LedgerAccount] { EntryAccounts.choices(accounts) }

  /// "Account and category from 3 Oct", while the form still shows what was suggested.
  private var suggestionText: String? {
    guard let suggestion = entry.suggestion else { return nil }
    let account =
      suggestion.accountID != nil && suggestion.accountID == accountID && !entry.accountChosen
    let category =
      suggestion.categoryID != nil && suggestion.categoryID == entry.categoryID
      && !entry.categoryChosen
    let what: String
    switch (account, category) {
    case (true, true): what = "Account and category"
    case (true, false): what = "Account"
    case (false, true): what = "Category"
    case (false, false): return nil
    }
    return "\(what) suggested from an entry on \(formatter.date(suggestion.fromDay))"
  }

  var body: some View {
    Form {
      if activeAccounts.isEmpty {
        LedgerEmptyState(
          "No open accounts", systemImage: "rectangle.stack",
          message: "Create an account, or restore a closed one, before entering a transaction."
        ) {
          Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
      } else {
        TextField("Amount", text: $entry.amount)
          .focused($amountFocused)
        Picker("Type", selection: $kind) {
          ForEach([LedgerEntryType.expense, .income, .refund], id: \.self) {
            Text($0.title).tag($0)
          }
        }
        if kind == .refund {
          LedgerFormNote("Money back from something you bought. It lowers what you spent in its category.")
        }
        Picker(
          "Account",
          selection: Binding(
            get: { accountID }, set: { accountID = $0; entry.accountChosen = true })
        ) {
          ForEach(activeAccounts, id: \.id) { account in
            Text("\(account.name) (\(account.currencyUnit))").tag(account.id)
          }
        }
        Picker(
          "Category",
          selection: Binding(
            get: { entry.categoryID }, set: { entry.categoryID = $0; entry.categoryChosen = true })
        ) {
          Text("No category").tag(String?.none)
          ForEach(availableCategories, id: \.id) { category in
            Text(CategoryPresentation.label(category, in: categories)).tag(Optional(category.id))
          }
        }
        EntryDateField(
          day: Binding(
            get: { day },
            set: {
              day = $0
              dayChosen = true
            }))
        TextField("Note (optional)", text: $entry.note)
        if let suggestionText {
          Text(suggestionText)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .accessibilityLabel(suggestionText)
        }
        let activeTags = AnnotationPresentation.selectableTags(tags, keeping: [])
        if !activeTags.isEmpty {
          Section("Tags") {
            ForEach(activeTags, id: \.id) { tag in
              Toggle(
                tag.name,
                isOn: Binding(
                  get: { entry.selectedTags.contains(tag.id) },
                  set: {
                    if $0 { entry.selectedTags.insert(tag.id) } else { entry.selectedTags.remove(tag.id) }
                  }))
            }
          }
        }
        if let error = entry.saveError {
          Text(error)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.negative)
            .fixedSize(horizontal: false, vertical: true)
        } else if let notice = entry.saveNotice {
          Text(notice)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
        } else if entry.savedCount > 0 {
          Text(
            entry.savedCount == 1
              ? "Saved. Enter the next one." : "Saved \(entry.savedCount). Enter the next one.")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
        HStack {
          // Escape closes; Return saves and starts the next entry with the account kept.
          Button(entry.savedCount == 0 ? "Cancel" : "Done", role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
          Spacer()
          Button("Save") { save() }
            .keyboardShortcut(.defaultAction)
            .disabled(
              isSaving || entry.amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || accountID.isEmpty)
        }
      }
    }
    .padding(20)
    .frame(width: 460)
    .onAppear {
      if accountID.isEmpty {
        accountID =
          activeAccounts.first(where: { $0.id == lastAccountID })?.id
          ?? activeAccounts.first?.id ?? ""
      }
      defaultAccountID = accountID
      amountFocused = true
    }
    .onChange(of: kind) { _, _ in
      if let categoryID = entry.categoryID,
        !availableCategories.contains(where: { $0.id == categoryID })
      {
        entry.categoryID = nil
        // The person's pick no longer applies, so a suggestion may fill the empty field.
        entry.categoryChosen = false
      }
    }
    // Looked up a moment after typing stops, off the main thread: on a 100,000-entry ledger
    // the scan takes a noticeable fraction of a second.
    .task(id: SuggestionKey(note: entry.note, kind: kind)) {
      await suggest()
    }
    .accessibilityElement(children: .contain)
  }

  /// A memo and kind as the matcher sees them: a case or spacing edit is the same memo, so it
  /// neither withdraws the suggestion nor starts another lookup.
  private struct SuggestionKey: Equatable {
    let memo: String
    let kind: LedgerEntryType
    init(note: String, kind: LedgerEntryType) {
      memo = LedgerEntrySuggestion.normalizedMemo(note)
      self.kind = kind
    }
  }

  private func suggest() async {
    let memo = entry.note
    let kind = kind
    guard !LedgerEntrySuggestion.normalizedMemo(memo).isEmpty, !entries.isEmpty else {
      withdrawSuggestion()
      return
    }
    // The old suggestion goes the moment the memo or kind changes, not after the lookup, so a
    // Save pressed while typing never carries values chosen for different words.
    if suggestedFor != SuggestionKey(note: memo, kind: kind) { withdrawSuggestion() }
    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
    let (accounts, categories, entries) = (accounts, categories, entries)
    let found = await Task.detached(priority: .userInitiated) {
      LedgerEntrySuggestion.suggestion(
        // A refund goes back to where the money was spent, so an expense's words fit it.
        forMemo: memo, kind: kind == .refund ? .expense : kind.kind, accounts: accounts, categories: categories,
        transactions: entries)
    }.value
    guard !Task.isCancelled,
      SuggestionKey(note: memo, kind: kind) == SuggestionKey(note: entry.note, kind: self.kind)
    else { return }
    withdrawSuggestion()
    guard let found else { return }
    entry.suggestion = found
    suggestedFor = SuggestionKey(note: memo, kind: kind)
    // Fill only what the person hasn't chosen; nothing is saved until they save.
    if !entry.accountChosen, let id = found.accountID,
      activeAccounts.contains(where: { $0.id == id })
    {
      accountID = id
    }
    if !entry.categoryChosen, let id = found.categoryID,
      availableCategories.contains(where: { $0.id == id })
    {
      entry.categoryID = id
    }
  }

  /// Takes back what the last suggestion filled once the memo no longer matches it, so a
  /// field never keeps a suggested value without the words that say where it came from.
  /// Anything the person picked themselves stays.
  private func withdrawSuggestion() {
    suggestedFor = nil
    guard let old = entry.suggestion else { return }
    entry.suggestion = nil
    if !entry.accountChosen, old.accountID != nil, accountID == old.accountID {
      accountID = defaultAccountID
    }
    if !entry.categoryChosen, old.categoryID != nil, entry.categoryID == old.categoryID {
      entry.categoryID = nil
    }
  }

  private func save() {
    guard !isSaving else { return }
    // Return can come before the lookup task has run for the latest keystroke.
    if entry.suggestion != nil, suggestedFor != SuggestionKey(note: entry.note, kind: kind) {
      withdrawSuggestion()
    }
    let cleanAmount = entry.amount.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanAmount.isEmpty, !accountID.isEmpty else { return }
    isSaving = true
    defer { isSaving = false }
    let cleanNote = entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
    let links = (try? LedgerTagLinks(Array(entry.selectedTags))) ?? .empty
    entry.finishSave(
      onSave(
        entry.submissionID, cleanAmount, kind, accountID, entry.categoryID,
        cleanNote.isEmpty ? nil : cleanNote, day, links))
    guard entry.saveError == nil else { return }
    if !dayChosen { day = EntryDateField.today() }
    lastAccountID = accountID
    defaultAccountID = accountID
    amountFocused = true
  }
}

/// What one entry in the form holds (#169), and what a save keeps of it.
struct NativeEntryFields: Equatable {
  var submissionID = UUID().uuidString
  var amount = ""
  var note = ""
  var categoryID: String?
  var selectedTags: Set<String> = []
  /// Set once the person picks an account or category themselves; a suggestion never
  /// overrides a choice.
  var accountChosen = false
  var categoryChosen = false
  var suggestion: LedgerEntrySuggestion?
  /// Entries saved since the form opened, for "Saved. Enter the next one."
  var savedCount = 0
  /// Why the last Save did not save, shown under the form until the next Save.
  var saveError: String?
  /// What a Save that did save needs said, such as an earlier Save having recorded it.
  var saveNotice: String?

  /// After `onSave` answers. Saved: a fresh entry with a new submission ID, so the next Save is
  /// a new entry; the form keeps the kind and account. Not saved: every field and the same
  /// submission ID stay, so nothing typed is lost and Save again is the same submission.
  mutating func finishSave(_ result: NativeEntrySaveResult) {
    switch result {
    case .saved: self = NativeEntryFields(savedCount: savedCount + 1)
    case .savedEarlier(let notice):
      self = NativeEntryFields(savedCount: savedCount + 1, saveNotice: notice)
    case .notSaved(let failure): saveError = failure
    }
  }
}

/// Records one purchase across categories, or changes it. Lines can be added and removed (#275).
struct SplitPurchaseForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  /// When set, the form edits this purchase: its lines and the purchase keep their identity.
  let existing: LedgerSplitPurchase?
  /// Nil once saved, or why it wasn't.
  let onSave: (LedgerSplitDraft) -> String?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var fields: SplitFields
  @State private var problem: String?

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory], existing: LedgerSplitPurchase? = nil,
    hidesAmounts: Bool = false, onSave: @escaping (LedgerSplitDraft) -> String?
  ) {
    self.accounts = accounts
    self.categories = categories
    self.existing = existing
    self.onSave = onSave
    _fields = State(
      initialValue: existing.map { SplitFields($0, hidesAmounts: hidesAmounts) }
        ?? SplitFields(
          accountID: EntryAccounts.choices(accounts).first?.id ?? "", day: EntryDateField.today()))
  }

  private var availableCategories: [LedgerCategory] {
    let current = Set(existing?.lines.map(\.categoryID) ?? [])
    return categories.filter {
      ($0.lifecycle == .active && !$0.hidden && $0.kind == .expense) || current.contains($0.id)
    }
    .sorted { $0.name < $1.name }
  }

  private var accountChoices: [LedgerAccount] {
    EntryAccounts.choices(accounts, keeping: Set([existing?.accountID].compactMap { $0 }))
  }

  var body: some View {
    let available = availableCategories
    Form {
      if accountChoices.isEmpty || available.isEmpty {
        LedgerEmptyState(
          "Split purchase needs setup", systemImage: "square.split.2x1",
          message: "Create an account and an expense category first."
        ) {
          Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
      } else {
        LedgerFormTitle(existing == nil ? "New split purchase" : "Edit split purchase")
        LedgerAmountField(
          title: "Total (optional)", text: $fields.total, keepsWhenEmpty: existing != nil)
        EntryAccountPicker(
          title: "Account", accounts: accountChoices, selection: $fields.accountID)
        EntryDateField(day: $fields.day)
        TextField("Purchase note (optional)", text: $fields.note)
        lines(available)
        if problem == nil, let mismatch {
          LedgerFormNote(mismatch)
        }
        LedgerFormButtons(
          problem: problem, title: existing == nil ? "Save split purchase" : "Save changes",
          save: save)
      }
    }
    .padding(20)
    .frame(width: 560)
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private func lines(_ available: [LedgerCategory]) -> some View {
    Section("Lines") {
      // Two lines fit without scrolling; a long receipt scrolls inside the form, so the
      // buttons stay on screen.
      ScrollView {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
          ForEach(Array(fields.lines.enumerated()), id: \.element.id) { index, line in
            row(line.id, number: index + 1, available)
          }
        }
        .padding(.trailing, LedgerTheme.Space.s)
      }
      .frame(height: min(CGFloat(fields.lines.count) * 74, 300))
      Button("Add Line", systemImage: "plus") { fields.addLine() }
        .disabled(!fields.canAddLine)
    }
  }

  private func row(_ id: Int, number: Int, _ available: [LedgerCategory]) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
      HStack(spacing: LedgerTheme.Space.s) {
        Picker("Category", selection: $fields[line: id].categoryID) {
          Text("Choose category…").tag("")
          ForEach(available, id: \.id) { category in
            Text(CategoryPresentation.label(category, in: categories)).tag(category.id)
          }
        }
        .labelsHidden()
        .accessibilityLabel("Category of line \(number)")
        LedgerAmountField(
          title: "Amount", text: $fields[line: id].amount,
          keepsWhenEmpty: fields[line: id].lineID != nil
        )
        .labelsHidden()
        .frame(width: 120)
        .accessibilityLabel("Amount of line \(number)")
        Button("Remove line \(number)", systemImage: "minus.circle") { fields.removeLine(id) }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .disabled(!fields.canRemoveLine)
          .help("Remove this line")
      }
      TextField(
        "Description", text: $fields[line: id].description, prompt: Text("Description (optional)")
      )
      .labelsHidden()
      .accessibilityLabel("Description of line \(number)")
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Split line \(number)")
  }

  /// How far the lines are from the total, so a save that would be refused is explained first.
  private var mismatch: String? {
    accounts.first { $0.id == fields.accountID }.flatMap {
      fields.mismatch(unit: $0.currencyUnit, formatter: formatter)
    }
  }

  private func save() {
    switch fields.reading(changing: existing, accounts: accounts, formatter: formatter) {
    case .problem(let text): problem = text
    case .value(let draft):
      problem = onSave(draft)
      if problem == nil { dismiss() }
    }
  }
}
