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

  private static func date(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
    try SourceLocalDate(year: year, month: month, day: day)
  }

  private static func money(_ amount: String, _ unit: String = "INR") throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: unit, amount: ExactDecimal(amount))
  }

  private static func spend(
    _ n: Int, _ amount: String, on day: SourceLocalDate, category: String? = food,
    unit: String = "INR", kind: LedgerTransactionKind = .expense,
    lifecycle: LedgerLifecycleState = .active, plan: String? = nil
  ) throws -> LedgerTransactionSnapshot {
    let transactionID = try StableLedgerID.transaction(
      origin: origin, localKey: String(format: "%064x", n))
    let draft = try LedgerTransactionDraft(
      effects: [
        try .init(
          accountID: account, direction: kind == .income ? .increase : .decrease,
          amount: money(amount, unit))
      ], categoryID: category, kind: kind,
      occurredAt: SourceTemporal(startOf: day, in: SourceTimeZone(fixedOffsetSeconds: 0)),
      sourceLiterals: plan.map { [try! LedgerSourceLiteral(field: "installment.planID", literal: $0)] } ?? [],
      origin: origin)
    return try LedgerTransactionSnapshot(
      id: transactionID,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
        transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
        lifecycle: lifecycle, createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static func category(_ id: String, _ name: String, hidden: Bool = false) throws -> LedgerCategory {
    try LedgerCategory(id: id, name: name, kind: .expense, origin: origin, hidden: hidden)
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
      ])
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
      through: try Self.date(2026, 12, 31), transactions: [])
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
      budgets: [], categories: categories, transactions: transactions, unit: "INR", today: today)
    let expected = try Self.money("24001")
    #expect(suggestion?.categoryName == "Rent")
    #expect(suggestion?.monthly == expected)

    let rentBudget = try LedgerBudget(
      id: String(repeating: "b", count: 64), origin: Self.origin, name: "Rent", categoryID: Self.rent,
      amount: Self.money("25000"), period: .monthly, rollover: false, start: Self.date(2026, 8, 1))
    let next = PlanningInsights.budgetSuggestion(
      budgets: [rentBudget], categories: categories, transactions: transactions, unit: "INR", today: today)
    #expect(next?.categoryName == "Food")

    let none = PlanningInsights.budgetSuggestion(
      budgets: [rentBudget], categories: [try Self.category(Self.food, "Food", hidden: true)],
      transactions: transactions, unit: "INR", today: today)
    #expect(none == nil)
  }

  @Test("the three months before January reach into last year")
  func suggestionAcrossTheYear() throws {
    let suggestion = PlanningInsights.budgetSuggestion(
      budgets: [], categories: [try Self.category(Self.food, "Food")],
      transactions: [
        try Self.spend(1, "300", on: Self.date(2026, 11, 3)),
        try Self.spend(2, "300", on: Self.date(2026, 12, 3)),
      ], unit: "INR", today: try Self.date(2027, 1, 10))
    let expected = try Self.money("200")
    #expect(suggestion?.monthly == expected)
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
