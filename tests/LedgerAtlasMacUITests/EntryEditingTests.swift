import AppKit
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

private let today = try! SourceLocalDate(year: 2026, month: 3, day: 10)
private let written = UTCInstant(epochMilliseconds: 1_773_100_800_000)
private let later = UTCInstant(epochMilliseconds: 1_773_100_900_000)

/// A ledger open for editing with a bank, a card and a dollar account, and one category of each
/// kind.
@MainActor
private struct Fixture {
  let journey = LedgerJourney()
  let bank: LedgerAccount
  let card: LedgerAccount
  let dollars: LedgerAccount
  let food: LedgerCategory
  let travel: LedgerCategory
  let salary: LedgerCategory

  init(_ url: URL) throws {
    let origin = try LedgerOrigin.macNative()
    func account(_ name: String, _ seed: Character, _ unit: String = "INR") throws -> LedgerAccount {
      try LedgerAccount(
        id: StableLedgerID.account(origin: origin, localKey: String(repeating: seed, count: 64)),
        name: name, currencyUnit: unit, origin: origin)
    }
    func category(_ name: String, _ seed: Character, _ kind: LedgerCategoryKind) throws
      -> LedgerCategory
    {
      try LedgerCategory(
        id: StableLedgerID.category(origin: origin, localKey: String(repeating: seed, count: 64)),
        name: name, kind: kind, origin: origin)
    }
    bank = try account("Bank", "1")
    card = try account("Card", "2")
    dollars = try account("Dollars", "3", "USD")
    food = try category("Food", "4", .expense)
    travel = try category("Travel", "5", .expense)
    salary = try category("Salary", "6", .income)
    _ = try LedgerStoreLifecycle.create(at: url)
    try journey.beginEditing(url)
    for each in [bank, card, dollars] { try journey.createAccount(each) }
    for each in [food, travel, salary] { try journey.createCategory(each) }
  }

  @discardableResult
  func expense(_ amount: String, note: String? = "Lunch") throws -> LedgerTransactionRevision {
    try journey.createNativeTransaction(
      amountLiteral: amount, kind: .expense, accountID: bank.id, categoryID: food.id, note: note,
      day: today, createdAt: written)
  }

  func entry(_ id: String) throws -> LedgerTransactionSnapshot {
    try #require(journey.snapshot?.transactions.first { $0.id == id })
  }

  func refund(
    _ id: String, _ amount: String?, into account: LedgerAccount? = nil,
    submission: String = UUID().uuidString, hidesAmounts: Bool = false
  ) throws -> String? {
    journey.saveRefund(
      EntryRefundRequest(
        submissionID: submission, transactionID: id, accountID: (account ?? bank).id,
        amount: try amount.map { try ExactDecimal($0) }, day: today, note: nil),
      createdAt: later, hidesAmounts: hidesAmounts)
  }
}

@MainActor
private func withFixture(_ body: (Fixture) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try body(Fixture(directory.appendingPathComponent("canonical.sqlite")))
}

/// #271: account, category, amount, date and note are corrected together, as one edit.
@MainActor
@Test func aWholeEntryIsCorrectedInOneEdit() throws {
  try withFixture { ledger in
    let id = try ledger.expense("250").transactionID
    let entry = try ledger.entry(id)
    var edit = LedgerEntryEdit(entry.currentRevision.draft)
    edit.amount = try ExactDecimal("275.50")
    edit.accountID = ledger.card.id
    edit.categoryID = ledger.travel.id
    edit.day = try SourceLocalDate(year: 2026, month: 3, day: 8)
    edit.note = "Train"
    let message = ledger.journey.saveEdit(
      edit, transactionID: id, expectedRevisionID: entry.currentRevision.id, createdAt: later)
    #expect(message == nil)
    let saved = try ledger.entry(id).currentRevision
    #expect(saved.revision == 2)
    #expect(LedgerEntryEdit(saved.draft) == edit)
  }
}

/// Keep the same view and selection as the journey publishes each edit.
private struct EditableLedger: View {
  let journey: LedgerJourney

  var body: some View {
    if let snapshot = journey.snapshot {
      LedgerView(
        state: .loaded(LedgerSession.Presentation(snapshot: snapshot)), isEditing: true,
        accounts: snapshot.accounts, categories: snapshot.categories,
        transactions: snapshot.transactions, splitPurchases: [], splitTransactionIDs: [],
        splitNotice: nil, intentRequest: nil, consumeIntent: {}, open: {},
        lifecycleMessage: nil, lastFailure: nil, beginEditing: {}, saveAmount: { _, _ in },
        saveDate: { _, _ in }, tombstone: { _ in }, copy: { _ in }, addMacTransaction: { _ in },
        createTransaction: { _, _, _, _, _, _, _, _ in .saved }, createSplit: { _ in nil })
    }
  }
}

