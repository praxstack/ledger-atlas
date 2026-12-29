import CryptoKit
import Foundation
import LedgerCore

/// What a form holds once it is read: what to save, or what is wrong with it, in words (#273).
enum FormReading<Value> {
  case value(Value)
  case problem(String)
}

extension FormReading: Equatable where Value: Equatable {}

enum FormText {
  static func trimmed(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// The place after the last one, for something new. A ledger from an edited package can already
  /// use the largest number there is.
  static func nextOrder(_ orders: [Int]) -> Int {
    min(orders.max() ?? -1, Int.max - 1) + 1
  }

  static let chooseAccount = "Choose an account."
  static let notSaved = "Not saved. Check the form and try again; everything you typed is still here."

  /// `notSaved`, or the Mac's own reason when the form isn't what is wrong.
  static func notSaved(for error: any Error) -> String {
    let reason = LedgerJourney.failureMessage(for: error, otherwise: "")
    return reason.isEmpty ? notSaved : "Not saved; everything you typed is still here." + reason
  }
}

/// Local keys for things made on this Mac.
enum NativeKey {
  /// A form keeps one submission ID, so saving it again after a failure is the same thing.
  static func key(_ prefix: String, _ submissionID: String) -> String {
    digest("ledger-atlas/\(prefix)/\(submissionID)")
  }

  static func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

// MARK: - Recurring rules

extension LedgerRecurrenceRule {
  /// This rule with only the named parts changed.
  func changing(
    paused: Bool? = nil, skippedDates: [SourceLocalDate]? = nil,
    lifecycle: LedgerLifecycleState? = nil
  ) -> LedgerRecurrenceRule? {
    try? LedgerRecurrenceRule(
      id: id, origin: origin, accountID: accountID, categoryID: categoryID, kind: kind,
      amount: amount, frequency: frequency, interval: interval, dayOfMonth: dayOfMonth,
      timeZone: timeZone, start: start, until: until, paused: paused ?? self.paused,
      skippedDates: skippedDates ?? self.skippedDates, lifecycle: lifecycle ?? self.lifecycle)
  }

  /// The first date on or after `day` the rule gives that is neither skipped nor in `entered`.
  /// Nil once the rule has ended, unless `ignoringEnd`.
  func nextDate(
    onOrAfter day: SourceLocalDate, entered: Set<SourceLocalDate>, ignoringEnd: Bool = false
  ) -> SourceLocalDate? {
    let done = entered.union(skippedDates)
    for index in firstIndex(near: day)..<LedgerSchedule.maximumOccurrences {
      guard
        let date = try? LedgerSchedule.occurrence(
          index, from: start, frequency: frequency, interval: interval, dayOfMonth: dayOfMonth)
      else { return nil }
      if !ignoringEnd, let until, date > until { return nil }
      if date >= day, !done.contains(date) { return date }
    }
    return nil
  }

  /// The oldest date not entered yet, which may be in the past.
  func nextUnentered(_ entered: Set<SourceLocalDate>, ignoringEnd: Bool = false) -> SourceLocalDate?
  {
    nextDate(onOrAfter: start, entered: entered, ignoringEnd: ignoringEnd)
  }

  /// An occurrence index just before `day`, so `nextDate` skips the rule's history instead of
  /// walking it from the start.
  private func firstIndex(near day: SourceLocalDate) -> Int {
    let steps: Int
    switch frequency {
    case .monthly:
      steps = ((day.year - start.year) * 12 + day.month - start.month) / interval
    case .yearly:
      steps = (day.year - start.year) / interval
    case .daily, .weekly:
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
      guard
        let from = calendar.date(
          from: DateComponents(year: start.year, month: start.month, day: start.day)),
        let to = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)),
        let days = calendar.dateComponents([.day], from: from, to: to).day
      else { return 0 }
      steps = (frequency == .weekly ? days / 7 : days) / interval
    }
    return min(max(0, steps - 1), LedgerSchedule.maximumOccurrences - 1)
  }
}

