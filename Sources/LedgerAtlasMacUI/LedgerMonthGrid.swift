import Foundation
import LedgerCore

/// The squares of one month: every day, under its own weekday. Pure, so the layout is
/// checked without a window.
struct LedgerMonthGrid: Equatable, Sendable {
  /// One square. `day` is nil for the blanks before the first and after the last day.
  struct Cell: Equatable, Identifiable, Sendable {
    let id: Int
    let day: SourceLocalDate?
  }

  /// The column headings in order, 1 = Sunday … 7 = Saturday.
  let weekdays: [Int]
  /// Whole weeks, left to right and top to bottom.
  let cells: [Cell]

  /// Nil when the month is outside the dates a ledger can hold.
  init?(_ month: LedgerBrowseMonth, firstWeekday: Int) {
    let dates = month.dates
    guard let first = dates.first else { return nil }
    let start = min(max(firstWeekday, 1), 7)
    weekdays = (0..<7).map { (start - 1 + $0) % 7 + 1 }
    let blanks = (LedgerPeriodRule.weekday(of: first) - start + 7) % 7
    let weeks = (blanks + dates.count + 6) / 7
    cells = (0..<weeks * 7).map { index in
      let day = index - blanks
      return Cell(id: index, day: dates.indices.contains(day) ? dates[day] : nil)
    }
  }

  /// The month `offset` months away, or nil outside the dates a ledger can hold.
  static func month(_ month: LedgerBrowseMonth, movedBy offset: Int) -> LedgerBrowseMonth? {
    let moved = month.moved(by: offset)
    return moved.dates.isEmpty ? nil : moved
  }

  /// What to show in place of `month` once months start on `startDay`: the month that holds the
  /// picked day, or today when it was on show. Any other month keeps its name's year and month, so
  /// going through the days in Settings never wanders off.
  static func month(
    _ month: LedgerBrowseMonth, startingOn startDay: Int, picked: SourceLocalDate?,
    today: SourceLocalDate?
  ) -> LedgerBrowseMonth {
    if let day = picked ?? today.flatMap({ month.contains($0) ? $0 : nil }) {
      return LedgerBrowseMonth(containing: day, startDay: startDay)
    }
    return LedgerBrowseMonth(year: month.year, month: month.month, startDay: startDay)
  }

  /// The month the calendar opens on: this month when it has entries, otherwise the latest one
  /// that has some (`newestFirst` is in the ledger's order). Entries dated ahead, such as a year
  /// of installments, never pull it into the future while there are earlier ones.
  static func openingMonth(
    newestFirst dates: some Sequence<SourceLocalDate>, today: SourceLocalDate, startDay: Int = 1
  ) -> LedgerBrowseMonth {
    let current = LedgerBrowseMonth(containing: today, startDay: startDay)
    var newest: SourceLocalDate?
    for date in dates {
      if newest == nil { newest = date }
      if date <= today || current.contains(date) {
        return LedgerBrowseMonth(containing: date, startDay: startDay)
      }
    }
    return newest.map { LedgerBrowseMonth(containing: $0, startDay: startDay) } ?? current
  }

  /// The days of `month` that went by without an entry (#174), so a forgotten one can be found.
  /// Nothing is missing before the first entry, and today isn't over yet.
  static func emptyDays(
    in month: LedgerBrowseMonth, entriesOn dates: some Sequence<SourceLocalDate>,
    today: SourceLocalDate
  ) -> [SourceLocalDate] {
    var first: SourceLocalDate?
    var used = Set<SourceLocalDate>()
    for date in dates {
      if first.map({ date < $0 }) ?? true { first = date }
      if month.contains(date) { used.insert(date) }
    }
    guard let first else { return [] }
    return month.dates.filter { !used.contains($0) && first < $0 && $0 < today }
  }

  /// "6 days without an entry", or nil when none is missing.
  static func emptyDaysText(_ count: Int) -> String? {
    count == 0
      ? nil
      : count == 1
        ? "1 day without an entry. Press it to add what's missing."
        : "\(count) days without an entry. Press one to add what's missing."
  }

  /// The currency a square shows when there is room for one: the one used on most days of the
  /// month, the first by code when several tie.
  static func leadingUnit(of days: [LedgerBrowseDay]) -> String? {
    var uses: [String: Int] = [:]
    for day in days { for total in day.totals { uses[total.unitCode, default: 0] += 1 } }
    return uses.min { ($1.value, $0.key) < ($0.value, $1.key) }?.key
  }
}
