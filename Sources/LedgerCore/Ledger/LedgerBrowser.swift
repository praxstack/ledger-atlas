import Foundation

/// How entries are grouped into sections. `note` groups by day and lists only entries with a note.
public enum LedgerBrowseMode: String, CaseIterable, Sendable {
  case daily, calendar, monthly, total, note
}

/// One month, the period Transactions shows: a calendar month, or the month from `startDay` on when
/// the person's months start on another day (the setting "Month starts on day").
public struct LedgerBrowseMonth: Equatable, Hashable, Comparable, Sendable {
  /// The calendar month it starts in.
  public let year: Int
  public let month: Int
  /// 1…31. In a calendar month shorter than this it starts on that month's last day.
  public let startDay: Int

  public init(year: Int, month: Int, startDay: Int = 1) {
    self.year = year
    self.month = month
    self.startDay = min(max(startDay, 1), 31)
  }

  public init(containing date: SourceLocalDate, startDay: Int = 1) {
    let own = Self(year: date.year, month: date.month, startDay: startDay)
    self = date.day >= own.firstDay ? own : own.moved(by: -1)
  }

  public func contains(_ date: SourceLocalDate) -> Bool {
    Self(containing: date, startDay: startDay) == self
  }

  /// The month `offset` months away, starting on the same day.
  public func moved(by offset: Int) -> Self {
    let index = year * 12 + (month - 1) + offset
    let place = (index % 12 + 12) % 12
    return Self(year: (index - place) / 12, month: place + 1, startDay: startDay)
  }

  /// Its days in order. Empty outside the dates a ledger can hold.
  public var dates: [SourceLocalDate] {
    guard (1...12).contains(month) else { return [] }
    let next = moved(by: 1)
    let own = (firstDay...LedgerSchedule.daysInMonth(year: year, month: month))
      .compactMap { try? SourceLocalDate(year: year, month: month, day: $0) }
    return own
      + (1..<next.firstDay).compactMap {
        try? SourceLocalDate(year: next.year, month: next.month, day: $0)
      }
  }

  /// The day of the calendar month it starts on.
  private var firstDay: Int { min(startDay, LedgerSchedule.daysInMonth(year: year, month: month)) }

  public static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.year, lhs.month) < (rhs.year, rhs.month)
  }
}

/// Narrows the ledger. Empty fields mean "no limit".
public struct LedgerBrowseFilter: Equatable, Sendable {
  public var text: String
  public var accountID: String?
  public var categoryID: String?
  /// The subcategories of `categoryID`, whose entries match too: a category's figures count them.
  public var subcategoryIDs: Set<String> = []
  public var kinds: Set<LedgerTransactionKind>
  public var includesClosed: Bool
  /// A day picked by the person; only that day's entries match.
  public var day: SourceLocalDate?
  /// Only entries dated in these days match, such as the week a budget counts.
  public var dates: ClosedRange<SourceLocalDate>?
  /// The month on show; only its entries match. It is where the person is looking, not a filter
  /// they set, so it does not count as active.
  public var month: LedgerBrowseMonth?
  /// Only entries whose current revision carries this tag match.
  public var tagID: String?
  /// The last day shown, for leaving out what is dated after today. It isn't a filter the person
  /// picked, so it doesn't count in `isActive`.
  public var through: SourceLocalDate?
  /// Only entries that carry a note match.
  public var withNote = false
  /// Only split payments match.
  public var splitsOnly = false
  /// Only these entries match, such as the ones waiting for a look.
  public var onlyIDs: Set<String>?

  public init(
    text: String = "", accountID: String? = nil, categoryID: String? = nil,
    kinds: Set<LedgerTransactionKind> = [], includesClosed: Bool = true,
    day: SourceLocalDate? = nil, tagID: String? = nil, month: LedgerBrowseMonth? = nil,
    through: SourceLocalDate? = nil
  ) {
    self.text = text
    self.accountID = accountID
    self.categoryID = categoryID
    self.kinds = kinds
    self.includesClosed = includesClosed
    self.day = day
    self.tagID = tagID
    self.through = through
    self.month = month
  }