/// The recurring rule form, as typed. The same form makes a rule and changes one (#272).
struct RecurrenceFields: Equatable {
  private let submissionID = UUID().uuidString
  var kind: LedgerEntryType = .expense
  var accountID: String
  var categoryID: String?
  var amount = ""
  var frequency: LedgerRecurrenceFrequency = .monthly
  var interval = 1
  /// The first date of a new rule, or the next date of one that is changed.
  var day: SourceLocalDate
  /// Every month's last day, whatever its number.
  var onLastDay = false
  var ends = false
  var end: SourceLocalDate

  init(accountID: String, today: SourceLocalDate) {
    self.accountID = accountID
    day = today
    end = today
  }

  init(
    _ rule: LedgerRecurrenceRule, entered: Set<SourceLocalDate>, today: SourceLocalDate,
    hidesAmounts: Bool
  ) {
    kind = rule.kind == .income ? .income : .expense
    accountID = rule.accountID
    categoryID = rule.categoryID
    amount = hidesAmounts ? "" : rule.amount.amount.rawLiteral
    frequency = rule.frequency
    interval = rule.interval
    day = rule.nextUnentered(entered, ignoringEnd: true) ?? today
    onLastDay = rule.dayOfMonth == 31
    ends = rule.until != nil
    end = rule.until ?? day
  }

  /// A new rule.
  func reading(accounts: [LedgerAccount], timeZone: String) -> FormReading<LedgerRecurrenceRule> {
    guard let account = accounts.first(where: { $0.id == accountID }) else {
      return .problem(FormText.chooseAccount)
    }
    guard let value = EntryAmount.value(amount) else { return .problem(EntryAmount.problem) }
    if ends, end < day { return .problem("The end date is before the first date.") }
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.recurrenceRule(
        origin: origin, localKey: NativeKey.key("recurrence", submissionID)),
      let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: value),
      let zone = try? SourceTimeZone(ianaIdentifier: timeZone),
      let rule = try? LedgerRecurrenceRule(
        id: id, origin: origin, accountID: accountID, categoryID: categoryID, kind: kind.kind,
        amount: money, frequency: frequency, interval: interval, dayOfMonth: dayOfMonth,
        timeZone: zone, start: day, until: ends ? end : nil)
    else { return .problem(FormText.notSaved) }
    return .value(rule)
  }

  /// `rule` with what was typed. Only dates not entered yet change: when the dates themselves
  /// move, the rule starts again from the next one, so what was entered is never entered twice.
  func reading(
    changing rule: LedgerRecurrenceRule, from original: RecurrenceFields,
    entered: Set<SourceLocalDate>, accounts: [LedgerAccount], hidesAmounts: Bool,
    date: (SourceLocalDate) -> String
  ) -> FormReading<LedgerRecurrenceRule> {
    guard let account = accounts.first(where: { $0.id == accountID }) else {
      return .problem(FormText.chooseAccount)
    }
    let value: ExactDecimal
    if hidesAmounts, FormText.trimmed(amount) == nil {
      guard account.currencyUnit == rule.amount.unitCode else {
        return .problem("\(account.name) uses \(account.currencyUnit). Enter the amount in it.")
      }
      value = rule.amount.amount
    } else {
      guard let typed = EntryAmount.value(amount) else { return .problem(EntryAmount.problem) }
      value = typed
    }
    let sameDates =
      frequency == original.frequency && interval == original.interval && day == original.day
      && onLastDay == original.onLastDay
    if !sameDates, let last = entered.max(), day <= last {
      return .problem("This was already added on \(date(last)). Choose a later next date.")
    }
    if ends, end != original.end || !original.ends, end < day {
      return .problem("The end date is before the next date.")
    }
    if !sameDates, ends, end < day {
      return .problem("This rule ended on \(date(end)). Turn off Ends, or choose a later last date.")
    }
    guard let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: value),
      let changed = try? LedgerRecurrenceRule(
        id: rule.id, origin: rule.origin, accountID: accountID, categoryID: categoryID,
        kind: kind.kind, amount: money, frequency: frequency, interval: interval,
        dayOfMonth: sameDates ? rule.dayOfMonth : dayOfMonth(restarting: rule, from: original),
        timeZone: rule.timeZone,
        start: sameDates ? rule.start : day, until: ends ? end : nil, paused: rule.paused,
        skippedDates: sameDates ? rule.skippedDates : rule.skippedDates.filter { $0 > day },
        lifecycle: rule.lifecycle)
    else { return .problem(FormText.notSaved) }
    return .value(changed)
  }

  private var dayOfMonth: Int? { onLastDay && frequency == .monthly ? 31 : nil }

  /// A rule for the 30th whose next date is 28 February starts again on the 28th, and is still
  /// for the 30th: only a date the person picked gives it another day.
  private func dayOfMonth(
    restarting rule: LedgerRecurrenceRule, from original: RecurrenceFields
  ) -> Int? {
    guard frequency == original.frequency, [.monthly, .yearly].contains(frequency),
      day == original.day, onLastDay == original.onLastDay
    else { return dayOfMonth }
    let wanted = rule.dayOfMonth ?? rule.start.day
    return wanted == day.day ? rule.dayOfMonth : wanted
  }

  /// "Every 2 weeks", for the stepper.
  static func cadence(_ frequency: LedgerRecurrenceFrequency, _ interval: Int) -> String {
    let unit =
      switch frequency {
      case .daily: "day"
      case .weekly: "week"
      case .monthly: "month"
      case .yearly: "year"
      }
    return interval == 1 ? "Every \(unit)" : "Every \(interval) \(unit)s"
  }
}