@MainActor
@Test func theCorrectionFieldTracksTheAmountAndIgnoresNoteEdits() async throws {
  let root = try await MountedRoot(showing: .overview, appWindow: true, readsInProcess: true)
  defer { root.close() }
  let ledger = try Fixture(root.directory.appendingPathComponent("Expense.sqlite"))
  let id = try ledger.expense("500.00").transactionID
  root.window.contentViewController = NSHostingController(
    rootView: NavigationStack { EditableLedger(journey: ledger.journey) })
  root.window.setContentSize(NSSize(width: 1240, height: 600))
  try await root.settle()

  let label = "Corrected amount for the selected transaction"
  func fieldText() -> String? {
    root.accessibilityElements().first { $0.spokenName == label }?.value
  }
  func waitForText(_ text: String) async throws {
    for _ in 0..<30 where fieldText() != text {
      try await Task.sleep(for: .milliseconds(100))
    }
    try #require(fieldText() == text)
  }

  try #require(selectFirstEntry(in: root.window))
  try await waitForText("500.00")
  try ledger.journey.correctAmount(transactionID: id, amountLiteral: "800.00", createdAt: later)
  try await waitForText("800.00")

  try #require(root.click(named: label))
  let editor = try #require(root.window.firstResponder as? NSTextView)
  editor.selectAll(nil)
  editor.insertText("925.50")
  try #require(root.window.makeFirstResponder(nil))
  try await waitForText("925.50")

  let revision = try ledger.entry(id).currentRevision
  var edit = LedgerEntryEdit(revision.draft)
  edit.note = "Dinner"
  try ledger.journey.editEntry(
    transactionID: id, expectedRevisionID: revision.id, to: edit, createdAt: later)
  // Wait for the new note so we don't check the draft against the old snapshot.
  for _ in 0..<30 where !root.spoken().contains(where: { $0.contains("Dinner") }) {
    try await Task.sleep(for: .milliseconds(100))
  }
  #expect(root.spoken().contains { $0.contains("Dinner") })
  #expect(fieldText() == "925.50")
}

/// Which form is open, and what Delete was asked for one by one.
@MainActor @Observable
private final class SplittingState {
  var sheet: EntrySheet?
  var selectedIDs: Set<String> = []
  var deletedEntries: [String] = []
}

/// The list and its forms put together as in Transactions, over a ledger that is really written.
private struct SplittingLedger: View {
  let journey: LedgerJourney
  @Bindable var state: SplittingState

  var body: some View {
    if let snapshot = journey.snapshot {
      let listing = LedgerApplication.splitPurchaseListing(from: snapshot)
      let lineIDs = Set(snapshot.transactions.filter(LedgerEntryEdit.isSplitLine).map(\.id))
        .subtracting(listing.closedTransactionIDs)
      LedgerBrowseList(
        transactions: snapshot.transactions, hiddenIDs: [], splitLineIDs: lineIDs,
        purchaseLineIDs: lineIDs, accounts: snapshot.accounts, categories: snapshot.categories,
        splitPurchases: listing.purchases, selectedIDs: $state.selectedIDs, copy: { _ in },
        tombstone: { state.deletedEntries.append($0) },
        closeSplit: { try? journey.closeSplit(purchaseID: $0.id, createdAt: later) }
      )
      .modifier(
        EntrySheets(
          sheet: $state.sheet, transactions: snapshot.transactions, accounts: snapshot.accounts,
          categories: snapshot.categories, saveEdit: { _, _, _ in nil }, saveRefund: { _ in nil },
          saveSplit: { journey.saveSplit(of: $0, as: $1, createdAt: later) }))
    }
  }
}

/// The amount of each line in the split form, from the top. They are the form's narrow fields: how
/// a text field passes on its spoken name differs between Macs, so that can't find them.
@MainActor
private func amountFields(in form: NSWindow) -> [NSTextField] {
  func fields(in view: NSView) -> [NSTextField] {
    ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
  }
  func top(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }
  return (form.contentView.map(fields) ?? [])
    .filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.frame.width < 150 }
    .sorted { top($0) > top($1) }
}

