import CSQLite
import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: every name, amount and date here is made up.

/// Refunds (#269) and correcting a whole entry at once (#271).

private func makeStore() throws -> LedgerStore {
  var database: OpaquePointer?
  guard sqlite3_open(":memory:", &database) == SQLITE_OK, let database else {
    throw LedgerStore.Error.incompatibleCanonicalStore
  }
  for statement in CanonicalLedgerSchema.creationStatements {
    guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
      throw LedgerStore.Error.incompatibleCanonicalStore
    }
  }
  guard
    sqlite3_exec(
      database, "PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)", nil, nil, nil)
      == SQLITE_OK,
    sqlite3_exec(
      database,
      "INSERT INTO ledger_meta(key, value) VALUES('schema_version', '\(CanonicalLedgerSchema.version)'), ('ledger_identity', 'ledger-atlas-canonical'), ('schema_fingerprint', '\(CanonicalLedgerSchema.fingerprint)')",
      nil, nil, nil) == SQLITE_OK
  else { throw LedgerStore.Error.incompatibleCanonicalStore }
  return try LedgerStore(takingOwnershipOfValidatedCanonicalDatabase: database)
}

private func hex(_ n: Int) -> String { String(format: "%064x", n) }
private func at(_ milliseconds: Int64) -> UTCInstant { UTCInstant(epochMilliseconds: milliseconds) }
private func decimal(_ literal: String) throws -> ExactDecimal { try ExactDecimal(literal) }

private struct Fixture {
  let app: LedgerApplication
  let origin: LedgerOrigin
  let bank: LedgerAccount
  let card: LedgerAccount
  let euros: LedgerAccount
  let food: LedgerCategory
  let clothes: LedgerCategory
  let salary: LedgerCategory
  let march: SourceLocalDate

  init() throws {
    app = LedgerApplication(store: try makeStore())
    origin = try LedgerOrigin(id: String(repeating: "9", count: 64), label: "local")
    let origin = origin
    func account(_ n: Int, _ name: String, _ unit: String) throws -> LedgerAccount {
      try LedgerAccount(
        id: StableLedgerID.account(origin: origin, localKey: hex(n)), name: name,
        currencyUnit: unit, origin: origin)
    }
    func category(_ n: Int, _ name: String, _ kind: LedgerCategoryKind) throws -> LedgerCategory {
      try LedgerCategory(
        id: StableLedgerID.category(origin: origin, localKey: hex(n)), name: name, kind: kind,
        origin: origin)
    }
    bank = try account(1, "Bank", "INR")
    card = try account(2, "Card", "INR")
    euros = try account(3, "Trip", "EUR")
    food = try category(4, "Food", .expense)
    clothes = try category(5, "Clothes", .expense)
    salary = try category(6, "Salary", .income)
    march = try SourceLocalDate(year: 2026, month: 3, day: 10)
    for account in [bank, card, euros] { try app.createAccount(account) }
    for category in [food, clothes, salary] { try app.createCategory(category) }
  }

  func money(_ literal: String, _ unit: String = "INR") throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: unit, amount: ExactDecimal(literal))
  }

  func when(_ month: Int = 3, _ day: Int = 10) throws -> SourceTemporal {
    try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: month, day: day), hour: 18, minute: 45),
      in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .minute)
  }

  func spend(
    _ key: Int, _ literal: String, _ category: LedgerCategory?, from account: LedgerAccount? = nil,
    literals: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionRevision {
    try app.createTransaction(
      idempotencyKey: hex(key),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: (account ?? bank).id, direction: .decrease, amount: money(literal))
        ], categoryID: category?.id, kind: .expense, occurredAt: when(), note: "Shoes",
        sourceLiterals: literals, origin: origin), createdAt: at(1))
  }

  func refund(
    _ key: Int, _ literal: String, _ category: LedgerCategory?, of id: String? = nil,
    on day: SourceTemporal? = nil
  ) throws -> LedgerTransactionRevision {
    try app.createTransaction(
      idempotencyKey: hex(key),
      draft: .refund(
        money(literal), into: bank.id, categoryID: category?.id, of: id,
        occurredAt: day ?? when(), origin: origin), createdAt: at(2))
  }

  func entry(_ id: String) throws -> LedgerTransactionSnapshot {
    try #require(try app.snapshot().transactions.first { $0.id == id })
  }

  func edit(_ id: String, _ change: (inout LedgerEntryEdit) throws -> Void) throws
    -> LedgerTransactionRevision
  {
    let current = try entry(id).currentRevision
    var edit = LedgerEntryEdit(current.draft)
    try change(&edit)
    return try app.editEntry(
      transactionID: id, expectedCurrentRevisionID: current.id, to: edit, createdAt: at(50))
  }

  func statistics() throws -> LedgerPeriodStatistics {
    let snapshot = try app.snapshot()
    return try LedgerPeriodStatistics(
      accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions, unitCode: "INR",
      period: LedgerStatisticsPeriod(
        start: SourceLocalDate(year: 2026, month: 3, day: 1),
        end: SourceLocalDate(year: 2026, month: 4, day: 1)))
  }
}

