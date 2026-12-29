import LedgerCore
import Testing

/// Card statements, savings goals and budgets that run in days (#174).
@Suite("Card statements, goals and budget cycles")
struct LedgerStatementsAndGoalsTests {
  let origin: LedgerOrigin

  init() throws {
    origin = try LedgerOrigin(id: String(repeating: "3", count: 64), label: "local")
  }

  private func account(
    _ key: Character, unit: String = "INR", lifecycle: LedgerLifecycleState = .active,
    variant: LedgerAccountVariant = .standard
  ) throws -> LedgerAccount {
    try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: String(repeating: key, count: 64)),
      name: "Account \(key)", currencyUnit: unit, origin: origin, lifecycle: lifecycle,
      variant: variant)
  }

  private func date(_ month: Int, _ day: Int, _ year: Int = 2026) throws -> SourceLocalDate {
    try SourceLocalDate(year: year, month: month, day: day)
  }

  private func decimal(_ literal: String) throws -> ExactDecimal { try ExactDecimal(literal) }

  private func entry(
    _ key: Character, _ account: LedgerAccount, _ literal: String,
    _ direction: LedgerEffectDirection = .decrease, on day: SourceLocalDate,
    category: String? = nil, lifecycle: LedgerLifecycleState = .active
  ) throws -> LedgerTransactionSnapshot {
    let draft = try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: account.id, direction: direction,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(literal)))
      ], categoryID: category, kind: direction == .increase ? .income : .expense,
      occurredAt: SourceTemporal(startOf: day, in: SourceTimeZone(fixedOffsetSeconds: 19_800)),
      origin: origin)
    let id = try StableLedgerID.transaction(
      origin: origin, localKey: String(repeating: key, count: 64))
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil, draft: draft, lifecycle: lifecycle,
        createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  @Test("a card says what its statement asks for apart from what was spent since")
  func statementAndSpendingSince() throws {
    let card = try account("a", variant: .overdraft)
    let statement = try LedgerAccountStatement(accountID: card.id, closingDay: 5, dueDay: 25)
    var entries = [
      try entry("1", card, "900", on: date(2, 20)),
      try entry("2", card, "100", on: date(3, 5)),  // the closing day still counts
      try entry("3", card, "40", on: date(3, 6)),
      try entry("4", card, "5000", on: date(3, 7), lifecycle: .tombstoned),
      try entry("5", card, "60", on: date(3, 20)),  // after the day asked about
    ]
    let open = try #require(try statement.status(on: date(3, 10), account: card, transactions: entries))
    #expect(open.closedOn == (try date(3, 5)))
    #expect(open.dueOn == (try date(3, 25)))
    #expect(open.closesNext == (try date(4, 5)))
    #expect(open.statementAmount == (try decimal("1000")))
    #expect(open.payable == (try decimal("1000")))
    #expect(open.outstanding == (try decimal("1040")))
    #expect(open.unbilled == (try decimal("40")))
    #expect(!open.isOverdue && !open.isPaid)

    // Part paid: the rest is still due, then late.
    entries.append(try entry("6", card, "700", .increase, on: date(3, 11)))
    let part = try #require(try statement.status(on: date(3, 26), account: card, transactions: entries))
    #expect(part.payable == (try decimal("300")))
    #expect(part.outstanding == (try decimal("400")))
    #expect(part.isOverdue)
    #expect(!(try #require(try statement.status(on: date(3, 25), account: card, transactions: entries)).isOverdue))

    // Paid with some to spare: nothing is payable, and the rest lowers the next statement.
    entries.append(try entry("7", card, "350", .increase, on: date(3, 25)))
    let paid = try #require(try statement.status(on: date(3, 27), account: card, transactions: entries))
    #expect(paid.isPaid && !paid.isOverdue)
    #expect(paid.outstanding == (try decimal("50")))
    #expect(paid.unbilled == (try decimal("50")))
  }

  @Test("on its closing day a statement is still open, and short months use their last day")
  func closingDays() throws {
    let card = try account("a")
    let statement = try LedgerAccountStatement(accountID: card.id, closingDay: 31, dueDay: 15)
    let entries = [try entry("1", card, "10", on: date(2, 28))]
    let onClosing = try #require(try statement.status(on: date(2, 28), account: card, transactions: entries))
    #expect(onClosing.closedOn == (try date(1, 31)))
    #expect(onClosing.payable == (try decimal("0")))
    #expect(onClosing.unbilled == (try decimal("10")))
    let after = try #require(try statement.status(on: date(3, 1), account: card, transactions: entries))
    #expect(after.closedOn == (try date(2, 28)))
    #expect(after.dueOn == (try date(3, 15)))
    #expect(after.payable == (try decimal("10")))
    // Across the year.
    let january = try #require(try statement.status(on: date(1, 3), account: card, transactions: []))
    #expect(january.closedOn == (try date(12, 31, 2025)))
    #expect(january.dueOn == (try date(1, 15)))
  }

  @Test("a card in credit has nothing to pay, and a closed account has no statement")
  func creditAndClosed() throws {
    let card = try account("a")
    let statement = try LedgerAccountStatement(accountID: card.id, closingDay: 5, dueDay: 25)
    let credit = [try entry("1", card, "200", .increase, on: date(2, 1))]
    let status = try #require(try statement.status(on: date(3, 10), account: card, transactions: credit))
    #expect(status.isPaid)
    #expect(status.statementAmount == (try decimal("0")))
    #expect(status.outstanding == (try decimal("-200")))
    let closed = try account("a", lifecycle: .tombstoned)
    #expect(try statement.status(on: date(3, 10), account: closed, transactions: credit) == nil)
    #expect(try statement.status(on: date(3, 10), account: account("b"), transactions: []) == nil)
    #expect(throws: LedgerCommandError.invalidStatement) {
      try LedgerAccountStatement(accountID: card.id, closingDay: 0, dueDay: 25)
    }
    #expect(throws: LedgerCommandError.invalidStatement) {
      try LedgerAccountStatement(
        accountID: card.id, closingDay: 5, dueDay: 25, paymentAccountID: card.id)
    }
  }

  @Test("Upcoming lists an unpaid statement without counting it as spending")
  func upcomingStatement() throws {
    let card = try account("a")
    let statement = try LedgerAccountStatement(accountID: card.id, closingDay: 5, dueDay: 25)
    let entries = [try entry("1", card, "75", on: date(3, 1))]
    func upcoming(on day: SourceLocalDate, _ entries: [LedgerTransactionSnapshot]) throws
      -> LedgerUpcoming
    {
      let status = try statement.status(on: day, account: card, transactions: entries)
      return LedgerUpcoming(
        rules: [], installmentPlans: [], transactions: entries,
        statements: status.map { [$0] } ?? [], today: day)
    }
    let soon = try upcoming(on: date(3, 20), entries)
    let item = try #require(soon.days.first?.items.first)
    #expect(item.date == (try date(3, 25)))
    #expect(item.amount.amount == (try decimal("75")))
    #expect(item.source == .statement(accountID: card.id))
    #expect(!item.isOverdue)
    #expect(soon.totals.isEmpty)
    #expect(try upcoming(on: date(3, 28), entries).days.first?.items.first?.isOverdue == true)
    let paid = entries + [try entry("2", card, "75", .increase, on: date(3, 21))]
    #expect(try upcoming(on: date(3, 28), paid).days.isEmpty)
  }

  private func goal(
    _ key: Character, _ account: LedgerAccount, _ literal: String, order: Int = 0,
    target: SourceLocalDate? = nil, lifecycle: LedgerLifecycleState = .active
  ) throws -> LedgerGoal {
    try LedgerGoal(
      id: StableLedgerID.goal(origin: origin, localKey: String(repeating: key, count: 64)),
      origin: origin, name: "Goal \(key)", accountID: account.id,
      amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(literal)),
      target: target, displayOrder: order, lifecycle: lifecycle)
  }

  @Test("goals on one account share its balance in order, and never count it twice")
  func goalsShareABalance() throws {
    let savings = try account("a")
    let other = try account("b")
    let goals = [
      try goal("2", savings, "500", order: 1, target: date(6, 30)),
      try goal("1", savings, "1000", order: 0, target: date(2, 1)),
      try goal("3", other, "50"),
      try goal("4", savings, "10", order: 0, lifecycle: .tombstoned),
    ]
    let balances = [
      savings.id: try CurrencyAmount(unitCode: "INR", amount: decimal("1200")),
      other.id: try CurrencyAmount(unitCode: "INR", amount: decimal("-20")),
    ]
    let progress = try LedgerGoalProgress.progress(of: goals, balances: balances, on: date(3, 10))
    #expect(Set(progress.map(\.goal.name)) == ["Goal 1", "Goal 2", "Goal 3"])
    let byName = Dictionary(uniqueKeysWithValues: progress.map { ($0.goal.name, $0) })
    let first = try #require(byName["Goal 1"])
    #expect(first.isReached && first.isPastTarget && first.monthsLeft == nil)
    let second = try #require(byName["Goal 2"])
    #expect(second.saved == (try decimal("200")))
    #expect(second.remaining == (try decimal("300")))
    #expect(second.monthsLeft == 4)
    // An account that owes money has saved nothing.
    let third = try #require(byName["Goal 3"])
    #expect(third.saved == (try decimal("0")))
    #expect(third.monthsLeft == nil && !third.isPastTarget)
  }

  @Test("a goal in another currency takes nothing from the goals beside it")
  func aGoalInAnotherCurrency() throws {
    let savings = try account("a")
    let foreign = try LedgerGoal(
      id: StableLedgerID.budget(origin: origin, localKey: String(repeating: "7", count: 64)),
      origin: origin, name: "Foreign", accountID: savings.id,
      amount: CurrencyAmount(unitCode: "USD", amount: decimal("5")), displayOrder: 0)
    let own = try goal("1", savings, "100", order: 1)
    let progress = try LedgerGoalProgress.progress(
      of: [foreign, own],
      balances: [savings.id: CurrencyAmount(unitCode: "INR", amount: decimal("40"))],
      on: date(3, 10))
    #expect(progress.map(\.saved.description) == ["0", "40"])
  }

  private func budget(cycleDays: Int?, rollover: Bool, period: LedgerBudget.Period = .monthly)
    throws -> LedgerBudget
  {
    try LedgerBudget(
      id: StableLedgerID.budget(origin: origin, localKey: String(repeating: "9", count: 64)),
      origin: origin, name: "Food", categoryID: String(repeating: "f", count: 64),
      amount: CurrencyAmount(unitCode: "INR", amount: decimal("100")), period: period,
      cycleDays: cycleDays, rollover: rollover, start: date(3, 2))
  }

  @Test("a weekly budget starts again every seven days")
  func weeklyBudget() throws {
    let cash = try account("a")
    let food = try LedgerCategory(
      id: String(repeating: "f", count: 64), name: "Food", kind: .expense, origin: origin)
    let entries = [
      try entry("1", cash, "30", on: date(3, 8), category: food.id),
      try entry("2", cash, "45", on: date(3, 9), category: food.id),
    ]
    let weekly = try budget(cycleDays: 7, rollover: false)
    let first = try #require(
      try weekly.status(on: date(3, 8), transactions: entries, accounts: [cash], categories: [food]))
    #expect(first.periodStart == (try date(3, 2)))
    #expect(first.periodEnd == (try date(3, 8)))
    #expect(first.spent == (try decimal("30")))
    let second = try #require(
      try weekly.status(on: date(3, 9), transactions: entries, accounts: [cash], categories: [food]))
    #expect(second.periodStart == (try date(3, 9)))
    #expect(second.periodEnd == (try date(3, 15)))
    #expect(second.spent == (try decimal("45")))
    let carried = try #require(
      try budget(cycleDays: 7, rollover: true).status(
        on: date(3, 9), transactions: entries, accounts: [cash], categories: [food]))
    #expect(carried.carried == (try decimal("70")))
    #expect(throws: LedgerCommandError.invalidBudget) { try budget(cycleDays: 0, rollover: false) }
    #expect(throws: LedgerCommandError.invalidBudget) {
      try budget(cycleDays: 7, rollover: false, period: .yearly)
    }
  }
}
