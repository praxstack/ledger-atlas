import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

private let origin = try! LedgerOrigin(id: String(repeating: "7", count: 64), label: "tests")

private func key(_ seed: String) -> String { String(repeating: seed, count: 64 / seed.count) }

private func entry(
  _ seed: String, _ account: LedgerAccount, _ direction: LedgerEffectDirection, _ literal: String,
  kind: LedgerTransactionKind, category: LedgerCategory? = nil, month: Int, day: Int, note: String? = nil
) throws -> LedgerTransactionSnapshot {
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: month, day: day)),
    in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .minute)
  let draft = try LedgerTransactionDraft(
    effects: [
      try LedgerTransactionEffect(
        accountID: account.id, direction: direction,
        amount: try CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(literal)))
    ], categoryID: category?.id, kind: kind, occurredAt: when, note: note, origin: origin)
  let id = try StableLedgerID.transaction(origin: origin, localKey: key(seed))
  let revision = try LedgerTransactionRevision(
    id: try StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
    predecessorID: nil, draft: draft, createdAt: UTCInstant(epochMilliseconds: 0))
  return try LedgerTransactionSnapshot(id: id, currentRevision: revision)
}

@Test func overviewReconcilesNetWorthSpendingAndRecentEntries() throws {
  let bank = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("a")), name: "Everyday Bank",
    currencyUnit: "INR", origin: origin)
  let food = try LedgerCategory(
    id: StableLedgerID.category(origin: origin, localKey: key("f")), name: "Food", kind: .expense,
    origin: origin)
  let rent = try LedgerCategory(
    id: StableLedgerID.category(origin: origin, localKey: key("e")), name: "Rent", kind: .expense,
    origin: origin)
  let transactions = [
    try entry("1", bank, .increase, "100000", kind: .income, month: 10, day: 1, note: "Salary"),
    try entry("2", bank, .decrease, "30000", kind: .expense, category: rent, month: 11, day: 2),
    try entry("3", bank, .decrease, "10000", kind: .expense, category: food, month: 11, day: 5),
    try entry("4", bank, .increase, "100000", kind: .income, month: 11, day: 1, note: "Salary"),
  ]
  let snapshot = LedgerStore.LedgerReadSnapshot(
    accounts: [bank], transactions: transactions,
    revisionHistory: transactions.map(\.currentRevision), undisplayedImportedEventCount: 0,
    categories: [food, rent])
  let model = try OverviewModel(
    snapshot: snapshot, today: SourceLocalDate(year: 2026, month: 11, day: 20),
    rule: LedgerPeriodRule())

  #expect(model.unitCode == "INR")
  #expect(model.netWorth.amount == (try ExactDecimal("160000")))
  #expect(model.monthChange?.amount == (try ExactDecimal("60000")))
  #expect(model.history.count == 12)
  #expect(model.history.last?.value == model.netWorth.amount)
  #expect(model.history.dropLast().last?.value == (try ExactDecimal("100000")))
  #expect(model.spending.map(\.name) == ["Rent", "Food"])
  #expect(abs((model.spending.first?.share ?? 0) - 0.75) < 0.0001)
  #expect(model.recent.first?.title == "Food")
  #expect(model.recent.first?.sign == .always)
  #expect(model.recent.first?.amount.amount.isNegative == true)
  #expect(model.recent.contains { $0.title == "Salary" && $0.isIncome })
  #expect(!model.hasLaterEntries)

  // An entry dated next month isn't money moved yet: the headline leaves it out and says so
  // (#264).
  let later = transactions + [
    try entry("5", bank, .decrease, "5000", kind: .expense, category: food, month: 12, day: 3)
  ]
  let ahead = try OverviewModel(
    snapshot: LedgerStore.LedgerReadSnapshot(
      accounts: [bank], transactions: later, revisionHistory: later.map(\.currentRevision),
      undisplayedImportedEventCount: 0, categories: [food, rent]),
    today: SourceLocalDate(year: 2026, month: 11, day: 20), rule: LedgerPeriodRule())
  #expect(ahead.hasLaterEntries)
  #expect(ahead.netWorth.amount == (try ExactDecimal("160000")))
  #expect(ahead.history.last?.value == (try ExactDecimal("160000")))
}

@Test func overviewKeepsTheLatestEntriesNewestFirst() throws {
  let bank = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("a")), name: "Bank",
    currencyUnit: "INR", origin: origin)
  let days = [14, 3, 27, 9, 21, 1, 18, 30, 6, 12, 25]
  let transactions = try days.enumerated().map { index, day in
    try entry(String(index, radix: 16), bank, .decrease, "1", kind: .expense, month: 11, day: day)
  }
  let monthEnd = try SourceLocalDate(year: 2026, month: 11, day: 30)
  let latest = OverviewModel.latest(4, of: transactions, through: monthEnd)
  #expect(latest.map { $0.currentRevision.draft.occurredAt.localDateTime.date.day } == [30, 27, 25, 21])
  #expect(OverviewModel.latest(20, of: transactions, through: monthEnd).count == days.count)
  // #284: a payment dated later never takes the place of what has happened.
  let today = try SourceLocalDate(year: 2026, month: 11, day: 21)
  let sofar = OverviewModel.latest(3, of: transactions, through: today)
  #expect(sofar.map { $0.currentRevision.draft.occurredAt.localDateTime.date.day } == [21, 18, 14])
}

