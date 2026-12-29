import Foundation
@testable import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

// What a Transactions row and the month's header say. Synthetic figures only.

private let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
private let cash = String(repeating: "a", count: 64)
private let bank = String(repeating: "b", count: 64)
private let food = String(repeating: "c", count: 64)
private let trip = String(repeating: "e", count: 64)
private let shown = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
private let hidden = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"), hidesAmounts: true)

private func words(
  _ draft: LedgerTransactionDraft, tags: [String] = [], formatter: LedgerDisplayFormatter = shown
) throws -> TransactionPresentation {
  let id = try StableLedgerID.transaction(origin: origin, localKey: String(repeating: "2", count: 64))
  let revision = try LedgerTransactionRevision(
    id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
    predecessorID: nil, draft: draft, lifecycle: .active,
    createdAt: UTCInstant(epochMilliseconds: 0))
  let browser = LedgerBrowser(
    transactions: [try LedgerTransactionSnapshot(id: id, currentRevision: revision)],
    revisionTags: [revision.id: try LedgerTagLinks(tags)])
  return TransactionPresentation(
    try #require(browser.entries.first), accountNames: [cash: "Cash", bank: "Bank"],
    categoryNames: [food: "Food"], tagNames: [trip: "Trip"], formatter: formatter)
}

private func when() throws -> SourceTemporal {
  try SourceTemporal(
    resolving: SourceLocalDateTime(
      date: SourceLocalDate(year: 2026, month: 3, day: 4), hour: 9, minute: 5),
    in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute)
}

private func amount(_ text: String) throws -> CurrencyAmount {
  try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(text))
}

private func expense(note: String?, category: String? = food) throws -> LedgerTransactionDraft {
  try LedgerTransactionDraft(
    effects: [.init(accountID: cash, direction: .decrease, amount: amount("40"))],
    categoryID: category, kind: .expense, occurredAt: when(), note: note, origin: origin)
}

@Test func aRowIsNamedAfterWhoWasPaid() throws {
  let tea = try words(expense(note: "Tea House <Dining, Friends>\nwith samosas"), tags: [trip])
  #expect(tea.name == "Tea House")
  #expect(tea.filing == "Food")
  #expect(tea.labels == ["Dining", "Friends"])
  #expect(tea.tags == ["#Trip"])
  // The note keeps every word it had.
  #expect(tea.furtherNote == "Tea House <Dining, Friends>\nwith samosas")
  #expect(
    tea.spoken(amount: "−₹40.00", conversion: nil)
      == "Tea House, Food, Expense · Cash · 09:05, −₹40.00, "
      + "Tea House <Dining, Friends>\nwith samosas, tags #Trip")
}

@Test func aRowWithoutANoteIsNamedAfterItsCategoryOnce() throws {
  let plain = try words(expense(note: nil))
  #expect(plain.name == "Food")
  #expect(plain.filing == nil)
  #expect(plain.spoken(amount: "−₹40.00", conversion: nil) == "Food, Expense · Cash · 09:05, −₹40.00")
  let unfiled = try words(expense(note: "Tea House", category: nil))
  #expect(unfiled.filing == "No category")
  #expect(unfiled.furtherNote == nil)
  #expect(try words(expense(note: nil, category: nil)).name == "Expense")
}

/// People write amounts in their notes, and the name of a row comes from there.
@Test func hiddenAmountsAreHiddenInNamesToo() throws {
  let taxi = try words(expense(note: "Taxi ₹450\nPaid 450 in cash"), formatter: hidden)
  #expect(taxi.name.hasPrefix("Taxi ₹"))
  let spoken = taxi.spoken(amount: LedgerDisplayFormatter.hiddenAmountLabel, conversion: nil)
  #expect(!taxi.name.contains("450") && !spoken.contains("450"), "\(spoken)")
  #expect(taxi.furtherNote != nil)
  #expect(try words(expense(note: "Taxi ₹450")).name == "Taxi ₹450")
}

@Test func aTransferSaysThatNothingWasSpent() throws {
  let transfer = try words(
    LedgerTransactionDraft(
      effects: [
        .init(accountID: bank, direction: .decrease, amount: amount("500")),
        .init(accountID: cash, direction: .increase, amount: amount("500")),
      ], categoryID: nil, kind: .transfer, occurredAt: when(), origin: origin))
  #expect(transfer.name == "Transfer")
  #expect(transfer.filing == "Moved, not spent")
  #expect(transfer.account == "Bank → Cash")
}

