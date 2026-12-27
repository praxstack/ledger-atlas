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
  /// `amount` is money in minus money out, so its sign means something.
  let isNet: Bool
  /// How many whole months an average is over. Nil when only this month has entries: `amount` is
  /// then their sum, as half a month has no average.
  let averagedMonths: Int?
  /// Purchases and other entries; the lines of one split purchase count once.
  let count: Int
  /// The same figure for the period before; nil when that period has no entries.
  let previous: CurrencyAmount?
  /// Month by month, oldest first, when the entries span more than one; at most twelve.
  let months: [Month]
  /// The largest categories, when the question is not already about one.
  let categories: [Category]
  /// Entries in other currencies matched too. They are never added in.
  let hasOtherCurrencies: Bool
  /// The entries behind the figure, a split purchase line by line.
  let transactionIDs: [String]

  /// An average is rounded to a whole unit, so it is shown as "about".
  var isRounded: Bool { averagedMonths != nil }

  private struct Match {
    let id: String
    /// The first line of its split purchase, or the entry itself.
    let purchaseID: String
    let day: SourceLocalDate
    let categoryID: String?
    /// Money in minus money out.
    let signed: CurrencyAmount
    let isIncome: Bool
  }

  /// Nil when a sum goes past the exact-decimal limits, or the task asking was cancelled.
  init?(
    _ question: LedgerQuestion, accounts: [LedgerAccount], categories: [LedgerCategory],
    tags: [LedgerTag], transactions: [LedgerTransactionSnapshot],
    revisionTags: [String: LedgerTagLinks], today: SourceLocalDate
  ) {
    let counted = question.account?.ids ?? Set(accounts.filter(\.countsInActivity).map(\.id))
    let accountNames = Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let categoryNames = Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let tagNames = Dictionary(tags.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })

    var found: [Match] = []
    var before: [Match] = []
    var ledgerStart: SourceLocalDate?
    for transaction in transactions {
      // The next key press asks again; a large ledger should not finish the last question first.
      if Task.isCancelled { return nil }
      let revision = transaction.currentRevision
      let draft = revision.draft
      // A refund is asked about as spending, and takes its amount back.
      let kind = draft.reportKind
      guard revision.lifecycle == .active, kind == .income || kind == .expense else { continue }
      let day = draft.occurredAt.localDateTime.date
      ledgerStart = ledgerStart.map { min($0, day) } ?? day
      if question.measure != .net, !question.countsBoth, (kind == .income) != question.isIncome { continue }
      let isNow = question.period.range?.contains(day) ?? true
      guard isNow || question.period.previous?.range.contains(day) == true else { continue }
      if let category = question.category {
        guard let id = draft.reportCategoryID, category.ids.contains(id) else { continue }
      }
      let tagIDs = revisionTags[revision.id]?.tagIDs ?? []
      if let tag = question.tag, tag.ids.isDisjoint(with: tagIDs) { continue }
      let effects = draft.effects.filter { counted.contains($0.accountID) }
      guard let unit = effects.first?.amount.unitCode else { continue }
      if !question.words.isEmpty {
        let text = Self.words(
          of: draft, tagIDs: tagIDs, accounts: accountNames, categories: categoryNames, tags: tagNames)
        guard question.words.allSatisfy({ LedgerQuestionReader.mentions($0, in: text) }) else { continue }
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
        id: transaction.id,
        purchaseID: transaction.links.first { $0.kind == .split }?.fromTransactionID ?? transaction.id, day: day, categoryID: draft.reportCategoryID.flatMap { categoryNames[$0] == nil ? nil : $0 },
        signed: signed, isIncome: kind == .income)
      if isNow { found.append(match) } else { before.append(match) }
    }

    // The currency most of the entries use leads.
    let units = Dictionary(grouping: found, by: \.signed.unitCode)
    let unit = units.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
    let own = found.filter { $0.signed.unitCode == unit }
    // Spending is stored as money out; it is asked about as a positive amount.
    let isNet = question.measure == .net || Set(own.map(\.isIncome)).count > 1
    let flips = !isNet && own.contains { !$0.isIncome }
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
    self.isNet = isNet
    hasOtherCurrencies = units.count > 1
    guard let unit, !own.isEmpty else {
      amount = nil
      averagedMonths = nil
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
    var averaged: Int?
    switch question.measure {
    case .largest:
      // A split purchase is as large as its lines together.
      let ranked = Dictionary(grouping: own, by: \.purchaseID)
        .compactMap { id, lines in total(lines).map { (id: id, lines: lines, sum: $0) } }
        .sorted { $0.sum != $1.sum ? $0.sum > $1.sum : $0.id < $1.id }
      figure = ranked.first?.sum ?? whole
      shown = ranked.prefix(5).flatMap(\.lines)
    case .monthlyAverage:
      // Whole months only: this month would pull the average down until it ends.
      let thisMonth = Self.month(of: today)
      let past = own.filter { Self.month(of: $0.day) < thisMonth }
      if let first = past.map({ Self.month(of: $0.day) }).min(), let sum = total(past) {
        // A period counts from its start, or from the ledger's: a category first used in June has
        // no spending before it, and those months are part of "this year". With no period, the
        // first matching entry begins the count.
        let start =
          question.period.range.map {
            max(Self.month(of: $0.start), ledgerStart.map(Self.month(of:)) ?? first)
          } ?? first
        let end = question.period.range.map { min(thisMonth, Self.lastMonth(of: $0) + 1) } ?? thisMonth
        let length = max(end - start, 1)
        let mean = ((Double(sum.description) ?? 0) / Double(length)).rounded()
        guard abs(mean) < 1e15, let value = try? ExactDecimal(String(Int(mean))) else { return nil }
        figure = value
        averaged = length
        shown = past
      }
    default:
      break
    }
    guard let amount = try? CurrencyAmount(unitCode: unit, amount: figure) else { return nil }
    self.amount = amount
    averagedMonths = averaged
    count = Set(shown.map(\.purchaseID)).count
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

  /// What a free word is looked for in: note, category, tags and accounts, as Search does.
  private static func words(
    of draft: LedgerTransactionDraft, tagIDs: some Sequence<String>, accounts: [String: String],
    categories: [String: String], tags: [String: String]
  ) -> [String] {
    let names =
      [draft.note, draft.reportCategoryID.flatMap { categories[$0] }].compactMap { $0 }
      + tagIDs.compactMap { tags[$0] } + draft.effects.compactMap { accounts[$0.accountID] }
    return LedgerQuestionReader.words(in: names.joined(separator: " "))
  }

  /// The words no live entry mentions, whatever its account, kind or date.
  static func unknownWords(
    in words: [String], accounts: [LedgerAccount], categories: [LedgerCategory], tags: [LedgerTag],
    transactions: [LedgerTransactionSnapshot], revisionTags: [String: LedgerTagLinks]
  ) -> [String] {
    let accountNames = Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let categoryNames = Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    let tagNames = Dictionary(tags.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    var unknown = words
    for transaction in transactions where transaction.currentRevision.lifecycle == .active {
      guard !unknown.isEmpty, !Task.isCancelled else { break }
      let revision = transaction.currentRevision
      let text = Self.words(
        of: revision.draft, tagIDs: revisionTags[revision.id]?.tagIDs ?? [], accounts: accountNames,
        categories: categoryNames, tags: tagNames)
      unknown.removeAll { LedgerQuestionReader.mentions($0, in: text) }
    }
    return unknown
  }

  /// Months counted from year 0, so they subtract.
  private static func month(of date: SourceLocalDate) -> Int { date.year * 12 + date.month - 1 }

  private static func lastMonth(of range: LedgerLocalDateRange) -> Int {
    month(of: LedgerPeriodRule.date(fromDays: LedgerPeriodRule.days(from: range.end) - 1))
  }
}