/// A draft keeps its effects sorted by account ID. Whichever account sorts first, a transfer
/// between currencies reads from the account the money left and shows what left it.
@Test func aRecentTransferShowsWhatLeftWhicheverAccountSortsFirst() throws {
  let rupees = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("a")), name: "Everyday Bank",
    currencyUnit: "INR", origin: origin)
  let dollars = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("b")), name: "Travel Wallet",
    currencyUnit: "USD", origin: origin)
  let names = [rupees.id: rupees.name, dollars.id: dollars.name]
  let inr = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("41625"))
  let usd = try CurrencyAmount(unitCode: "USD", amount: ExactDecimal("500"))
  let moves = [
    (from: (rupees, inr), to: (dollars, usd)), (from: (dollars, usd), to: (rupees, inr)),
  ]
  let template = try entry("7", rupees, .decrease, "1", kind: .expense, month: 11, day: 5)
  for move in moves {
    let draft = try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: move.from.0.id, direction: .decrease, amount: move.from.1),
        LedgerTransactionEffect(accountID: move.to.0.id, direction: .increase, amount: move.to.1),
      ], categoryID: nil, kind: .transfer,
      occurredAt: template.currentRevision.draft.occurredAt, origin: origin)
    let transfer = try LedgerTransactionSnapshot(
      id: template.id,
      currentRevision: LedgerTransactionRevision(
        id: template.currentRevision.id, transactionID: template.id, revision: 1,
        predecessorID: nil, draft: draft, createdAt: template.currentRevision.createdAt))
    let line = try #require(
      OverviewModel.recentLine(transfer, categories: [:], accounts: names))
    #expect(line.detail == "\(move.from.0.name) → \(move.to.0.name)")
    #expect(line.amount == move.from.1)
  }
}

/// #295: with rates on, one line adds the other currencies; without, nothing changes.
@Test func overviewEstimatesEveryCurrencyTogetherOnlyWithRates() throws {
  func account(_ seed: String, _ unit: String) throws -> LedgerAccount {
    try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key(seed)), name: unit,
      currencyUnit: unit, origin: origin)
  }
  /// The first account also gets a second entry of 0.50, so its currency is the screen's.
  func model(_ accounts: [LedgerAccount], _ amounts: [String]) throws -> OverviewModel {
    let all = Array(zip(accounts, amounts)) + [(accounts[0], "0.50")]
    let pay = try all.enumerated().map { index, pair in
      try entry(
        "\(index + 1)", pair.0, .increase, pair.1, kind: .income, month: 11, day: 1)
    }
    return try OverviewModel(
      snapshot: LedgerStore.LedgerReadSnapshot(
        accounts: accounts, transactions: pay, revisionHistory: pay.map(\.currentRevision),
        undisplayedImportedEventCount: 0, categories: []),
      today: SourceLocalDate(year: 2026, month: 11, day: 20), rule: LedgerPeriodRule())
  }
  let rates = LedgerExchangeRates(
    day: try SourceLocalDate(year: 2026, month: 11, day: 19),
    perEuro: ["INR": try ExactDecimal("100"), "USD": try ExactDecimal("1.25")])
  let formatter = LedgerDisplayFormatter(settings: LedgerProductSettings(localeIdentifier: "en_IN"))
  let rupees = try account("a", "INR")
  let dollars = try account("b", "USD")
  let two = try model([rupees, dollars], ["2000", "10"])
  #expect(two.unitCode == "INR")
  #expect(two.netByUnit["USD"] == (try ExactDecimal("10")))
  #expect(OverviewWording.withOtherCurrencies(two, rates: nil, formatter: formatter) == nil)
  // 10 dollars are 800 rupees. An estimate shows no paise.
  let line = try #require(
    OverviewWording.withOtherCurrencies(two, rates: rates, formatter: formatter))
  #expect(line.hasPrefix("About ") && line.contains("2,800 with") && line.contains("Central Bank"))
  let hiding = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"), hidesAmounts: true)
  let hidden = try #require(
    OverviewWording.withOtherCurrencies(two, rates: rates, formatter: hiding))
  #expect(!hidden.contains("800") && hidden.contains(LedgerDisplayFormatter.hiddenAmountMask))
  let one = try model([rupees], ["2000"])
  #expect(OverviewWording.withOtherCurrencies(one, rates: rates, formatter: formatter) == nil)
  let dirhams = try account("c", "AED")
  let unknown = try model([rupees, dirhams], ["2000", "5"])
  #expect(
    OverviewWording.withOtherCurrencies(unknown, rates: rates, formatter: formatter)
      == "No exchange rate for AED, so there is no total with other currencies.")
  // An empty account needs no rate, so it doesn't stand in the way of the others.
  let empty = try model([rupees, dollars, dirhams], ["2000", "10"])
  #expect(OverviewWording.withOtherCurrencies(empty, rates: rates, formatter: formatter) == line)
  let emptied = try model([rupees, dollars, dirhams], ["2000", "10", "0.00000000000582"])
  #expect(OverviewWording.withOtherCurrencies(emptied, rates: rates, formatter: formatter) == line)
  let nothing = try model([rupees, dollars], ["2000"])
  #expect(OverviewWording.withOtherCurrencies(nothing, rates: rates, formatter: formatter) == nil)
}