/// Click an entry, split it in the form, press Delete: with no click in between, the key reaches
/// the list again after the form closes, and deletes the whole purchase.
@MainActor
@Test func deleteRightAfterSplittingInTheFormDeletesThePurchase() async throws {
  let root = try await MountedRoot(showing: .overview, appWindow: true, readsInProcess: true)
  defer { root.close() }
  let ledger = try Fixture(root.directory.appendingPathComponent("Split.sqlite"))
  try ledger.expense("500.00", note: "Market")
  try ledger.expense("500.00", note: "Shop")
  let state = SplittingState()
  root.window.contentViewController = NSHostingController(
    rootView: NavigationStack { SplittingLedger(journey: ledger.journey, state: state) })
  root.window.setContentSize(NSSize(width: 1240, height: 600))
  try await root.settle()

  try #require(selectFirstEntry(in: root.window))
  let id = try #require(state.selectedIDs.first, "the click selected nothing")
  state.sheet = .split(id)
  for _ in 0..<30 where root.window.attachedSheet == nil {
    try await Task.sleep(for: .milliseconds(100))
  }
  let form = try #require(root.window.attachedSheet, "the form didn't open")
  try await Task.sleep(for: .milliseconds(800))
  captureLog("split form says: \(root.spoken(in: form))")
  let fields = amountFields(in: form)
  try #require(fields.count == 2, "\(fields.map(\.frame)) of: \(root.spoken(in: form))")
  for (field, amount) in zip(fields, ["300", "200"]) {
    try #require(form.makeFirstResponder(field))
    let editor = try #require(form.firstResponder as? NSTextView, "\(field) isn't edited")
    editor.selectAll(nil)
    editor.insertText(amount, replacementRange: editor.selectedRange())
    try await Task.sleep(for: .milliseconds(200))
  }
  try #require(
    root.chooseMenuItem("Travel", from: "Category of line 2", orRow: 1, in: form),
    "no category for line 2")
  try #require(root.click(named: "Split entry", in: form))
  for _ in 0..<30 where root.window.attachedSheet != nil {
    try await Task.sleep(for: .milliseconds(100))
  }
  try #require(
    root.window.attachedSheet == nil, "the form stayed open: \(root.spoken(in: form))")
  // Not `pump`, which holds back what SwiftUI does on the main queue, such as moving the focus.
  try await Task.sleep(for: .milliseconds(800))
  let saved = try #require(ledger.journey.snapshot)
  let lines = saved.transactions.filter(LedgerEntryEdit.isSplitLine).map(\.id)
  try #require(lines.count == 2)
  #expect(state.selectedIDs.isEmpty)

  let focus = root.window.firstResponder.map { "\(type(of: $0))" } ?? "none"
  root.press("\u{7f}", keyCode: 51)
  try await Task.sleep(for: .milliseconds(300))
  #expect(state.deletedEntries.isEmpty)
  for other in saved.transactions where !lines.contains(other.id) {
    #expect(try ledger.entry(other.id).currentRevision.lifecycle == .active)
  }
  for line in lines {
    #expect(
      try ledger.entry(line).currentRevision.lifecycle == .tombstoned,
      "Delete did nothing: first responder \(focus), key window \(root.window.isKeyWindow)")
  }
}

/// An edit made on an old version of the entry is refused and changes nothing.
@MainActor
@Test func anEditOfAnEntryThatChangedSinceIsRefusedInWords() throws {
  try withFixture { ledger in
    let first = try ledger.expense("250")
    var edit = LedgerEntryEdit(first.draft)
    edit.note = "Dinner"
    let saved = ledger.journey.saveEdit(
      edit, transactionID: first.transactionID, expectedRevisionID: first.id, createdAt: later)
    #expect(saved == nil)
    edit.note = "Breakfast"
    let stale = ledger.journey.saveEdit(
      edit, transactionID: first.transactionID, expectedRevisionID: first.id, createdAt: later)
    let conflict = LedgerJourney.entryEditMessage(for: LedgerStore.Error.revisionConflict)
    #expect(stale == conflict)
    #expect(try ledger.entry(first.transactionID).currentRevision.draft.note == "Dinner")
  }
}