@Suite("Refunds take spending back")
struct LedgerRefundTests {
  @Test("a refund raises the account and lowers its category, and is never income")
  func totals() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    _ = try f.spend(11, "200", f.food)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    #expect(back.draft.isRefund)
    #expect(back.draft.refundedTransactionID == bought.transactionID)

    let statistics = try f.statistics()
    #expect(statistics.income == (try decimal("0")))
    #expect(statistics.expense == (try decimal("2000")))
    #expect(statistics.adjustmentCount == 0)
    let clothes = try #require(statistics.expenseCategories.first { $0.id == f.clothes.id })
    #expect(clothes.totalAmount == (try decimal("1800")))
    #expect(
      statistics.transactionIDs(inCategory: f.clothes.id, includingSubcategories: true).count == 2)

    let snapshot = try f.app.snapshot()
    let trend = try LedgerPeriodStatistics.trend(
      accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions, unitCode: "INR", periods: [statistics.period])
    #expect(trend[0].expense == statistics.expense)
    let sheet = try LedgerAccountBalanceSheet(
      accounts: snapshot.accounts, transactions: snapshot.transactions)
    #expect(sheet.balances[f.bank.id]?.amount == (try decimal("-2000")))
    let recap = try LedgerPeriodRecap(
      period: .month(2026, 3), accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions)
    #expect(recap.currencies.first?.expense == statistics.expense)
    let report = try f.app.report(unitCode: "INR")
    #expect(report.rows.map(\.id) == ["expense"])
    #expect(report.rows.first?.amountLiteral == "2000")
    #expect(report.categoryRows.first { $0.id == f.clothes.id }?.amountLiteral == "1800")
  }

  @Test("a budget gets the money back, and the list and search call it a refund")
  func budgetsAndLists() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    let snapshot = try f.app.snapshot()
    let budget = try LedgerBudget(
      id: hex(77), origin: f.origin, name: "Clothes", categoryID: f.clothes.id,
      amount: f.money("2500"), period: .monthly, rollover: false,
      start: SourceLocalDate(year: 2026, month: 3, day: 1))
    let status = try #require(
      try budget.status(
        on: f.march, transactions: snapshot.transactions, accounts: snapshot.accounts,
        categories: snapshot.categories))
    #expect(status.spent == (try decimal("1800")))
    #expect(!status.isOverBudget)

    let browser = LedgerBrowser(
      transactions: snapshot.transactions, categoryNames: [f.clothes.id: "Clothes"])
    let row = try #require(browser.entry(id: back.transactionID))
    #expect(row.isRefund)
    #expect(row.categoryID == f.clothes.id)
    #expect(browser.totals(mode: .daily).first?.expense == (try decimal("1800")))
    #expect(browser.totals(mode: .daily).first?.income == (try decimal("0")))
    #expect(browser.matches(mode: .daily, filter: .init(kinds: [.expense])).count == 2)
    #expect(browser.matches(mode: .daily, filter: .init(kinds: [.adjustment])).isEmpty)
    #expect(browser.matches(mode: .daily, filter: .init(text: "refund clothes")).count == 1)
    #expect(
      try f.app.search(LedgerSearchQuery(textContains: "refund")).map(\.id) == [back.transactionID])
    #expect(try f.app.search(LedgerSearchQuery(categoryID: f.clothes.id)).count == 2)
  }

  @Test("what is left to refund shrinks with each live refund")
  func remaining() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let id = bought.transactionID
    func left(excluding: String? = nil) throws -> String? {
      try LedgerRefunds.remaining(
        of: id, in: f.app.snapshot().transactions, excluding: excluding)?.amount.rawLiteral
    }
    #expect(try left() == "3000")
    let first = try f.refund(12, "1200", f.clothes, of: id)
    _ = try f.refund(13, "800", f.clothes, of: id)
    #expect(try left() == "1000")
    #expect(try left(excluding: first.transactionID) == "2200")
    _ = try f.app.tombstoneTransaction(
      transactionID: first.transactionID, expectedCurrentRevisionID: first.id, createdAt: at(9))
    #expect(try left() == "2200")
    #expect(
      try LedgerRefunds.remaining(
        of: first.transactionID, in: f.app.snapshot().transactions) == nil)
  }

  @Test("a bulk change refiles a refund with the spending it takes back, and reverts it")
  func bulkCategory() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    let ids = [bought.transactionID, back.transactionID]
    let plan = try LedgerBulkEditPlan.make(
      .category(f.food.id), transactionIDs: ids, in: f.app.snapshot())
    #expect(plan.changeCount == 2)
    let receipt = try f.app.applyBulkEdit(plan, createdAt: at(20))
    let moved = try f.entry(back.transactionID).currentRevision.draft
    #expect(moved.reportCategoryID == f.food.id)
    #expect(moved.categoryID == nil)
    #expect(moved.refundedTransactionID == bought.transactionID)
    try f.app.revertBulkEdit(receipt, createdAt: at(21))
    #expect(
      try f.entry(back.transactionID).currentRevision.draft.reportCategoryID == f.clothes.id)
    // Income isn't where the money was spent from.
    #expect(throws: LedgerBulkEditRefusal.categoryDoesNotFit(count: 1)) {
      try LedgerBulkEditPlan.make(
        .category(f.salary.id), transactionIDs: [back.transactionID], in: f.app.snapshot())
    }
  }

  @Test("a refund with no category counts as uncategorized spending taken back")
  func uncategorized() throws {
    let f = try Fixture()
    _ = try f.spend(10, "100", nil)
    let back = try f.refund(12, "40", nil)
    #expect(back.draft.isRefund)
    #expect(back.draft.reportCategoryID == nil)
    #expect(try f.statistics().expense == (try decimal("60")))
  }
}

