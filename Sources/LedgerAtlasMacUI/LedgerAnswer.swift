import Foundation
import LedgerCore

/// The answer to a `LedgerQuestion`, added up from the entries it lists. No model takes part:
/// every figure is exact and the entries behind it are shown under it.
///
/// It follows Insights' rules, so the two never disagree: live entries on accounts that count in
/// totals, transfers and adjustments left out, a category together with its subcategories.
/// Naming an account asks about that account even when it is left out of totals.
struct LedgerAnswer: Equatable, Sendable {
  struct Month: Equatable, Sendable, Identifiable {
    let start: SourceLocalDate
    let amount: ExactDecimal
    var id: SourceLocalDate { start }
  }

  struct Category: Equatable, Sendable, Identifiable {
    /// Nil for entries with no category.
    let categoryID: String?
    let amount: CurrencyAmount
    /// Its part of the whole, 0...1.
    let share: Double
    var id: String { categoryID ?? "" }
  }

  let question: LedgerQuestion
  /// The figure the question asks for; for a count, what those entries add up to. Nil when no
  /// entry matches.
  let amount: CurrencyAmount?
  /// An average is rounded to a whole unit, so it is shown as "about".
  let isRounded: Bool
  let count: Int
  /// The same figure for the period before; nil when that period has no entries.
  let previous: CurrencyAmount?
  /// Month by month, oldest first, when the entries span more than one; at most twelve.
  let months: [Month]
  /// The largest categories, when the question is not already about one.
  let categories: [Category]
  /// Entries in other currencies matched too. They are never added in.
  let hasOtherCurrencies: Bool
  /// The entries behind the figure.
  let transactionIDs: [String]

  private struct Match {
    let id: String
    let day: SourceLocalDate
    let categoryID: String?
    /// Money in minus money out.
    let signed: CurrencyAmount
    let isIncome: Bool
  }

  /// Nil only when a sum goes past the exact-decimal limits.
  init?(
    _ question: LedgerQuestion, accounts: [LedgerAccount], categories: [LedgerCategory],
    tags: [LedgerTag], transactions: [LedgerTransactionSnapshot],
    revisionTags: [String: LedgerTagLinks], today: SourceLocalDate
  ) {
    let counted = question.account?.ids ?? Set(accounts.filter(\.countsInTotals).map(\.id))
    let accountNames = Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let categoryNames = Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let tagNames = Dictionary(tags.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })

    var found: [Match] = []
    var before: [Match] = []
    for transaction in transactions {
      let revision = transaction.currentRevision
      let draft = revision.draft
      guard revision.lifecycle == .active, draft.kind == .income || draft.kind == .expense else { continue }
      switch question.measure {
      case .net: break
      case .count where !question.isIncome && question.category == nil: break
      default: guard (draft.kind == .income) == question.isIncome else { continue }
      }
      let day = draft.occurredAt.localDateTime.date
      let isNow = question.period.range?.contains(day) ?? true
      guard isNow || question.period.previous?.range.contains(day) == true else { continue }
      if let category = question.category {
        guard let id = draft.categoryID, category.ids.contains(id) else { continue }
      }
      let tagIDs = revisionTags[revision.id]?.tagIDs ?? []
      if let tag = question.tag, tag.ids.isDisjoint(with: tagIDs) { continue }
      let effects = draft.effects.filter { counted.contains($0.accountID) }
      guard let unit = effects.first?.amount.unitCode else { continue }
      if !question.words.isEmpty {
        let names =
          [draft.note, draft.categoryID.flatMap { categoryNames[$0] }].compactMap { $0 }
          + tagIDs.compactMap { tagNames[$0] } + draft.effects.compactMap { accountNames[$0.accountID] }
        let text = LedgerQuestionReader.words(in: names.joined(separator: " ")).joined(separator: " ")
        guard question.words.allSatisfy(text.contains) else { continue }
      }
      guard var sum = try? ExactDecimal("0") else { return nil }
      for effect in effects where effect.amount.unitCode == unit {
        guard
          let next = try? effect.direction == .increase
            ? sum.adding(effect.amount.amount) : sum.subtracting(effect.amount.amount)
        else { return nil }
        sum = next
      }
      guard let signed = try? CurrencyAmount(unitCode: unit, amount: sum) else { return nil }
      let match = Match(
        id: transaction.id, day: day, categoryID: draft.categoryID.flatMap { categoryNames[$0] == nil ? nil : $0 },
        signed: signed, isIncome: draft.kind == .income)
      if isNow { found.append(match) } else { before.append(match) }
    }

