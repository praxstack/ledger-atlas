import CSQLite
import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: every name, amount and date here is made up.

/// Changing an entry's date (#188), transfer fees as spending (#191) and how an installment
/// total is shared out (#194).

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

private func day(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
  try SourceLocalDate(year: year, month: month, day: day)
}

private func at(_ milliseconds: Int64) -> UTCInstant { UTCInstant(epochMilliseconds: milliseconds) }

private struct Fixture {
  let store: LedgerStore
  let app: LedgerApplication
  let origin: LedgerOrigin
  let cash: LedgerAccount
  let bank: LedgerAccount
  let food: LedgerCategory
  let charges: LedgerCategory
  /// 10 March 2026, 18:45 in India.
  let when: SourceTemporal

  init() throws {
    store = try makeStore()
    app = LedgerApplication(store: store)
    origin = try LedgerOrigin(id: String(repeating: "9", count: 64), label: "local")
    cash = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: hex(1)), name: "Cash",
      currencyUnit: "INR", origin: origin)
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: hex(2)), name: "Bank",
      currencyUnit: "INR", origin: origin)
    food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: hex(3)), name: "Food",
      kind: .expense, origin: origin)
    charges = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: hex(4)), name: "Bank charges",
      kind: .expense, origin: origin)
    when = try SourceTemporal(
      resolving: SourceLocalDateTime(date: day(2026, 3, 10), hour: 18, minute: 45),
      in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .minute)
    try app.createAccount(cash)
    try app.createAccount(bank)
    try app.createCategory(food)
    try app.createCategory(charges)
  }

  func money(_ literal: String, _ unit: String = "INR") throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: unit, amount: ExactDecimal(literal))
  }

  func expense(
    _ key: Int, _ amount: String = "250", literals: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionRevision {
    try app.createTransaction(
      idempotencyKey: hex(key),
      draft: LedgerTransactionDraft(
        effects: [.init(accountID: cash.id, direction: .decrease, amount: money(amount))],
        categoryID: food.id, kind: .expense, occurredAt: when, note: "Lunch",
        sourceLiterals: literals, origin: origin),
      createdAt: at(1))
  }

  func transfer(fee: String?) throws
    -> (transfer: LedgerTransactionRevision, fee: LedgerTransactionRevision?)
  {
    try app.createTransfer(
      idempotencyKey: hex(50), sourceAccountID: bank.id, destinationAccountID: cash.id,
      sourceAmount: money("500"), destinationAmount: money("500"), conversion: nil,
      fee: fee.map { try money($0) }, feeAccountID: fee == nil ? nil : bank.id,
      feeCategoryID: fee == nil ? nil : charges.id, occurredAt: when, origin: origin,
      createdAt: at(1))
  }

  func current(_ id: String) throws -> LedgerTransactionRevision {
    try #require(try app.snapshot().transactions.first { $0.id == id }).currentRevision
  }

  func spent() throws -> String {
    let snapshot = try app.snapshot()
    return try LedgerPeriodStatistics(
      accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions, unitCode: "INR",
      period: LedgerStatisticsPeriod(start: day(2026, 1, 1), end: day(2027, 1, 1))
    ).expense.rawLiteral
  }
}

// MARK: - #188: change a saved entry's date

@Test func changingADateKeepsTheTimeAndEverythingElse() throws {
  let fixture = try Fixture()
  let tag = try LedgerSourceLiteral(field: "tag", literal: "synthetic-tag")
  let marker = try LedgerSourceLiteral(field: "import.row", literal: "7")
  let entry = try fixture.expense(10, literals: [tag, marker])
  let moved = try fixture.app.correctDate(
    transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, day: day(2026, 2, 27),
    createdAt: at(2))
  #expect(moved.revision == 2)
  #expect(moved.draft.occurredAt.localDay == (try day(2026, 2, 27)))
  #expect(moved.draft.occurredAt.localDateTime.hour == 18)
  #expect(moved.draft.occurredAt.localDateTime.minute == 45)
  #expect(moved.draft.occurredAt.timeZone == entry.draft.occurredAt.timeZone)
  #expect(moved.draft.effects == entry.draft.effects)
  #expect(moved.draft.categoryID == entry.draft.categoryID)
  #expect(moved.draft.note == "Lunch")
  // The import marker stays on the imported revision, as for any correction.
  #expect(moved.draft.sourceLiterals == [tag])
  #expect(try fixture.app.snapshot().revisionHistory.contains(entry))
}