@Test func theHeaderComparesWithTheMonthBefore() throws {
  func text(_ now: String, _ before: String, same: Bool = false, _ formatter: LedgerDisplayFormatter = shown)
    throws -> String?
  {
    TransactionPresentation.comparison(
      spending: try ExactDecimal(now), before: try ExactDecimal(before), unitCode: "INR",
      month: "November", upToSameDay: same, formatter: formatter)
  }
  let difference = shown.parts(try amount("150"), sign: .never).text
  #expect(try text("100", "250") == "\(difference) less than in November")
  #expect(try text("250", "100", same: true) == "\(difference) more than by this day in November")
  #expect(try text("100", "100.00") == "The same as in November")
  // Nothing to compare with, or a direction that a hidden figure must not give away.
  #expect(try text("100", "0") == nil)
  #expect(try text("100", "250", hidden) == nil)
}

@Test func barsMeasureEachDayAgainstTheCostliest() throws {
  func day(_ number: Int, _ unit: String, _ spent: String) throws -> LedgerBrowseDay {
    LedgerBrowseDay(
      date: try SourceLocalDate(year: 2026, month: 2, day: number), count: 1,
      totals: [.init(unitCode: unit, income: nil, expense: try ExactDecimal(spent))])
  }
  let february = LedgerBrowseMonth(year: 2026, month: 2)
  // A refund bigger than the day's spending has no bar.
  let days = [
    try day(1, "INR", "50"), try day(2, "INR", "200"), try day(3, "USD", "900"),
    try day(28, "INR", "-20"),
  ]
  let shares = TransactionPresentation.dailyShares(february, days: days, unitCode: "INR")
  #expect(shares.count == 28)
  #expect(shares[0] == 0.25 && shares[1] == 1 && shares[2] == 0 && shares[27] == 0)
  #expect(
    TransactionPresentation.dailyShares(february, days: [], unitCode: nil).allSatisfy { $0 == 0 })
  #expect(
    TransactionPresentation.leadingUnit(
      days: days, months: [],
      totals: [
        .init(unitCode: "EUR", income: nil, expense: nil),
        .init(unitCode: "INR", income: nil, expense: nil),
      ]) == "INR")
}

@Test func recentDaysAreNamedByWord() throws {
  let today = try SourceLocalDate(year: 2026, month: 3, day: 1)
  func title(_ year: Int, _ month: Int, _ day: Int) throws -> String {
    shown.dayTitle(try SourceLocalDate(year: year, month: month, day: day), today: today)
  }
  #expect(try title(2026, 3, 1).hasPrefix("Today, "))
  #expect(try title(2026, 2, 28).hasPrefix("Yesterday, "))
  let older = try title(2026, 2, 3)
  #expect(older.contains("3") && older.contains("February") && !older.contains("2026"))
  #expect(try title(2025, 12, 31).contains("2025"))
}

@Test func aSplitBarStaysInsideItsWidth() {
  let uneven = [1_000.0] + Array(repeating: 0.01, count: 63)
  let widths = TransactionPresentation.barWidths(uneven, in: 280, gap: 2)
  #expect(widths.count == 64 && widths.allSatisfy { $0 >= 2 } && widths[0] > widths[1])
  let filled: Double = widths.reduce(0, +) + 126
  #expect(abs(filled - 280) < 0.001)
  #expect(TransactionPresentation.barWidths([3, 1], in: 106, gap: 2) == [77, 27])
  // Before the first layout there is no room at all, and a payment can be for nothing.
  #expect(TransactionPresentation.barWidths(uneven, in: 0, gap: 2).allSatisfy { $0 == 0 })
  #expect(TransactionPresentation.barWidths([0, 0], in: 102, gap: 2) == [50, 50])
}