// MARK: - Budgets

/// The budget form, as typed. The same form makes a budget and changes one (#272).
struct BudgetFields: Equatable {
  private let submissionID = UUID().uuidString
  var name = ""
  var categoryID = ""
  var unit: String
  var amount = ""
  var cycle = BudgetCycle.month
  /// How many days a period lasts, for a cycle of `.days`.
  var dayCount = "10"
  var rollover = false
  private let today: SourceLocalDate
  private let rule: LedgerPeriodRule
  /// The start the person picked, or the one a saved budget has.
  private var pickedStart: SourceLocalDate?

  /// The first day the budget counts, which is also the day each period begins on. Until one is
  /// picked it is the start of the week, month or year in progress: from today, a budget made on the
  /// 26th would leave out everything already spent this month (#283).
  var start: SourceLocalDate {
    get { pickedStart ?? Self.start(of: cycle, containing: today, rule: rule) }
    set { if newValue != start { pickedStart = newValue } }
  }

  static func start(
    of cycle: BudgetCycle, containing today: SourceLocalDate, rule: LedgerPeriodRule
  ) -> SourceLocalDate {
    switch cycle {
    case .week, .twoWeeks: rule.weekPeriod(containing: today).start
    case .month: rule.monthPeriod(containing: today).start
    case .year: (try? SourceLocalDate(year: today.year, month: 1, day: 1)) ?? today
    case .days: today
    }
  }

  init(unit: String, today: SourceLocalDate, rule: LedgerPeriodRule = .init()) {
    self.unit = unit
    self.today = today
    self.rule = rule
  }

  init(_ budget: LedgerBudget, hidesAmounts: Bool) {
    name = budget.name
    categoryID = budget.categoryID
    unit = budget.amount.unitCode
    amount = hidesAmounts ? "" : budget.amount.amount.rawLiteral
    cycle = BudgetCycle(budget)
    if let days = budget.cycleDays { dayCount = String(days) }
    rollover = budget.rollover
    today = budget.start
    rule = .init()
    pickedStart = budget.start
  }