@Test func theSameDateWritesNothingAndAnOldVersionIsRefused() throws {
  let fixture = try Fixture()
  let entry = try fixture.expense(10)
  let checksum = try fixture.app.checksum()
  let same = try fixture.app.correctDate(
    transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, day: day(2026, 3, 10),
    createdAt: at(2))
  #expect(same == entry)
  #expect(try fixture.app.checksum() == checksum)
  let moved = try fixture.app.correctDate(
    transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, day: day(2026, 3, 9),
    createdAt: at(3))
  let after = try fixture.app.checksum()
  // The same change sent twice is one change; another one from the old version is refused.
  let retried = try fixture.app.correctDate(
    transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, day: day(2026, 3, 9),
    createdAt: at(4))
  #expect(retried == moved)
  for target in [8, 10] {
    #expect(throws: (any Swift.Error).self) {
      try fixture.app.correctDate(
        transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
        day: day(2026, 3, target), createdAt: at(4))
    }
  }
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try fixture.app.correctDate(
      transactionID: hex(999), expectedCurrentRevisionID: entry.id, day: day(2026, 3, 1),
      createdAt: at(4))
  }
  #expect(try fixture.app.checksum() == after)
}

@Test func aTransferTakesItsFeeToTheNewDate() throws {
  let fixture = try Fixture()
  let saved = try fixture.transfer(fee: "5")
  let fee = try #require(saved.fee)
  _ = try fixture.app.correctDate(
    transactionID: saved.transfer.transactionID, expectedCurrentRevisionID: saved.transfer.id,
    day: day(2026, 3, 1), createdAt: at(2))
  let first = try day(2026, 3, 1)
  #expect(try fixture.current(saved.transfer.transactionID).draft.occurredAt.localDay == first)
  #expect(try fixture.current(fee.transactionID).draft.occurredAt.localDay == first)
  // The fee can still be moved alone: a bank may charge it later.
  let feeNow = try fixture.current(fee.transactionID)
  _ = try fixture.app.correctDate(
    transactionID: fee.transactionID, expectedCurrentRevisionID: feeNow.id, day: day(2026, 3, 4),
    createdAt: at(3))
  #expect(try fixture.current(saved.transfer.transactionID).draft.occurredAt.localDay == first)
  #expect(try fixture.current(fee.transactionID).draft.occurredAt.localDay == day(2026, 3, 4))
  // From then on it has its own date, and moving the transfer leaves it there.
  let transferNow = try fixture.current(saved.transfer.transactionID)
  _ = try fixture.app.correctDate(
    transactionID: transferNow.transactionID, expectedCurrentRevisionID: transferNow.id,
    day: day(2026, 3, 2), createdAt: at(4))
  #expect(
    try fixture.current(transferNow.transactionID).draft.occurredAt.localDay == day(2026, 3, 2))
  #expect(try fixture.current(fee.transactionID).draft.occurredAt.localDay == day(2026, 3, 4))
}

