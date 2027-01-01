import Foundation
import LedgerCore
import LedgerStore

/// Everything the Overview screen shows, computed once from one ledger snapshot off the main
/// thread. Every figure follows the rules the Accounts and Insights screens use, so the
/// numbers here always match theirs.
struct OverviewModel: Sendable {
  struct NetWorthPoint: Identifiable, Sendable {
    /// First day of the month this point closes.
    let month: SourceLocalDate
    let value: ExactDecimal
    var id: SourceLocalDate { month }
  }

  struct SpendingLine: Identifiable, Sendable {
    let id: String
    let name: String
    let amount: ExactDecimal
    /// Share of the month's spending, 0...1.
    let share: Double
  }

  struct BudgetLine: Identifiable, Sendable {
    let id: String
    let name: String
    /// The budget's category, whose colour it wears.
    let category: String
    let categoryID: String
    /// The days the figures count.
    let dates: ClosedRange<SourceLocalDate>
    let spent: CurrencyAmount
    let available: CurrencyAmount
    let remaining: CurrencyAmount
    let fraction: Double
    var isOver: Bool { remaining.amount.isNegative }
  }

  struct RecentLine: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let day: SourceLocalDate
    let amount: CurrencyAmount
    let sign: LedgerDisplayFormatter.SignStyle
    let isIncome: Bool
    /// The category's name, nil for transfers and uncategorised entries. Picks the icon.
    let category: String?
    let kind: LedgerTransactionKind
    var isRefund = false
  }

  let unitCode: String
  let netWorth: CurrencyAmount
  /// Change since the close of last month, nil without a previous month. Like `netWorth`, it
  /// counts nothing dated after today.
  let monthChange: CurrencyAmount?
  /// True when entries dated after today will still change net worth. They aren't in
  /// `netWorth` or the chart until their day (#264), so the screen says so.
  let hasLaterEntries: Bool
  /// The currency of each account that counts in totals but not here, because Overview adds up
  /// `unitCode` only and never converts. The screen says how many there are.
  let otherUnits: [String]
  /// Net worth in each currency that counts, `unitCode` included, for an estimate of it all.
  /// Another currency that comes to nothing is left out: it needs no rate.
  let netByUnit: [String: ExactDecimal]
  /// Twelve month-end closes, oldest first. The month in progress closes today.
  let history: [NetWorthPoint]
  /// This month's statistics and the six-month trend (money in and out).
  let month: InsightsReport
  let spending: [SpendingLine]
  let budgets: [BudgetLine]
  let recent: [RecentLine]

  init(
    snapshot: LedgerStore.LedgerReadSnapshot, today: SourceLocalDate, rule: LedgerPeriodRule
  ) throws {
    let day = InsightsReport.openingDay(in: snapshot, today: today, .month, rule: rule)
    let month = try InsightsReport(
      snapshot: snapshot, kind: .month, containing: day, unitCode: nil, rule: rule,
      today: today)
    let unit = month.unitCode
    self.unitCode = unit
    self.month = month

    // Twelve months ending with the shown one.
    var periods = [month.period]
    for _ in 1..<12 {
      periods.insert(try InsightsReport.period(before: periods[0], .month, rule: rule), at: 0)
    }
    let tomorrow = try LedgerSchedule.addingDays(1, to: today)
    let closes = try LedgerNetWorthHistory.closing(
      accounts: snapshot.accounts, transactions: snapshot.transactions, unitCode: unit,
      before: periods.map { min($0.end, tomorrow) })
    history = zip(periods, closes).map { NetWorthPoint(month: $0.start, value: $1) }

    let sheet = try LedgerAccountBalanceSheet(
      accounts: snapshot.accounts, transactions: snapshot.transactions, through: today)
    let zero = try ExactDecimal("0")
    let net = sheet.summaries.first { $0.unitCode == unit }?.net ?? zero
    netWorth = try CurrencyAmount(unitCode: unit, amount: net)
    hasLaterEntries = sheet.laterChanges[unit] != nil
    otherUnits = snapshot.accounts.filter { $0.countsInTotals && $0.currencyUnit != unit }
      .map(\.currencyUnit)
    let counted = Set(otherUnits).union([unit])
    netByUnit = Dictionary(
      sheet.summaries.filter {
        // What a phone's binary arithmetic leaves behind in an emptied account is nothing too.
        let left = $0.net.withoutBinaryNoise
        return counted.contains($0.unitCode)
          && ($0.unitCode == unit || left.isPositive || left.isNegative)
      }.map { ($0.unitCode, $0.net) },
      uniquingKeysWith: { first, _ in first })
    if closes.count >= 2 {
      monthChange = try CurrencyAmount(
        unitCode: unit, amount: try closes[closes.count - 1].subtracting(closes[closes.count - 2]))
    } else {
      monthChange = nil
    }

    // Top-level spending categories, largest first.
    let topLevel = month.statistics.expenseCategories.filter { $0.depth == 0 }
    let total = Self.double(month.statistics.expense)
    spending =
      topLevel
      .sorted { $0.totalAmount > $1.totalAmount }
      .prefix(6)
      .map {
        SpendingLine(
          id: $0.id, name: $0.name, amount: $0.totalAmount,
          share: Self.share($0.totalAmount, of: total))
      }

    budgets = Self.budgetLines(snapshot: snapshot, unitCode: unit, on: day)

    let categoryNames = Dictionary(
      snapshot.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    let accountNames = Dictionary(
      snapshot.accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    recent = Self.latest(8, of: snapshot.transactions, through: today).compactMap { transaction in
      Self.recentLine(transaction, categories: categoryNames, accounts: accountNames)
    }
  }

  /// Active budgets in `unitCode` as they stand on `day`, the most used first. The Overview card
  /// and the phone and iPad view both read this, so their figures match.
  static func budgetLines(
    snapshot: LedgerStore.LedgerReadSnapshot, unitCode unit: String, on day: SourceLocalDate
  ) -> [BudgetLine] {
    snapshot.budgets
      .filter { $0.lifecycle == .active && $0.amount.unitCode == unit }
      .compactMap { budget -> BudgetLine? in
        guard
          let status = try? budget.status(
            on: day, transactions: snapshot.transactions, accounts: snapshot.accounts,
            categories: snapshot.categories),
          let spent = try? CurrencyAmount(unitCode: unit, amount: status.spent),
          let available = try? CurrencyAmount(unitCode: unit, amount: status.available),
          let remaining = try? CurrencyAmount(unitCode: unit, amount: status.remaining)
        else { return nil }
        let limit = Self.double(status.available)
        return BudgetLine(
          id: budget.id, name: budget.name,
          category: snapshot.categories.first { $0.id == budget.categoryID }?.name ?? budget.name,
          categoryID: budget.categoryID, dates: status.periodStart...status.periodEnd,
          spent: spent, available: available, remaining: remaining,
          fraction: limit > 0 ? Self.double(status.spent) / limit : (status.spent.isPositive ? 2 : 0))
      }
      .sorted { $0.fraction > $1.fraction }
  }

  /// The `count` latest active transactions up to `today`, newest first, in one pass (no full
  /// sort). What is dated later hasn't happened: a two-year plan would fill the list (#284).
  static func latest(
    _ count: Int, of transactions: [LedgerTransactionSnapshot], through today: SourceLocalDate
  ) -> [LedgerTransactionSnapshot] {
    func when(_ t: LedgerTransactionSnapshot) -> SourceLocalDateTime {
      t.currentRevision.draft.occurredAt.localDateTime
    }
    var kept: [LedgerTransactionSnapshot] = []
    kept.reserveCapacity(count + 1)
    for transaction in transactions where transaction.currentRevision.lifecycle == .active {
      if when(transaction).date > today { continue }
      if kept.count == count, let last = kept.last, when(transaction) <= when(last) { continue }
      let index = kept.firstIndex { when(transaction) > when($0) } ?? kept.endIndex
      kept.insert(transaction, at: index)
      if kept.count > count { kept.removeLast() }
    }
    return kept
  }

  static func recentLine(
    _ transaction: LedgerTransactionSnapshot, categories: [String: String], accounts: [String: String]
  ) -> RecentLine? {
    let draft = transaction.currentRevision.draft
    guard let first = draft.movement.first else { return nil }
    let category = draft.reportCategoryID.flatMap { categories[$0] }
    let account = accounts[first.accountID] ?? "Account"
    let note = draft.note?.trimmingCharacters(in: .whitespacesAndNewlines)
    switch draft.kind {
    case .transfer:
      let destination = draft.effects.dropFirst().first.flatMap { accounts[$0.accountID] }
      let from = draft.effects.first { $0.direction == .decrease }.flatMap { accounts[$0.accountID] }
      let to = draft.effects.first { $0.direction == .increase }.flatMap { accounts[$0.accountID] }
      return RecentLine(
        id: transaction.id, title: note.flatMap { $0.isEmpty ? nil : $0 } ?? "Transfer",
        detail: "\(from ?? account) → \(to ?? destination ?? account)",
        day: draft.occurredAt.localDateTime.date, amount: first.amount, sign: .never,
        isIncome: false, category: nil, kind: draft.kind)
    default:
      guard
        let signed = try? draft.effects.reduce(ExactDecimal("0"), { total, effect in
          switch effect.direction {
          case .increase: try total.adding(effect.amount.amount)
          case .decrease: try total.subtracting(effect.amount.amount)
          }
        }),
        let amount = try? CurrencyAmount(unitCode: first.amount.unitCode, amount: signed)
      else { return nil }
      let title = note.flatMap { $0.isEmpty ? nil : $0 } ?? category ?? draft.kindName.capitalized
      let detail = [category == title ? nil : category, account].compactMap { $0 }.joined(separator: " · ")
      return RecentLine(
        id: transaction.id, title: title, detail: detail, day: draft.occurredAt.localDateTime.date,
        amount: amount, sign: .always, isIncome: signed.isPositive, category: category, kind: draft.kind,
        isRefund: draft.isRefund)
    }
  }

  /// How much of `total` a category is, from 0 to 1. A category refunded more than it cost has
  /// no share, and can leave another one larger than the total.
  static func share(_ amount: ExactDecimal, of total: Double) -> Double {
    total > 0 ? min(max(double(amount) / total, 0), 1) : 0
  }

  static func double(_ value: ExactDecimal) -> Double { Double(value.description) ?? 0 }
}