/// #269: a refund lowers spending in the expense's category, and is never income.
@MainActor
@Test func aRefundLowersSpendingAndIsNotIncome() throws {
  try withFixture { ledger in
    let id = try ledger.expense("1000").transactionID
    let message = try ledger.refund(id, "400", into: ledger.card)
    #expect(message == nil)
    let snapshot = try #require(ledger.journey.snapshot)
    let month = try LedgerPeriodStatistics(
      accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions, unitCode: "INR",
      period: LedgerStatisticsPeriod(
        start: SourceLocalDate(year: 2026, month: 3, day: 1),
        end: SourceLocalDate(year: 2026, month: 4, day: 1)))
    let left = try ExactDecimal("600")
    let zero = try ExactDecimal("0")
    #expect(month.expense == left)
    #expect(month.income == zero)
    let refund = try #require(
      snapshot.transactions.map(\.currentRevision.draft).first { $0.isRefund })
    #expect(refund.reportCategoryID == ledger.food.id)
    #expect(refund.refundedTransactionID == id)
  }
}

/// Refunds of one expense never add up to more than it cost, and a repeated Save is one refund.
@MainActor
@Test func refundsStopAtWhatTheExpenseCost() throws {
  try withFixture { ledger in
    let id = try ledger.expense("1000").transactionID
    let form = UUID().uuidString
    #expect(try ledger.refund(id, "600", submission: form) == nil)
    let entries = try #require(ledger.journey.snapshot).transactions.count
    let tooMuch = try ledger.refund(id, "500")
    #expect(tooMuch?.contains("400") == true)
    let hidden = try ledger.refund(id, "500", hidesAmounts: true)
    #expect(hidden == "That is more than is left to refund.")
    #expect(ledger.journey.snapshot?.transactions.count == entries)
    // Empty means all that is left.
    let rest = try ledger.refund(id, nil)
    #expect(rest == nil)
    let again = try ledger.refund(id, "1")
    #expect(again == "This expense is already refunded in full.")
  }
}

/// Raising a refund by editing it is held to the same limit, not counting itself.
@MainActor
@Test func editingARefundKeepsItWithinTheExpense() throws {
  try withFixture { ledger in
    let id = try ledger.expense("1000").transactionID
    #expect(try ledger.refund(id, "400") == nil)
    let refund = try #require(
      ledger.journey.snapshot?.transactions.first { $0.currentRevision.draft.isRefund })
    var edit = LedgerEntryEdit(refund.currentRevision.draft)
    #expect(edit.type == .refund)
    edit.amount = try ExactDecimal("1001")
    let tooMuch = ledger.journey.saveEdit(
      edit, transactionID: refund.id, expectedRevisionID: refund.currentRevision.id,
      createdAt: later)
    #expect(tooMuch != nil)
    edit.amount = try ExactDecimal("1000")
    let whole = ledger.journey.saveEdit(
      edit, transactionID: refund.id, expectedRevisionID: refund.currentRevision.id,
      createdAt: later)
    #expect(whole == nil)
  }
}

/// A refund entered on its own, with no expense to pick, and its copy both stay refunds.
@MainActor
@Test func aRefundFromTheEntryFormAndItsCopyStayRefunds() throws {
  try withFixture { ledger in
    let result = ledger.journey.saveNativeEntry(
      amountLiteral: "75", kind: .expense, accountID: ledger.bank.id, categoryID: ledger.food.id,
      note: "Returned shirt", day: today, createdAt: written, submissionID: UUID().uuidString,
      tags: .empty, isRefund: true)
    #expect(result == .saved)
    let refund = try #require(ledger.journey.snapshot?.transactions.first)
    #expect(refund.currentRevision.draft.isRefund)
    _ = try ledger.journey.copyTransaction(transactionID: refund.id, createdAt: later)
    let drafts = try #require(ledger.journey.snapshot).transactions.map(\.currentRevision.draft)
    #expect(drafts.count == 2)
    #expect(drafts.allSatisfy { $0.isRefund && $0.reportCategoryID == ledger.food.id })
  }
}

/// The account a form starts on is one the person can see.
@MainActor
@Test func entryFormsOfferOpenVisibleAccountsAndTheOneTheEntryHas() throws {
  try withFixture { ledger in
    let hidden = try #require(ledger.bank.changing(hidden: true))
    let closed = try #require(ledger.card.changing(lifecycle: .tombstoned))
    let all = [hidden, closed, ledger.dollars]
    #expect(EntryAccounts.choices(all).map(\.id) == [ledger.dollars.id])
    let kept = EntryAccounts.choices(all, keeping: [closed.id]).map(\.id)
    #expect(kept == [ledger.dollars.id, closed.id])
    #expect(EntryAccounts.label(closed) == "Card (INR, closed)")
    // Nothing visible is worse than something hidden.
    #expect(EntryAccounts.choices([hidden, closed]).map(\.id) == [hidden.id])
  }
}