  /// A new budget, or `existing` with what was typed.
  func reading(
    changing existing: LedgerBudget? = nil, categories: [LedgerCategory], hidesAmounts: Bool = false
  ) -> FormReading<LedgerBudget> {
    guard let category = categories.first(where: { $0.id == categoryID }) else {
      return .problem("Choose the category to limit.")
    }
    let value: ExactDecimal
    if let existing, hidesAmounts, FormText.trimmed(amount) == nil {
      value = existing.amount.amount
    } else {
      guard let typed = EntryAmount.value(amount) else { return .problem(EntryAmount.problem) }
      value = typed
    }
    let days: Int?
    switch cycle {
    case .week: days = 7
    case .twoWeeks: days = 14
    case .month, .year: days = nil
    case .days:
      guard let typed = FormText.trimmed(dayCount).flatMap({ Int($0) }),
        LedgerBudget.cycleDayRange.contains(typed)
      else {
        return .problem(
          "Enter how many days each period lasts, from 1 to \(LedgerBudget.cycleDayRange.upperBound).")
      }
      days = typed
    }
    guard let origin = try? existing?.origin ?? LedgerOrigin.macNative(),
      let id = try? existing?.id
        ?? StableLedgerID.budget(origin: origin, localKey: NativeKey.key("budget", submissionID)),
      let money = try? CurrencyAmount(unitCode: unit, amount: value),
      let budget = try? LedgerBudget(
        id: id, origin: origin, name: FormText.trimmed(name) ?? category.name,
        categoryID: categoryID, amount: money, period: cycle == .year ? .yearly : .monthly,
        cycleDays: days, rollover: rollover, start: start,
        lifecycle: existing?.lifecycle ?? .active)
    else { return .problem(FormText.notSaved) }
    return .value(budget)
  }
}

/// How often a budget starts again (#174).
enum BudgetCycle: Hashable, CaseIterable {
  case week, twoWeeks, month, year, days

  init(_ budget: LedgerBudget) {
    switch budget.cycleDays {
    case 7: self = .week
    case 14: self = .twoWeeks
    case .some: self = .days
    case nil: self = budget.period == .yearly ? .year : .month
    }
  }

  var title: String {
    switch self {
    case .week: "Weekly"
    case .twoWeeks: "Every 2 weeks"
    case .month: "Monthly"
    case .year: "Yearly"
    case .days: "A number of days"
    }
  }

  /// What the form says under the start date.
  var startNote: String {
    switch self {
    case .week: "Counts spending from this day. Each week begins on the same weekday."
    case .twoWeeks:
      "Counts spending from this day. Each two weeks begin on the same weekday, such as payday."
    case .month: "Counts spending from this day. Each month begins on the same day."
    case .year: "Counts spending from this day. Each year begins on the same day."
    case .days: "Counts spending from this day. The next period begins when the days are over."
    }
  }
}

extension LedgerBudget {
  func changing(lifecycle: LedgerLifecycleState) -> LedgerBudget? {
    try? LedgerBudget(
      id: id, origin: origin, name: name, categoryID: categoryID, amount: amount, period: period,
      cycleDays: cycleDays, rollover: rollover, start: start, lifecycle: lifecycle)
  }

  /// "Weekly", "Every 10 days".
  var cycleLabel: String {
    let cycle = BudgetCycle(self)
    guard cycle == .days, let cycleDays else { return cycle.title }
    return cycleDays == 1 ? "Daily" : "Every \(cycleDays) days"
  }
}

// MARK: - Goals

/// The goal form, as typed (#174). The same form makes a goal and changes one.
struct GoalFields: Equatable {
  private let submissionID = UUID().uuidString
  var name = ""
  var accountID: String
  var amount = ""
  var hasTarget = false
  var target: SourceLocalDate

  init(accountID: String, today: SourceLocalDate) {
    self.accountID = accountID
    target = (try? LedgerSchedule.addingDays(365, to: today)) ?? today
  }

  init(_ goal: LedgerGoal, today: SourceLocalDate, hidesAmounts: Bool) {
    self.init(accountID: goal.accountID, today: today)
    name = goal.name
    amount = hidesAmounts ? "" : goal.amount.amount.rawLiteral
    hasTarget = goal.target != nil
    if let day = goal.target { target = day }
  }

  /// A new goal placed after the `goals` there are, or `existing` with what was typed.
  func reading(
    changing existing: LedgerGoal? = nil, goals: [LedgerGoal], accounts: [LedgerAccount],
    hidesAmounts: Bool = false
  ) -> FormReading<LedgerGoal> {
    guard let name = FormText.trimmed(name) else { return .problem("Name what you are saving for.") }
    guard let account = accounts.first(where: { $0.id == accountID }) else {
      return .problem("Choose the account you save in.")
    }
    let value: ExactDecimal
    if let existing, hidesAmounts, FormText.trimmed(amount) == nil {
      value = existing.amount.amount
    } else {
      guard let typed = EntryAmount.value(amount) else { return .problem(EntryAmount.problem) }
      value = typed
    }
    guard let origin = try? existing?.origin ?? LedgerOrigin.macNative(),
      let id = try? existing?.id
        ?? StableLedgerID.goal(origin: origin, localKey: NativeKey.key("goal", submissionID)),
      let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: value),
      let goal = try? LedgerGoal(
        id: id, origin: origin, name: name, accountID: accountID, amount: money,
        target: hasTarget ? target : nil,
        displayOrder: existing?.displayOrder ?? FormText.nextOrder(goals.map(\.displayOrder)),
        lifecycle: existing?.lifecycle ?? .active)
    else { return .problem(FormText.notSaved) }
    return .value(goal)
  }
}