@Test func aSplitPurchaseMovesAsOnePurchaseFromAnyLine() throws {
  let fixture = try Fixture()
  let lines = try [(1, "60", fixture.food), (2, "30", fixture.charges), (3, "10", fixture.food)]
    .map { index, amount, category in
      try LedgerSplitLine(
        id: StableLedgerID.splitLine(origin: fixture.origin, localKey: hex(index)),
        amount: fixture.money(amount), categoryID: category.id, description: "Line \(index)",
        displayOrder: index)
    }
  let purchase = try fixture.app.createSplit(
    LedgerSplitDraft(
      id: hex(70), accountID: fixture.cash.id, parentAmount: fixture.money("100"), lines: lines,
      occurredAt: fixture.when, note: "Market", origin: fixture.origin),
    createdAt: at(1))
  let target = try day(2026, 3, 2)
  let splitIDs = try fixture.app.snapshot().transactions.map(\.id)
  #expect(splitIDs.count == 3)
  let last = try fixture.current(try #require(splitIDs.last))
  _ = try fixture.app.correctDate(
    transactionID: last.transactionID, expectedCurrentRevisionID: last.id, day: target,
    createdAt: at(2))
  let moved = try fixture.app.snapshot().transactions
  #expect(moved.allSatisfy { $0.currentRevision.draft.occurredAt.localDay == target })
  // It is still one readable purchase, on the new date.
  let read = try #require(try fixture.app.splitPurchases().first)
  #expect(read.id == purchase.id)
  #expect(read.lines.count == 3)
  #expect(read.occurredAt.localDay == target)
  // Repeating that first change after another one moves nothing, so no line is left behind.
  let lastNow = try fixture.current(last.transactionID)
  _ = try fixture.app.correctDate(
    transactionID: last.transactionID, expectedCurrentRevisionID: lastNow.id,
    day: day(2026, 3, 1), createdAt: at(3))
  let settled = try fixture.app.checksum()
  _ = try fixture.app.correctDate(
    transactionID: last.transactionID, expectedCurrentRevisionID: last.id, day: target,
    createdAt: at(4))
  #expect(try fixture.app.checksum() == settled)
  #expect(try fixture.app.splitPurchases().first?.lines.count == 3)
}

@Test func anInstallmentPaymentMovesAlone() throws {
  let fixture = try Fixture()
  let payments = try installments("90", count: 3, fixture: fixture)
  _ = try fixture.app.correctDate(
    transactionID: payments[1].transactionID, expectedCurrentRevisionID: payments[1].id,
    day: day(2026, 4, 12), createdAt: at(2))
  let days = try payments.map {
    LedgerUpcoming.literal(for: try fixture.current($0.transactionID).draft.occurredAt.localDay)
  }
  #expect(days == ["2026-03-10", "2026-04-12", "2026-05-10"])
}

@Test func aMovedOccurrenceIsNotDueOrGeneratedAgain() throws {
  let fixture = try Fixture()
  let rule = try LedgerRecurrenceRule(
    id: StableLedgerID.recurrenceRule(origin: fixture.origin, localKey: hex(80)),
    origin: fixture.origin, accountID: fixture.cash.id, categoryID: fixture.food.id,
    kind: .expense, amount: fixture.money("40"), frequency: .monthly, interval: 1,
    timeZone: SourceTimeZone(fixedOffsetSeconds: 19_800), start: day(2026, 3, 5))
  try fixture.app.createRecurrence(rule)
  let made = try fixture.app.generateOccurrences(
    rule, through: day(2026, 3, 5), createdAt: at(1))
  let occurrence = try #require(made.first)
  // Moved twice: it still stands for 5 March, the date its rule gave it.
  let once = try fixture.app.correctDate(
    transactionID: occurrence.transactionID, expectedCurrentRevisionID: occurrence.id,
    day: day(2026, 3, 8), createdAt: at(2))
  let twice = try fixture.app.correctDate(
    transactionID: occurrence.transactionID, expectedCurrentRevisionID: once.id,
    day: day(2026, 3, 9), createdAt: at(3))
  #expect(
    twice.draft.sourceLiterals.first { $0.field == LedgerUpcoming.recurrenceDateField }?.literal
      == "2026-03-05")
  let again = try fixture.app.generateOccurrences(
    rule, through: day(2026, 3, 5), createdAt: at(4))
  #expect(again.count == 1)
  let snapshot = try fixture.app.snapshot()
  #expect(snapshot.transactions.count == 1)
  let upcoming = LedgerUpcoming(
    rules: snapshot.recurrenceRules, installmentPlans: [], transactions: snapshot.transactions,
    today: try day(2026, 3, 10), days: 30)
  let due = upcoming.items.map { LedgerUpcoming.literal(for: $0.date) }
  #expect(due == ["2026-04-05"])
}