  /// True when anything narrows the ledger, so an empty result means "no match", not "empty".
  public var isActive: Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || accountID != nil
      || categoryID != nil || !kinds.isEmpty || !includesClosed || day != nil
      || dates != nil
      || tagID != nil || withNote || splitsOnly || onlyIDs != nil
  }
}

/// Small markers shown next to an entry.
public enum LedgerBrowseIndicator: String, CaseIterable, Sendable {
  case note, edited, closed, transfer, conversion
}

public struct LedgerBrowseEntry: Identifiable, Equatable, Sendable {
  public let id: String
  public let occurredAt: SourceLocalDateTime
  public let kind: LedgerTransactionKind
  /// Money back from something bought: it lowers the category's spending (see `LedgerRefund`).
  public let isRefund: Bool
  /// What totals and the kind filter count it as.
  public var reportKind: LedgerTransactionKind { isRefund ? .expense : kind }
  /// The kind in words.
  public var kindName: String { isRefund ? "refund" : kind.rawValue }
  public let lifecycle: LedgerLifecycleState
  /// For a transfer, what left the first account.
  public let amount: CurrencyAmount
  public let note: String?
  public let categoryID: String?
  /// For a transfer, the account the money left, then the account it reached.
  public let accountIDs: [String]
  public let revision: Int
  public let indicators: [LedgerBrowseIndicator]
  /// Tags on the current revision, sorted by ID.
  public let tagIDs: [String]
  /// For a cross-currency transfer: what arrived and the recorded rate, read from the stored
  /// literals (for example "received 8325.50 INR, rate 0.0120112906 USD per INR"). Nil for
  /// everything else. It holds real amounts whatever the Hide amounts setting says.
  public let conversion: String?
  /// What the search box matches against, from `LedgerTextSearch`.
  let searchText: String
  /// The purchase this is a line of, when the list shows that purchase instead of a row for each
  /// line. The line's money counts like any other. On a page, such an entry stands for the whole
  /// purchase.
  public let splitPurchaseID: String?
  var isRow: Bool { splitPurchaseID == nil }
}

/// Income and expense for one currency. Transfers and adjustments move money between
/// accounts, so they are not counted here; a refund is, as spending taken back. A nil total went past the exact-decimal limits and
/// is shown as unavailable rather than as a wrong number.
public struct LedgerBrowseTotal: Equatable, Sendable {
  public let unitCode: String
  public let income: ExactDecimal?
  public let expense: ExactDecimal?

  public init(unitCode: String, income: ExactDecimal?, expense: ExactDecimal?) {
    self.unitCode = unitCode
    self.income = income
    self.expense = expense
  }
}

public struct LedgerBrowseSection: Identifiable, Equatable, Sendable {
  /// "2026-11-02" (daily, calendar, note), "2026-11" (monthly) or "total".
  public let id: String
  /// The rows, in order. A split purchase is one of them, as its first matching line.
  public let entries: [LedgerBrowseEntry]
  /// How many rows the section has in all, including ones on other pages.
  public let rowCount: Int
  /// Totals for every matching entry in this section, including ones on other pages.
  public let totals: [LedgerBrowseTotal]
}

public struct LedgerBrowsePage: Equatable, Sendable {
  public let sections: [LedgerBrowseSection]
  public let pageIndex: Int
  public let pageCount: Int
  public let matchCount: Int

  public var entries: [LedgerBrowseEntry] { sections.flatMap(\.entries) }
}

public struct LedgerBrowseDay: Equatable, Sendable {
  public let date: SourceLocalDate
  public let count: Int
  public let totals: [LedgerBrowseTotal]
}

/// Sorts the ledger once, newest first, then pages, filters, groups and totals it.
/// Everything here is pure so a 100,000-entry ledger can be checked without a UI.
public struct LedgerBrowser: Sendable {
  public static let defaultPageSize = 100

