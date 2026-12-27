import Foundation
import LedgerCore

/// How the Overview names its month and how much history its chart draws. Pure, so both are
/// checked without a window.
enum OverviewWording {
  /// "this month" while the shown month holds today, otherwise "in October" (or "in October
  /// 2025" for another year). The Overview falls back to the latest month with entries, and a
  /// figure from October must not call itself this month's.
  static func phrase(
    for period: LedgerStatisticsPeriod, today: SourceLocalDate, formatter: LedgerDisplayFormatter
  ) -> String {
    if period.start <= today, today < period.end { return "this month" }
    return period.start.year == today.year
      ? "in \(formatter.monthName(period.start))" : "in \(formatter.monthTitle(period.start))"
  }

  /// "Not counting 1 account in USD." for the accounts in another currency than the figures, nil
  /// when there are none.
  static func notCounted(_ units: [String]) -> String? {
    guard let first = units.first else { return nil }
    let currency = units.allSatisfy { $0 == first } ? first : "other currencies"
    return "Not counting \(units.count) \(units.count == 1 ? "account" : "accounts") in \(currency)."
  }

  /// Everything counted, in the screen's currency, while exchange rates are on (#295). Nil when
  /// they are off or no other currency has anything in it.
  static func withOtherCurrencies(
    _ model: OverviewModel, rates: LedgerExchangeRates?, formatter: LedgerDisplayFormatter
  ) -> String? {
    guard let rates, model.netByUnit.keys.contains(where: { $0 != model.unitCode }) else {
      return nil
    }
    let missing = model.netByUnit.keys.filter { !rates.covers($0) }.sorted()
    guard missing.isEmpty else { return ExchangeRateWording.missing(missing) }
    return rates.estimate(model.netByUnit, in: model.unitCode).map {
      ExchangeRateWording.estimate(
        formatter.parts($0).withoutFraction.text, day: formatter.date(rates.day))
    }
  }

  /// The closes worth drawing: from the first month that has a figure. A ledger that began in
  /// June has no net worth in January, and a flat line at zero says it had one. At least two
  /// points stay, so there is a line to draw.
  static func drawn(_ history: [OverviewModel.NetWorthPoint]) -> [OverviewModel.NetWorthPoint] {
    let first =
      history.firstIndex { $0.value.isPositive || $0.value.isNegative } ?? history.endIndex
    return Array(history.suffix(max(history.count - first, min(2, history.count))))
  }

  /// The chart ranges, in months, that each show something different: every one shorter than the
  /// history, and the first that holds all of it.
  static func ranges(_ offered: [Int], months: Int) -> [Int] {
    var shown: [Int] = []
    for range in offered.sorted() {
      shown.append(range)
      if range >= months { break }
    }
    return shown
  }
}