// MARK: - #191: a transfer fee is spending

@Test func aTransferFeeIsSpendingInItsCategory() throws {
  let fixture = try Fixture()
  let saved = try fixture.transfer(fee: "5")
  let fee = try #require(saved.fee)
  #expect(fee.draft.kind == .expense)
  #expect(fee.draft.categoryID == fixture.charges.id)
  // The 500 moved is not spending; the 5 it cost is.
  #expect(try fixture.spent() == "5")
  let budget = try LedgerBudget(
    id: StableLedgerID.budget(origin: fixture.origin, localKey: hex(90)), origin: fixture.origin,
    name: "Bank charges", categoryID: fixture.charges.id, amount: fixture.money("20"),
    period: .monthly, rollover: false, start: day(2026, 3, 1))
  let snapshot = try fixture.app.snapshot()
  let status = try #require(
    try budget.status(
      on: day(2026, 3, 31), transactions: snapshot.transactions, accounts: snapshot.accounts,
      categories: snapshot.categories))
  #expect(status.spent.rawLiteral == "5")
}

@Test func aFeeNeedsACategoryAndACategoryNeedsAFee() throws {
  let fixture = try Fixture()
  let checksum = try fixture.app.checksum()
  for (fee, category) in [("5", nil), (nil, fixture.charges.id)] as [(String?, String?)] {
    #expect(throws: LedgerApplication.Error.invalidCommand) {
      try fixture.app.createTransfer(
        idempotencyKey: hex(50), sourceAccountID: fixture.bank.id,
        destinationAccountID: fixture.cash.id, sourceAmount: fixture.money("500"),
        destinationAmount: fixture.money("500"), conversion: nil,
        fee: fee.map { try fixture.money($0) }, feeAccountID: fee == nil ? nil : fixture.bank.id,
        feeCategoryID: category, occurredAt: fixture.when, origin: fixture.origin,
        createdAt: at(1))
    }
  }
  #expect(try fixture.app.checksum() == checksum)
}

@Test func closingATransferClosesItsFee() throws {
  let fixture = try Fixture()
  let saved = try fixture.transfer(fee: "5")
  let fee = try #require(saved.fee)
  let closed = try fixture.app.tombstoneTransfer(
    transactionID: saved.transfer.transactionID, expectedCurrentRevisionID: saved.transfer.id,
    createdAt: at(2))
  #expect(closed.transactionID == saved.transfer.transactionID)
  #expect(closed.lifecycle == .tombstoned)
  #expect(try fixture.current(fee.transactionID).lifecycle == .tombstoned)
  #expect(try fixture.spent() == "0")
}

@Test func closingATransferWhoseFeeIsAlreadyClosedOrMissingStillWorks() throws {
  let fixture = try Fixture()
  let saved = try fixture.transfer(fee: "5")
  let fee = try #require(saved.fee)
  let feeClosed = try fixture.app.tombstoneTransaction(
    transactionID: fee.transactionID, expectedCurrentRevisionID: fee.id, createdAt: at(2))
  _ = try fixture.app.tombstoneTransfer(
    transactionID: saved.transfer.transactionID, expectedCurrentRevisionID: saved.transfer.id,
    createdAt: at(3))
  #expect(try fixture.current(fee.transactionID) == feeClosed)
  #expect(try fixture.current(saved.transfer.transactionID).lifecycle == .tombstoned)

  let plain = try Fixture()
  let noFee = try plain.transfer(fee: nil)
  _ = try plain.app.tombstoneTransfer(
    transactionID: noFee.transfer.transactionID, expectedCurrentRevisionID: noFee.transfer.id,
    createdAt: at(2))
  #expect(try plain.current(noFee.transfer.transactionID).lifecycle == .tombstoned)
  // Only transfers are closed this way.
  let entry = try plain.expense(10)
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try plain.app.tombstoneTransfer(
      transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, createdAt: at(3))
  }
}

