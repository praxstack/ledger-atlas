import Foundation

/// One month of the ledger: how many entries it has and what came in and went out.
public struct LedgerBrowseMonthSummary: Equatable, Identifiable, Sendable {
  public let month: LedgerBrowseMonth
  /// A split payment is one entry.
  public let count: Int
  public let totals: [LedgerBrowseTotal]

  public var id: LedgerBrowseMonth { month }
}

extension LedgerBrowser {
  /// Every month with matching entries, newest first, each starting on `startDay`. The filter's own month and day are left
  /// out, so the answer is the same whichever month is on show.
  public func months(startDay: Int = 1, filter: LedgerBrowseFilter = .init())
    -> [LedgerBrowseMonthSummary] {
    var filter = filter
    filter.month = nil
    filter.day = nil
    var result: [LedgerBrowseMonthSummary] = []
    var current: LedgerBrowseMonth?
    var count = 0
    var sum = TotalsAccumulator()
    var purchases: Set<String> = []
    func close() {
      if let current { result.append(.init(month: current, count: count, totals: sum.totals)) }
    }
    // Entries are newest first, so each month is one stretch of them.
    for position in counted(mode: .monthly, filter: filter) {
      let entry = entries[position]
      let month = LedgerBrowseMonth(containing: entry.occurredAt.date, startDay: startDay)
      if month != current {
        close()
        current = month
        count = 0
        sum = TotalsAccumulator()
      }
      if entry.splitPurchaseID.map({ purchases.insert($0).inserted }) ?? true { count += 1 }
      sum.add(entry)
    }
    close()
    return result
  }

  /// What the month before `month` came to, for "more than last month": up to the same day a
  /// calendar month earlier when `today` is given, because half a month can't be compared with a
  /// whole one.
  public func totalsOfMonth(
    before month: LedgerBrowseMonth, through today: SourceLocalDate? = nil, filter: LedgerBrowseFilter = .init()
  ) -> [LedgerBrowseTotal] {
    let previous = month.moved(by: -1)
    var filter = filter
    filter.day = nil
    filter.month = previous
    filter.through = today.flatMap { today in
      let earlier = LedgerBrowseMonth(containing: today).moved(by: -1).dates
      let same = earlier.isEmpty ? nil : earlier[min(today.day, earlier.count) - 1]
      // On the first day of a month that starts late, such as 28 February for the 31st, the same
      // day a month earlier is still before that month began.
      return [same, previous.dates.first].compactMap { $0 }.max()
    }
    return totals(mode: .daily, filter: filter)
  }
}
