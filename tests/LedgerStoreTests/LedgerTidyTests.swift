import CSQLite
import Darwin
import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: every name, amount and date here is made up.

private func hex(_ n: Int) -> String { String(format: "%064x", n) }
private func at(_ milliseconds: Int64) -> UTCInstant { UTCInstant(epochMilliseconds: milliseconds) }

private struct Tidy {
  let directory: URL
  let app: LedgerApplication
  let origin: LedgerOrigin
  let bank: LedgerAccount
  let food: LedgerCategory
  let snacks: LedgerCategory
  let home: LedgerCategory
  let salary: LedgerCategory
  let trip: LedgerTag
  let today: SourceLocalDate

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("ledger.sqlite")
    _ = try LedgerStoreLifecycle.create(at: url)
    app = LedgerApplication(store: try LedgerStoreLifecycle.open(at: url).store)
    let origin = try LedgerOrigin.macNative()
    self.origin = origin
    func category(_ n: Int, _ name: String, _ kind: LedgerCategoryKind = .expense) throws
      -> LedgerCategory
    {
      try LedgerCategory(
        id: StableLedgerID.category(origin: origin, localKey: hex(n)), name: name, kind: kind,
        origin: origin)
    }
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: hex(1)), name: "Bank",
      currencyUnit: "INR", origin: origin)
    food = try category(4, "Food")
    snacks = try category(5, "Snacks")
    home = try category(6, "Home")
    salary = try category(7, "Salary", .income)
    trip = try LedgerTag(id: hex(8), name: "trip", origin: origin)
    today = try SourceLocalDate(year: 2026, month: 3, day: 10)
    try app.createAccount(bank)
    for category in [food, snacks, home, salary] { try app.createCategory(category) }
    try app.createTag(trip)
  }

  func done() { try? FileManager.default.removeItem(at: directory) }

  func inr(_ literal: String) throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal))
  }

  func when() throws -> SourceTemporal {
    try SourceTemporal(startOf: today, in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata"))
  }

  @discardableResult
  func spend(
    _ key: Int, _ amount: String, _ category: LedgerCategory, literals: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionRevision {
    try app.createTransaction(
      idempotencyKey: hex(key),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(accountID: bank.id, direction: .decrease, amount: inr(amount))
        ], categoryID: category.id, kind: .expense, occurredAt: when(), note: "Market",
        sourceLiterals: literals, origin: origin),
      createdAt: at(1), tags: LedgerTagLinks([trip.id]))
  }

  func refund(_ key: Int, _ amount: String, _ category: LedgerCategory, of id: String) throws
    -> LedgerTransactionRevision
  {
    try app.createTransaction(
      idempotencyKey: hex(key),
      draft: .refund(
        inr(amount), into: bank.id, categoryID: category.id, of: id, occurredAt: when(),
        origin: origin), createdAt: at(2))
  }

  func lines(_ parts: [(String, LedgerCategory)], seed: Int = 100) throws -> [LedgerSplitLine] {
    try parts.enumerated().map { index, part in
      try LedgerSplitLine(
        id: StableLedgerID.splitLine(origin: origin, localKey: hex(seed + index)),
        amount: inr(part.0), categoryID: part.1.id, displayOrder: index)
    }
  }

  @discardableResult
  func split(
    _ entry: LedgerTransactionRevision, _ parts: [(String, LedgerCategory)], purchase: Int = 90,
    seed: Int = 100
  ) throws -> LedgerSplitPurchase {
    try app.splitEntry(
      transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
      purchaseID: hex(purchase), lines: lines(parts, seed: seed), createdAt: at(10))
  }

  func current(_ id: String) throws -> LedgerTransactionSnapshot {
    try #require(try app.snapshot().transactions.first { $0.id == id })
  }

  func spent() throws -> String? {
    try app.report(unitCode: "INR").rows.first { $0.id == "expense" }?.amountLiteral
  }
}