  /// Newest first; ties keep a stable order by id so positions never shuffle.
  public let entries: [LedgerBrowseEntry]
  /// How many of them are rows of their own, which the lines of a split purchase aren't.
  public let rowCount: Int
  private let positionByID: [String: Int]
  /// What each split purchase cost in all, so typing the amount paid finds it.
  private let splitTotals: [String: ExactDecimal]

  /// - Parameters:
  ///   - hiddenIDs: Entries left out of everything, totals too.
  ///   - withoutRowIDs: Entries that count in every total, the calendar and a CSV file but aren't
  ///     rows: the lines of split purchases, which the list shows together.
  public init(
    transactions: [LedgerTransactionSnapshot], hiding hiddenIDs: Set<String> = [],
    countingWithoutRows withoutRowIDs: Set<String> = [],
    accountNames: [String: String] = [:], categoryNames: [String: String] = [:],
    revisionTags: [String: LedgerTagLinks] = [:], tagNames: [String: String] = [:]
  ) {
    var built: [LedgerBrowseEntry] = []
    built.reserveCapacity(transactions.count)
    for transaction in transactions where !hiddenIDs.contains(transaction.id) {
      let revision = transaction.currentRevision
      let draft = revision.draft
      // A transfer shows what left the first account, then where it went.
      let movement = draft.movement
      guard let first = movement.first else { continue }
      var indicators: [LedgerBrowseIndicator] = []
      if draft.note != nil { indicators.append(.note) }
      if revision.revision > 1 { indicators.append(.edited) }
      if revision.lifecycle == .tombstoned { indicators.append(.closed) }
      if draft.kind == .transfer { indicators.append(.transfer) }
      if draft.sourceLiterals.contains(where: { $0.field == "conversion.rate" }) {
        indicators.append(.conversion)
      }
      let accountIDs = movement.map(\.accountID)
      let categoryID = draft.reportCategoryID
      let tagIDs = revisionTags[revision.id]?.tagIDs ?? []
      let conversion = Self.conversionSummary(draft)
      // Older splits use the entry at the start of the link as the purchase ID.
      var purchaseID: String?
      if withoutRowIDs.contains(transaction.id) {
        purchaseID = draft.splitPurchaseID
          ?? transaction.links.first(where: { $0.kind == .split })?.fromTransactionID
          ?? transaction.id
      }
      built.append(
        LedgerBrowseEntry(
          id: transaction.id, occurredAt: draft.occurredAt.localDateTime, kind: draft.kind,
          isRefund: draft.isRefund, lifecycle: revision.lifecycle, amount: first.amount, note: draft.note,
          categoryID: categoryID, accountIDs: accountIDs, revision: revision.revision,
          indicators: indicators, tagIDs: tagIDs, conversion: conversion,
          searchText: LedgerTextSearch.text(
            of: draft, lifecycle: revision.lifecycle, accountNames: accountNames,
            categoryNames: categoryNames, tagNames: tagIDs.lazy.compactMap { tagNames[$0] }),
          splitPurchaseID: purchaseID))
    }
    built.sort { lhs, rhs in
      lhs.occurredAt != rhs.occurredAt ? lhs.occurredAt > rhs.occurredAt : lhs.id < rhs.id
    }
    entries = built
    rowCount = built.count { $0.isRow }
    var positions: [String: Int] = [:]
    positions.reserveCapacity(built.count)
    for (index, entry) in built.enumerated() { positions[entry.id] = index }
    positionByID = positions
    splitTotals = LedgerTextSearch.splitTotals(
      of: built.lazy.compactMap { entry in
        entry.splitPurchaseID.map { (purchaseID: $0, amount: entry.amount.amount) }
      })
  }

  static func conversionSummary(_ draft: LedgerTransactionDraft) -> String? {
    func literal(_ field: String) -> String? {
      draft.sourceLiterals.first(where: { $0.field == field })?.literal
    }
    guard draft.kind == .transfer, let rate = literal("conversion.rate"),
      let sourceUnit = literal("conversion.sourceUnit"),
      let convertedUnit = literal("conversion.convertedUnit"),
      let converted = literal("conversion.convertedAmount")
    else { return nil }
    return "received \(converted) \(convertedUnit), rate \(rate) \(sourceUnit) per \(convertedUnit)"
  }