@MainActor
@Test func theEditFormReadsWhatWasTypedOrSaysWhatIsWrong() throws {
  try withFixture { ledger in
    let original = LedgerEntryEdit(try ledger.expense("250").draft)
    var fields = EntryEditFields(original, hidesAmounts: false)
    #expect(fields.amount == "250")
    let same = fields.reading(from: original, needsReceived: false, hidesAmounts: false)
    #expect(same == .edit(original))
    for wrong in ["", "0", "-5", "abc"] {
      fields.amount = wrong
      let reading = fields.reading(from: original, needsReceived: false, hidesAmounts: false)
      #expect(reading == .problem(EntryAmount.problem), "\(wrong)")
    }
    // With amounts hidden the field starts empty, and empty keeps the amount.
    fields = EntryEditFields(original, hidesAmounts: true)
    #expect(fields.amount.isEmpty)
    fields.note = "  "
    var withoutNote = original
    withoutNote.note = nil
    let hidden = fields.reading(from: original, needsReceived: false, hidesAmounts: true)
    #expect(hidden == .edit(withoutNote))

    // An amount with a phone's binary tail starts without it, and stays exact until retyped.
    let noisy = LedgerEntryEdit(try ledger.expense("420.00000000000582").draft)
    fields = EntryEditFields(noisy, hidesAmounts: false)
    #expect(try ExactDecimal(fields.amount) == ExactDecimal("420"))
    #expect(fields.reading(from: noisy, needsReceived: false, hidesAmounts: false) == .edit(noisy))
    fields.amount = "421"
    var retyped = noisy
    retyped.amount = try ExactDecimal("421")
    #expect(fields.reading(from: noisy, needsReceived: false, hidesAmounts: false) == .edit(retyped))
  }
}

@Test func aCategoryRefundedPastItsCostHasNoShare() throws {
  let back = try ExactDecimal("-20")
  let most = try ExactDecimal("120")
  #expect(OverviewModel.share(back, of: 100) == 0)
  #expect(OverviewModel.share(most, of: 100) == 1)
  #expect(OverviewModel.share(most, of: 0) == 0)
}

/// #282: Search finds an entry by everything a row shows, the same as the box in Transactions.
@MainActor
@Test func searchFindsWhatTransactionsFinds() throws {
  try withFixture { ledger in
    let lunch = try ledger.expense("1250").transactionID
    let taxi = try ledger.journey.createNativeTransaction(
      amountLiteral: "80.50", kind: .expense, accountID: ledger.card.id,
      categoryID: ledger.travel.id, note: nil, day: today, createdAt: written
    ).transactionID
    let origin = try LedgerOrigin.macNative()
    let goa = try LedgerTag(
      id: StableLedgerID.tag(origin: origin, localKey: String(repeating: "7", count: 64)),
      name: "Goa", origin: origin)
    try ledger.journey.createTag(goa)
    try ledger.journey.setTags(LedgerTagLinks([goa.id]), onTransaction: taxi, createdAt: later)
    let snapshot = try #require(ledger.journey.snapshot)
    let browser = LedgerBrowser(
      transactions: snapshot.transactions,
      accountNames: Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0.name) }),
      categoryNames: Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0.name) }),
      revisionTags: snapshot.revisionTags, tagNames: [goa.id: goa.name])
    for (typed, expected) in [
      ("travel", [taxi]), ("card", [taxi]), ("goa", [taxi]), ("80.5", [taxi]), ("1,250", [lunch]),
      ("food bank", [lunch]), ("lunch", [lunch]), ("travel lunch", []),
    ] {
      let found = LedgerApplication.search(LedgerSearchQuery(textContains: typed), in: snapshot)
      #expect(found.map(\.id) == expected, "\(typed)")
      let listed = browser.matches(mode: .daily, filter: .init(text: typed)).map {
        browser.entries[$0].id
      }
      #expect(listed == expected, "\(typed)")
    }
  }
}

@Test func aFullDiskIsNamedInsteadOfBlamingTheForm() {
  let full = FormText.notSaved(for: LedgerStore.Error.storageFull)
  #expect(full.hasPrefix("Not saved; everything you typed is still here. The disk is full."))
  #expect(LedgerJourney.entryEditMessage(for: LedgerStore.Error.storageFull) == full)
  #expect(FormText.notSaved(for: LedgerStore.Error.duplicateTagName) == FormText.notSaved)
}
