import Foundation
import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

/// The figures behind Budgets, Installments and Tags (`PlanningInsights`).
@Suite("Planning insights")
struct PlanningInsightsTests {
  private static let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
  private static let account = String(repeating: "a", count: 64)
  private static let food = String(repeating: "c", count: 64)
  private static let rent = String(repeating: "d", count: 64)
  private static let laptop = String(repeating: "e", count: 64)

  private static let cash = try! LedgerAccount(
    id: account, name: "Cash", currencyUnit: "INR", origin: origin)

  private static func date(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
    try SourceLocalDate(year: year, month: month, day: day)
  }

  private static func money(_ amount: String, _ unit: String = "INR") throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: unit, amount: ExactDecimal(amount))
  }

  private static func spend(
    _ n: Int, _ amount: String, on day: SourceLocalDate, category: String? = food,
    unit: String = "INR", kind: LedgerTransactionKind = .expense,
    lifecycle: LedgerLifecycleState = .active, plan: String? = nil, account: String = account,
    refund: Bool = false
  ) throws -> LedgerTransactionSnapshot {
    let transactionID = try StableLedgerID.transaction(
      origin: origin, localKey: String(format: "%064x", n))
    let when = try SourceTemporal(startOf: day, in: SourceTimeZone(fixedOffsetSeconds: 0))
    let draft: LedgerTransactionDraft
    if refund {
      draft = try .refund(
        money(amount, unit), into: account, categoryID: category, occurredAt: when, origin: origin)
    } else {
      draft = try LedgerTransactionDraft(
        effects: [
          try .init(
            accountID: account, direction: kind == .income ? .increase : .decrease,
            amount: money(amount, unit))
        ], categoryID: category, kind: kind, occurredAt: when,
        sourceLiterals: plan.map {
          [try! LedgerSourceLiteral(field: "installment.planID", literal: $0)]
        } ?? [], origin: origin)
    }
    return try LedgerTransactionSnapshot(
      id: transactionID,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
        transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
        lifecycle: lifecycle, createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static func category(
    _ id: String, _ name: String, parent: String? = nil, hidden: Bool = false
  ) throws -> LedgerCategory {
    try LedgerCategory(
      id: id, name: name, kind: .expense, origin: origin, parentID: parent, hidden: hidden)
  }

  @Test("daily spending covers every day of the period and only what the budgets watch")
  func dailySpending() throws {
    let days = PlanningInsights.spendingByDay(
      categoryIDs: [Self.food], unit: "INR", from: try Self.date(2026, 10, 1),
      through: try Self.date(2026, 10, 31),
      transactions: [
        try Self.spend(1, "100.50", on: Self.date(2026, 10, 1)),
        try Self.spend(2, "20.25", on: Self.date(2026, 10, 1)),
        try Self.spend(3, "7", on: Self.date(2026, 10, 31)),
        try Self.spend(4, "9", on: Self.date(2026, 11, 1)),
        try Self.spend(5, "9", on: Self.date(2026, 10, 2), category: Self.rent),
        try Self.spend(6, "9", on: Self.date(2026, 10, 2), unit: "USD"),
        try Self.spend(7, "9", on: Self.date(2026, 10, 2), lifecycle: .tombstoned),
        try Self.spend(8, "9", on: Self.date(2026, 10, 2), kind: .income),
      ], accounts: [Self.cash])
    let first = try ExactDecimal("120.75")
    let last = try ExactDecimal("7")
    let zero = try ExactDecimal("0")
    let end = try Self.date(2026, 10, 31)
    #expect(days.map(\.number) == Array(1...31))
    #expect(days.first?.spent == first)
    #expect(days.dropFirst().dropLast().allSatisfy { $0.spent == zero })
    #expect(days.last?.spent == last)
    #expect(days.last?.date == end)
  }

  @Test("a yearly period has no day-by-day chart")
  func yearlyPeriodHasNoDailyChart() throws {
    let days = PlanningInsights.spendingByDay(
      categoryIDs: [Self.food], unit: "INR", from: try Self.date(2026, 1, 1),
      through: try Self.date(2026, 12, 31), transactions: [], accounts: [Self.cash])
    #expect(days.isEmpty)
  }

  @Test("the suggestion is the costliest regular category that has no budget")
  func suggestion() throws {
    let transactions = [
      // Rent: three months. The laptop cost more but only once.
      try Self.spend(1, "24000", on: Self.date(2026, 8, 3), category: Self.rent),
      try Self.spend(2, "24000", on: Self.date(2026, 9, 3), category: Self.rent),
      try Self.spend(3, "24001", on: Self.date(2026, 10, 3), category: Self.rent),
      try Self.spend(4, "150000", on: Self.date(2026, 9, 9), category: Self.laptop),
      try Self.spend(5, "900", on: Self.date(2026, 9, 9)),
      try Self.spend(6, "900", on: Self.date(2026, 10, 9)),
      // This month is not over, so it never counts.
      try Self.spend(7, "99999", on: Self.date(2026, 11, 1), category: Self.rent),
    ]
    let categories = [
      try Self.category(Self.food, "Food"), try Self.category(Self.rent, "Rent"),
      try Self.category(Self.laptop, "Computers"),
    ]
    let today = try Self.date(2026, 11, 5)
    let suggestion = PlanningInsights.budgetSuggestion(
      budgets: [], accounts: [Self.cash], categories: categories,
      transactions: transactions, unit: "INR", today: today)
    let expected = try Self.money("24001")
    #expect(suggestion?.categoryName == "Rent")
    #expect(suggestion?.monthly == expected)

    let rentBudget = try LedgerBudget(
      id: String(repeating: "b", count: 64), origin: Self.origin, name: "Rent", categoryID: Self.rent,
      amount: Self.money("25000"), period: .monthly, rollover: false, start: Self.date(2026, 8, 1))
    let next = PlanningInsights.budgetSuggestion(
      budgets: [rentBudget], accounts: [Self.cash], categories: categories,
      transactions: transactions, unit: "INR", today: today)
    #expect(next?.categoryName == "Food")

    let none = PlanningInsights.budgetSuggestion(
      budgets: [rentBudget], accounts: [Self.cash],
      categories: [try Self.category(Self.food, "Food", hidden: true)],
      transactions: transactions, unit: "INR", today: today)
    #expect(none == nil)
  }

  @Test("the suggestion counts as a budget would: subcategories in, every account in (#192)")
  func suggestionCountsAsABudgetWould() throws {
    let snacks = String(repeating: "7", count: 64)
    let hidden = String(repeating: "8", count: 64)
    let categories = [
      try Self.category(Self.food, "Food"), try Self.category(snacks, "Snacks", parent: Self.food),
      try Self.category(Self.rent, "Rent"),
    ]
    let uncounted = try LedgerAccount(
      id: hidden, name: "Shared card", currencyUnit: "INR", origin: Self.origin,
      includeInTotals: false)
    let transactions = [
      // A phone's binary tail must not round the suggestion up by a whole rupee.
      try Self.spend(1, "600.00000000000582", on: Self.date(2026, 9, 3)),
      try Self.spend(2, "600", on: Self.date(2026, 10, 3)),
      try Self.spend(3, "150", on: Self.date(2026, 10, 4), category: snacks),
      try Self.spend(4, "100", on: Self.date(2026, 9, 5), account: hidden),
      try Self.spend(5, "100", on: Self.date(2026, 10, 5), account: hidden),
    ]
    let today = try Self.date(2026, 11, 5)
    let suggestion = PlanningInsights.budgetSuggestion(
      budgets: [], accounts: [Self.cash, uncounted], categories: categories,
      transactions: transactions, unit: "INR", today: today)
    // 1,550 over September and October: the ledger has no August to average over.
    let expected = try Self.money("775")
    #expect(suggestion?.categoryName == "Food")
    #expect(suggestion?.monthly == expected)

    // With Food budgeted, its subcategory already has a limit, so nothing is left to suggest.
    let foodBudget = try LedgerBudget(
      id: String(repeating: "b", count: 64), origin: Self.origin, name: "Food",
      categoryID: Self.food, amount: Self.money("500"), period: .monthly, rollover: false,
      start: Self.date(2026, 8, 1))
    let more = try transactions + [Self.spend(6, "150", on: Self.date(2026, 9, 4), category: snacks)]
    let next = PlanningInsights.budgetSuggestion(
      budgets: [foodBudget], accounts: [Self.cash, uncounted], categories: categories,
      transactions: more, unit: "INR", today: today)
    #expect(next == nil)
  }

  @Test("categories are compared with their subcategories included (#192)")
  func suggestionRanksWholeCategories() throws {
    let snacks = String(repeating: "7", count: 64)
    let categories = [
      try Self.category(Self.food, "Food"), try Self.category(snacks, "Snacks", parent: Self.food),
      try Self.category(Self.rent, "Rent"),
    ]
    let rent = [
      try Self.spend(1, "500", on: Self.date(2026, 9, 1), category: Self.rent),
      try Self.spend(2, "500", on: Self.date(2026, 10, 1), category: Self.rent),
    ]
    let snacking = [
      try Self.spend(3, "450", on: Self.date(2026, 9, 2), category: snacks),
      try Self.spend(4, "450", on: Self.date(2026, 10, 2), category: snacks),
    ]
    // Food shows up in one month only by itself, and in two with its subcategory.
    let food = [try Self.spend(5, "600", on: Self.date(2026, 10, 3))]
    let today = try Self.date(2026, 11, 5)
    func suggestion(
      _ transactions: [LedgerTransactionSnapshot], budgets: [LedgerBudget] = []
    ) -> PlanningInsights.BudgetSuggestion? {
      PlanningInsights.budgetSuggestion(
        budgets: budgets, accounts: [Self.cash], categories: categories,
        transactions: transactions, unit: "INR", today: today)
    }
    let whole = suggestion(rent + snacking + food)
    let wholeAmount = try Self.money("750")
    #expect(whole?.categoryName == "Food")
    #expect(whole?.monthly == wholeAmount)

    // When all of it is in one subcategory, the subcategory is the better budget.
    let narrow = suggestion(snacking)
    #expect(narrow?.categoryName == "Snacks")

    // Spending that already has a limit does not push its parent up the list.
    let snacksBudget = try LedgerBudget(
      id: String(repeating: "b", count: 64), origin: Self.origin, name: "Snacks",
      categoryID: snacks, amount: Self.money("400"), period: .monthly, rollover: false,
      start: Self.date(2026, 8, 1))
    let limited = suggestion(rent + snacking + food, budgets: [snacksBudget])
    #expect(limited?.categoryName == "Rent")

    // A budget in another currency limits none of it.
    let dollars = try LedgerBudget(
      id: String(repeating: "c", count: 64), origin: Self.origin, name: "Food abroad",
      categoryID: Self.food, amount: Self.money("40", "USD"), period: .monthly, rollover: false,
      start: Self.date(2026, 8, 1))
    let unlimited = suggestion(rent + snacking + food, budgets: [dollars])
    #expect(unlimited?.categoryName == "Food")
  }

  @Test("tiny positive spending still rounds up to a whole unit")
  func tinyBudgetSuggestion() throws {
    let suggestion = PlanningInsights.budgetSuggestion(
      budgets: [], accounts: [Self.cash], categories: [try Self.category(Self.food, "Food")],
      transactions: [
        try Self.spend(1, "0.000000001", on: Self.date(2026, 9, 3)),
        try Self.spend(2, "0.000000001", on: Self.date(2026, 10, 3)),
      ], unit: "INR", today: try Self.date(2026, 11, 5))
    #expect(suggestion?.monthly == (try Self.money("1")))
  }

  @Test("the suggested amount is added up exactly, in any order (#192)")
  func suggestionAddsUpExactly() throws {
    let snacks = String(repeating: "7", count: 64)
    let lunch = String(repeating: "8", count: 64)
    let categories = [
      try Self.category(Self.food, "Food"), try Self.category(snacks, "Snacks", parent: Self.food),
      try Self.category(lunch, "Lunch", parent: Self.food),
    ]
    // Exactly 3.00. As binary fractions, 1.50 + 1.07 + 0.43 comes to a little more.
    let transactions = [
      // The ledger began in August, so three months are averaged.
      try Self.spend(9, "5", on: Self.date(2026, 8, 20), category: nil),
      try Self.spend(1, "0.75", on: Self.date(2026, 9, 3)),
      try Self.spend(2, "0.75", on: Self.date(2026, 10, 3)),
      try Self.spend(3, "1.07", on: Self.date(2026, 10, 4), category: snacks),
      try Self.spend(4, "0.43", on: Self.date(2026, 10, 5), category: lunch),
    ]
    let expected = try Self.money("1")
    for order in [transactions, transactions.reversed()] {
      let suggestion = PlanningInsights.budgetSuggestion(
        budgets: [], accounts: [Self.cash], categories: categories,
        transactions: order, unit: "INR", today: try Self.date(2026, 11, 5))
      #expect(suggestion?.monthly == expected)
    }
  }

  @MainActor
  @Test("a budget inside another budget's category is not added to the totals twice (#192)")
  func nestedBudgetsAreCountedOnce() throws {
    let snacks = String(repeating: "7", count: 64)
    let categories = [
      try Self.category(Self.food, "Food"), try Self.category(snacks, "Snacks", parent: Self.food),
      try Self.category(Self.rent, "Rent"),
    ]
    let transactions = [
      try Self.spend(1, "100", on: Self.date(2026, 10, 3)),
      try Self.spend(2, "50", on: Self.date(2026, 10, 4), category: snacks),
      try Self.spend(3, "900", on: Self.date(2026, 10, 5), category: Self.rent),
    ]
    let today = try Self.date(2026, 10, 10)
    func standing(_ seed: Character, _ name: String, _ category: String, _ limit: String) throws
      -> (budget: LedgerBudget, status: LedgerBudgetStatus)
    {
      let budget = try LedgerBudget(
        id: String(repeating: seed, count: 64), origin: Self.origin, name: name,
        categoryID: category, amount: Self.money(limit), period: .monthly, rollover: false,
        start: Self.date(2026, 10, 1))
      let status = try budget.status(
        on: today, transactions: transactions, accounts: [Self.cash], categories: categories)
      return (budget, try #require(status))
    }
    let all = [
      try standing("1", "Snacks", snacks, "80"), try standing("2", "Food", Self.food, "400"),
      try standing("3", "Rent", Self.rent, "1000"),
    ]
    let summary = try #require(BudgetsView.summary(of: all, categories: categories, today: today))
    let spent = try Self.money("1050")
    let available = try Self.money("1400")
    #expect(summary.spent == spent)
    #expect(summary.available == available)
    #expect(summary.segments.map(\.name) == ["Food", "Rent"])
    #expect(summary.categoryIDs == [Self.food, snacks, Self.rent])
    #expect(
      summary.insideLine == "1 budget is inside another one's category, so it is listed but not added in")
    // Without the one inside Food there is nothing to explain.
    let apart = BudgetsView.summary(of: Array(all.dropFirst()), categories: categories, today: today)
    #expect(try #require(apart).insideLine == nil)
  }

  @MainActor
  @Test("a weekly and a monthly budget on one category count its spending once")
  func summaryCountsSpendingOnce() throws {
    let today = try Self.date(2026, 10, 10)
    let transactions = [try Self.spend(1, "60", on: Self.date(2026, 10, 9))]
    let categories = [try Self.category(Self.food, "Food")]
    let all = try [("1", 7 as Int?, "100"), ("2", nil, "400")].map { seed, days, limit in
      let budget = try LedgerBudget(
        id: String(repeating: seed, count: 64), origin: Self.origin, name: "Food \(seed)",
        categoryID: Self.food, amount: Self.money(limit), period: .monthly, cycleDays: days,
        rollover: false, start: Self.date(2026, 10, 1))
      return (
        budget: budget,
        status: try #require(
          try budget.status(
            on: today, transactions: transactions, accounts: [Self.cash], categories: categories)))
    }
    let summary = try #require(BudgetsView.summary(of: all, categories: categories, today: today))
    let spent = try Self.money("60")
    let available = try Self.money("400")
    #expect(summary.spent == spent)
    #expect(summary.available == available)
    #expect(summary.overLimitLine == nil)
    #expect(summary.insideLine == nil)
  }

  @MainActor
  @Test("the headline says when a budget it leaves out is over its limit")
  func summaryNamesOverspentBudgets() throws {
    let today = try Self.date(2026, 10, 10)
    let transactions = [try Self.spend(1, "120", on: Self.date(2026, 10, 9))]
    let categories = [try Self.category(Self.food, "Food")]
    func summary(_ budgets: [(seed: String, days: Int?, limit: String)]) throws
      -> BudgetsView.Summary
    {
      let all = try budgets.map { item in
        let budget = try LedgerBudget(
          id: String(repeating: item.seed, count: 64), origin: Self.origin, name: item.seed,
          categoryID: Self.food, amount: Self.money(item.limit), period: .monthly,
          cycleDays: item.days, rollover: false, start: Self.date(2026, 10, 1))
        return (
          budget: budget,
          status: try #require(
            try budget.status(
              on: today, transactions: transactions, accounts: [Self.cash],
              categories: categories))
        )
      }
      return try #require(BudgetsView.summary(of: all, categories: categories, today: today))
    }
    let weekly = try summary([("1", 7, "100"), ("2", nil, "400")])
    let left = try Self.money("280")
    #expect(weekly.headline == left)
    #expect(!weekly.isOver)
    #expect(weekly.overLimitLine == "1 budget below is over its limit")

    // Two as long: the smaller limit counts, whichever was made first.
    let over = try Self.money("20")
    for limits in [("100", "400"), ("400", "100")] {
      let equal = try summary([("1", nil, limits.0), ("2", nil, limits.1)])
      #expect(equal.headline == over)
      #expect(equal.isOver)
      #expect(equal.overLimitLine == nil)
    }
  }

  @Test("a new goal or category goes last, also after the largest order there is")
  func nextOrder() {
    #expect(FormText.nextOrder([]) == 0)
    #expect(FormText.nextOrder([4, 2]) == 5)
    #expect(FormText.nextOrder([Int.max, 2]) == Int.max)
  }

  @MainActor
  @Test("a budget with a tiny limit shows a share instead of stopping the app")
  func tinyLimit() throws {
    let budget = try LedgerBudget(
      id: String(repeating: "1", count: 64), origin: Self.origin, name: "Food",
      categoryID: Self.food, amount: Self.money("0.000000000000000001"), period: .monthly,
      rollover: false, start: Self.date(2026, 10, 1))
    for (refund, share) in [(false, "999999%"), (true, "-999999%")] {
      let entry = try Self.spend(1, "60", on: Self.date(2026, 10, 9), refund: refund)
      let status = try #require(
        try budget.status(
          on: Self.date(2026, 10, 10), transactions: [entry], accounts: [Self.cash],
          categories: [Self.category(Self.food, "Food")]))
      #expect(BudgetsView.percent(status) == share)
    }
  }

  @Test("a goal's share is exact and only reaches 100% when the goal does")
  func goalShare() throws {
    let day = try Self.date(2026, 10, 10)
    for (saved, expected) in [
      ("29", "29%"), ("57", "57%"), ("58", "58%"), ("99.99", "99%"), ("0", "0%"), ("100", "100%"),
    ] {
      let goal = try LedgerGoal(
        id: String(repeating: "1", count: 64), origin: Self.origin, name: "Trip",
        accountID: Self.cash.id, amount: Self.money("100"))
      let progress = try LedgerGoalProgress.progress(
        of: [goal], balances: [Self.cash.id: Self.money(saved)], on: day)
      #expect(progress.map(GoalText.percent) == [expected])
    }
  }

  @Test("the three months before January reach into last year")
  func suggestionAcrossTheYear() throws {
    let suggestion = PlanningInsights.budgetSuggestion(
      budgets: [], accounts: [Self.cash], categories: [try Self.category(Self.food, "Food")],
      transactions: [
        try Self.spend(1, "300", on: Self.date(2026, 11, 3)),
        try Self.spend(2, "300", on: Self.date(2026, 12, 3)),
      ], unit: "INR", today: try Self.date(2027, 1, 10))
    let expected = try Self.money("300")
    #expect(suggestion?.monthly == expected)
  }

  @Test("a young ledger's suggestion is averaged over the months it has")
  func suggestionInAYoungLedger() throws {
    let rent = [
      try Self.spend(1, "24000", on: Self.date(2026, 10, 3), category: Self.rent),
      try Self.spend(2, "24000", on: Self.date(2026, 11, 3), category: Self.rent),
      try Self.spend(3, "24000", on: Self.date(2026, 12, 3), category: Self.rent),
    ]
    func monthly(_ transactions: [LedgerTransactionSnapshot]) throws -> CurrencyAmount? {
      PlanningInsights.budgetSuggestion(
        budgets: [], accounts: [Self.cash], categories: [try Self.category(Self.rent, "Rent")],
        transactions: transactions, unit: "INR", today: try Self.date(2026, 12, 27))?.monthly
    }
    // October and November are whole; December is not over and never counts.
    let paid = try monthly(rent)
    let rentAmount = try Self.money("24000")
    #expect(paid == rentAmount)

    // An earlier salary means the ledger was already in use, so September counts as a month
    // without rent. An entry since deleted does not.
    let salary = try Self.spend(
      4, "90000", on: Self.date(2026, 9, 1), category: nil, kind: .income)
    let used = try monthly(rent + [salary])
    let overThree = try Self.money("16000")
    #expect(used == overThree)
    let deleted = try Self.spend(
      5, "10", on: Self.date(2026, 9, 1), category: nil, lifecycle: .tombstoned)
    let ignoring = try monthly(rent + [deleted])
    #expect(ignoring == rentAmount)

    // One whole month is not enough to tell a habit from a one-off.
    let tooYoung = try monthly(Array(rent.dropFirst()))
    #expect(tooYoung == nil)
  }

  @Test("installments count the payments dated so far and add up the rest exactly")
  func installments() throws {
    let planID = String(repeating: "f", count: 64)
    let plan = try LedgerInstallmentPlan(
      id: planID, origin: Self.origin, accountID: Self.account, categoryID: Self.laptop,
      principal: Self.money("100.00"), occurrenceCount: 3)
    let entries = [
      try Self.spend(1, "33.33", on: Self.date(2026, 9, 5), category: Self.laptop, plan: planID),
      try Self.spend(2, "33.33", on: Self.date(2026, 10, 5), category: Self.laptop, plan: planID),
      try Self.spend(3, "33.34", on: Self.date(2026, 11, 5), category: Self.laptop, plan: planID),
    ]
    let today = try Self.date(2026, 10, 5)
    let progress = PlanningInsights.installmentProgress(plans: [plan], transactions: entries, today: today)
    let left = try Self.money("33.34")
    let next = try Self.date(2026, 11, 5)
    #expect(progress[planID]?.paid == 2)
    #expect(progress[planID]?.left == left)
    #expect(progress[planID]?.nextDate == next)
    #expect(PlanningInsights.installmentsLeft(plans: [plan], progress: progress) == left)

    // An entry is missing, so the amount left is unknown rather than guessed.
    let partial = PlanningInsights.installmentProgress(
      plans: [plan], transactions: Array(entries.dropLast()), today: today)
    #expect(partial[planID]?.left == nil)
    #expect(PlanningInsights.installmentsLeft(plans: [plan], progress: partial) == nil)
  }

  @Test("tag spending keeps currencies apart and measures against the largest tag")
  func tagSpending() throws {
    let trip = String(repeating: "2", count: 64)
    let work = String(repeating: "3", count: 64)
    let transactions = [
      try Self.spend(1, "100", on: Self.date(2026, 10, 1)),
      try Self.spend(2, "50", on: Self.date(2026, 10, 2)),
      try Self.spend(3, "999", on: Self.date(2026, 10, 3), unit: "USD"),
      try Self.spend(4, "999", on: Self.date(2026, 10, 4), kind: .income),
    ]
    let links = [
      transactions[0].currentRevision.id: try LedgerTagLinks([trip]),
      transactions[1].currentRevision.id: try LedgerTagLinks([trip, work]),
      transactions[2].currentRevision.id: try LedgerTagLinks([work]),
      transactions[3].currentRevision.id: try LedgerTagLinks([work]),
    ]
    let spending = PlanningInsights.tagSpending(transactions: transactions, revisionTags: links)
    let tripTotal = try Self.money("150")
    let workTotal = try Self.money("50")
    #expect(spending[trip]?.spent == tripTotal)
    #expect(spending[trip]?.share == 1)
    #expect(spending[trip]?.hasOtherCurrencies == false)
    #expect(spending[work]?.hasOtherCurrencies == true)
    #expect(spending[work]?.spent == workTotal)
    #expect(abs((spending[work]?.share ?? 0) - 1.0 / 3) < 1e-9)
  }
}