  public func entry(id: String) -> LedgerBrowseEntry? {
    positionByID[id].map { entries[$0] }
  }

  /// Indexes into `entries` of the entries that match and can be selected, in display order. Split
  /// purchases aren't among them: their lines are changed together, by editing the split.
  public func matches(mode: LedgerBrowseMode, filter: LedgerBrowseFilter) -> [Int] {
    counted(mode: mode, filter: filter).filter { entries[$0].isRow }
  }

  /// Indexes into `entries` of one row each for what matches: an entry, or the first matching line
  /// of a split purchase, which stands for the whole purchase on its day.
  private func rows(of counted: [Int]) -> [Int] {
    var purchases: Set<String> = []
    return counted.filter { index in
      entries[index].splitPurchaseID.map { purchases.insert($0).inserted } ?? true
    }
  }

  /// Indexes into `entries` of everything that matches, the lines of split purchases too: what
  /// totals add up and a CSV file lists.
  public func counted(mode: LedgerBrowseMode, filter: LedgerBrowseFilter) -> [Int] {
    let words = LedgerTextSearch(filter.text)
    var result: [Int] = []
    result.reserveCapacity(entries.count)
    for (index, entry) in entries.enumerated() {
      if mode == .note || filter.withNote, entry.note == nil { continue }
      if filter.splitsOnly, entry.isRow { continue }
      if let onlyIDs = filter.onlyIDs, !onlyIDs.contains(entry.id) { continue }
      if !filter.includesClosed, entry.lifecycle == .tombstoned { continue }
      if !filter.kinds.isEmpty, !filter.kinds.contains(entry.reportKind) { continue }
      if let accountID = filter.accountID, !entry.accountIDs.contains(accountID) { continue }
      if let categoryID = filter.categoryID, entry.categoryID != categoryID,
        !(entry.categoryID.map(filter.subcategoryIDs.contains) ?? false)
      {
        continue
      }
      if let day = filter.day, entry.occurredAt.date != day { continue }
      if let dates = filter.dates, !dates.contains(entry.occurredAt.date) { continue }
      if let last = filter.through, entry.occurredAt.date > last { continue }
      if let month = filter.month, !month.contains(entry.occurredAt.date) { continue }
      if let tagID = filter.tagID, !entry.tagIDs.contains(tagID) { continue }
      if !words.isEmpty,
        !words.matches(
          entry.searchText,
          amounts: [entry.amount.amount, entry.splitPurchaseID.flatMap { splitTotals[$0] }]
            .compactMap { $0 })
      {
        continue
      }
      result.append(index)
    }
    return result
  }

  public func page(
    mode: LedgerBrowseMode, filter: LedgerBrowseFilter = .init(), pageIndex: Int,
    pageSize: Int = defaultPageSize
  ) -> LedgerBrowsePage {
    let size = max(1, pageSize)
    let counted = counted(mode: mode, filter: filter)
    let matched = rows(of: counted)
    let pageCount = max(1, (matched.count + size - 1) / size)
    let index = min(max(0, pageIndex), pageCount - 1)
    let slice = matched.dropFirst(index * size).prefix(size)

    // Group the page into sections. Section totals cover the whole section, including entries
    // on neighbouring pages; matches are sorted, so only the stretch around this page can share
    // its first or last section.
    var sections: [LedgerBrowseSection] = []
    if !slice.isEmpty {
      let start = index * size
      let end = start + slice.count - 1
      var low = start
      while low > 0, Self.sameSection(entries[matched[low - 1]], entries[matched[start]], mode) {
        low -= 1
      }
      var high = end
      while high + 1 < matched.count,
        Self.sameSection(entries[matched[high + 1]], entries[matched[end]], mode)
      {
        high += 1
      }
      var groupStart = low
      for position in low...high
      where position == high
        || !Self.sameSection(entries[matched[position]], entries[matched[position + 1]], mode)
      {
        let group = matched[groupStart...position]
        groupStart = position + 1
        let visible = group.indices.filter { $0 >= start && $0 <= end }.map { entries[matched[$0]] }
        guard let firstVisible = visible.first else { continue }
        // Every line of the section's split purchases counts too, up to its end.
        var totals = TotalsAccumulator()
        var next = Self.firstOffset(in: counted, atLeast: group[group.startIndex])
        while next < counted.count, Self.sameSection(entries[counted[next]], firstVisible, mode) {
          totals.add(entries[counted[next]])
          next += 1
        }
        sections.append(
          .init(
            id: Self.sectionKey(firstVisible, mode: mode), entries: visible,
            rowCount: group.count, totals: totals.totals))
      }
    }
    return LedgerBrowsePage(
      sections: sections, pageIndex: index, pageCount: pageCount, matchCount: matched.count)
  }