@Suite("Splitting an entry that is already there")
struct LedgerSplitEntryTests {
  @Test("the entry becomes the first line, and nothing about the payment changes")
  func split() throws {
    let f = try Tidy()
    defer { f.done() }
    let rule = try LedgerSourceLiteral(field: "recurrence.ruleID", literal: hex(70))
    let paid = try f.spend(20, "1100", f.food, literals: [rule])
    let before = try f.spent()
    let purchase = try f.split(paid, [("600", f.food), ("300", f.home), ("200", f.snacks)])

    #expect(purchase.parentAmount == (try f.inr("1100")))
    #expect(purchase.note == "Market" && purchase.occurredAt == paid.draft.occurredAt)
    #expect(purchase.lines.map(\.categoryID) == [f.food.id, f.home.id, f.snacks.id])
    #expect(try f.spent() == before)
    let snapshot = try f.app.snapshot()
    #expect(snapshot.transactions.count == 3)
    #expect(
      try snapshot.transactions.allSatisfy {
        snapshot.tags(forRevision: $0.currentRevision.id) == (try LedgerTagLinks([f.trip.id]))
      })
    let first = try f.current(paid.transactionID).currentRevision
    #expect(first.revision == 2 && first.draft.sourceLiterals.contains(rule))
    // The same split again writes nothing.
    #expect(try f.split(paid, [("600", f.food), ("300", f.home), ("200", f.snacks)]) == purchase)
    #expect(try f.app.snapshot().revisionHistory.count == snapshot.revisionHistory.count)
  }

  @Test(
    "an amount an iPhone stored with a binary tail is split by what it shows",
    arguments: ["420.00000000000582", "419.99999999999418"])
  func binaryTail(stored: String) throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, stored, f.food)
    let parts = [("300", f.food), ("120", f.home)]
    let purchase = try f.split(paid, parts)
    #expect(purchase.parentAmount == (try f.inr(stored)))
    #expect(purchase.lines[0].amount.amount.withoutBinaryNoise == (try ExactDecimal("300")))
    #expect(purchase.lines[1].amount == (try f.inr("120")))
    #expect(try f.split(paid, parts) == purchase)
  }

  @Test("what can't be split is refused, and nothing is written")
  func refusals() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "1000", f.food)
    let back = try f.refund(21, "700", f.food, of: paid.transactionID)
    let before = try f.app.checksum()
    #expect(throws: LedgerSplitEntryRefusal.linesDoNotAddUp) {
      try f.split(paid, [("900", f.food), ("99", f.home)])
    }
    #expect(throws: LedgerSplitEntryRefusal.tooFewLines) { try f.split(paid, [("1000", f.food)]) }
    #expect(throws: LedgerSplitEntryRefusal.notAnExpense) {
      try f.split(back, [("300", f.food), ("400", f.home)])
    }
    // 700 came back from the entry, so its own line can't be smaller than that.
    #expect(throws: LedgerStore.Error.refundedMoreThanCost) {
      try f.split(paid, [("500", f.food), ("500", f.home)])
    }
    #expect(try f.app.checksum() == before)
    try f.split(paid, [("800", f.food), ("200", f.home)])
    let line = try f.current(paid.transactionID).currentRevision
    #expect(throws: LedgerSplitEntryRefusal.partOfSomethingElse) {
      try f.split(line, [("400", f.food), ("400", f.home)], purchase: 91, seed: 200)
    }
    #expect(throws: LedgerStore.Error.revisionConflict) {
      try f.split(paid, [("400", f.food), ("600", f.home)], purchase: 91, seed: 200)
    }
  }

  @Test("a purchase or line already used for something else is refused, and nothing is written")
  func usedIDs() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    let other = try f.spend(21, "100", f.food)
    let old = try f.app.snapshot()
    let parts = [("60", f.food), ("40", f.home)]
    try f.split(paid, parts)
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    var before = try f.app.checksum()
    #expect(throws: LedgerApplication.Error.invalidCommand) { try f.split(other, parts) }
    #expect(try f.app.checksum() == before)
    try f.app.undo(change, createdAt: at(20))
    before = try f.app.checksum()
    let whole = try f.current(paid.transactionID).currentRevision
    #expect(throws: LedgerApplication.Error.invalidCommand) { try f.split(whole, parts) }
    #expect(throws: LedgerApplication.Error.invalidCommand) {
      try f.split(whole, parts, purchase: 91)
    }
    #expect(try f.app.checksum() == before)
  }

  @Test("a retired tag goes with every line")
  func retiredTag() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    try f.app.updateTag(f.trip.tombstoned())
    try f.split(paid, [("60", f.food), ("40", f.home)])
    let snapshot = try f.app.snapshot()
    #expect(
      snapshot.transactions.allSatisfy {
        snapshot.tags(forRevision: $0.currentRevision.id).tagIDs == [f.trip.id]
      })
  }

  @Test("undo gives back a category that was closed before the split")
  func undoToClosedCategory() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.snacks)
    try f.app.tombstoneCategory(f.snacks.id)
    let old = try f.app.snapshot()
    try f.split(paid, [("60", f.food), ("40", f.home)])
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    try f.app.undo(change, createdAt: at(20))
    #expect(try f.current(paid.transactionID).currentRevision.draft.categoryID == f.snacks.id)
  }

  @Test("moving a split that a rule made keeps the day it was due")
  func movedRepeat() throws {
    let f = try Tidy()
    defer { f.done() }
    let rule = try LedgerSourceLiteral(field: "recurrence.ruleID", literal: hex(70))
    let paid = try f.spend(20, "100", f.food, literals: [rule])
    let purchase = try f.split(paid, [("60", f.food), ("40", f.home)])
    let later = try purchase.occurredAt.moved(to: SourceLocalDate(year: 2026, month: 3, day: 12))
    _ = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: purchase.accountID, parentAmount: purchase.parentAmount,
        lines: purchase.lines, occurredAt: later, note: purchase.note, origin: purchase.origin),
      createdAt: at(20))
    let literals = try f.current(paid.transactionID).currentRevision.draft.sourceLiterals
    #expect(literals.contains { $0.field == "recurrence.date" && $0.literal == "2026-03-10" })
  }

  @Test(
    "taking off the first line keeps the entry the phone knows",
    arguments: [["50", "30", "20"], ["40", "40", "20"]])
  func firstLineRemoved(amounts: [String]) throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    let id = paid.transactionID
    let purchase = try f.split(
      paid, [(amounts[0], f.food), (amounts[1], f.home), (amounts[2], f.snacks)])
    let old = try f.app.snapshot()
    let rest = try f.inr(amounts[0] == "50" ? "50" : "60")
    let left = Array(purchase.lines.dropFirst())
    let smaller = try LedgerSplitDraft(
      id: purchase.id, accountID: purchase.accountID, parentAmount: rest, lines: left,
      occurredAt: purchase.occurredAt, note: purchase.note, origin: purchase.origin)
    let edited = try f.app.editSplit(smaller, createdAt: at(20))
    #expect(edited.lines == left && edited.parentAmount == rest)
    let first = try f.current(id).currentRevision
    #expect(first.lifecycle == .active && first.draft.categoryID == f.home.id)
    #expect(try f.app.editSplit(smaller, createdAt: at(21)) == edited)
    // The closed entry says what was taken off, so restoring it brings that line back.
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    let gone = try #require(
      try f.app.snapshot().transactions.first { $0.currentRevision.lifecycle == .tombstoned })
    #expect(gone.currentRevision.draft.categoryID == f.food.id)
    #expect(gone.currentRevision.draft.effects[0].amount == (try f.inr(amounts[0])))
    try f.app.undo(change, createdAt: at(22))
    #expect(try f.app.splitPurchases() == [purchase])
    try f.app.undo(change.reversed, createdAt: at(23))
    try f.app.reopenTransactions([gone.id], createdAt: at(24))
    let back = try #require(try f.app.splitPurchases().first)
    #expect(back.parentAmount == purchase.parentAmount && back.lines == purchase.lines)
  }

  /// The form numbers the lines that are left from 0 again.
  @Test("a line that is restored finds a free place when its own was given away")
  func restoredLineFindsAPlace() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    let purchase = try f.split(paid, [("50", f.food), ("30", f.home), ("20", f.snacks)])
    let left = try purchase.lines.dropFirst().enumerated().map { index, line in
      try LedgerSplitLine(
        id: line.id, amount: line.amount, categoryID: line.categoryID, displayOrder: index)
    }
    _ = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: purchase.accountID, parentAmount: f.inr("50"), lines: left,
        occurredAt: purchase.occurredAt, note: purchase.note, origin: purchase.origin),
      createdAt: at(20))
    let gone = try #require(
      try f.app.snapshot().transactions.first { $0.currentRevision.lifecycle == .tombstoned })
    try f.app.reopenTransactions([gone.id], createdAt: at(21))
    let listing = LedgerApplication.splitPurchaseListing(from: try f.app.snapshot())
    #expect(listing.unreadableGroupCount == 0)
    #expect(listing.purchases.first?.parentAmount == purchase.parentAmount)
    #expect(listing.purchases.first?.lines.map(\.categoryID) == [f.home.id, f.snacks.id, f.food.id])
  }

  @Test("undo and redo remember both places of a restored middle line")
  func undoRestoredLine() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    let purchase = try f.split(paid, [("50", f.food), ("30", f.home), ("20", f.snacks)])
    let old = try f.app.snapshot()
    let last = purchase.lines[2]
    let moved = try LedgerSplitLine(
      id: last.id, amount: last.amount, categoryID: last.categoryID, displayOrder: 1)
    let smaller = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: f.bank.id, parentAmount: f.inr("70"),
        lines: [purchase.lines[0], moved], occurredAt: purchase.occurredAt,
        note: purchase.note, origin: f.origin), createdAt: at(20))
    let cut = try f.app.snapshot()
    let removal = try #require(try LedgerEntryChange.between(old, cut))
    let gone = try #require(cut.transactions.first { $0.currentRevision.lifecycle == .tombstoned })
    try f.app.reopenTransactions([gone.id], createdAt: at(21))
    let restore = try #require(try LedgerEntryChange.between(cut, f.app.snapshot()))
    let restored = try #require(try f.app.splitPurchases().first)
    #expect(restored.lines.last?.id == purchase.lines[1].id)
    #expect(restored.parentAmount == purchase.parentAmount)
    for round: Int64 in 0..<3 {
      let time = 30 + round * 4
      try f.app.undo(restore, createdAt: at(time))
      #expect(try f.current(gone.id).currentRevision.draft == gone.currentRevision.draft)
      #expect(try f.app.splitPurchases() == [smaller])
      try f.app.undo(removal, createdAt: at(time + 1))
      #expect(try f.app.splitPurchases() == [purchase])
      try f.app.undo(removal.reversed, createdAt: at(time + 2))
      #expect(try f.app.splitPurchases() == [smaller])
      try f.app.undo(restore.reversed, createdAt: at(time + 3))
      #expect(try f.app.splitPurchases() == [restored])
    }
    // A person putting the lines back in the old order is still an edit.
    _ = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: f.bank.id, parentAmount: purchase.parentAmount,
        lines: purchase.lines, occurredAt: purchase.occurredAt, note: purchase.note,
        origin: f.origin), createdAt: at(50))
    let checksum = try f.app.checksum()
    #expect(throws: LedgerEntryChangeRefusal.changedSince(count: 1)) {
      try f.app.undo(restore, createdAt: at(51))
    }
    #expect(try f.app.checksum() == checksum)
  }

  @Test("a category on a child of an older split finds the purchase")
  func olderSplitFilter() throws {
    let f = try Tidy()
    defer { f.done() }
    let lines = try f.app.createSplit(
      idempotencyKey: hex(50), accountID: f.bank.id, parentAmount: f.inr("30"),
      components: [(f.inr("20"), f.food.id), (f.inr("10"), f.home.id)],
      occurredAt: f.when(), origin: f.origin, createdAt: at(1))
    let browser = LedgerBrowser(
      transactions: try f.app.snapshot().transactions,
      countingWithoutRows: Set(lines.map(\.transactionID)))
    let purchase = try #require(try f.app.splitPurchases().first)
    func found(_ filter: LedgerBrowseFilter) -> [String?] {
      browser.page(mode: .daily, filter: filter, pageIndex: 0).entries.map(\.splitPurchaseID)
    }
    #expect(found(.init(categoryID: f.home.id)) == [purchase.id])
    #expect(found(.init()) == [purchase.id])
  }

  @Test("redo closes the right line of an older split with equal amounts")
  func olderSplitEqualLines() throws {
    let f = try Tidy()
    defer { f.done() }
    let lines = try f.app.createSplit(
      idempotencyKey: hex(50), accountID: f.bank.id, parentAmount: f.inr("90"),
      components: [(f.inr("30"), f.food.id), (f.inr("30"), f.home.id), (f.inr("30"), f.snacks.id)],
      occurredAt: f.when(), origin: f.origin, createdAt: at(1))
    let purchase = try #require(try f.app.splitPurchases().first)
    let old = try f.app.snapshot()
    let smaller = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: f.bank.id, parentAmount: f.inr("60"),
        lines: purchase.lines.filter { $0.id != lines[0].transactionID },
        occurredAt: purchase.occurredAt, origin: f.origin), createdAt: at(2))
    let cut = try f.app.snapshot()
    let change = try #require(try LedgerEntryChange.between(old, cut))
    let gone = try #require(cut.transactions.first { $0.currentRevision.lifecycle == .tombstoned })
    #expect(gone.currentRevision.draft.categoryID == f.food.id)
    for round: Int64 in 0..<3 {
      try f.app.undo(change, createdAt: at(10 + 2 * round))
      #expect(try f.app.splitPurchases() == [purchase])
      #expect(try f.app.snapshot().transactions.allSatisfy { LedgerEntryEdit.isSplitLine($0) })
      try f.app.undo(change.reversed, createdAt: at(11 + 2 * round))
      #expect(try f.app.splitPurchases() == [smaller])
      #expect(try f.current(gone.id).currentRevision.draft == gone.currentRevision.draft)
    }
    try f.app.reopenTransactions([gone.id], createdAt: at(20))
    #expect(try f.app.splitPurchases() == [purchase])
  }

  @Test("replacing every line keeps the entry the phone knows, and new lines get its tags")
  func everyLineReplaced() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.food)
    let purchase = try f.split(paid, [("60", f.food), ("40", f.home)])
    let edited = try f.app.editSplit(
      LedgerSplitDraft(
        id: purchase.id, accountID: purchase.accountID, parentAmount: purchase.parentAmount,
        lines: f.lines([("70", f.snacks), ("30", f.home)], seed: 300),
        occurredAt: purchase.occurredAt, note: purchase.note, origin: purchase.origin),
      createdAt: at(20))
    #expect(edited.lines.count == 2 && edited.parentAmount == purchase.parentAmount)
    let snapshot = try f.app.snapshot()
    let open = snapshot.transactions.filter { $0.currentRevision.lifecycle == .active }
    #expect(open.count == 2 && open.contains { $0.id == paid.transactionID })
    #expect(open.allSatisfy { snapshot.tags(forRevision: $0.currentRevision.id).tagIDs == [f.trip.id] })
  }

  @Test("undo makes the entry whole and editable again, and redo splits it again")
  func undo() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "1100", f.food)
    let id = paid.transactionID
    let old = try f.app.snapshot()
    let purchase = try f.split(paid, [("600", f.food), ("500", f.home)])
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))

    for round in 0..<2 {
      try f.app.undo(change, createdAt: at(Int64(20 + round * 10)))
      let whole = try f.app.snapshot()
      let entry = try f.current(id)
      #expect(entry.currentRevision.draft.effects == paid.draft.effects)
      let listing = LedgerApplication.splitPurchaseListing(from: whole)
      #expect(listing.purchases.isEmpty && listing.unreadableGroupCount == 0)
      #expect(listing.closedTransactionIDs.count == 1 && !listing.closedTransactionIDs.contains(id))
      #expect(!LedgerEntryEdit.isSplitLine(entry))
      #expect(LedgerApplication.splitRefusal(for: entry) == nil)
      #expect(LedgerSplitEntryTests.canRefile(id, to: f.home, in: whole))
      try f.app.undo(change.reversed, createdAt: at(Int64(25 + round * 10)))
      #expect(try f.app.splitPurchases() == [purchase])
      #expect(LedgerEntryEdit.isSplitLine(try f.current(id)))
    }

    // Whole again, it is deleted and restored alone; the line that is gone stays gone.
    try f.app.undo(change, createdAt: at(50))
    let line = try #require(try f.app.snapshot().transactions.first { $0.id != id })
    #expect(throws: LedgerEntryChangeRefusal.splitWasUndone) {
      try f.app.reopenTransactions([line.id], createdAt: at(50))
    }
    let there = try f.app.snapshot()
    _ = try f.app.applyBulkEdit(
      LedgerBulkEditPlan.make(.delete, transactionIDs: [id], in: there), createdAt: at(50))
    let deletion = try #require(try LedgerEntryChange.between(there, f.app.snapshot()))
    try f.app.undo(deletion, createdAt: at(50))
    #expect(!LedgerEntryEdit.isSplitLine(try f.current(id)))
    #expect(try f.current(line.id).currentRevision.lifecycle == .tombstoned)

    // It takes an edit and can be split another way.
    var edit = LedgerEntryEdit(try f.current(id).currentRevision.draft)
    edit.amount = try ExactDecimal("1200")
    let edited = try f.app.editEntry(
      transactionID: id, expectedCurrentRevisionID: f.current(id).currentRevision.id, to: edit,
      createdAt: at(51))
    #expect(!LedgerEntryEdit.isSplitLine(try f.current(id)))
    let again = try f.app.splitEntry(
      transactionID: id, expectedCurrentRevisionID: edited.id, purchaseID: hex(92),
      lines: f.lines([("1000", f.food), ("200", f.snacks)], seed: 300), createdAt: at(52))
    #expect(try f.app.splitPurchases() == [again])

    // The line of the first split stays gone: its money is in the new one.
    let spent = try f.spent()
    #expect(throws: LedgerEntryChangeRefusal.splitWasUndone) {
      try f.app.reopenTransactions([line.id], createdAt: at(53))
    }
    // Deleting and restoring the new split, or tagging it, leaves that line out.
    _ = try f.app.applyBulkEdit(
      LedgerBulkEditPlan.make(.removeTag(f.trip.id), transactionIDs: [id], in: f.app.snapshot()),
      createdAt: at(54))
    _ = try f.app.applyBulkEdit(
      LedgerBulkEditPlan.make(.delete, transactionIDs: [id], in: f.app.snapshot()),
      createdAt: at(55))
    try f.app.reopenTransactions([id], createdAt: at(56))
    #expect(try f.app.splitPurchases() == [again])
    #expect(try f.spent() == spent)
    #expect(try f.current(line.id).currentRevision.lifecycle == .tombstoned)
  }

  private static func canRefile(
    _ id: String, to category: LedgerCategory, in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> Bool {
    (try? LedgerBulkEditPlan.make(.category(category.id), transactionIDs: [id], in: snapshot))
      != nil
  }
}