/// Transactions shows a month for the same days, and under the same name, as Insights (#330).
@Test func aMonthCoversTheSameDaysAsInInsights() throws {
  for startDay in [1, 15, 31] {
    let rule = LedgerPeriodRule(monthStartDay: startDay)
    var day = try SourceLocalDate(year: 2027, month: 1, day: 1)
    // Through February of a leap year.
    while day.year < 2028 || day.month < 4 {
      let month = LedgerBrowseMonth(containing: day, startDay: startDay)
      let period = rule.monthPeriod(containing: day)
      #expect(month.dates.first == period.start)
      #expect(try month.dates.last == LedgerSchedule.addingDays(-1, to: period.end))
      #expect(month.contains(day))
      let insights = try InsightsReport.period(.month, containing: day, rule: rule)
      #expect(
        shown.monthTitle(month) == InsightsReport.title(of: insights, kind: .month, shown),
        "\(day) with months from day \(startDay)")
      day = try LedgerSchedule.addingDays(1, to: day)
    }
  }
}

@Test func aMonthFromThe15thHasItsBarsSquaresAndNames() throws {
  func date(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
    try SourceLocalDate(year: year, month: month, day: day)
  }
  let month = LedgerBrowseMonth(year: 2026, month: 11, startDay: 15)
  let days = [
    LedgerBrowseDay(
      date: try date(2026, 11, 15), count: 1,
      totals: [.init(unitCode: "INR", income: nil, expense: try ExactDecimal("50"))]),
    LedgerBrowseDay(
      date: try date(2026, 12, 14), count: 1,
      totals: [.init(unitCode: "INR", income: nil, expense: try ExactDecimal("200"))]),
  ]
  let shares = TransactionPresentation.dailyShares(month, days: days, unitCode: "INR")
  #expect(shares.count == 30 && shares.first == 0.25 && shares.last == 1)
  #expect(
    TransactionPeriodHeader.day(at: 165, slot: 10, in: month.dates) == (try date(2026, 12, 1)))
  #expect(TransactionPeriodHeader.day(at: 300, slot: 10, in: month.dates) == nil)

  // 15 November 2026 is a Sunday.
  let grid = try #require(LedgerMonthGrid(month, firstWeekday: 1))
  #expect(grid.cells.count == 35)
  #expect(grid.cells.first?.day == (try date(2026, 11, 15)))
  #expect(grid.cells.compactMap(\.day) == month.dates)
  #expect(
    LedgerMonthGrid.emptyDays(
      in: month, entriesOn: [try date(2026, 11, 28), try date(2026, 11, 30)],
      today: try date(2026, 12, 3)) == [
        try date(2026, 11, 29), try date(2026, 12, 1), try date(2026, 12, 2),
      ])
  #expect(
    LedgerMonthGrid.openingMonth(
      newestFirst: [try date(2026, 12, 10)], today: try date(2026, 12, 12), startDay: 15) == month)

  #expect(LedgerViewCSV.periodName(month) == "2026-11-15-to-2026-12-14")
  #expect(LedgerViewCSV.periodName(.init(year: 2026, month: 11)) == "2026-11")
  let text = TransactionPresentation.comparison(
    spending: try ExactDecimal("50"), before: try ExactDecimal("200"), unitCode: "INR",
    month: nil, upToSameDay: true, formatter: shown)
  #expect(text?.hasSuffix("less than by this day in the month before") == true)
}

@Test func anotherStartDayKeepsTheMonthLookedAt() throws {
  func date(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
    try SourceLocalDate(year: year, month: month, day: day)
  }
  let today = try date(2026, 12, 3)
  let march = LedgerBrowseMonth(year: 2026, month: 3)
  #expect(
    LedgerMonthGrid.month(march, startingOn: 5, picked: nil, today: today)
      == .init(year: 2026, month: 3, startDay: 5))
  // One day at a time, as the stepper in Settings goes.
  var stepped = march
  for day in 2...31 {
    stepped = LedgerMonthGrid.month(stepped, startingOn: day, picked: nil, today: today)
  }
  #expect(stepped == .init(year: 2026, month: 3, startDay: 31))

  // Today and a picked day stay on show.
  let december = LedgerBrowseMonth(year: 2026, month: 12)
  #expect(
    LedgerMonthGrid.month(december, startingOn: 15, picked: nil, today: today)
      == .init(year: 2026, month: 11, startDay: 15))
  #expect(
    LedgerMonthGrid.month(march, startingOn: 15, picked: try date(2026, 3, 2), today: today)
      == .init(year: 2026, month: 2, startDay: 15))
}