// MARK: - #194: sharing out an installment total

private func installments(
  _ total: String, unit: String = "INR", count: Int, fixture: Fixture
) throws -> [LedgerTransactionRevision] {
  var account = fixture.cash
  if unit != "INR" {
    account = try LedgerAccount(
      id: StableLedgerID.account(origin: fixture.origin, localKey: hex(20)), name: "Travel",
      currencyUnit: unit, origin: fixture.origin)
    try fixture.app.createAccount(account)
  }
  return try fixture.app.createInstallmentPlan(
    LedgerInstallmentPlan(
      id: StableLedgerID.installmentPlan(origin: fixture.origin, localKey: hex(60)),
      origin: fixture.origin, accountID: account.id, categoryID: fixture.food.id,
      principal: fixture.money(total, unit), occurrenceCount: count),
    occurredAt: fixture.when, createdAt: at(1))
}

private func shares(_ total: String, unit: String = "INR", count: Int) throws -> [String] {
  try installments(total, unit: unit, count: count, fixture: Fixture())
    .map { $0.draft.effects[0].amount.amount.description }
}

@Test(arguments: ["100", "100.0", "100.00"])
func aTotalIsSharedTheSameHoweverItIsTyped(_ total: String) throws {
  #expect(try shares(total, count: 3) == ["33.33", "33.33", "33.34"])
}

@Test func sharesRoundToTheNearestSmallestUnitAndAddUp() throws {
  #expect(try shares("200", count: 3) == ["66.67", "66.67", "66.66"])
  #expect(try shares("0.05", count: 3) == ["0.02", "0.02", "0.01"])
  #expect(try shares("90", count: 3) == ["30", "30", "30"])
  // Yen have no smaller unit, Kuwaiti dinars have three decimals.
  #expect(try shares("100", unit: "JPY", count: 3) == ["33", "33", "34"])
  #expect(try shares("100.00", unit: "JPY", count: 3) == ["33", "33", "34"])
  #expect(try shares("10", unit: "KWD", count: 3) == ["3.333", "3.333", "3.334"])
}

@Test func roundingUpNeverUsesTheWholeTotalBeforeTheLastPayment() throws {
  // 1.55 over 100 payments rounds to 0.02 each, which would spend 1.98 before the last.
  let payments = try shares("1.55", count: 100)
  #expect(payments.count == 100)
  #expect(payments.dropLast().allSatisfy { $0 == "0.01" })
  #expect(payments.last == "0.56")
}

// MARK: - #266: cancelling a plan stops its payments

private func makePlan(_ fixture: Fixture) throws -> LedgerInstallmentPlan {
  let plan = try LedgerInstallmentPlan(
    id: hex(90), origin: fixture.origin, accountID: fixture.cash.id, categoryID: fixture.food.id,
    principal: fixture.money("400"), occurrenceCount: 4)
  // 10 March, April, May and June.
  _ = try fixture.app.createInstallmentPlan(plan, occurredAt: fixture.when, createdAt: at(1))
  return plan
}