@Suite("Merging one category into another")
struct LedgerCategoryMergeTests {
  @Test("everything filed in the category moves, and it closes inside the other")
  func merge() throws {
    let f = try Tidy()
    defer { f.done() }
    let bought = try f.spend(20, "300", f.snacks)
    let back = try f.refund(21, "100", f.snacks, of: bought.transactionID)
    let split = try f.spend(22, "500", f.home)
    try f.split(split, [("400", f.home), ("100", f.snacks)])
    let closed = try f.spend(23, "50", f.snacks)
    _ = try f.app.tombstoneTransaction(
      transactionID: closed.transactionID, expectedCurrentRevisionID: closed.id, createdAt: at(3))
    try f.app.createBudget(
      LedgerBudget(
        id: hex(30), origin: f.origin, name: "Snacks", categoryID: f.snacks.id,
        amount: f.inr("1000"), period: .monthly, rollover: false, start: f.today))
    try f.app.createRecurrence(
      LedgerRecurrenceRule(
        id: hex(31), origin: f.origin, accountID: f.bank.id, categoryID: f.snacks.id,
        kind: .expense, amount: f.inr("10"), frequency: .weekly, interval: 1,
        timeZone: SourceTimeZone(ianaIdentifier: "Asia/Kolkata"), start: f.today))
    try f.app.saveTransactionTemplate(
      LedgerTransactionTemplate(
        id: hex(32), name: "Tea", kind: .expense, categoryID: f.snacks.id, amount: f.inr("10"),
        accountID: f.bank.id, origin: f.origin))
    let spent = try f.spent()

    let plan = try LedgerCategoryMergePlan.make(
      merging: f.snacks.id, into: f.food.id, in: f.app.snapshot())
    #expect(plan.entryCount == 3 && plan.ruleCount == 1)
    #expect(plan.templateCount == 1 && plan.budgetCount == 1)
    let old = try f.app.snapshot()
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(40))

