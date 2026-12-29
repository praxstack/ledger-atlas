import Foundation
import LedgerCore

/// The figures behind the planning and tag screens: spending day by day against the budgets, the
/// next budget worth setting, what is left to pay on installments, and what each tag adds up to.
/// Pure reads of the ledger; amounts in different currencies are never added together.
enum PlanningInsights {
  // MARK: Spending day by day

  struct SpendingDay: Identifiable, Equatable, Sendable {
    let date: SourceLocalDate
    /// Place in the period, from 1.
    let number: Int
    let spent: ExactDecimal
    var id: Int { number }
  }

  /// One entry per day from `start` through `end` with what the categories cost in `unit`, on
  /// every account, as budgets count it.
  /// Empty when the period is longer than `maximumDays` (a yearly budget has no readable
  /// day-by-day chart) or a sum cannot be made.
  static func spendingByDay(
    categoryIDs: Set<String>, unit: String, from start: SourceLocalDate, through end: SourceLocalDate,
    transactions: [LedgerTransactionSnapshot], accounts: [LedgerAccount], maximumDays: Int = 31
  ) -> [SpendingDay] {
    let first = LedgerPeriodRule.days(from: start)
    let count = LedgerPeriodRule.days(from: end) - first + 1
    guard count > 0, count <= maximumDays, let zero = try? ExactDecimal("0") else { return [] }
    let counted = Set(accounts.map(\.id))
    var sums = [ExactDecimal](repeating: zero, count: count)
    for transaction in transactions {
      guard let expense = expense(of: transaction, on: counted), let categoryID = expense.categoryID,
        categoryIDs.contains(categoryID)
      else { continue }
      let index = LedgerPeriodRule.days(from: expense.day) - first
      guard sums.indices.contains(index) else { continue }
      for amount in expense.amounts where amount.unitCode == unit {
        guard let sum = try? sums[index].adding(amount.amount) else { return [] }
        sums[index] = sum
      }
    }
    return sums.enumerated().map { offset, spent in
      SpendingDay(date: LedgerPeriodRule.date(fromDays: first + offset), number: offset + 1, spent: spent)
    }
  }

  // MARK: The next budget

  struct BudgetSuggestion: Equatable, Sendable {
    let categoryID: String
    let categoryName: String
    /// What the category and its subcategories cost in an average month, rounded up to a whole
    /// unit: what a budget on it would count.
    let monthly: CurrencyAmount
  }