@Test func cancellingAPlanClosesOnlyThePaymentsStillAhead() throws {
  let fixture = try Fixture()
  let plan = try makePlan(fixture)
  let lunch = try fixture.expense(10)
  // On the day the second payment is due, that payment has been made.
  let closed = try fixture.app.cancelInstallmentPlan(
    id: plan.id, after: day(2026, 4, 10), createdAt: at(2))
  #expect(closed == 2)
  let snapshot = try fixture.app.snapshot()
  #expect(snapshot.installmentPlans.first?.lifecycle == .cancelled)
  #expect(snapshot.installmentPlans.first?.principal == plan.principal)
  let open = snapshot.transactions.filter { $0.currentRevision.lifecycle == .active }
  #expect(open.count == 3)
  #expect(open.contains { $0.id == lunch.transactionID })
  // 200 of the plan and the 250 lunch.
  #expect(try fixture.spent() == "450")
  // Nothing is erased: the closed payments keep their history.
  #expect(snapshot.transactions.count == 5)
  // Asking again finds nothing more to close.
  #expect(
    try fixture.app.cancelInstallmentPlan(
      id: plan.id, after: day(2026, 4, 10), createdAt: at(3)) == 0)
}

@Test func aPlanCancelledByAnOlderVersionCanStillStopItsPayments() throws {
  let fixture = try Fixture()
  let plan = try makePlan(fixture)
  try fixture.app.updateInstallmentPlan(
    LedgerInstallmentPlan(
      id: plan.id, origin: plan.origin, accountID: plan.accountID, categoryID: plan.categoryID,
      principal: plan.principal, occurrenceCount: plan.occurrenceCount, lifecycle: .cancelled))
  #expect(try fixture.spent() == "400")
  let closed = try fixture.app.cancelInstallmentPlan(
    id: plan.id, after: day(2026, 3, 10), createdAt: at(2))
  #expect(closed == 3)
  #expect(try fixture.spent() == "100")
}

@Test func aCancelThatCannotCloseEveryPaymentChangesNothing() throws {
  let fixture = try Fixture()
  let plan = try makePlan(fixture)
  let payments = LedgerApplication.paymentsToClose(
    planID: plan.id, after: try day(2026, 3, 10), in: try fixture.app.snapshot().transactions)
  try #require(payments.count == 3)
  // The first two can be closed; the last has a newer version since, so the store refuses.
  let last = try #require(payments.last)
  let old = last.currentRevision.draft
  _ = try fixture.app.correctTransaction(
    transactionID: last.id, expectedCurrentRevisionID: last.currentRevision.id,
    draft: LedgerTransactionDraft(
      effects: old.effects, categoryID: old.categoryID, kind: old.kind, occurredAt: old.occurredAt,
      note: "Paid early", sourceLiterals: old.sourceLiterals, origin: old.origin),
    createdAt: at(1))
  #expect(throws: (any Error).self) {
    _ = try fixture.store.persistInstallment(
      LedgerInstallmentPlan(
        id: plan.id, origin: plan.origin, accountID: plan.accountID, categoryID: plan.categoryID,
        principal: plan.principal, occurrenceCount: plan.occurrenceCount, lifecycle: .cancelled),
      setting: .tombstoned, of: { _ in payments }, createdAt: at(2))
  }
  let snapshot = try fixture.app.snapshot()
  #expect(snapshot.installmentPlans.first?.lifecycle == .active)
  #expect(snapshot.transactions.allSatisfy { $0.currentRevision.lifecycle == .active })
}