    let after = try f.app.snapshot()
    let merged = try #require(after.categories.first { $0.id == f.snacks.id })
    #expect(merged.lifecycle == .tombstoned && merged.parentID == f.food.id)
    let open = after.transactions.map(\.currentRevision).filter { $0.lifecycle == .active }
    #expect(!open.contains { $0.draft.reportCategoryID == f.snacks.id })
    #expect(
      try f.current(back.transactionID).currentRevision.draft.reportCategoryID == f.food.id)
    #expect(try f.app.splitPurchases().first?.lines.map(\.categoryID) == [f.home.id, f.food.id])
    #expect(after.budgets.map(\.categoryID) == [f.food.id])
    #expect(after.recurrenceRules.map(\.categoryID) == [f.food.id])
    #expect(after.transactionTemplates.map(\.categoryID) == [f.food.id])
    #expect(try f.spent() == spent)
    // Undo works on entries, and these can't go back to a closed category, so it isn't offered.
    #expect(try LedgerEntryChange.between(old, after) == nil)
    let again = try LedgerStoreLifecycle.open(
      at: f.directory.appendingPathComponent("ledger.sqlite"))
    #expect(try again.store.readSnapshot().transactions.count == after.transactions.count)
  }

  @Test("an entry restored after a merge goes where the rest went")
  func restoredAfterMerge() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.snacks)
    _ = try f.app.tombstoneTransaction(
      transactionID: paid.transactionID, expectedCurrentRevisionID: paid.id, createdAt: at(10))
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(11))
    try f.app.mergeCategory(f.food.id, into: f.home.id, createdAt: at(12))
    try f.app.reopenTransactions([paid.transactionID], createdAt: at(13))
    #expect(try f.current(paid.transactionID).currentRevision.draft.categoryID == f.home.id)
  }

  @Test("a delete can be undone and done again across a merge")
  func deleteAcrossAMerge() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.snacks)
    let old = try f.app.snapshot()
    _ = try f.app.tombstoneTransaction(
      transactionID: paid.transactionID, expectedCurrentRevisionID: paid.id, createdAt: at(10))
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(11))
    try f.app.undo(change, createdAt: at(12))
    #expect(try f.current(paid.transactionID).currentRevision.draft.categoryID == f.food.id)
    try f.app.undo(change.reversed, createdAt: at(13))
    #expect(try f.current(paid.transactionID).currentRevision.lifecycle == .tombstoned)
    try f.app.undo(change, createdAt: at(14))
    #expect(try f.current(paid.transactionID).currentRevision.draft.categoryID == f.food.id)
    try f.app.undo(change.reversed, createdAt: at(15))
    // Closed by hand since, it is still where the rest of the merged category is.
    try f.app.tombstoneCategory(f.food.id)
    try f.app.reopenTransactions([paid.transactionID], createdAt: at(16))
    #expect(try f.current(paid.transactionID).currentRevision.draft.categoryID == f.food.id)
  }

  @Test("add and delete keep their tags and refunds through repeated undo across a merge")
  func undoAcrossMerge() throws {
    let f = try Tidy()
    defer { f.done() }
    let empty = try f.app.snapshot()
    let paid = try f.spend(20, "100", f.snacks)
    let back = try f.refund(21, "20", f.snacks, of: paid.transactionID)
    let ids = [paid.transactionID, back.transactionID]
    let old = try f.app.snapshot()
    let added = try #require(try LedgerEntryChange.between(empty, old))
    let spent = try f.spent()
    _ = try f.app.applyBulkEdit(
      LedgerBulkEditPlan.make(.delete, transactionIDs: ids, in: old), createdAt: at(3))
    let deleted = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(4))
    func checkOpen() throws {
      let snapshot = try f.app.snapshot()
      for entry in snapshot.transactions {
        let revision = entry.currentRevision
        #expect(revision.lifecycle == .active && revision.draft.reportCategoryID == f.food.id)
        let tags = snapshot.tags(forRevision: revision.id)
        #expect(tags.tagIDs == (entry.id == paid.transactionID ? [f.trip.id] : []))
      }
      #expect(try f.spent() == spent)
    }
    for round: Int64 in 0..<3 {
      let time = 10 + 4 * round
      try f.app.undo(deleted, createdAt: at(time))
      try checkOpen()
      try f.app.undo(added, createdAt: at(time + 1))
      #expect(try f.app.snapshot().transactions.allSatisfy { $0.currentRevision.lifecycle == .tombstoned })
      try f.app.undo(added.reversed, createdAt: at(time + 2))
      try checkOpen()
      try f.app.undo(deleted.reversed, createdAt: at(time + 3))
    }
    try f.app.undo(deleted, createdAt: at(30))
    let current = try f.current(paid.transactionID).currentRevision
    _ = try f.app.correctTransaction(
      transactionID: paid.transactionID, expectedCurrentRevisionID: current.id,
      draft: current.draft, createdAt: at(31), tags: .empty)
    _ = try f.app.applyBulkEdit(
      LedgerBulkEditPlan.make(.delete, transactionIDs: ids, in: f.app.snapshot()), createdAt: at(32))
    let checksum = try f.app.checksum()
    #expect(throws: LedgerEntryChangeRefusal.changedSince(count: 1)) {
      try f.app.undo(deleted, createdAt: at(33))
    }
    #expect(try f.app.checksum() == checksum)
  }

  @Test("undo follows a merge even when its destination has since closed")
  func undoToClosedDestination() throws {
    let f = try Tidy()
    defer { f.done() }
    let paid = try f.spend(20, "100", f.snacks)
    let back = try f.refund(21, "20", f.snacks, of: paid.transactionID)
    let old = try f.app.snapshot()
    let spent = try f.spent()
    var edit = LedgerEntryEdit(paid.draft)
    edit.categoryID = f.home.id
    _ = try f.app.editEntry(
      transactionID: paid.transactionID, expectedCurrentRevisionID: paid.id, to: edit, createdAt: at(3))
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(4))
    try f.app.tombstoneCategory(f.food.id)
    for round: Int64 in 0..<3 {
      try f.app.undo(change, createdAt: at(10 + round * 2))
      for id in [paid.transactionID, back.transactionID] {
        #expect(try f.current(id).currentRevision.draft.reportCategoryID == f.food.id)
      }
      #expect(try f.spent() == spent)
      try f.app.undo(change.reversed, createdAt: at(11 + round * 2))
      for id in [paid.transactionID, back.transactionID] {
        #expect(try f.current(id).currentRevision.draft.reportCategoryID == f.home.id)
      }
    }
  }

  @Test("moving a closed merged category cannot erase its destination")
  func movingMergedCategory() throws {
    let f = try Tidy()
    defer { f.done() }
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(1))
    let before = try f.app.checksum()
    for parent in [nil, f.home.id] {
      let moved = try LedgerCategory(
        id: f.snacks.id, name: f.snacks.name, kind: .expense, origin: f.origin,
        lifecycle: .tombstoned, parentID: parent, hidden: true)
      #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) { try f.app.updateCategory(moved) }
      #expect(try f.app.checksum() == before)
    }
  }

  @Test("only a merge marks a category as merged, and opening it again takes that away")
  func mergeMark() throws {
    let f = try Tidy()
    defer { f.done() }
    func now(_ id: String) throws -> LedgerCategory {
      try #require(try f.app.snapshot().categories.first { $0.id == id })
    }
    func set(
      _ category: LedgerCategory, _ lifecycle: LedgerLifecycleState, hidden: Bool, in parent: String?
    ) throws {
      try f.app.updateCategory(
        LedgerCategory(
          id: category.id, name: category.name, kind: category.kind, origin: category.origin,
          lifecycle: lifecycle, parentID: parent, displayOrder: 1, hidden: hidden))
    }
    try set(f.snacks, .active, hidden: true, in: f.food.id)
    #expect(try now(f.snacks.id).hidden)
    try f.app.tombstoneCategory(f.snacks.id)
    #expect(try !now(f.snacks.id).isMergedAway)
    try set(f.snacks, .active, hidden: true, in: f.food.id)
    try set(f.snacks, .tombstoned, hidden: true, in: f.food.id)
    #expect(try !now(f.snacks.id).isMergedAway)
    try set(f.snacks, .active, hidden: false, in: nil)
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(11))
    #expect(try now(f.snacks.id).isMergedAway)
    try set(f.snacks, .active, hidden: true, in: f.food.id)
    let open = try now(f.snacks.id)
    #expect(open.lifecycle == .active && !open.hidden)
  }

  @Test("entries on an account closed since move too")
  func closedAccount() throws {
    let f = try Tidy()
    defer { f.done() }
    let bought = try f.spend(20, "300", f.snacks)
    try f.app.tombstoneAccount(f.bank.id)
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(40))
    #expect(try f.current(bought.transactionID).currentRevision.draft.categoryID == f.food.id)
  }

  @Test("a merge that can't be right is refused, and nothing is written")
  func refusals() throws {
    let f = try Tidy()
    defer { f.done() }
    try f.spend(20, "300", f.snacks)
    let child = try LedgerCategory(
      id: StableLedgerID.category(origin: f.origin, localKey: hex(9)), name: "Tea",
      kind: .expense, origin: f.origin, parentID: f.snacks.id)
    try f.app.createCategory(child)
    for (index, category) in [f.food, f.home].enumerated() {
      try f.app.createBudget(
        LedgerBudget(
          id: hex(30 + index), origin: f.origin, name: category.name, categoryID: category.id,
          amount: f.inr("1000"), period: .monthly, rollover: false, start: f.today))
    }
    let before = try f.app.checksum()
    func refused(_ from: LedgerCategory, _ to: LedgerCategory, _ why: LedgerCategoryMergeRefusal) {
      #expect(throws: why) { try f.app.mergeCategory(from.id, into: to.id, createdAt: at(40)) }
    }
    refused(f.snacks, f.food, .hasSubcategories)
    refused(f.snacks, child, .hasSubcategories)
    refused(f.food, f.home, .bothHaveBudgets)
    refused(f.food, f.salary, .differentKinds)
    refused(f.food, f.food, .targetUnavailable)
    #expect(try f.app.checksum() == before)
    // A subcategory goes into its own parent.
    try f.app.mergeCategory(child.id, into: f.snacks.id, createdAt: at(41))
    refused(f.food, child, .targetUnavailable)
  }
}