  /// The category without a budget that costs the most in an average month, over the three
  /// calendar months before `today`'s, its subcategories included. A younger ledger is averaged
  /// over the months it has, from the one with its first income or expense. The category must show
  /// up in at least two of them, so a one-off purchase is never suggested. Spending that a budget
  /// already watches has a limit, so it doesn't count towards the choice.
  static func budgetSuggestion(
    budgets: [LedgerBudget], accounts: [LedgerAccount], categories: [LedgerCategory],
    transactions: [LedgerTransactionSnapshot], unit: String, today: SourceLocalDate
  ) -> BudgetSuggestion? {
    // A budget only limits spending in its own currency.
    let budgeted = budgets.filter { $0.lifecycle == .active && $0.amount.unitCode == unit }
      .reduce(into: Set<String>()) { $0.formUnion($1.watchedCategoryIDs(in: categories)) }
    let counted = Set(accounts.map(\.id))
    let candidates = Dictionary(
      categories.filter { $0.lifecycle == .active && !$0.hidden && !budgeted.contains($0.id) }
        .map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    guard let zero = try? ExactDecimal("0") else { return nil }
    let tree = CategoryTree(categories)
    let thisMonth = today.year * 12 + today.month
    var firstMonth = thisMonth
    // A budget counts its subcategories, so each amount counts for its category and every one
    // above it. `whole` is what a budget there would count, `open` the part with no limit yet.
    var whole: [String: ExactDecimal] = [:]
    var open: [String: ExactDecimal] = [:]
    var months: [String: Set<Int>] = [:]
    for transaction in transactions {
      let revision = transaction.currentRevision
      let kind = revision.draft.reportKind
      if revision.lifecycle == .active, kind == .income || kind == .expense {
        let day = revision.draft.occurredAt.localDay
        firstMonth = min(firstMonth, day.year * 12 + day.month)
      }
      guard let expense = expense(of: transaction, on: counted), let categoryID = expense.categoryID
      else { continue }
      let month = expense.day.year * 12 + expense.day.month
      guard (thisMonth - 3..<thisMonth).contains(month) else { continue }
      let path = tree.path(to: categoryID).map(\.id)
      for amount in expense.amounts where amount.unitCode == unit {
        for id in path {
          guard let sum = try? (whole[id] ?? zero).adding(amount.amount) else { return nil }
          whole[id] = sum
          guard !budgeted.contains(categoryID) else { continue }
          guard let left = try? (open[id] ?? zero).adding(amount.amount) else { return nil }
          open[id] = left
          if amount.amount > zero { months[id, default: []].insert(month) }
        }
      }
    }
    let regular = open.filter {
      candidates[$0.key] != nil && (months[$0.key]?.count ?? 0) >= 2 && $0.value > zero
    }
    // A category that only spends through one subcategory ties with it: the subcategory wins.
    // Other ties fall back to the identifier, so the suggestion never flickers.
    let ranked = regular.map { (id: $0.key, cost: $0.value, depth: tree.path(to: $0.key).count) }
    let top = ranked.max { lhs, rhs in
      if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
      return lhs.depth != rhs.depth ? lhs.depth < rhs.depth : lhs.id > rhs.id
    }
    guard let top, let name = candidates[top.id], let total = whole[top.id], total > zero else {
      return nil
    }
    let shown = total.withoutBinaryNoise
    guard let averaged = try? ExactDecimal(String(min(thisMonth - firstMonth, 3))),
      let monthly = try? (shown.isPositive ? shown : total).divided(
        by: averaged, scale: 0, rounding: .ceiling),
      let amount = try? CurrencyAmount(unitCode: unit, amount: monthly)
    else { return nil }
    return BudgetSuggestion(categoryID: top.id, categoryName: name, monthly: amount)
  }

  // MARK: Installments

  struct InstallmentProgress: Equatable, Sendable {
    /// Payments dated today or earlier, or the count the plan itself carries when that is higher.
    let paid: Int
    let total: Int
    /// The payments still to come; nil when the plan's entries are not all in the ledger.
    let left: CurrencyAmount?
    let nextDate: SourceLocalDate?

    var fraction: Double { total > 0 ? min(Double(paid) / Double(total), 1) : 0 }
  }

  /// Where each plan stands on `today`, read from the dated entries the plan created.
  static func installmentProgress(
    plans: [LedgerInstallmentPlan], transactions: [LedgerTransactionSnapshot], today: SourceLocalDate
  ) -> [String: InstallmentProgress] {
    var entries: [String: [(day: SourceLocalDate, amounts: [CurrencyAmount])]] = [:]
    for transaction in transactions {
      guard let expense = expense(of: transaction) else { continue }
      for literal in transaction.currentRevision.draft.sourceLiterals
      where literal.field == "installment.planID" {
        entries[literal.literal, default: []].append((expense.day, expense.amounts))
      }
    }
    var result: [String: InstallmentProgress] = [:]
    for plan in plans {
      let own = entries[plan.id] ?? []
      let coming = own.filter { $0.day > today }
      var left: CurrencyAmount?
      if own.count == plan.occurrenceCount, var sum = try? ExactDecimal("0") {
        var complete = true
        for amount in coming.flatMap(\.amounts) {
          guard amount.unitCode == plan.principal.unitCode, let next = try? sum.adding(amount.amount) else {
            complete = false
            break
          }
          sum = next
        }
        if complete { left = try? CurrencyAmount(unitCode: plan.principal.unitCode, amount: sum) }
      }
      result[plan.id] = InstallmentProgress(
        paid: min(max(own.count - coming.count, plan.completedCount), plan.occurrenceCount),
        total: plan.occurrenceCount, left: left, nextDate: coming.map(\.day).min())
    }
    return result
  }

  /// What is left across the active plans in the currency most of them use; nil when any of
  /// those plans has no figure, so a partial sum is never shown as the whole.
  static func installmentsLeft(
    plans: [LedgerInstallmentPlan], progress: [String: InstallmentProgress]
  ) -> CurrencyAmount? {
    let active = plans.filter { $0.lifecycle == .active }
    let byUnit = Dictionary(grouping: active, by: \.principal.unitCode)
    guard let lead = byUnit.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) }),
      var sum = try? ExactDecimal("0")
    else { return nil }
    for plan in lead.value {
      guard let left = progress[plan.id]?.left, let next = try? sum.adding(left.amount) else { return nil }
      sum = next
    }
    return try? CurrencyAmount(unitCode: lead.key, amount: sum)
  }

  // MARK: Tags

  struct TagSpending: Equatable, Sendable {
    /// What the tag's expenses add up to in the currency tagged expenses use most.
    let spent: CurrencyAmount
    /// Its size next to the largest tag, 0...1.
    let share: Double
    /// The tag also has expenses in another currency, which `spent` leaves out.
    let hasOtherCurrencies: Bool
  }

  /// What each tag's live expenses cost. An expense with two tags counts under both, so these
  /// figures are never added up. Tags with no expense in the shared currency are left out.
  static func tagSpending(
    transactions: [LedgerTransactionSnapshot], revisionTags: [String: LedgerTagLinks]
  ) -> [String: TagSpending] {
    var sums: [String: [String: ExactDecimal]] = [:]
    var uses: [String: Int] = [:]
    for transaction in transactions {
      let tagIDs = revisionTags[transaction.currentRevision.id]?.tagIDs ?? []
      guard !tagIDs.isEmpty, let expense = expense(of: transaction) else { continue }
      for amount in expense.amounts {
        uses[amount.unitCode, default: 0] += 1
        for tagID in tagIDs {
          guard let running = sums[tagID]?[amount.unitCode] else {
            sums[tagID, default: [:]][amount.unitCode] = amount.amount
            continue
          }
          guard let sum = try? running.adding(amount.amount) else { return [:] }
          sums[tagID, default: [:]][amount.unitCode] = sum
        }
      }
    }
    guard let unit = uses.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return [:] }
    let spent = sums.compactMapValues { $0[unit] }
    let largest = spent.values.map { Double($0.description) ?? 0 }.max() ?? 0
    guard largest > 0 else { return [:] }
    var result: [String: TagSpending] = [:]
    for (tagID, value) in spent {
      guard let amount = try? CurrencyAmount(unitCode: unit, amount: value) else { continue }
      result[tagID] = TagSpending(
        spent: amount, share: max(0, (Double(value.description) ?? 0) / largest),
        hasOtherCurrencies: (sums[tagID]?.count ?? 0) > 1)
    }
    return result
  }

  // MARK: Reading an expense

  /// A live expense's day, category and amounts; nil for anything else. A refund counts as an
  /// expense with a negative amount. With `accountIDs`, only what those accounts paid.
  private static func expense(
    of transaction: LedgerTransactionSnapshot, on accountIDs: Set<String>? = nil
  )
    -> (day: SourceLocalDate, categoryID: String?, amounts: [CurrencyAmount])?
  {
    let revision = transaction.currentRevision
    guard revision.lifecycle == .active, revision.draft.reportKind == .expense else { return nil }
    return (
      revision.draft.occurredAt.localDay, revision.draft.reportCategoryID,
      revision.draft.effects.filter { accountIDs?.contains($0.accountID) != false }
        .compactMap {
          guard $0.direction == .increase else { return $0.amount }
          return (try? ExactDecimal("0").subtracting($0.amount.amount)).flatMap { [unit = $0.amount.unitCode] in
            try? CurrencyAmount(unitCode: unit, amount: $0)
          }
        }
    )
  }
}