    // The currency most of the entries use leads.
    let units = Dictionary(grouping: found, by: \.signed.unitCode)
    let unit = units.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
    let own = found.filter { $0.signed.unitCode == unit }
    // Spending is stored as money out; it is asked about as a positive amount.
    let flips = !question.isIncome && question.measure != .net
      && !(question.measure == .count && own.contains(where: \.isIncome))
    func total(_ matches: some Sequence<Match>) -> ExactDecimal? {
      guard var sum = try? ExactDecimal("0") else { return nil }
      for match in matches {
        guard
          let next = try? flips
            ? sum.subtracting(match.signed.amount) : sum.adding(match.signed.amount)
        else { return nil }
        sum = next
      }
      return sum
    }

    self.question = question
    hasOtherCurrencies = units.count > 1
    guard let unit, !own.isEmpty else {
      amount = nil
      isRounded = false
      count = 0
      previous = nil
      months = []
      self.categories = []
      transactionIDs = []
      return
    }
    guard let whole = total(own) else { return nil }

    var figure = whole
    var shown = own
    var rounded = false
    switch question.measure {
    case .largest:
      let ranked = own.compactMap { match in total([match]).map { (match, $0) } }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id < $1.0.id }
      figure = ranked.first?.1 ?? whole
      shown = ranked.prefix(5).map(\.0)
    case .monthlyAverage:
      // Whole months only: this month would pull the average down until it ends.
      let thisMonth = Self.month(of: today)
      let past = own.filter { Self.month(of: $0.day) < thisMonth }
      if let first = past.map({ Self.month(of: $0.day) }).min(), let sum = total(past) {
        let start = question.period.range.map { max(first, Self.month(of: $0.start)) } ?? first
        let end = question.period.range.map { min(thisMonth, Self.lastMonth(of: $0) + 1) } ?? thisMonth
        let mean = ((Double(sum.description) ?? 0) / Double(max(end - start, 1))).rounded()
        guard abs(mean) < 1e15, let value = try? ExactDecimal(String(Int(mean))) else { return nil }
        figure = value
        rounded = true
        shown = past
      }
    default:
      break
    }
    guard let amount = try? CurrencyAmount(unitCode: unit, amount: figure) else { return nil }
    self.amount = amount
    isRounded = rounded
    count = shown.count
    transactionIDs = shown.map(\.id)

    let earlier = before.filter { $0.signed.unitCode == unit }
    let compares = [.spent, .received, .net].contains(question.measure)
    previous =
      compares && !earlier.isEmpty
      ? total(earlier).flatMap { try? CurrencyAmount(unitCode: unit, amount: $0) } : nil

    let byMonth = Dictionary(grouping: shown, by: { Self.month(of: $0.day) })
    if question.measure != .largest, question.measure != .count, byMonth.count > 1,
      let first = byMonth.keys.min(), let last = byMonth.keys.max()
    {
      months = (max(first, last - 11)...last).compactMap { month in
        total(byMonth[month] ?? []).flatMap { sum in
          (try? SourceLocalDate(year: month / 12, month: month % 12 + 1, day: 1)).map {
            Month(start: $0, amount: sum)
          }
        }
      }
    } else {
      months = []
    }

    // Only for figures the categories add up to.
    let wholeValue = Double(whole.description) ?? 0
    if question.category == nil, [.spent, .received, .topCategories].contains(question.measure), wholeValue > 0 {
      self.categories = Dictionary(grouping: own, by: \.categoryID).compactMap { id, matches -> Category? in
        guard let sum = total(matches), sum.isPositive,
          let amount = try? CurrencyAmount(unitCode: unit, amount: sum)
        else { return nil }
        return Category(
          categoryID: id, amount: amount, share: (Double(sum.description) ?? 0) / wholeValue)
      }
      .sorted { $0.amount.amount != $1.amount.amount ? $0.amount.amount > $1.amount.amount : $0.id < $1.id }
      .prefix(5).map { $0 }
    } else {
      self.categories = []
    }
  }

  /// Months counted from year 0, so they subtract.
  private static func month(of date: SourceLocalDate) -> Int { date.year * 12 + date.month - 1 }

  private static func lastMonth(of range: LedgerLocalDateRange) -> Int {
    month(of: LedgerPeriodRule.date(fromDays: LedgerPeriodRule.days(from: range.end) - 1))
  }
}