extension LedgerGoal {
  func changing(lifecycle: LedgerLifecycleState? = nil, displayOrder: Int? = nil) -> LedgerGoal? {
    try? LedgerGoal(
      id: id, origin: origin, name: name, accountID: accountID, amount: amount, target: target,
      displayOrder: displayOrder ?? self.displayOrder, lifecycle: lifecycle ?? self.lifecycle)
  }

  /// The open goals with one moved up or down, numbered again; only the ones whose place changed.
  static func reordered(_ goals: [LedgerGoal], moving id: String, by offset: Int) -> [LedgerGoal] {
    var ordered = goals.filter { $0.lifecycle == .active }.sorted(by: LedgerGoal.areInOrder)
    guard let from = ordered.firstIndex(where: { $0.id == id }),
      ordered.indices.contains(from + offset)
    else { return [] }
    ordered.insert(ordered.remove(at: from), at: from + offset)
    return ordered.enumerated().compactMap { index, goal in
      goal.displayOrder == index ? nil : goal.changing(displayOrder: index)
    }
  }
}

// MARK: - Card statements

/// The statement form of a card (#174).
struct CardStatementFields: Equatable {
  var closingDay = 1
  var dueDay = 20
  /// Empty when no account is chosen.
  var paymentAccountID = ""

  init() {}

  init(_ statement: LedgerAccountStatement) {
    closingDay = statement.closingDay
    dueDay = statement.dueDay
    paymentAccountID = statement.paymentAccountID ?? ""
  }

  func reading(accountID: String) -> FormReading<LedgerAccountStatement> {
    guard
      let statement = try? LedgerAccountStatement(
        accountID: accountID, closingDay: closingDay, dueDay: dueDay,
        paymentAccountID: paymentAccountID.isEmpty ? nil : paymentAccountID)
    else { return .problem(FormText.notSaved) }
    return .value(statement)
  }
}

extension TransferFields {
  /// Paying a card: what its statement still asks for, or everything owed once that is paid,
  /// from the account it is usually paid from.
  static func payment(
    of status: LedgerStatementStatus, from paymentAccountID: String?, accounts: [LedgerAccount],
    day: SourceLocalDate, hidesAmounts: Bool
  ) -> TransferFields {
    var fields = TransferFields(day: day)
    fields.destinationAccountID = status.accountID
    let choices = EntryAccounts.choices(accounts).filter { $0.id != status.accountID }
    let source =
      choices.first { $0.id == paymentAccountID }
      ?? accounts.first { $0.id == paymentAccountID && $0.lifecycle == .active }
      ?? choices.first { $0.currencyUnit == status.unitCode && $0.accountClass == .asset }
      ?? choices.first
    fields.sourceAccountID = source?.id ?? ""
    let owed = status.isPaid ? status.outstanding : status.payable
    if !hidesAmounts, owed.isPositive {
      if fields.needsConversion(accounts) {
        fields.received = owed.description
      } else {
        fields.sent = owed.description
      }
    }
    return fields
  }
}

/// A card's statement in words.
enum CardStatementText {
  /// "Pay ₹12,000.00 by 5 Jan 2027", or that there is nothing to pay.
  static func headline(_ status: LedgerStatementStatus, formatter: LedgerDisplayFormatter) -> String {
    guard !status.isPaid,
      let amount = try? CurrencyAmount(unitCode: status.unitCode, amount: status.payable)
    else { return "Nothing to pay until the statement closes on \(formatter.date(status.closesNext))" }
    let money = formatter.parts(amount, sign: .never).text
    return status.isOverdue
      ? "\(money) was due on \(formatter.date(status.dueOn))"
      : "Pay \(money) by \(formatter.date(status.dueOn))"
  }

