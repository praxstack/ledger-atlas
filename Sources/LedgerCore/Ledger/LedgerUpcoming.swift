import Foundation

/// What is due soon (#171): dates recurrence rules produce, installment payments already in the
/// ledger and card statements to pay, for the next days, grouped by day. Read-only: nothing here writes, marks paid or
/// changes how occurrences are generated.
public struct LedgerUpcoming: Equatable, Sendable {
  public static let defaultDays = 30

  public enum Source: Equatable, Hashable, Sendable {
    /// A date a recurrence rule produces.
    case recurrence(ruleID: String)
    /// One payment of an installment plan, already recorded as a dated entry.
    case installment(planID: String, transactionID: String)
    /// What a card's last statement still asks for. Paying it is a transfer.
    case statement(accountID: String)
  }

  public struct Item: Equatable, Sendable, Identifiable {
    public let date: SourceLocalDate
    public let kind: LedgerTransactionKind
    public let amount: CurrencyAmount
    public let accountID: String
    public let categoryID: String?
    public let source: Source
    /// A rule's date before today that has not been entered yet, or a statement not paid by its
    /// due day.
    public let isOverdue: Bool

    public var id: String {
      let day = LedgerUpcoming.literal(for: date)
      switch source {
      case .recurrence(let ruleID): return "recurrence:\(ruleID):\(day)"
      case .installment(_, let transactionID): return "installment:\(transactionID)"
      case .statement(let accountID): return "statement:\(accountID):\(day)"
      }
    }
  }

  public struct Day: Equatable, Sendable, Identifiable {
    public let date: SourceLocalDate
    public let items: [Item]
    public var id: SourceLocalDate { date }
  }

  /// The person's calendar day the list was made for.
  public let today: SourceLocalDate
  /// How many days ahead the list looks, today included.
  public let daysAhead: Int
  /// Overdue days first (oldest first), then today and the days ahead.
  public let days: [Day]
  /// Income and expense of every listed item, per currency. Card statements are left out: what
  /// they ask for was already spent.
  public let totals: [LedgerBrowseTotal]
  /// Overdue dates older than the look-back window, left out of `days`.
  public let olderOverdueCount: Int

  public var items: [Item] { days.flatMap(\.items) }
  public var isEmpty: Bool { days.isEmpty }
  public var overdueCount: Int { items.filter(\.isOverdue).count }