  /// How many matching entries are dated after `day`, and how many there are at all. A split
  /// purchase is one entry.
  public func count(
    after day: SourceLocalDate, mode: LedgerBrowseMode, filter: LedgerBrowseFilter
  ) -> (later: Int, all: Int) {
    var purchases: Set<String> = []
    var (later, all) = (0, 0)
    for position in counted(mode: mode, filter: filter) {
      let entry = entries[position]
      if let id = entry.splitPurchaseID, !purchases.insert(id).inserted { continue }
      all += 1
      if entry.occurredAt.date > day { later += 1 }
    }
    return (later, all)
  }

  /// Income and expense for every matching entry. Separate from `page` so turning a page does
  /// not re-add the whole ledger; recompute only when the mode or filter changes.
  public func totals(mode: LedgerBrowseMode, filter: LedgerBrowseFilter = .init())
    -> [LedgerBrowseTotal]
  {
    var overall = TotalsAccumulator()
    for position in counted(mode: mode, filter: filter) { overall.add(entries[position]) }
    return overall.totals
  }

  /// Income and expense of the given entries (a selection, #237), by the summary row's rules:
  /// closed entries, transfers and adjustments add nothing. Ids this browser doesn't hold are
  /// skipped, and an id named twice counts once.
  public func totals(of ids: some Sequence<String>) -> [LedgerBrowseTotal] {
    var counted = Set<Int>()
    var sum = TotalsAccumulator()
    for id in ids {
      guard let position = positionByID[id], counted.insert(position).inserted else { continue }
      sum.add(entries[position])
    }
    return sum.totals
  }

  /// The page that shows `id`, so editing returns to the same place. Nil when the entry is gone
  /// or filtered out.
  public func pageIndex(
    of id: String, mode: LedgerBrowseMode, filter: LedgerBrowseFilter = .init(),
    pageSize: Int = defaultPageSize
  ) -> Int? {
    guard let position = positionByID[id] else { return nil }
    let listed = rows(of: counted(mode: mode, filter: filter))
    guard entries[position].isRow, let offset = Self.binarySearch(listed, for: position) else {
      return nil
    }
    return offset / max(1, pageSize)
  }

  /// The page that shows the last of `ids`, or nil when none of them matches.
  public func pageIndex(
    ofLastOf ids: Set<String>, mode: LedgerBrowseMode, filter: LedgerBrowseFilter = .init(),
    pageSize: Int = defaultPageSize
  ) -> Int? {
    guard !ids.isEmpty else { return nil }
    return rows(of: counted(mode: mode, filter: filter))
      .lastIndex { entries[$0].isRow && ids.contains(entries[$0].id) }.map { $0 / max(1, pageSize) }
  }

  /// The page that shows a split purchase, or nil when no line of it matches.
  public func pageIndex(
    ofSplitPurchase id: String, mode: LedgerBrowseMode, filter: LedgerBrowseFilter = .init(),
    pageSize: Int = defaultPageSize
  ) -> Int? {
    rows(of: counted(mode: mode, filter: filter))
      .firstIndex { entries[$0].splitPurchaseID == id }.map { $0 / max(1, pageSize) }
  }