@Suite("Refunds stay true to their expense, whatever changes it")
struct LedgerRefundRuleTests {
  @Test("no path pays back more than the expense cost")
  func overTheLimit() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let back = try f.refund(12, "2000", f.clothes, of: bought.transactionID)
    #expect(throws: LedgerStore.Error.refundOverLimit) {
      try f.refund(13, "1500", f.clothes, of: bought.transactionID)
    }
    // The amount field and the edit form end up in the same place.
    #expect(throws: LedgerStore.Error.refundOverLimit) {
      try f.edit(back.transactionID) { $0.amount = try ExactDecimal("3001") }
    }
    #expect(throws: LedgerStore.Error.refundedMoreThanCost) {
      try f.edit(bought.transactionID) { $0.amount = try ExactDecimal("1999.99") }
    }
    #expect(try f.app.snapshot().revisionHistory.count == 2)
    try f.edit(bought.transactionID) { $0.amount = try ExactDecimal("2000") }
    #expect(try f.statistics().expense == (try decimal("0")))
  }

  @Test("an expense keeps its currency and its kind while a refund of it is open")
  func expenseTurnedIntoSomethingElse() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    #expect(throws: LedgerStore.Error.refundedMoreThanCost) {
      try f.edit(bought.transactionID) { $0.accountID = f.euros.id }
    }
    #expect(throws: LedgerStore.Error.expenseHasRefund) {
      try f.edit(bought.transactionID) {
        $0.type = .income
        $0.categoryID = f.salary.id
      }
    }
    let current = try f.entry(bought.transactionID).currentRevision
    #expect(throws: LedgerStore.Error.expenseHasRefund) {
      try f.app.tombstoneTransaction(
        transactionID: current.transactionID, expectedCurrentRevisionID: current.id,
        createdAt: at(20))
    }
    // Refund first, then the expense.
    _ = try f.app.tombstoneTransaction(
      transactionID: back.transactionID, expectedCurrentRevisionID: back.id, createdAt: at(20))
    _ = try f.app.tombstoneTransaction(
      transactionID: current.transactionID, expectedCurrentRevisionID: current.id,
      createdAt: at(21))
    #expect(try f.statistics().expense == (try decimal("0")))
    #expect(throws: LedgerStore.Error.refundOverLimit) {
      try f.refund(14, "10", f.clothes, of: bought.transactionID)
    }
  }

  @Test("a split line with a refund stays until the refund is closed")
  func splitLine() throws {
    let f = try Fixture()
    func split(_ second: LedgerCategory) throws -> LedgerSplitDraft {
      try LedgerSplitDraft(
        id: hex(70), accountID: f.bank.id, parentAmount: f.money("300"),
        lines: [
          LedgerSplitLine(
            id: StableLedgerID.splitLine(origin: f.origin, localKey: hex(71)),
            amount: f.money("100"), categoryID: f.food.id, description: "Lunch", displayOrder: 0),
          LedgerSplitLine(
            id: StableLedgerID.splitLine(origin: f.origin, localKey: hex(72)),
            amount: f.money("200"), categoryID: second.id, description: "Socks", displayOrder: 1),
        ], occurredAt: f.when(), note: nil, origin: f.origin)
    }
    let purchase = try f.app.createSplit(split(f.clothes), createdAt: at(1))
    let line = try #require(
      try f.app.snapshot().transactions.first {
        $0.currentRevision.draft.categoryID == f.clothes.id
      })
    let back = try f.refund(12, "150", f.clothes, of: line.id)
    #expect(throws: LedgerStore.Error.expenseHasRefund) {
      try f.app.closeSplit(purchaseID: purchase.id, createdAt: at(30))
    }
    let open = try f.app.snapshot().transactions.filter { $0.currentRevision.lifecycle == .active }
    #expect(open.count == 3)
    // Refiling the line takes its refund along.
    _ = try f.app.editSplit(split(f.food), createdAt: at(31))
    #expect(
      try f.entry(back.transactionID).currentRevision.draft.reportCategoryID == f.food.id)
  }

  @Test("refunds follow their expense into another category, on closed accounts too")
  func categoryFollows() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes, from: f.card)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    let elsewhere = try f.refund(13, "300", f.food, of: bought.transactionID)
    try f.app.tombstoneAccount(f.bank.id)
    try f.edit(bought.transactionID) { $0.categoryID = f.food.id }
    let moved = try f.entry(back.transactionID).currentRevision
    #expect(moved.revision == 2)
    #expect(moved.draft.reportCategoryID == f.food.id)
    #expect(moved.draft.refundedTransactionID == bought.transactionID)
    // One filed elsewhere on purpose stays there.
    #expect(try f.entry(elsewhere.transactionID).currentRevision.revision == 1)
    try f.edit(bought.transactionID) { $0.categoryID = nil }
    let last = try f.entry(back.transactionID).currentRevision.draft
    #expect(last.isRefund)
    #expect(last.reportCategoryID == nil)
  }

  @Test("a bulk category change counts the refunds it takes along, and puts them back")
  func bulkCategoryTakesRefunds() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    let plan = try LedgerBulkEditPlan.make(
      .category(f.food.id), transactionIDs: [bought.transactionID], in: f.app.snapshot())
    #expect(plan.linkedCount == 1)
    #expect(plan.changeCount == 2)
    let receipt = try f.app.applyBulkEdit(plan, createdAt: at(20))
    #expect(try f.entry(back.transactionID).currentRevision.draft.reportCategoryID == f.food.id)
    try f.app.revertBulkEdit(receipt, createdAt: at(21))
    #expect(
      try f.entry(back.transactionID).currentRevision.draft.reportCategoryID == f.clothes.id)
  }

  @Test("undo refiles a refund with its expense, on an account closed since too")
  func undoTakesRefundsBack() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes, from: f.card)
    let back = try f.refund(12, "1200", f.clothes, of: bought.transactionID)
    try f.app.tombstoneAccount(f.bank.id)
    let old = try f.app.snapshot()
    try f.edit(bought.transactionID) { $0.categoryID = f.food.id }
    let change = try #require(try LedgerEntryChange.between(old, f.app.snapshot()))
    #expect(change.entries.count == 2)
    try f.app.undo(change, createdAt: at(60))
    for id in [bought.transactionID, back.transactionID] {
      #expect(try f.entry(id).currentRevision.draft.reportCategoryID == f.clothes.id)
    }
  }

  @Test("an expense and its refund are deleted together or refund first, and restored in reverse")
  func deletingAndRestoring() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes).transactionID
    let back = try f.refund(12, "1200", f.clothes, of: bought).transactionID
    func plan(_ ids: [String]) throws -> LedgerBulkEditPlan {
      try .make(.delete, transactionIDs: ids, in: f.app.snapshot())
    }
    #expect(throws: LedgerBulkEditRefusal.expensesHaveRefunds(count: 1)) { try plan([bought]) }
    let receipt = try f.app.applyBulkEdit(plan([bought, back]), createdAt: at(20))
    #expect(throws: LedgerEntryChangeRefusal.refundNeedsExpense) {
      try f.app.reopenTransactions([back], createdAt: at(21))
    }
    try f.app.revertBulkEdit(receipt, createdAt: at(22))
    #expect(try f.statistics().expense == (try decimal("1800")))

    // Restoring a refund never pays back more than its expense cost.
    _ = try f.app.applyBulkEdit(plan([back]), createdAt: at(23))
    _ = try f.refund(13, "2500", f.clothes, of: bought)
    #expect(throws: LedgerStore.Error.refundOverLimit) {
      try f.app.reopenTransactions([back], createdAt: at(24))
    }
    #expect(try f.entry(back).currentRevision.lifecycle == .tombstoned)
  }

  @Test("a refund's category has to be an open expense category, unless it already had it")
  func refundCategory() throws {
    let f = try Fixture()
    #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) {
      try f.refund(12, "10", f.salary)
    }
    let back = try f.refund(13, "10", f.clothes)
    try f.app.tombstoneCategory(f.clothes.id)
    #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) {
      try f.refund(14, "10", f.clothes)
    }
    try f.edit(back.transactionID) { $0.amount = try ExactDecimal("12") }
    #expect(
      try f.entry(back.transactionID).currentRevision.draft.reportCategoryID == f.clothes.id)
  }
}