  /// - Parameters:
  ///   - today: the person's calendar day.
  ///   - days: how far ahead to look; today counts as the first day.
  ///   - lookBackDays: how far back an overdue rule date is still listed.
  public init(
    rules: [LedgerRecurrenceRule], installmentPlans: [LedgerInstallmentPlan],
    transactions: [LedgerTransactionSnapshot], statements: [LedgerStatementStatus] = [],
    today: SourceLocalDate, days: Int = defaultDays, lookBackDays: Int = defaultDays
  ) {
    let ahead = max(1, days)
    let end = (try? LedgerSchedule.addingDays(ahead - 1, to: today)) ?? today
    let lookBackStart = (try? LedgerSchedule.addingDays(-max(0, lookBackDays), to: today)) ?? today

    let entered = Self.enteredDates(in: transactions)
    var installmentEntries: [String: [LedgerTransactionSnapshot]] = [:]
    for transaction in transactions {
      let draft = transaction.currentRevision.draft
      let isOpen = transaction.currentRevision.lifecycle == .active
      for literal in draft.sourceLiterals {
        if literal.field == "installment.planID", isOpen {
          installmentEntries[literal.literal, default: []].append(transaction)
        }
      }
    }

    var items: [Item] = []
    var olderOverdue = 0
    for rule in rules where rule.lifecycle == .active && !rule.paused {
      // A rule that cannot list its dates (one past the generation limits) is left out rather
      // than guessed at.
      guard let dates = try? LedgerSchedule.dates(for: rule, through: end) else { continue }
      let done = entered[rule.id] ?? []
      for date in dates {
        // A date already entered (by "Generate through today" or a later one) is done, whether
        // it is past, today or ahead.
        if done.contains(date) { continue }
        let overdue = date < today
        if overdue, date < lookBackStart {
          olderOverdue += 1
          continue
        }
        items.append(
          Item(
            date: date, kind: rule.kind, amount: rule.amount, accountID: rule.accountID,
            categoryID: rule.categoryID, source: .recurrence(ruleID: rule.id),
            isOverdue: overdue))
      }
    }
    for plan in installmentPlans where plan.lifecycle == .active {
      for transaction in installmentEntries[plan.id] ?? [] {
        let draft = transaction.currentRevision.draft
        let date = draft.occurredAt.localDay
        guard date >= today, date <= end, let effect = draft.effects.first else { continue }
        items.append(
          Item(
            date: date, kind: draft.kind, amount: effect.amount, accountID: effect.accountID,
            categoryID: draft.categoryID,
            source: .installment(planID: plan.id, transactionID: transaction.id),
            isOverdue: false))
      }
    }
    // One still unpaid from last month is never more than a month old, so it is always listed.
    for status in statements where !status.isPaid && status.dueOn <= end {
      guard let amount = try? CurrencyAmount(unitCode: status.unitCode, amount: status.payable)
      else { continue }
      items.append(
        Item(
          date: status.dueOn, kind: .transfer, amount: amount, accountID: status.accountID,
          categoryID: nil, source: .statement(accountID: status.accountID),
          isOverdue: status.isOverdue))
    }

    items.sort { lhs, rhs in lhs.date != rhs.date ? lhs.date < rhs.date : lhs.id < rhs.id }
    var grouped: [Day] = []
    for item in items {
      if let last = grouped.last, last.date == item.date {
        grouped[grouped.count - 1] = Day(date: last.date, items: last.items + [item])
      } else {
        grouped.append(Day(date: item.date, items: [item]))
      }
    }
    self.today = today
    self.daysAhead = ahead
    self.days = grouped
    self.totals = Self.totals(items)
    self.olderOverdueCount = olderOverdue
  }

  /// Dates each rule has already been entered on, by rule ID, read from the entries it
  /// generated. An entry closed since still answers for its date: generating never brings it
  /// back, so listing the date again would leave it overdue for good (#270).
  public static func enteredDates(
    in transactions: [LedgerTransactionSnapshot]
  ) -> [String: Set<SourceLocalDate>] {
    var entered: [String: Set<SourceLocalDate>] = [:]
    for transaction in transactions {
      let draft = transaction.currentRevision.draft
      for literal in draft.sourceLiterals where literal.field == "recurrence.ruleID" {
        // An occurrence whose date was changed still stands for the date the rule gave it.
        let due =
          draft.sourceLiterals.first { $0.field == recurrenceDateField }
          .flatMap { date(fromLiteral: $0.literal) } ?? draft.occurredAt.localDay
        entered[literal.literal, default: []].insert(due)
      }
    }
    return entered
  }

  /// The literal a generated occurrence keeps once its date is changed: the date its rule gave
  /// it, as YYYY-MM-DD.
  public static let recurrenceDateField = "recurrence.date"

  public static func literal(for date: SourceLocalDate) -> String {
    String(format: "%04d-%02d-%02d", date.year, date.month, date.day)
  }

  static func date(fromLiteral literal: String) -> SourceLocalDate? {
    let parts = literal.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
    guard parts.count == 3, let year = parts[0], let month = parts[1], let day = parts[2]
    else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }

  private static func totals(_ items: [Item]) -> [LedgerBrowseTotal] {
    var sums: [String: (income: ExactDecimal?, expense: ExactDecimal?)] = [:]
    let zero = try! ExactDecimal("0")
    for item in items where item.kind != .transfer {
      var sum = sums[item.amount.unitCode] ?? (zero, zero)
      // A sum past the exact-decimal limits becomes nil and is shown as unavailable.
      if item.kind == .income {
        sum.income = sum.income.flatMap { try? $0.adding(item.amount.amount) }
      } else {
        sum.expense = sum.expense.flatMap { try? $0.adding(item.amount.amount) }
      }
      sums[item.amount.unitCode] = sum
    }
    return sums.keys.sorted().map {
      LedgerBrowseTotal(unitCode: $0, income: sums[$0]!.income, expense: sums[$0]!.expense)
    }
  }
}