  /// One row per day of the month that has matching entries.
  public func calendar(_ month: LedgerBrowseMonth, filter: LedgerBrowseFilter = .init())
    -> [LedgerBrowseDay]
  {
    var dayFilter = filter
    dayFilter.day = nil
    dayFilter.month = nil
    var byDay: [SourceLocalDate: (count: Int, totals: TotalsAccumulator)] = [:]
    var purchases: Set<String> = []
    for position in counted(mode: .calendar, filter: dayFilter) {
      let entry = entries[position]
      let date = entry.occurredAt.date
      guard month.contains(date) else { continue }
      var day = byDay[date] ?? (0, TotalsAccumulator())
      // A split purchase is one entry on its day, however many lines it has.
      if entry.splitPurchaseID.map({ purchases.insert($0).inserted }) ?? true { day.count += 1 }
      day.totals.add(entry)
      byDay[date] = day
    }
    return byDay.keys.sorted().map {
      LedgerBrowseDay(date: $0, count: byDay[$0]!.count, totals: byDay[$0]!.totals.totals)
    }
  }

  private static func sameSection(
    _ lhs: LedgerBrowseEntry, _ rhs: LedgerBrowseEntry, _ mode: LedgerBrowseMode
  ) -> Bool {
    let left = lhs.occurredAt.date
    let right = rhs.occurredAt.date
    switch mode {
    case .total: return true
    case .monthly: return left.year == right.year && left.month == right.month
    case .daily, .calendar, .note: return left == right
    }
  }

  static func sectionKey(_ entry: LedgerBrowseEntry, mode: LedgerBrowseMode) -> String {
    let date = entry.occurredAt.date
    switch mode {
    case .monthly:
      return String(format: "%04d-%02d", date.year, date.month)
    case .total:
      return "total"
    case .daily, .calendar, .note:
      return String(format: "%04d-%02d-%02d", date.year, date.month, date.day)
    }
  }

  private static func binarySearch(_ sorted: [Int], for value: Int) -> Int? {
    let offset = firstOffset(in: sorted, atLeast: value)
    return offset < sorted.count && sorted[offset] == value ? offset : nil
  }

  private static func firstOffset(in sorted: [Int], atLeast value: Int) -> Int {
    var low = 0
    var high = sorted.count
    while low < high {
      let middle = (low + high) / 2
      if sorted[middle] < value { low = middle + 1 } else { high = middle }
    }
    return low
  }
}

struct TotalsAccumulator {
  private var income: [String: ExactDecimal?] = [:]
  private var expense: [String: ExactDecimal?] = [:]

  mutating func add(_ entry: LedgerBrowseEntry) {
    guard entry.lifecycle == .active else { return }
    let unit = entry.amount.unitCode
    if entry.isRefund {
      expense[unit] = Self.sum(expense[unit], Self.negated(entry.amount.amount))
      return
    }
    switch entry.kind {
    case .income:
      income[unit] = Self.sum(income[unit], entry.amount.amount)
    case .expense:
      expense[unit] = Self.sum(expense[unit], entry.amount.amount)
    case .transfer, .adjustment:
      return
    }
  }

  var totals: [LedgerBrowseTotal] {
    let zero = try? ExactDecimal("0")
    return Set(income.keys).union(expense.keys).sorted().map {
      LedgerBrowseTotal(
        unitCode: $0, income: income[$0] ?? zero, expense: expense[$0] ?? zero)
    }
  }

  private static func negated(_ value: ExactDecimal) -> ExactDecimal? {
    try? ExactDecimal("0").subtracting(value)
  }

  /// `running` is nil when this unit has no total yet, and `.some(nil)` once it overflowed.
  private static func sum(_ running: ExactDecimal??, _ value: ExactDecimal?) -> ExactDecimal? {
    guard let value else { return nil }
    guard let running else { return value }
    guard let running else { return nil }
    return try? running.adding(value)
  }
}