  /// "₹3,000.00 more is on the next statement": what is owed beyond what has to be paid now.
  static func unbilled(_ status: LedgerStatementStatus, formatter: LedgerDisplayFormatter) -> String? {
    guard status.unbilled.isPositive,
      let amount = try? CurrencyAmount(unitCode: status.unitCode, amount: status.unbilled)
    else { return nil }
    let money = formatter.parts(amount, sign: .never).text
    return "\(money)\(status.isPaid ? "" : " more") goes on the next statement"
  }

  /// Whether an account is offered statement days: a credit account, one that reads as a card,
  /// or one that already has them.
  static func isOffered(for account: LedgerAccount, statement: LedgerAccountStatement?) -> Bool {
    account.lifecycle == .active
      && (statement != nil || account.variant == .overdraft
        || account.name.lowercased().contains("card"))
  }
}

// MARK: - Installments

struct InstallmentFields: Equatable {
  /// Longer than any mortgage; a mistyped count would write thousands of entries.
  static let mostPayments = 600

  var accountID: String
  var categoryID: String?
  var principal = ""
  var count = "2"
  var firstDay: SourceLocalDate
  private let submissionID = UUID().uuidString

  init(accountID: String, firstDay: SourceLocalDate) {
    self.accountID = accountID
    self.firstDay = firstDay
  }

  func reading(accounts: [LedgerAccount]) -> FormReading<(LedgerInstallmentPlan, SourceTemporal)> {
    guard let account = accounts.first(where: { $0.id == accountID }) else {
      return .problem(FormText.chooseAccount)
    }
    guard let value = EntryAmount.value(principal) else { return .problem(EntryAmount.problem) }
    guard let payments = FormText.trimmed(count).flatMap({ Int($0) }),
      (2...Self.mostPayments).contains(payments)
    else {
      return .problem("Write how many monthly payments there are, from 2 to \(Self.mostPayments).")
    }
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.installmentPlan(
        origin: origin, localKey: NativeKey.key("installment", submissionID)),
      let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: value),
      let plan = try? LedgerInstallmentPlan(
        id: id, origin: origin, accountID: accountID, categoryID: categoryID, principal: money,
        occurrenceCount: payments),
      let occurredAt = try? SourceTemporal(
        startOf: firstDay, in: SourceTimeZone(ianaIdentifier: TimeZone.current.identifier))
    else { return .problem(FormText.notSaved) }
    return .value((plan, occurredAt))
  }
}

// MARK: - Split purchases

struct SplitLineInput: Identifiable, Equatable {
  let id: Int
  var amount = ""
  var categoryID = ""
  var description = ""
  /// Set when editing an existing purchase, so each line keeps its identity.
  var lineID: String?
}

/// The split purchase form, as typed: any number of lines, two at least (#275).
struct SplitFields: Equatable {
  static let mostLines = 64

  /// Empty means what the lines add up to.
  var total = ""
  var accountID: String
  var note = ""
  var day: SourceLocalDate
  private let submissionID = UUID().uuidString
  private(set) var lines = [SplitLineInput(id: 0), SplitLineInput(id: 1)]
  private var nextID = 2

  init(accountID: String, day: SourceLocalDate) {
    self.accountID = accountID
    self.day = day
  }

  init(_ purchase: LedgerSplitPurchase, hidesAmounts: Bool) {
    total = hidesAmounts ? "" : EntryAmount.text(purchase.parentAmount.amount)
    accountID = purchase.accountID
    note = purchase.note ?? ""
    day = purchase.occurredAt.localDay
    lines = purchase.lines.enumerated().map { index, line in
      SplitLineInput(
        id: index, amount: hidesAmounts ? "" : EntryAmount.text(line.amount.amount),
        categoryID: line.categoryID, description: line.description ?? "", lineID: line.id)
    }
    nextID = lines.count
  }