/// A plan stopped by mistake, or started again later, comes back whole.
@Test func restoringAPlanBringsBackThePaymentsItsCancellingClosed() throws {
  let fixture = try Fixture()
  let utc = try #require(TimeZone(identifier: "UTC"))
  let plan = try makePlan(fixture)
  func noon(_ month: Int, _ day: Int) throws -> UTCInstant {
    let date = DateComponents(
      calendar: Calendar(identifier: .gregorian), timeZone: utc, year: 2026, month: month,
      day: day, hour: 12
    ).date
    return at(Int64(try #require(date).timeIntervalSince1970 * 1_000))
  }
  func payment(_ month: Int) throws -> LedgerTransactionSnapshot {
    let day = try day(2026, month, 10)
    let found = try fixture.app.snapshot().transactions.first {
      $0.currentRevision.draft.occurredAt.localDay == day
    }
    return try #require(found)
  }
  func delete(_ month: Int, at time: UTCInstant) throws {
    let entry = try payment(month)
    _ = try fixture.app.tombstoneTransaction(
      transactionID: entry.id, expectedCurrentRevisionID: entry.currentRevision.id, createdAt: time)
  }
  #expect(throws: LedgerApplication.Error.self, "an active plan has nothing to restore") {
    try fixture.app.restoreInstallmentPlan(id: plan.id, createdAt: noon(3, 11), timeZone: utc)
  }

  // June is deleted by hand, then the plan is cancelled after April's payment, and later that
  // April payment is deleted too. Only May was closed by cancelling.
  try delete(6, at: noon(3, 12))
  try fixture.app.cancelInstallmentPlan(
    id: plan.id, after: day(2026, 4, 12), createdAt: noon(4, 12))
  try delete(4, at: noon(4, 20))
  #expect(try fixture.spent() == "100")
  let back = LedgerApplication.paymentsToReopen(
    planID: plan.id, in: try fixture.app.snapshot().transactions, timeZone: utc)
  let may = try payment(5)
  #expect(back.map(\.id) == [may.id])

  let restored = try fixture.app.restoreInstallmentPlan(
    id: plan.id, createdAt: noon(7, 1), timeZone: utc)
  #expect(restored == 1)
  let snapshot = try fixture.app.snapshot()
  #expect(snapshot.installmentPlans == [plan])
  #expect(try fixture.spent() == "200")
}

/// Cancelled on the evening of 9 April in New York, when it was already 10 April in India: April's
/// payment comes back in either place.
@Test func aPlanRestoredInAnotherTimeZoneLosesNoPayment() throws {
  let fixture = try Fixture()
  let plan = try makePlan(fixture)
  let newYork = try #require(TimeZone(identifier: "America/New_York"))
  let india = try #require(TimeZone(identifier: "Asia/Kolkata"))
  let evening = DateComponents(
    calendar: Calendar(identifier: .gregorian), timeZone: newYork, year: 2026, month: 4, day: 9,
    hour: 20
  ).date
  let cancelled = at(Int64(try #require(evening).timeIntervalSince1970 * 1_000))
  let closed = try fixture.app.cancelInstallmentPlan(
    id: plan.id, after: day(2026, 4, 9), createdAt: cancelled)
  #expect(closed == 3)
  let transactions = try fixture.app.snapshot().transactions
  for zone in [newYork, india] {
    let back = LedgerApplication.paymentsToReopen(
      planID: plan.id, in: transactions, timeZone: zone)
    #expect(back.count == 3, "\(zone.identifier)")
  }
  let restored = try fixture.app.restoreInstallmentPlan(
    id: plan.id, createdAt: cancelled, timeZone: india)
  #expect(restored == 3)
  #expect(try fixture.spent() == "400")
}

/// #265: an account and the balance it starts with are saved together, or not at all.
@Test func anOpeningBalanceThatCannotBeSavedLeavesNoAccount() throws {
  let fixture = try Fixture()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: fixture.origin, localKey: hex(900)), name: "Savings",
    currencyUnit: "INR", origin: fixture.origin)
  func opening(of accountID: String) throws -> LedgerTransactionDraft {
    try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: accountID, direction: .increase,
          amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("250")))
      ], categoryID: nil, kind: .adjustment, occurredAt: fixture.when, origin: fixture.origin)
  }
  let unknown = try StableLedgerID.account(origin: fixture.origin, localKey: hex(901))
  #expect(throws: (any Error).self) {
    try fixture.app.createAccount(
      account, openingKey: hex(902), opening: opening(of: unknown), createdAt: at(1))
  }
  #expect(try !fixture.app.snapshot().accounts.contains { $0.id == account.id })

  for _ in 0..<2 {  // The same request again changes nothing.
    try fixture.app.createAccount(
      account, openingKey: hex(902), opening: opening(of: account.id), createdAt: at(1))
    let snapshot = try fixture.app.snapshot()
    #expect(snapshot.accounts.contains(account))
    #expect(snapshot.transactions.count == 1)
  }
}
