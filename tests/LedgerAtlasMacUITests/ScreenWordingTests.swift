import Foundation
import Testing

@testable import LedgerAtlasMacUI
@testable import LedgerCore

// What the screens say and draw, checked without a window. Synthetic values only.

private let india = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))

private func day(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
  try SourceLocalDate(year: year, month: month, day: day)
}

private func rupees(_ literal: String) throws -> CurrencyAmount {
  try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal))
}

// MARK: - Calendar

@Test func aMonthGridPutsEveryDayUnderItsWeekday() throws {
  // 1 November 2026 is a Sunday.
  let sundayFirst = try #require(
    LedgerMonthGrid(LedgerBrowseMonth(year: 2026, month: 11), firstWeekday: 1))
  #expect(sundayFirst.weekdays == [1, 2, 3, 4, 5, 6, 7])
  #expect(sundayFirst.cells.count == 35)
  #expect(sundayFirst.cells[0].day == (try day(2026, 11, 1)))
  #expect(sundayFirst.cells[29].day == (try day(2026, 11, 30)))
  #expect(sundayFirst.cells[30].day == nil)

  // With Monday first the same Sunday is the last square of its week, and the month needs six.
  let mondayFirst = try #require(
    LedgerMonthGrid(LedgerBrowseMonth(year: 2026, month: 11), firstWeekday: 2))
  #expect(mondayFirst.weekdays == [2, 3, 4, 5, 6, 7, 1])
  #expect(mondayFirst.cells.count == 42)
  #expect(mondayFirst.cells[5].day == nil)
  #expect(mondayFirst.cells[6].day == (try day(2026, 11, 1)))
}

@Test func aMonthGridHandlesTheShortestAndLeapFebruary() throws {
  // February 2026 starts on a Sunday and has 28 days: exactly four weeks.
  let short = try #require(LedgerMonthGrid(.init(year: 2026, month: 2), firstWeekday: 1))
  #expect(short.cells.count == 28)
  #expect(short.cells.allSatisfy { $0.day != nil })
  let leap = try #require(LedgerMonthGrid(.init(year: 2028, month: 2), firstWeekday: 1))
  #expect(leap.cells.compactMap(\.day).count == 29)
  #expect(LedgerMonthGrid(.init(year: 2026, month: 13), firstWeekday: 1) == nil)
}

@Test func theCalendarStepsOverYearEnds() {
  let december = LedgerBrowseMonth(year: 2026, month: 12)
  #expect(LedgerMonthGrid.month(december, movedBy: 1) == LedgerBrowseMonth(year: 2027, month: 1))
  #expect(LedgerMonthGrid.month(december, movedBy: -12) == LedgerBrowseMonth(year: 2025, month: 12))
}

@Test func theCalendarOpensOnTheLatestMonthWithEntriesNotOnAFutureOne() throws {
  let today = try day(2026, 11, 20)
  // Installments booked ahead must not pull it to next year.
  #expect(
    LedgerMonthGrid.openingMonth(
      newestFirst: [try day(2027, 5, 1), try day(2026, 9, 3)], today: today)
      == LedgerBrowseMonth(year: 2026, month: 9))
  // Something later this month still opens this month.
  #expect(
    LedgerMonthGrid.openingMonth(
      newestFirst: [try day(2026, 11, 28), try day(2026, 9, 3)], today: today)
      == LedgerBrowseMonth(year: 2026, month: 11))
  // Nothing but future entries: the newest of them. Nothing at all: today.
  #expect(
    LedgerMonthGrid.openingMonth(newestFirst: [try day(2027, 5, 1)], today: today)
      == LedgerBrowseMonth(year: 2027, month: 5))
  #expect(
    LedgerMonthGrid.openingMonth(newestFirst: [SourceLocalDate](), today: today)
      == LedgerBrowseMonth(year: 2026, month: 11))
}

@Test func theCalendarFindsTheDaysThatWentByWithoutAnEntry() throws {
  let november = LedgerBrowseMonth(year: 2026, month: 11)
  let entries = [
    try day(2026, 11, 3), try day(2026, 11, 5), try day(2026, 11, 5), try day(2026, 11, 9),
  ]
  func empty(_ dates: [SourceLocalDate], _ today: SourceLocalDate) -> [Int] {
    LedgerMonthGrid.emptyDays(in: november, entriesOn: dates, today: today).map(\.day)
  }
  // Not the days before the first entry, and not today or later.
  #expect(empty(entries, try day(2026, 11, 8)) == [4, 6, 7])
  // With an earlier entry the month counts from its first day, and a past month to its last.
  #expect(
    empty(entries + [try day(2026, 10, 1)], try day(2027, 1, 1)).count == 30 - 3)
  #expect(empty([], try day(2026, 11, 8)).isEmpty)
  #expect(empty(entries, try day(2026, 10, 31)).isEmpty)
  #expect(LedgerMonthGrid.emptyDaysText(0) == nil)
  #expect(LedgerMonthGrid.emptyDaysText(1) == "1 day without an entry. Press it to add what's missing.")
  #expect(LedgerMonthGrid.emptyDaysText(3)?.hasPrefix("3 days") == true)
}