@Suite("Upgrading a ledger that was tidied in v1.2.0")
struct TidiedLedgerUpgradeTests {
  /// The same rows in a ledger file of format 13, as v1.2.0 keeps them.
  private func writeV13Copy(of source: URL, to url: URL) throws {
    var database: OpaquePointer?
    try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    func run(_ sql: String) throws {
      let status = sqlite3_exec(database, sql, nil, nil, nil)
      try #require(
        status == SQLITE_OK, Comment(rawValue: String(cString: sqlite3_errmsg(database))))
    }
    try run("PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)")
    try run("ATTACH '\(source.path)' AS new")
    let objects = CanonicalLedgerSchema.legacyV13Objects
    // The triggers and indexes come last, because they would refuse rows added one table at a time.
    for table in objects where table.type == "table" {
      try run(table.ddl)
      try run("INSERT INTO main.\(table.name) SELECT * FROM new.\(table.name)")
    }
    for object in objects where object.type != "table" { try run(object.ddl) }
    try run(
      """
      UPDATE main.ledger_meta SET value='13' WHERE key='schema_version';
      UPDATE main.ledger_meta SET value='\(CanonicalLedgerSchema.legacyV13Fingerprint)'
        WHERE key='schema_fingerprint';
      DETACH new;
      """)
    try #require(chmod(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0)
  }

  @Test("splits and merged categories come through unchanged and can still be undone and restored")
  func upgrade() throws {
    let f = try Tidy()
    defer { f.done() }
    let kept = try f.spend(20, "100", f.snacks)
    try f.split(kept, [("60", f.home), ("40", f.snacks)])
    let undone = try f.spend(21, "50", f.food)
    let whole = try f.app.snapshot()
    try f.split(undone, [("30", f.home), ("20", f.food)], purchase: 91, seed: 200)
    try f.app.undo(
      #require(try LedgerEntryChange.between(whole, f.app.snapshot())), createdAt: at(20))
    let deleted = try f.spend(22, "7", f.snacks)
    _ = try f.app.tombstoneTransaction(
      transactionID: deleted.transactionID, expectedCurrentRevisionID: deleted.id,
      createdAt: at(21))
    try f.app.mergeCategory(f.snacks.id, into: f.food.id, createdAt: at(22))
    let later = try f.spend(23, "80", f.food)
    let unsplit = try f.app.snapshot()
    try f.split(later, [("50", f.home), ("30", f.food)], purchase: 92, seed: 300)
    let before = try f.app.snapshot()
    let change = try #require(try LedgerEntryChange.between(unsplit, before))
    let purchases = try f.app.splitPurchases()
    let spent = try f.spent()

    let url = f.directory.appendingPathComponent("v13.sqlite")
    try writeV13Copy(of: f.directory.appendingPathComponent("ledger.sqlite"), to: url)
    #expect(try LedgerStoreLifecycle.inspect(at: url) == .upgradeRequired)
    let opened = try LedgerStoreLifecycle.open(at: url)
    #expect(opened.disposition == .upgraded)
    let app = LedgerApplication(store: opened.store)
    func snapshot(_ id: String) throws -> LedgerTransactionSnapshot {
      try #require(try app.snapshot().transactions.first { $0.id == id })
    }

    let after = try app.snapshot()
    #expect(after.transactions == before.transactions)
    #expect(after.categories == before.categories)
    #expect(try app.splitPurchases() == purchases)
    #expect(purchases.count == 2)
    #expect(try app.report(unitCode: "INR").rows.first { $0.id == "expense" }?.amountLiteral == spent)

    // A package of it brings the same ledger back, and its merged category stays merged.
    let package = try app.exportPackage()
    let copy = LedgerApplication(
      store: try LedgerStoreLifecycle.create(
        at: f.directory.appendingPathComponent("copy.sqlite")
      ).store)
    try copy.importPackage(manifest: package.manifest, payload: package.payload)
    #expect(try copy.checksum() == app.checksum())
    #expect(try copy.snapshot().transactions == after.transactions)
    #expect(try copy.snapshot().categories.filter(\.isMergedAway).map(\.id) == [f.snacks.id])
    try copy.reopenTransactions([deleted.transactionID], createdAt: at(31))
    #expect(
      try copy.snapshot().transactions.first { $0.id == deleted.transactionID }?.currentRevision
        .draft.categoryID == f.food.id)

    // A split made before the upgrade can be undone after it.
    try app.undo(change, createdAt: at(30))
    #expect(try app.splitPurchases().count == 1)
    #expect(
      try snapshot(later.transactionID).currentRevision.draft.effects
        == unsplit.transactions.first { $0.id == later.transactionID }?.currentRevision.draft
        .effects)
    // An entry of the merged category comes back where the rest went.
    try app.reopenTransactions([deleted.transactionID], createdAt: at(31))
    let restored = try snapshot(deleted.transactionID).currentRevision
    #expect(restored.lifecycle == .active && restored.draft.categoryID == f.food.id)
    #expect(try LedgerStoreLifecycle.inspect(at: url) == .current)
  }
}