@Suite("Correcting a whole entry at once")
struct LedgerEntryEditTests {
  @Test("amount, account, category, date and note change together, as one revision")
  func everything() throws {
    let f = try Fixture()
    let rule = try LedgerSourceLiteral(field: "recurrence.ruleID", literal: hex(70))
    let bought = try f.spend(10, "3000", f.clothes, literals: [rule])
    let id = bought.transactionID
    let edited = try f.edit(id) {
      $0.amount = try decimal("3250.50")
      $0.accountID = f.card.id
      $0.categoryID = f.food.id
      $0.day = try SourceLocalDate(year: 2026, month: 2, day: 27)
      $0.note = nil
    }
    #expect(edited.revision == 2)
    #expect(edited.draft.effects.first?.accountID == f.card.id)
    #expect(edited.draft.effects.first?.amount == (try f.money("3250.50")))
    #expect(edited.draft.categoryID == f.food.id)
    #expect(edited.draft.note == nil)
    // The time of day is kept, and the rule still knows which of its dates this was.
    #expect(edited.draft.occurredAt.localDateTime.hour == 18)
    #expect(edited.draft.occurredAt.localDay.day == 27)
    #expect(edited.draft.sourceLiterals.contains(rule))
    #expect(
      edited.draft.sourceLiterals.contains {
        $0.field == LedgerUpcoming.recurrenceDateField && $0.literal == "2026-03-10"
      })
    // The original is still there.
    let history = try f.app.snapshot().revisionHistory.filter { $0.transactionID == id }
    #expect(history.count == 2)
    #expect(history.first { $0.revision == 1 }?.draft == bought.draft)
  }

  @Test("saving without a change writes nothing, and an old version is refused")
  func noChange() throws {
    let f = try Fixture()
    let bought = try f.spend(10, "3000", f.clothes)
    let same = try f.edit(bought.transactionID) { _ in }
    #expect(same.id == bought.id)
    _ = try f.edit(bought.transactionID) { $0.note = "Boots" }
    #expect(throws: LedgerStore.Error.revisionConflict) {
      try f.app.editEntry(
        transactionID: bought.transactionID, expectedCurrentRevisionID: bought.id,
        to: LedgerEntryEdit(bought.draft), createdAt: at(60))
    }
  }

  @Test("an expense can turn out to be income or a refund, and back")
  func typeChanges() throws {
    let f = try Fixture()
    let id = try f.spend(10, "500", f.food).transactionID
    let income = try f.edit(id) {
      $0.type = .income
      $0.categoryID = f.salary.id
    }
    #expect(income.draft.kind == .income)
    #expect(income.draft.effects.first?.direction == .increase)
    let refund = try f.edit(id) {
      $0.type = .refund
      $0.categoryID = f.food.id
    }
    #expect(refund.draft.isRefund)
    #expect(refund.draft.reportCategoryID == f.food.id)
    let expense = try f.edit(id) { $0.type = .expense }
    #expect(expense.draft.kind == .expense)
    #expect(expense.draft.categoryID == f.food.id)
    #expect(!expense.draft.sourceLiterals.contains { $0.field.hasPrefix("refund.") })
    #expect(LedgerEntryEdit.allowsTypeChange(try f.entry(id)))
    // A category of the wrong kind is refused, and nothing is written.
    #expect(throws: (any Error).self) { try f.edit(id) { $0.categoryID = f.salary.id } }
    #expect(try f.entry(id).currentRevision.id == expense.id)
  }

  @Test("an entry keeps a category that was closed since, but can't move to one")
  func closedCategory() throws {
    let f = try Fixture()
    let id = try f.spend(10, "500", f.clothes).transactionID
    let other = try f.spend(11, "80", f.food).transactionID
    try f.app.updateCategory(
      LedgerCategory(
        id: f.clothes.id, name: f.clothes.name, kind: .expense, origin: f.origin,
        lifecycle: .tombstoned))
    let edited = try f.edit(id) { $0.amount = try decimal("550") }
    #expect(edited.draft.categoryID == f.clothes.id)
    #expect(throws: (any Error).self) { try f.edit(other) { $0.categoryID = f.clothes.id } }
  }

  @Test("a transfer's accounts and amounts change with its rate, and its fee follows the date")
  func transfers() throws {
    let f = try Fixture()
    let sent = try f.money("9000")
    let arrived = try f.money("100", "EUR")
    let saved = try f.app.createTransfer(
      idempotencyKey: hex(20), sourceAccountID: f.bank.id, destinationAccountID: f.euros.id,
      sourceAmount: sent, destinationAmount: arrived,
      conversion: LedgerConversion(
        sourceAmount: sent, convertedAmount: arrived, rate: ExactDecimal("90"), rateScale: 10,
        rounding: .halfEven),
      fee: f.money("25"), feeAccountID: f.bank.id, feeCategoryID: f.food.id, occurredAt: f.when(),
      origin: f.origin, createdAt: at(1))
    let id = saved.transfer.transactionID
    let feeID = try #require(saved.fee?.transactionID)
    #expect(!LedgerEntryEdit.allowsTypeChange(try f.entry(id)))
    #expect(!LedgerEntryEdit.allowsTypeChange(try f.entry(feeID)))

    // Only the note: the recorded rate stays as it was typed.
    let noted = try f.edit(id) { $0.note = "Trip money" }
    #expect(noted.draft.sourceLiterals.contains { $0.field == "conversion.rate" && $0.literal == "90" })

    let moved = try f.edit(id) {
      $0.accountID = f.card.id
      $0.received = try decimal("120")
      $0.day = try SourceLocalDate(year: 2026, month: 3, day: 12)
    }
    #expect(moved.draft.movement.map(\.accountID) == [f.card.id, f.euros.id])
    #expect(moved.draft.movement.last?.amount == (try f.money("120", "EUR")))
    let rates = moved.draft.sourceLiterals.filter { $0.field == "conversion.rate" }
    #expect(rates.count == 1 && rates.first?.literal.hasPrefix("75") == true)
    #expect(
      moved.draft.sourceLiterals.first { $0.field == "conversion.convertedAmount" }?.literal
        == "120")
    #expect(try f.entry(feeID).currentRevision.draft.occurredAt.localDay.day == 12)

    // To an account in the same currency there is no rate left to record.
    let same = try f.edit(id) {
      $0.counterAccountID = f.bank.id
      $0.received = nil
    }
    #expect(!same.draft.sourceLiterals.contains { $0.field.hasPrefix("conversion.") })
    #expect(Set(same.draft.effects.map(\.amount)) == [sent])
    #expect(throws: LedgerEntryEditError.sameAccount) {
      try f.edit(id) { $0.counterAccountID = f.card.id }
    }
    #expect(throws: LedgerEntryEditError.receivedAmountMissing) {
      try f.edit(id) { $0.counterAccountID = f.euros.id }
    }
    #expect(throws: LedgerEntryEditError.typeCannotChange) { try f.edit(id) { $0.type = .expense } }
  }
}
