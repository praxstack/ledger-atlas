import Foundation
import LedgerCore

/// What Transactions, Search and the details panel call an entry: who was paid, what it is filed
/// under and where the money moved. Words only, so it is checked without a window.
struct TransactionPresentation: Equatable, Sendable {
  /// The first line of the note, without its `<…>` words; the category, then the kind, for an
  /// entry without one.
  let name: String
  /// The category's name, or nil for none.
  let category: String?
  /// "Cash", or "Bank → Cash" for a transfer.
  let account: String
  /// "Expense", "Refund", …
  let kind: String
  /// The words in angle brackets in the note.
  let labels: [String]
  /// The entry's tags, sorted, as "#Trip".
  let tags: [String]
  /// "09:05".
  let time: String
  /// The note, when it says more than the name does.
  let furtherNote: String?

  init(
    _ entry: LedgerBrowseEntry, accountNames: [String: String], categoryNames: [String: String],
    tagNames: [String: String], formatter: LedgerDisplayFormatter
  ) {
    let headline = LedgerEntryHeadline(note: entry.note)
    let category = entry.categoryID.flatMap { categoryNames[$0] }
    let kind = entry.kindName.capitalized
    // People write amounts in notes ("Taxi ₹450"), so Hide Amounts hides the numbers there too.
    name = headline.name.map(formatter.figure) ?? category ?? kind
    self.category = category
    self.kind = kind
    account = entry.accountIDs.compactMap { accountNames[$0] }.joined(separator: " → ")
    labels = headline.labels.map(formatter.figure)
    tags = Self.tags(entry.tagIDs, names: tagNames)
    time = String(format: "%02d:%02d", entry.occurredAt.hour, entry.occurredAt.minute)
    furtherNote = entry.note == headline.name ? nil : entry.note.map(formatter.figure)
    isMoneyIn = entry.kind == .income || entry.isRefund
    isTransfer = entry.kind == .transfer
    isUnfiled = category == nil && (entry.kind == .expense || entry.kind == .income)
  }

  private let isTransfer: Bool
  private let isUnfiled: Bool

  /// Income or a refund: its tile is green when it has no category.
  let isMoneyIn: Bool

  /// What the row says in the category's place. Nil when the name says it already.
  var filing: String? {
    if let category { return category == name ? nil : category }
    if isTransfer { return "Moved, not spent" }
    if isUnfiled { return "No category" }
    return kind == name ? nil : kind
  }

  static func tags(_ ids: [String], names: [String: String]) -> [String] {
    ids.compactMap { names[$0] }
      .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
      .map { "#\($0)" }
  }

  /// What VoiceOver reads for the row. The kind is always in words, so income and expense never
  /// rely on colour or a sign.
  func spoken(amount: String, conversion: String?, markers: [String] = []) -> String {
    let named = category == name ? nil : category
    let place = [kind == name ? nil : kind, account.isEmpty ? nil : account, time]
      .compactMap { $0 }.joined(separator: " · ")
    let parts: [String?] =
      [name, named, place, amount, conversion, furtherNote]
      + [tags.isEmpty ? nil : "tags " + tags.joined(separator: " ")] + markers
    return parts.compactMap { $0 }.joined(separator: ", ")
  }

  // MARK: The month's figures

  /// The currency the figures lead with: the one used on most days of the month on show, or in
  /// most months when that says nothing.
  static func leadingUnit(
    days: [LedgerBrowseDay], months: [LedgerBrowseMonthSummary], totals: [LedgerBrowseTotal]
  ) -> String? {
    let units = Set(totals.map(\.unitCode))
    return [LedgerMonthGrid.leadingUnit(of: days), mostUsedUnit(months)]
      .compactMap { $0 }.first(where: units.contains) ?? totals.first?.unitCode
  }

  /// The currency most months use, the first by code when several tie.
  static func mostUsedUnit(_ months: [LedgerBrowseMonthSummary]) -> String? {
    var uses: [String: Int] = [:]
    for month in months { for total in month.totals { uses[total.unitCode, default: 0] += 1 } }
    return uses.min { ($1.value, $0.key) < ($0.value, $1.key) }?.key
  }

  /// "₹2,310.00 less than by this day in November". Without a `month` to name, "the month before". Nil when there is nothing to compare with or
  /// amounts are hidden, because the direction is part of the figure.
  static func comparison(
    spending: ExactDecimal, before: ExactDecimal, unitCode: String, month: String?,
    upToSameDay: Bool, formatter: LedgerDisplayFormatter
  ) -> String? {
    guard !formatter.hidesAmounts, before.isPositive else { return nil }
    let month = month ?? "the month before"
    let place = upToSameDay ? "by this day in \(month)" : "in \(month)"
    let isMore = before < spending
    guard isMore || spending < before else { return "The same as \(place)" }
    guard
      let difference = isMore
        ? try? spending.subtracting(before) : try? before.subtracting(spending),
      let amount = try? CurrencyAmount(unitCode: unitCode, amount: difference)
    else { return nil }
    let text = formatter.parts(amount, sign: .never).text
    return "\(text) \(isMore ? "more" : "less") than \(place)"
  }

  /// Each day's spending in `unitCode` against the costliest day, from the month's first day to
  /// its last: 0 for a day without any.
  static func dailyShares(
    _ month: LedgerBrowseMonth, days: [LedgerBrowseDay], unitCode: String?
  ) -> [Double] {
    let byDate = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
    let spent = month.dates.map { date in
      let expense = byDate[date]?.totals.first { $0.unitCode == unitCode }?.expense
      return max(0, expense.map(OverviewModel.double) ?? 0)
    }
    let largest = spent.max() ?? 0
    return largest > 0 ? spent.map { $0 / largest } : spent
  }

  /// How wide each part of a split payment's bar is. Every part gets a sliver first, so the smallest
  /// shows too, and the rest is divided by share: parts and gaps together never pass `width`.
  static func barWidths(_ shares: [Double], in width: Double, gap: Double) -> [Double] {
    guard !shares.isEmpty else { return [] }
    let count = Double(shares.count)
    let room = max(0, width - gap * (count - 1))
    let sliver = min(2, room / count)
    let total = shares.reduce(0, +)
    guard total > 0 else { return shares.map { _ in room / count } }
    return shares.map { sliver + (room - sliver * count) * $0 / total }
  }
}