@Test func weekdayHeadingsFollowTheDisplayLanguage() {
  #expect((1...7).map(india.shortWeekday) == ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"])
  #expect(india.shortWeekday(0) == "" && india.shortWeekday(8) == "")
}

// MARK: - Overview

@Test func aFigureFromAnOlderMonthIsNotCalledThisMonths() throws {
  let october = try LedgerStatisticsPeriod(start: day(2026, 10, 1), end: day(2026, 11, 1))
  let phrase = { (today: SourceLocalDate) in
    OverviewWording.phrase(for: october, today: today, formatter: india)
  }
  #expect(phrase(try day(2026, 10, 31)) == "this month")
  #expect(phrase(try day(2026, 11, 1)) == "in October")
  #expect(phrase(try day(2027, 1, 5)) == "in October 2026")
}

@Test func theNetWorthChartStartsWhenTheLedgerDoes() throws {
  let closes = { (values: [String]) in
    try values.enumerated().map {
      OverviewModel.NetWorthPoint(
        month: try day(2026, $0.offset + 1, 1), value: try ExactDecimal($0.element))
    }
  }
  let drawn = { (values: [String]) in
    OverviewWording.drawn(try closes(values)).map(\.value.description)
  }
  #expect(try drawn(["0", "0", "500", "0", "900"]) == ["500", "0", "900"])
  #expect(try drawn(["100", "200"]) == ["100", "200"])
  // A line needs two points, and a ledger in debt has started too.
  #expect(try drawn(["0", "0", "700"]) == ["0", "700"])
  #expect(try drawn(["0", "-20", "10"]) == ["-20", "10"])
  #expect(try drawn(["0", "0", "0"]).count == 2)
  #expect(try drawn([]).isEmpty)
}

@Test func onlyRangesThatShowSomethingDifferentAreOffered() {
  #expect(OverviewWording.ranges([3, 6, 12], months: 2) == [3])
  #expect(OverviewWording.ranges([3, 6, 12], months: 5) == [3, 6])
  #expect(OverviewWording.ranges([3, 6, 12], months: 12) == [3, 6, 12])
  #expect(OverviewWording.ranges([3, 6, 12], months: 40) == [3, 6, 12])
}

// MARK: - Sidebar balances

@Test func aBalanceWithoutPaiseIsNeverShownAsZero() throws {
  func whole(_ literal: String) throws -> (sign: MoneyParts.Sign, whole: String, fraction: String) {
    let parts = india.parts(try rupees(literal)).withoutFraction
    return (parts.sign, parts.whole, parts.fraction)
  }
  #expect(try whole("123456.78") == (.none, india.parts(try rupees("123456")).whole, ""))
  // Under one rupee the paise are all there is, so they stay.
  #expect(try whole("0.45") == (.none, "0", ".45"))
  #expect(try whole("-0.45") == (.minus, "0", ".45"))
  #expect(try whole("0") == (.none, "0", ""))
}

// MARK: - Insights

@Test func categoriesReadLargestFirstWithTheirSubcategoriesUnderThem() throws {
  let row = { (id: String, parent: String?, total: String) in
    LedgerCategoryStatistic(
      id: id, name: id, parentID: parent, depth: parent == nil ? 0 : 1,
      ownAmount: try ExactDecimal(total), totalAmount: try ExactDecimal(total), ownCount: 1,
      totalCount: 1)
  }
  let rows = [
    try row("Food", nil, "300"), try row("Cafes", "Food", "100"), try row("Groceries", "Food", "200"),
    try row("Rent", nil, "9000"), try row("Orphan", "not shown", "500"),
  ]
  #expect(
    InsightsReport.byAmount(rows).map(\.id) == ["Rent", "Orphan", "Food", "Groceries", "Cafes"])
}

@Test func theMakeupSentenceOnlyExplainsWhatIsThere() {
  let makeup = InsightsReport.makeup(income:expense:transfers:adjustments:)
  #expect(makeup(1, 12, 0, 0) == "From 1 entry of money in and 12 of spending.")
  #expect(
    makeup(2, 3, 1, 0)
      == "From 2 entries of money in and 3 of spending. Not counted: 1 transfer, because it is neither.")
  #expect(
    makeup(0, 0, 2, 1)
      == "Nothing came in or went out. Not counted: 2 transfers and 1 balance adjustment, because they are neither."
  )
}

@Test func overviewSaysWhichAccountsItDoesNotAddUp() {
  #expect(OverviewWording.notCounted([]) == nil)
  #expect(OverviewWording.notCounted(["USD"]) == "Not counting 1 account in USD.")
  #expect(OverviewWording.notCounted(["USD", "USD"]) == "Not counting 2 accounts in USD.")
  #expect(OverviewWording.notCounted(["USD", "EUR"]) == "Not counting 2 accounts in other currencies.")
}