  /// An entry about to be split: its total, account and date are settled, and its own category
  /// starts the first line.
  init(splitting entry: LedgerTransactionRevision) {
    let paid = entry.draft.effects.first
    total = (paid?.amount.amount).map(EntryAmount.text) ?? ""
    accountID = paid?.accountID ?? ""
    note = entry.draft.note ?? ""
    day = entry.draft.occurredAt.localDay
    lines[0].categoryID = entry.draft.categoryID ?? ""
  }

  subscript(line id: Int) -> SplitLineInput {
    get { lines.first { $0.id == id } ?? SplitLineInput(id: id) }
    set { if let index = lines.firstIndex(where: { $0.id == id }) { lines[index] = newValue } }
  }

  var canAddLine: Bool { lines.count < Self.mostLines }
  var canRemoveLine: Bool { lines.count > 2 }

  mutating func addLine() {
    guard canAddLine else { return }
    lines.append(SplitLineInput(id: nextID))
    nextID += 1
  }

  mutating func removeLine(_ id: Int) {
    guard canRemoveLine else { return }
    lines.removeAll { $0.id == id }
  }

  /// How far the lines are from the total, while something is left to put on a line or taken
  /// off one. Nil when they match or can't be read yet.
  func mismatch(unit: String, formatter: LedgerDisplayFormatter) -> String? {
    guard let total = EntryAmount.value(total) else { return nil }
    var left = total
    for line in lines where FormText.trimmed(line.amount) != nil {
      guard let value = EntryAmount.value(line.amount), let rest = try? left.subtracting(value)
      else { return nil }
      left = rest
    }
    guard left.isPositive || left.isNegative else { return nil }
    if formatter.hidesAmounts { return "The lines don't add up to the total yet." }
    let size = left.isNegative ? (try? ExactDecimal("0").subtracting(left)) ?? left : left
    guard let amount = try? CurrencyAmount(unitCode: unit, amount: size) else { return nil }
    let text = formatter.parts(amount, sign: .never).text
    return left.isPositive
      ? "\(text) of the total isn't on a line yet." : "The lines are \(text) more than the total."
  }

  func reading(
    changing existing: LedgerSplitPurchase? = nil, accounts: [LedgerAccount],
    formatter: LedgerDisplayFormatter
  ) -> FormReading<LedgerSplitDraft> {
    guard let account = accounts.first(where: { $0.id == accountID }) else {
      return .problem(FormText.chooseAccount)
    }
    let unit = account.currencyUnit
    guard let origin = try? existing?.origin ?? LedgerOrigin.macNative(),
      let id = try? existing?.id
        ?? StableLedgerID.transaction(origin: origin, localKey: NativeKey.key("split", submissionID))
    else { return .problem(FormText.notSaved) }

    var built: [LedgerSplitLine] = []
    var sum = try? ExactDecimal("0")
    for (index, line) in lines.enumerated() {
      let isUntouched =
        line.lineID == nil && line.categoryID.isEmpty && FormText.trimmed(line.amount) == nil
        && FormText.trimmed(line.description) == nil
      if isUntouched { continue }
      let name = "Line \(index + 1)"
      let kept = existing?.lines.first { $0.id == line.lineID }
      let value: ExactDecimal
      if let typed = EntryAmount.value(line.amount) {
        // An amount nobody touched stays what it is to the last decimal.
        if let kept, kept.amount.unitCode == unit,
          EntryAmount.text(kept.amount.amount) == line.amount
        {
          value = kept.amount.amount
        } else {
          value = typed
        }
      } else if formatter.hidesAmounts, FormText.trimmed(line.amount) == nil, let kept,
        kept.amount.unitCode == unit
      {
        value = kept.amount.amount
      } else {
        return .problem("\(name): \(EntryAmount.problem)")
      }
      guard !line.categoryID.isEmpty else { return .problem("\(name) needs a category.") }
      guard
        let lineID = try? line.lineID
          ?? StableLedgerID.splitLine(origin: origin, localKey: NativeKey.key("split-line", "\(submissionID)/\(line.id)")),
        let amount = try? CurrencyAmount(unitCode: unit, amount: value),
        let next = try? LedgerSplitLine(
          id: lineID, amount: amount, categoryID: line.categoryID,
          description: FormText.trimmed(line.description), displayOrder: index)
      else { return .problem(FormText.notSaved) }
      sum = try? sum?.adding(value)
      built.append(next)
    }
    guard built.count >= 2 else {
      return .problem("A split needs at least two lines. For one, use New Transaction.")
    }
    if FormText.trimmed(total) != nil {
      guard let typed = EntryAmount.value(total) else {
        return .problem("Total: \(EntryAmount.problem)")
      }
      // A line under 0.00000001 is lost when tails are cut off, so the exact sum matches as well.
      guard typed == sum || typed == sum?.withoutBinaryNoise else {
        return .problem(
          mismatch(unit: unit, formatter: formatter) ?? "The lines don't add up to the total yet.")
      }
    }
    if let whole = existing?.parentAmount, whole.unitCode == unit,
      let settled = try? LedgerSplitLine.settling(built, to: whole)
    {
      built = settled
      sum = try? built.reduce(ExactDecimal("0")) { try $0.adding($1.amount.amount) }
    }
    guard let sum, let parent = try? CurrencyAmount(unitCode: unit, amount: sum),
      let occurredAt = try? existing?.occurredAt.moved(to: day)
        ?? SourceTemporal(
          startOf: day, in: SourceTimeZone(ianaIdentifier: TimeZone.current.identifier)),
      let draft = try? LedgerSplitDraft(
        id: id, accountID: accountID, parentAmount: parent, lines: built, occurredAt: occurredAt,
        note: FormText.trimmed(note), origin: origin)
    else { return .problem(FormText.notSaved) }
    return .value(draft)
  }
}

