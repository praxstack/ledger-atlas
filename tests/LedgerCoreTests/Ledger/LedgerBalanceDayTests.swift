import LedgerCore
import Testing

/// Which entries and accounts today's money counts: entries dated later (#264), accounts below
/// zero (#268) and accounts since closed (#267).
@Suite("Today's money counts what has happened, on the right side")
struct LedgerBalanceDayTests {
  let origin: LedgerOrigin

  init() throws {
    origin = try LedgerOrigin(id: String(repeating: "3", count: 64), label: "local")
  }

  private func account(
    _ key: Character, unit: String = "INR", lifecycle: LedgerLifecycleState = .active,
    hidden: Bool = false, variant: LedgerAccountVariant = .standard
  ) throws -> LedgerAccount {
    try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: String(repeating: key, count: 64)),
      name: "Account \(key)", currencyUnit: unit, origin: origin, lifecycle: lifecycle,
      hidden: hidden, variant: variant)
  }

  private func date(_ month: Int, _ day: Int) throws -> SourceLocalDate {
    try SourceLocalDate(year: 2026, month: month, day: day)
  }

  private func entry(
    _ key: Character, _ account: LedgerAccount, _ literal: String,
    _ direction: LedgerEffectDirection = .decrease, on day: SourceLocalDate,
    category: LedgerCategory? = nil
  ) throws -> LedgerTransactionSnapshot {
    let draft = try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: account.id, direction: direction,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(literal)))
      ], categoryID: category?.id, kind: direction == .increase ? .income : .expense,
      occurredAt: SourceTemporal(
        startOf: day, in: SourceTimeZone(fixedOffsetSeconds: 19_800)), origin: origin)
    let id = try StableLedgerID.transaction(
      origin: origin, localKey: String(repeating: key, count: 64))
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil, draft: draft, createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private func food() throws -> LedgerCategory {
    try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: String(repeating: "f", count: 64)),
      name: "Food", kind: .expense, origin: origin)
  }

  private func decimal(_ literal: String) throws -> ExactDecimal { try ExactDecimal(literal) }

  @Test("an entry dated after the day waits, and says what it will change")
  func laterEntriesWait() throws {
    let bank = try account("a")
    let euros = try account("b", unit: "EUR")
    let hidden = try account("c", hidden: true)
    let today = try date(3, 10)
    let transactions = [
      try entry("1", bank, "1000", .increase, on: date(3, 1)),
      try entry("2", bank, "100", on: today),
      try entry("3", bank, "300", on: date(3, 11)),
      try entry("4", hidden, "7", on: date(4, 1)),
    ]
    let accounts = [bank, euros, hidden]
    let sheet = try LedgerAccountBalanceSheet(
      accounts: accounts, transactions: transactions, through: today)
    #expect(sheet.balances[bank.id]?.amount == (try decimal("900")))
    #expect(sheet.balances[hidden.id]?.amount == (try decimal("0")))
    // Only what will move the totals: not the hidden account, and no euro line.
    #expect(sheet.laterChanges == ["INR": try decimal("-300")])

    // The day it falls due it counts, with nothing left to announce.
    let next = try LedgerAccountBalanceSheet(
      accounts: accounts, transactions: transactions, through: date(4, 1))
    #expect(next.balances[bank.id]?.amount == (try decimal("600")))
    #expect(next.laterChanges.isEmpty)

    // Without a day every entry counts, as the imported-backup comparison needs.
    let everything = try LedgerAccountBalanceSheet(accounts: accounts, transactions: transactions)
    #expect(everything.balances[bank.id]?.amount == (try decimal("600")))
    #expect(everything.laterChanges.isEmpty)
  }

  @Test("an account below zero is money owed whatever its type")
  func overdrawnAccountsAreLiabilities() throws {
    let bank = try account("a")
    let card = try account("b")
    let loan = try account("c", variant: .loan)
    let transactions = [
      try entry("1", bank, "1000", .increase, on: date(3, 1)),
      try entry("2", card, "250", on: date(3, 2)),
      try entry("3", loan, "400", on: date(3, 2)),
    ]
    let sheet = try LedgerAccountBalanceSheet(
      accounts: [bank, card, loan], transactions: transactions)
    let summary = try #require(sheet.summaries.first)
    #expect(summary.assets == (try decimal("1000")))
    #expect(summary.liabilities == (try decimal("-650")))
    #expect(summary.net == (try decimal("350")))
  }

  @Test("closing an account keeps the months it was used in")
  func closedAccountsKeepTheirPast() throws {
    let food = try food()
    let old = try account("a", lifecycle: .tombstoned)
    let bank = try account("b")
    let transactions = [
      try entry("1", old, "500", .increase, on: date(2, 1)),
      try entry("2", old, "120", on: date(2, 5), category: food),
      // Emptied before it was closed.
      try entry("3", old, "380", on: date(3, 1)),
      try entry("4", bank, "380", .increase, on: date(3, 1)),
    ]
    let february = try LedgerStatisticsPeriod(start: date(2, 1), end: date(3, 1))
    let statistics = try LedgerPeriodStatistics(
      accounts: [old, bank], categories: [food], transactions: transactions, unitCode: "INR",
      period: february)
    #expect(statistics.income == (try decimal("500")))
    #expect(statistics.expense == (try decimal("120")))
    // What it held at the end of February was real money then.
    #expect(statistics.closingBalance?.net == (try decimal("380")))

    let closes = try LedgerNetWorthHistory.closing(
      accounts: [old, bank], transactions: transactions, unitCode: "INR",
      before: [date(3, 1), date(4, 1)])
    #expect(closes == [try decimal("380"), try decimal("380")])
    let today = try LedgerAccountBalanceSheet(accounts: [old, bank], transactions: transactions)
    #expect(today.summaries.first?.net == closes.last)
  }

  @Test("an account closed with money in it leaves the whole chart, so its end matches today")
  func closedWithMoneyLeavesNetWorth() throws {
    let old = try account("a", lifecycle: .tombstoned)
    let bank = try account("b")
    let transactions = [
      try entry("1", old, "500", .increase, on: date(2, 1)),
      try entry("2", bank, "10", .increase, on: date(2, 1)),
    ]
    let closes = try LedgerNetWorthHistory.closing(
      accounts: [old, bank], transactions: transactions, unitCode: "INR", before: [date(3, 1)])
    #expect(closes == [try decimal("10")])
  }

  /// Net worth at the end of February and of today (10 March), Insights' balance for February,
  /// and the headline, for a bank holding 10 and a closed account with these entries.
  private func figures(_ old: LedgerAccount, _ entries: [LedgerTransactionSnapshot]) throws
    -> (chart: [ExactDecimal], february: ExactDecimal?, headline: ExactDecimal?)
  {
    let bank = try account("b")
    let accounts = [old, bank]
    let transactions = entries + [try entry("9", bank, "10", .increase, on: date(2, 1))]
    let today = try date(3, 10)
    let chart = try LedgerNetWorthHistory.closing(
      accounts: accounts, transactions: transactions, unitCode: "INR",
      before: [date(3, 1), date(3, 11)])
    let february = try LedgerPeriodStatistics(
      accounts: accounts, categories: [], transactions: transactions, unitCode: "INR",
      period: LedgerStatisticsPeriod(start: date(2, 1), end: date(3, 1)), today: today)
    let headline = try LedgerAccountBalanceSheet(
      accounts: accounts, transactions: transactions, through: today)
    return (chart, february.closingBalance?.net, headline.summaries.first?.net)
  }

  @Test("a closed account that a later entry will empty still holds money today, so it stays out")
  func laterEntryDoesNotEmptyAClosedAccount() throws {
    let old = try account("a", lifecycle: .tombstoned)
    let found = try figures(
      old,
      [
        try entry("1", old, "500", .increase, on: date(2, 1)),
        try entry("2", old, "500", on: date(4, 1)),
      ])
    let ten = try decimal("10")
    #expect(found.chart == [ten, ten])
    #expect(found.february == ten)
    #expect(found.headline == ten)
  }

  @Test("a closed account at zero keeps its past with a payment still ahead")
  func laterEntryDoesNotEraseAClosedAccountsPast() throws {
    let old = try account("a", lifecycle: .tombstoned)
    let found = try figures(
      old,
      [
        try entry("1", old, "500", .increase, on: date(2, 1)),
        try entry("2", old, "500", on: date(3, 1)),
        try entry("3", old, "100", on: date(4, 1)),
      ])
    #expect(found.chart == [try decimal("510"), try decimal("10")])
    #expect(found.february == (try decimal("510")))
    #expect(found.headline == (try decimal("10")))
  }

  @Test("spending on a hidden account stays in reports, as it does on the phone")
  func hiddenAccountsStayIn() throws {
    let hidden = try account("a", hidden: true)
    let transactions = [try entry("1", hidden, "120", on: date(2, 5))]
    let statistics = try LedgerPeriodStatistics(
      accounts: [hidden], categories: [], transactions: transactions, unitCode: "INR",
      period: LedgerStatisticsPeriod(start: date(2, 1), end: date(3, 1)))
    #expect(statistics.expense == (try decimal("120")))
  }
}