// MARK: - Transfers

/// What the transfer form says, with every amount a plain literal.
struct NativeTransferEntry: Equatable {
  struct Fee: Equatable {
    let amount: String
    let accountID: String
    let categoryID: String
  }

  /// Fixed for one form, so a repeated Save is the same transfer.
  let submissionID: String
  let sourceAccountID: String
  let destinationAccountID: String
  let sourceAmount: String
  /// Only when the two accounts use different currencies.
  let destinationAmount: String?
  let fee: Fee?
  let day: SourceLocalDate
}

/// The transfer form, as typed.
struct TransferFields: Equatable {
  var sourceAccountID = ""
  var destinationAccountID = ""
  var sent = ""
  var received = ""
  var fee = ""
  /// Nil takes the fee from the account the money left.
  var feeAccountID: String?
  var feeCategoryID: String?
  var day: SourceLocalDate

  var hasFee: Bool { FormText.trimmed(fee) != nil }

  func needsConversion(_ accounts: [LedgerAccount]) -> Bool {
    let units = [sourceAccountID, destinationAccountID].compactMap { id in
      accounts.first { $0.id == id }?.currencyUnit
    }
    return units.count == 2 && units[0] != units[1]
  }

  func reading(submissionID: String, accounts: [LedgerAccount]) -> FormReading<NativeTransferEntry>
  {
    guard !sourceAccountID.isEmpty, !destinationAccountID.isEmpty else {
      return .problem("Choose both accounts.")
    }
    guard sourceAccountID != destinationAccountID else {
      return .problem("Choose two different accounts.")
    }
    guard let sent = EntryAmount.value(sent) else { return .problem(EntryAmount.problem) }
    var arrived: ExactDecimal?
    if needsConversion(accounts) {
      arrived = EntryAmount.value(received)
      if arrived == nil {
        return .problem(
          "These accounts use different currencies. Enter the amount received as a number above zero.")
      }
    }
    var charged: NativeTransferEntry.Fee?
    if hasFee {
      guard let amount = EntryAmount.value(fee) else {
        return .problem("Fee: \(EntryAmount.problem)")
      }
      guard let feeCategoryID else {
        return .problem("Choose a category for the fee: it counts as spending.")
      }
      charged = .init(
        amount: amount.rawLiteral, accountID: feeAccountID ?? sourceAccountID,
        categoryID: feeCategoryID)
    }
    return .value(
      NativeTransferEntry(
        submissionID: submissionID, sourceAccountID: sourceAccountID,
        destinationAccountID: destinationAccountID, sourceAmount: sent.rawLiteral,
        destinationAmount: arrived?.rawLiteral, fee: charged, day: day))
  }
}
