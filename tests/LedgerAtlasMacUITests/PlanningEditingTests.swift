import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

private let now = UTCInstant(epochMilliseconds: 1_773_100_800_000)
private let plain = LedgerDisplayFormatter(locale: Locale(identifier: "en_US"))
private let hiding = LedgerDisplayFormatter(locale: Locale(identifier: "en_US"), hidesAmounts: true)

private func day(_ month: Int, _ day: Int, _ year: Int = 2026) -> SourceLocalDate {
  try! SourceLocalDate(year: year, month: month, day: day)
}

/// "2026-3-10", for reading failures.
private func words(_ day: SourceLocalDate) -> String { "\(day.year)-\(day.month)-\(day.day)" }

private func saved<Value>(_ reading: FormReading<Value>) throws -> Value {
  switch reading {
  case .value(let value): return value
  case .problem(let text): throw Refused(text: text)
  }
}

private func problem<Value>(_ reading: FormReading<Value>) -> String? {
  if case .problem(let text) = reading { return text }
  return nil
}

private struct Refused: Error { let text: String }

@MainActor
private struct Fixture {
  let journey = LedgerJourney()
  let bank: LedgerAccount
  let card: LedgerAccount
  let dollars: LedgerAccount
  let food: LedgerCategory
  let travel: LedgerCategory
  let home: LedgerCategory

  init(_ url: URL) throws {
    let origin = try LedgerOrigin.macNative()
    func account(_ name: String, _ seed: Character, _ unit: String = "INR") throws -> LedgerAccount {
      try LedgerAccount(
        id: StableLedgerID.account(origin: origin, localKey: String(repeating: seed, count: 64)),
        name: name, currencyUnit: unit, origin: origin)
    }
    func category(_ name: String, _ seed: Character) throws -> LedgerCategory {
      try LedgerCategory(
        id: StableLedgerID.category(origin: origin, localKey: String(repeating: seed, count: 64)),
        name: name, kind: .expense, origin: origin)
    }
    bank = try account("Bank", "1")
    card = try account("Card", "2")
    dollars = try account("Dollars", "3", "USD")
    food = try category("Food", "4")
    travel = try category("Travel", "5")
    home = try category("Home", "6")
    _ = try LedgerStoreLifecycle.create(at: url)
    try journey.beginEditing(url)
    for each in [bank, card, dollars] { try journey.createAccount(each) }
    for each in [food, travel, home] { try journey.createCategory(each) }
  }

  var accounts: [LedgerAccount] { journey.snapshot?.accounts ?? [] }
  var categories: [LedgerCategory] { journey.snapshot?.categories ?? [] }

  /// A monthly rent of 9,000 from the bank, saved through the form.
  func rent(from start: SourceLocalDate, amount: String = "9,000") throws -> LedgerRecurrenceRule {
    var fields = RecurrenceFields(accountID: bank.id, today: start)
    fields.amount = amount
    fields.categoryID = home.id
    let rule = try saved(fields.reading(accounts: accounts, timeZone: "Asia/Kolkata"))
    #expect(journey.saveNew(rule) == nil)
    return try self.rule(rule.id)
  }

  func rule(_ id: String) throws -> LedgerRecurrenceRule {
    try #require(journey.snapshot?.recurrenceRules.first { $0.id == id })
  }

  func entered(_ id: String) -> Set<SourceLocalDate> {
    LedgerUpcoming.enteredDates(in: journey.snapshot?.transactions ?? [])[id] ?? []
  }

  func split() throws -> LedgerSplitPurchase {
    let snapshot = try #require(journey.snapshot)
    return try #require(LedgerApplication.splitPurchaseListing(from: snapshot).purchases.first)
  }

  /// The day and amount of each entry a rule made, oldest first.
  func entries(_ id: String) -> [String] {
    (journey.snapshot?.transactions ?? []).map(\.currentRevision.draft)
      .filter { draft in
        draft.sourceLiterals.contains { $0.field == "recurrence.ruleID" && $0.literal == id }
      }
      .sorted { $0.occurredAt.instant < $1.occurredAt.instant }
      .map { "\(words($0.occurredAt.localDay)) \($0.effects[0].amount.amount.rawLiteral)" }
  }

  /// Opens a rule in the form, changes it and saves. Nil once saved, or what the form says.
  func edit(
    _ id: String, hidesAmounts: Bool = false, _ change: (inout RecurrenceFields) -> Void
  ) throws -> String? {
    let rule = try rule(id)
    let original = RecurrenceFields(
      rule, entered: entered(id), today: day(3, 10), hidesAmounts: hidesAmounts)
    var fields = original
    change(&fields)
    switch fields.reading(
      changing: rule, from: original, entered: entered(id), accounts: accounts,
      hidesAmounts: hidesAmounts, date: words)
    {
    case .problem(let text): return text
    case .value(let changed): return journey.saveChanged(changed)
    }
  }
}

@MainActor
private func withFixture(_ body: (Fixture) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try body(Fixture(directory.appendingPathComponent("canonical.sqlite")))
}

// MARK: - Recurring rules

/// #272: the rent goes up. Entries already made keep the old amount, the next ones get the new.
@MainActor
@Test func editingARuleChangesOnlyDatesNotEnteredYet() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(1, 5))
    #expect(ledger.journey.addDueEntries(through: day(3, 10), createdAt: now).added == 3)

    #expect(try ledger.edit(rule.id) { $0.amount = "9,500" } == nil)
    #expect(ledger.journey.addDueEntries(through: day(4, 10), createdAt: now).added == 1)
    #expect(
      ledger.entries(rule.id) == [
        "2026-1-5 9000", "2026-2-5 9000", "2026-3-5 9000", "2026-4-5 9500",
      ])
  }
}

/// #272: rent moves from the 5th to the 1st. No month is entered twice.
@MainActor
@Test func movingARulesDatesNeverEntersADateTwice() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(1, 5))
    _ = ledger.journey.addDueEntries(through: day(3, 10), createdAt: now)

    #expect(
      try ledger.edit(rule.id) { $0.day = day(3, 5) }
        == "This was already added on 2026-3-5. Choose a later next date.")
    #expect(try ledger.edit(rule.id) { $0.day = day(4, 1) } == nil)
    #expect(ledger.journey.addDueEntries(through: day(5, 10), createdAt: now).added == 2)
    #expect(
      ledger.entries(rule.id) == [
        "2026-1-5 9000", "2026-2-5 9000", "2026-3-5 9000", "2026-4-1 9000", "2026-5-1 9000",
      ])
    #expect(ledger.journey.addDueEntries(through: day(5, 10), createdAt: now).added == 0)
  }
}

/// A rule for the 30th is on the 28th in February. Changing how often it repeats there must not
/// make it a rule for the 28th.
@MainActor
@Test func aRuleForTheThirtiethStaysThereWhenItsIntervalChangesInFebruary() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(1, 30))
    #expect(ledger.journey.addDueEntries(through: day(2, 10), createdAt: now).added == 1)
    #expect(try ledger.edit(rule.id) { $0.interval = 2 } == nil)
    #expect(ledger.journey.addDueEntries(through: day(7, 1), createdAt: now).added == 3)
    #expect(
      ledger.entries(rule.id) == [
        "2026-1-30 9000", "2026-2-28 9000", "2026-4-30 9000", "2026-6-30 9000",
      ])
    // A date the person picks is the new day.
    #expect(try ledger.edit(rule.id) { $0.day = day(8, 15) } == nil)
    #expect(ledger.journey.addDueEntries(through: day(10, 20), createdAt: now).added == 2)
    #expect(ledger.entries(rule.id).suffix(2) == ["2026-8-15 9000", "2026-10-15 9000"])
  }
}

@MainActor
@Test func aRuleThatEndedSaysSoWhenItsDatesChange() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(1, 5))
    #expect(
      try ledger.edit(rule.id) {
        $0.ends = true
        $0.end = day(2, 10)
      } == nil)
    #expect(ledger.journey.addDueEntries(through: day(3, 10), createdAt: now).added == 2)
    #expect(
      try ledger.edit(rule.id) { $0.interval = 2 }
        == "This rule ended on 2026-2-10. Turn off Ends, or choose a later last date.")
    #expect(
      try ledger.edit(rule.id) {
        $0.interval = 2
        $0.ends = false
      } == nil)
  }
}

@MainActor
@Test func anEditedRuleKeepsAHiddenAmountAndRefusesAGuess() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(1, 5))
    #expect(try ledger.edit(rule.id, hidesAmounts: true) { $0.categoryID = ledger.food.id } == nil)
    #expect(try ledger.rule(rule.id).amount == rule.amount)
    #expect(try ledger.rule(rule.id).categoryID == ledger.food.id)
    // 9,000 rupees never becomes 9,000 dollars unseen.
    #expect(
      try ledger.edit(rule.id, hidesAmounts: true) { $0.accountID = ledger.dollars.id }
        == "Dollars uses USD. Enter the amount in it.")
    #expect(try ledger.edit(rule.id) { $0.amount = "9,50" } == EntryAmount.problem)
  }
}

/// #272: one month without the gym. It can be taken back.
@MainActor
@Test func aSkippedDateIsNotEnteredUntilItIsTakenBack() throws {
  try withFixture { ledger in
    let id = try ledger.rent(from: day(1, 5)).id
    #expect(try ledger.rule(id).nextUnentered([]) == day(1, 5))
    let skipping = try #require(ledger.rule(id).changing(skippedDates: [day(2, 5)]))
    #expect(ledger.journey.saveChanged(skipping) == nil)
    #expect(ledger.journey.addDueEntries(through: day(3, 10), createdAt: now).added == 2)
    #expect(ledger.entries(id) == ["2026-1-5 9000", "2026-3-5 9000"])

    let back = try #require(ledger.rule(id).changing(skippedDates: []))
    #expect(ledger.journey.saveChanged(back) == nil)
    #expect(try ledger.rule(id).nextUnentered(ledger.entered(id)) == day(2, 5))
    #expect(ledger.journey.addDueEntries(through: day(3, 10), createdAt: now).added == 1)
    #expect(ledger.entries(id).count == 3)
  }
}

@MainActor
@Test func aMonthEndRuleStaysOnTheLastDay() throws {
  try withFixture { ledger in
    var fields = RecurrenceFields(accountID: ledger.bank.id, today: day(1, 31))
    fields.amount = "100"
    fields.onLastDay = true
    let rule = try saved(fields.reading(accounts: ledger.accounts, timeZone: "Asia/Kolkata"))
    #expect(ledger.journey.saveNew(rule) == nil)
    #expect(ledger.journey.addDueEntries(through: day(4, 30), createdAt: now).added == 4)
    #expect(
      ledger.entries(rule.id)
        == ["2026-1-31 100", "2026-2-28 100", "2026-3-31 100", "2026-4-30 100"])
    fields.ends = true
    fields.end = day(1, 1)
    #expect(
      problem(fields.reading(accounts: ledger.accounts, timeZone: "Asia/Kolkata"))
        == "The end date is before the first date.")
  }
}

/// #274: one click adds everything due, and one closed account doesn't stop the rest.
@MainActor
@Test func addingAllDueEntriesNamesWhatItCouldNotAdd() throws {
  try withFixture { ledger in
    let rent = try ledger.rent(from: day(1, 5))
    var gym = RecurrenceFields(accountID: ledger.card.id, today: day(2, 1))
    gym.amount = "1200"
    gym.categoryID = ledger.food.id
    let gymRule = try saved(gym.reading(accounts: ledger.accounts, timeZone: "Asia/Kolkata"))
    #expect(ledger.journey.saveNew(gymRule) == nil)
    let paused = try ledger.rent(from: day(1, 1), amount: "1")
    let stopped = try #require(paused.changing(paused: true))
    #expect(ledger.journey.saveChanged(stopped) == nil)
    try ledger.journey.tombstoneAccount(ledger.card.id)

    let result = ledger.journey.addDueEntries(through: day(3, 10), createdAt: now)
    #expect(result.added == 3)
    #expect(
      result.message
        == "Added 3 entries. Food wasn't added: Card is closed. Choose an open account, or restore it in Accounts first."
    )
    #expect(ledger.entries(rent.id).count == 3)
    #expect(ledger.entries(gymRule.id).isEmpty)
    #expect(ledger.entries(paused.id).isEmpty)
    // Saving the rule on the closed account says the same.
    #expect(try ledger.edit(gymRule.id) { $0.amount = "1300" }?.hasPrefix("Card is closed.") == true)
    #expect(try ledger.edit(gymRule.id) { $0.accountID = ledger.bank.id } == nil)
    #expect(
      ledger.journey.addDueEntries(for: gymRule.id, through: day(3, 10), createdAt: now).message
        == "Added 2 entries.")
    #expect(
      ledger.journey.addDueEntries(through: day(3, 10), createdAt: now).message
        == "Nothing was due.")
  }
}

/// Skipping through a long history starts near the day asked about, for every cadence.
@MainActor
@Test func theNextDateIsRightForEveryCadence() throws {
  try withFixture { ledger in
    for (frequency, interval, expected) in [
      (LedgerRecurrenceFrequency.daily, 3, day(3, 12)), (.weekly, 2, day(3, 12)),
      (.monthly, 5, day(4, 1)), (.yearly, 2, day(1, 1, 2028)),
    ] {
      var fields = RecurrenceFields(accountID: ledger.bank.id, today: day(1, 1, 2020))
      fields.amount = "5"
      fields.frequency = frequency
      fields.interval = interval
      let rule = try saved(fields.reading(accounts: ledger.accounts, timeZone: "UTC"))
      var slow = 0
      var found = rule.start
      while found < day(3, 10) {
        slow += 1
        found = try LedgerSchedule.occurrence(
          slow, from: rule.start, frequency: frequency, interval: interval, dayOfMonth: nil)
      }
      #expect(rule.nextDate(onOrAfter: day(3, 10), entered: []) == found)
      if frequency == .monthly || frequency == .yearly { #expect(found == expected) }
    }
  }
}

// MARK: - Budgets

/// #283: a budget made on the 26th counts the whole month, and one that began on the wrong day can
/// be put right.
@MainActor
@Test func aBudgetStartsWithTheMonthInProgress() throws {
  var fields = BudgetFields(unit: "INR", today: day(12, 26))
  #expect(fields.start == day(12, 1))
  fields.cycle = .year
  #expect(fields.start == day(1, 1))
  // A picked day stays, whatever else changes.
  fields.start = day(12, 5)
  fields.cycle = .month
  #expect(fields.start == day(12, 5))

  let salary = LedgerPeriodRule(monthStartDay: 25)
  #expect(BudgetFields(unit: "INR", today: day(12, 24), rule: salary).start == day(11, 25))
  #expect(BudgetFields(unit: "INR", today: day(12, 26), rule: salary).start == day(12, 25))
}

/// #272: the limit and start change, and the budget keeps its identity and history.
@MainActor
@Test func aBudgetIsEditedAndClosedInPlace() throws {
  try withFixture { ledger in
    var fields = BudgetFields(unit: "INR", today: day(1, 1))
    #expect(
      problem(fields.reading(categories: ledger.categories)) == "Choose the category to limit.")
    fields.categoryID = ledger.food.id
    fields.amount = "12,000"
    let budget = try saved(fields.reading(categories: ledger.categories))
    #expect(budget.name == "Food")
    #expect(ledger.journey.saveNew(budget) == nil)

    var edit = BudgetFields(budget, hidesAmounts: false)
    edit.amount = "1,25,000"
    edit.name = "Eating out"
    edit.start = day(3, 1)
    let changed = try saved(edit.reading(changing: budget, categories: ledger.categories))
    #expect(ledger.journey.saveChanged(changed) == nil)
    let stored = try #require(ledger.journey.snapshot?.budgets.first)
    #expect(ledger.journey.snapshot?.budgets.count == 1)
    #expect(stored.id == budget.id && stored.start == day(3, 1) && stored.name == "Eating out")
    #expect(stored.amount.amount == (try ExactDecimal("125000")))

    // Hidden amounts: an empty field keeps the limit.
    let hidden = BudgetFields(stored, hidesAmounts: true)
    #expect(hidden.amount.isEmpty)
    #expect(
      try saved(
        hidden.reading(changing: stored, categories: ledger.categories, hidesAmounts: true)
      ).amount == stored.amount)

    let closed = try #require(stored.changing(lifecycle: .tombstoned))
    #expect(ledger.journey.saveChanged(closed) == nil)
    #expect(ledger.journey.snapshot?.budgets.first?.lifecycle == .tombstoned)
  }
}

// MARK: - Installments

@MainActor
@Test func anInstallmentPlanSaysWhatIsWrongWithIt() throws {
  try withFixture { ledger in
    var fields = InstallmentFields(accountID: ledger.card.id, firstDay: day(3, 10))
    #expect(problem(fields.reading(accounts: ledger.accounts)) == EntryAmount.problem)
    fields.principal = "60,000"
    for count in ["1", "", "six", "6000"] {
      fields.count = count
      #expect(problem(fields.reading(accounts: ledger.accounts))?.contains("from 2 to 600") == true)
    }
    fields.count = " 6 "
    let (plan, first) = try saved(fields.reading(accounts: ledger.accounts))
    #expect(ledger.journey.saveNew(plan, firstPayment: first, createdAt: now) == nil)
    #expect(ledger.journey.snapshot?.transactions.count == 6)
  }
}

// MARK: - Splits

/// #275: three lines, then one is taken off and another added.
@MainActor
@Test func aSplitGainsAndLosesLinesInTheForm() throws {
  try withFixture { ledger in
    var fields = SplitFields(accountID: ledger.bank.id, day: day(3, 10))
    #expect(!fields.canRemoveLine)
    fields.addLine()
    for (line, amount, category) in [
      (0, "1,000", ledger.food), (1, "250.50", ledger.travel), (2, "49.50", ledger.home),
    ] {
      fields[line: line].amount = amount
      fields[line: line].categoryID = category.id
    }
    // Without a total the lines are the total; with one they must match it.
    fields.total = "1,400"
    let short = problem(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(short?.contains("100") == true && short?.contains("isn't on a line yet") == true)
    #expect(
      problem(fields.reading(accounts: ledger.accounts, formatter: hiding))
        == "The lines don't add up to the total yet.")
    fields.total = ""
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(ledger.journey.saveNew(draft, createdAt: now) == nil)
    let purchase = try ledger.split()
    #expect(purchase.parentAmount.amount == (try ExactDecimal("1300")))
    #expect(purchase.lines.count == 3)

    var edit = SplitFields(purchase, hidesAmounts: true)
    edit.removeLine(1)
    edit.addLine()
    edit[line: 3].amount = "200"
    edit[line: 3].categoryID = ledger.travel.id
    let changed = try saved(
      edit.reading(changing: purchase, accounts: ledger.accounts, formatter: hiding))
    #expect(ledger.journey.saveChanged(changed, createdAt: now) == nil)
    let after = try ledger.split()
    #expect(after.id == purchase.id)
    #expect(after.lines.map(\.amount.amount.rawLiteral) == ["1000", "49.50", "200"])
    #expect(after.lines[0].id == purchase.lines[0].id && after.lines[1].id == purchase.lines[2].id)
    #expect(after.parentAmount.amount == (try ExactDecimal("1249.50")))
  }
}

@MainActor
@Test func aSplitSaysWhichLineIsWrong() throws {
  try withFixture { ledger in
    var fields = SplitFields(accountID: ledger.bank.id, day: day(3, 10))
    #expect(
      problem(fields.reading(accounts: ledger.accounts, formatter: plain))
        == "A split needs at least two lines. For one, use New Transaction.")
    fields[line: 0].amount = "10"
    #expect(
      problem(fields.reading(accounts: ledger.accounts, formatter: plain))
        == "Line 1 needs a category.")
    fields[line: 0].categoryID = ledger.food.id
    fields[line: 1].categoryID = ledger.food.id
    #expect(
      problem(fields.reading(accounts: ledger.accounts, formatter: plain))
        == "Line 2: \(EntryAmount.problem)")
    fields[line: 1].amount = "5"
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    try ledger.journey.tombstoneCategory(ledger.food.id)
    let refused = ledger.journey.saveNew(draft, createdAt: now)
    #expect(refused?.hasPrefix("Food is closed.") == true)
    #expect(ledger.journey.snapshot?.transactions.isEmpty == true)
  }
}

/// An entry already in the ledger is split by its lines alone; the rest stays as it is.
@MainActor
@Test func anEntryIsSplitInTheForm() throws {
  try withFixture { ledger in
    _ = try ledger.journey.createTransaction(
      idempotencyKey: String(repeating: "a", count: 64),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: ledger.bank.id, direction: .decrease,
            amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1100")))
        ], categoryID: ledger.food.id, kind: .expense,
        occurredAt: SourceTemporal(
          startOf: day(3, 4), in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
        note: "Market", origin: LedgerOrigin.macNative()), createdAt: now)
    let entry = try #require(ledger.journey.snapshot?.transactions.first)
    #expect(LedgerJourney.splitProblem(for: entry) == nil)
    var fields = SplitFields(splitting: entry.currentRevision)
    #expect(fields[line: 0].categoryID == ledger.food.id)
    fields[line: 0].amount = "800"
    fields[line: 1].amount = "200"
    fields[line: 1].categoryID = ledger.home.id
    #expect(
      problem(fields.reading(accounts: ledger.accounts, formatter: plain))?.contains("100") == true)
    fields[line: 1].amount = "300"
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(
      ledger.journey.saveSplit(of: entry.currentRevision, as: draft, createdAt: now) == nil)
    let purchase = try ledger.split()
    #expect(purchase.lines.map(\.amount.amount.rawLiteral) == ["800", "300"])
    #expect(purchase.note == "Market")
    let line = try #require(ledger.journey.snapshot?.transactions.first { $0.id == entry.id })
    #expect(LedgerJourney.splitProblem(for: line)?.contains("belongs to a split") == true)
  }
}

/// An iPhone can store 420 as 420.00000000000582: the form works with what is shown, and the
/// ledger keeps what is stored, also when the split is edited later.
@MainActor
@Test(arguments: ["420.00000000000582", "419.99999999999418"])
func anEntryWithABinaryTailIsSplitInTheForm(stored: String) throws {
  try withFixture { ledger in
    _ = try ledger.journey.createTransaction(
      idempotencyKey: String(repeating: "a", count: 64),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: ledger.bank.id, direction: .decrease,
            amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(stored)))
        ], categoryID: ledger.food.id, kind: .expense,
        occurredAt: SourceTemporal(
          startOf: day(3, 4), in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
        origin: LedgerOrigin.macNative()), createdAt: now)
    let entry = try #require(ledger.journey.snapshot?.transactions.first?.currentRevision)
    var fields = SplitFields(splitting: entry)
    fields[line: 0].amount = "300"
    fields[line: 1].amount = "120"
    fields[line: 1].categoryID = ledger.home.id
    #expect(fields.mismatch(unit: "INR", formatter: plain) == nil)
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(ledger.journey.saveSplit(of: entry, as: draft, createdAt: now) == nil)
    let whole = try ExactDecimal(stored)
    #expect(try ledger.split().parentAmount.amount == whole)

    @MainActor func edit(_ change: (inout SplitFields) -> Void) throws {
      let purchase = try ledger.split()
      var fields = SplitFields(purchase, hidesAmounts: false)
      #expect(!fields.total.contains("0000000") && !fields.total.contains("9999"))
      #expect(fields.lines.allSatisfy { $0.amount.count < 12 })
      change(&fields)
      #expect(fields.mismatch(unit: "INR", formatter: plain) == nil)
      let draft = try saved(
        fields.reading(changing: purchase, accounts: ledger.accounts, formatter: plain))
      #expect(ledger.journey.saveChanged(draft, createdAt: now) == nil)
    }
    // Another category, then other amounts with the same total: what was paid stays exact.
    try edit { $0[line: 1].categoryID = ledger.travel.id }
    #expect(try ledger.split().parentAmount.amount == whole)
    try edit {
      $0[line: 0].amount = "290"
      $0[line: 1].amount = "130"
    }
    #expect(try ledger.split().parentAmount.amount == whole)
    // Another total is what the person typed.
    try edit {
      $0.total = "430"
      $0[line: 0].amount = "300"
    }
    #expect(try ledger.split().parentAmount.amount == (try ExactDecimal("430")))
  }
}

/// The amount bar is filled in with 420 for a stored 420.00000000000582.
@MainActor
@Test func savingAnUnchangedAmountChangesNothing() throws {
  try withFixture { ledger in
    let revision = try ledger.journey.createTransaction(
      idempotencyKey: String(repeating: "a", count: 64),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: ledger.bank.id, direction: .decrease,
            amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("420.00000000000582")))
        ], categoryID: ledger.food.id, kind: .expense,
        occurredAt: SourceTemporal(
          startOf: day(3, 4), in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
        origin: LedgerOrigin.macNative()), createdAt: now)
    let id = revision.transactionID
    ledger.journey.performCorrectAmount(transactionID: id, amountLiteral: "420", createdAt: now)
    #expect(ledger.journey.lastFailure == nil)
    #expect(ledger.journey.snapshot?.transactions.first?.currentRevision == revision)
    ledger.journey.performCorrectAmount(transactionID: id, amountLiteral: "421", createdAt: now)
    #expect(ledger.journey.snapshot?.transactions.first?.currentRevision.revision == 2)

    // One line of a split has no amount bar of its own: the lines would no longer add up.
    var fields = SplitFields(accountID: ledger.bank.id, day: day(3, 10))
    fields[line: 0].amount = "10"
    fields[line: 0].categoryID = ledger.food.id
    fields[line: 1].amount = "5"
    fields[line: 1].categoryID = ledger.home.id
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(ledger.journey.saveNew(draft, createdAt: now) == nil)
    let line = try #require(
      ledger.journey.snapshot?.transactions.first { LedgerEntryEdit.isSplitLine($0) })
    ledger.journey.performCorrectAmount(
      transactionID: line.id, amountLiteral: "7", createdAt: now)
    #expect(ledger.journey.lastFailure != nil)
    #expect(try ledger.split().parentAmount.amount == (try ExactDecimal("15")))
  }
}

/// Lines smaller than any binary tail still add up, show what they are and can be edited.
@MainActor
@Test func aSplitWithATinyLineCanBeEdited() throws {
  try withFixture { ledger in
    var fields = SplitFields(accountID: ledger.bank.id, day: day(3, 10))
    fields.total = "1.000000001"
    fields[line: 0].amount = "1"
    fields[line: 0].categoryID = ledger.food.id
    fields[line: 1].amount = "0.000000001"
    fields[line: 1].categoryID = ledger.home.id
    let draft = try saved(fields.reading(accounts: ledger.accounts, formatter: plain))
    #expect(ledger.journey.saveNew(draft, createdAt: now) == nil)
    let purchase = try ledger.split()
    var edit = SplitFields(purchase, hidesAmounts: false)
    #expect(edit[line: 1].amount == "0.000000001")
    edit[line: 1].categoryID = ledger.travel.id
    let changed = try saved(
      edit.reading(changing: purchase, accounts: ledger.accounts, formatter: plain))
    #expect(ledger.journey.saveChanged(changed, createdAt: now) == nil)
    let after = try ledger.split()
    #expect(after.parentAmount == purchase.parentAmount)
    #expect(after.lines[1].categoryID == ledger.travel.id)
  }
}

/// The merge form says what moves, and why it can't when it can't.
@MainActor
@Test func aMergeSaysWhatItMoves() throws {
  try withFixture { ledger in
    let rule = try ledger.rent(from: day(3, 1))
    var snapshot = try #require(ledger.journey.snapshot)
    let reading = CategoryMerging.reading(ledger.home.id, into: ledger.food.id, in: snapshot)
    #expect(reading.plan?.ruleCount == 1)
    #expect(reading.message.hasPrefix("Moves 0 entries and 1 repeat, then closes this category."))
    #expect(CategoryMerging.reading(ledger.home.id, into: "", in: snapshot).plan == nil)
    try ledger.journey.tombstoneCategory(ledger.travel.id)
    snapshot = try #require(ledger.journey.snapshot)
    let closed = CategoryMerging.reading(ledger.home.id, into: ledger.travel.id, in: snapshot)
    #expect(closed.plan == nil && closed.message.contains("closed or hidden"))
    #expect(rule.categoryID == ledger.home.id)
  }
}

@Test func mergeSummaryIncludesPlansAndDeletedItems() throws {
  let origin = try LedgerOrigin.macNative()
  func key(_ digit: Character) -> String { String(repeating: digit, count: 64) }
  let home = try LedgerCategory(id: key("1"), name: "Home", kind: .expense, origin: origin)
  let rent = try LedgerCategory(id: key("2"), name: "Rent", kind: .expense, origin: origin)
  let bank = try LedgerAccount(id: key("3"), name: "Bank", currencyUnit: "INR", origin: origin)
  let amount = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("30"))
  let snapshot = try LedgerStore.LedgerReadSnapshot(
    accounts: [bank], transactions: [], revisionHistory: [], undisplayedImportedEventCount: 0,
    categories: [home, rent],
    recurrenceRules: [
      LedgerRecurrenceRule(
        id: key("4"), origin: origin, accountID: bank.id, categoryID: rent.id, kind: .expense,
        amount: amount, frequency: .monthly, interval: 1, timeZone: SourceTimeZone(fixedOffsetSeconds: 0),
        start: day(3, 1), lifecycle: .tombstoned)
    ], budgets: [
      LedgerBudget(
        id: key("5"), origin: origin, name: "Old", categoryID: rent.id, amount: amount,
        period: .monthly, rollover: false, start: day(3, 1), lifecycle: .tombstoned),
      LedgerBudget(
        id: key("6"), origin: origin, name: "Current", categoryID: home.id, amount: amount,
        period: .monthly, rollover: false, start: day(3, 1)),
    ], installmentPlans: [
      LedgerInstallmentPlan(
        id: key("7"), origin: origin, accountID: bank.id, categoryID: rent.id,
        principal: amount, occurrenceCount: 3)
    ], transactionTemplates: [
      LedgerTransactionTemplate(
        id: key("8"), name: "Rent", kind: .expense, categoryID: rent.id, amount: amount,
        accountID: bank.id, origin: origin, lifecycle: .tombstoned)
    ])
  let reading = CategoryMerging.reading(rent.id, into: home.id, in: snapshot)
  #expect(reading.plan?.ruleCount == 1)
  #expect(reading.plan?.templateCount == 1)
  #expect(reading.plan?.budgetCount == 1)
  #expect(reading.message.contains("1 installment plan"))
}

@MainActor
@Test func aSavedMergeReportsWhenTheLedgerCannotBeReadAgain() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let ledger = try Fixture(directory.appendingPathComponent("canonical.sqlite"))
  let journey = ledger.journey
  let plan = try LedgerCategoryMergePlan.make(
    merging: ledger.home.id, into: ledger.food.id, in: #require(journey.snapshot))
  journey.readAfterBackgroundWrite = { _ in throw LedgerApplication.Error.invalidCommand }
  do {
    try await journey.mergeCategory(plan, createdAt: now)
    Issue.record("Expected the failed read to be reported")
  } catch {
    #expect(error is LedgerJourney.SavedButNotShown)
    #expect(CategoryMerging.message(for: error).contains("was saved"))
  }
  try journey.reloadSnapshot()
  let merged = try #require(ledger.categories.first { $0.id == ledger.home.id })
  #expect(merged.isMergedAway && merged.parentID == ledger.food.id)
}

// MARK: - Transfers

/// #273: a transfer that can't be saved says why, and nothing is written.
@MainActor
@Test func aTransferSaysWhatIsWrongAndReadsCommas() throws {
  try withFixture { ledger in
    let accounts = ledger.accounts
    func says(_ fields: TransferFields) -> String? {
      problem(fields.reading(submissionID: "one", accounts: accounts))
    }
    var fields = TransferFields(day: day(3, 10))
    #expect(says(fields) == "Choose both accounts.")
    fields.sourceAccountID = ledger.bank.id
    fields.destinationAccountID = ledger.bank.id
    #expect(says(fields) == "Choose two different accounts.")
    fields.destinationAccountID = ledger.dollars.id
    fields.sent = "8,300"
    #expect(says(fields)?.contains("Enter the amount received") == true)
    fields.received = "100"
    fields.fee = "50"
    #expect(says(fields) == "Choose a category for the fee: it counts as spending.")
    fields.feeCategoryID = ledger.home.id
    let transfer = try saved(fields.reading(submissionID: "one", accounts: ledger.accounts))
    #expect(transfer.sourceAmount == "8300" && transfer.destinationAmount == "100")
    #expect(transfer.fee?.accountID == ledger.bank.id)
    #expect(ledger.journey.saveNew(transfer, createdAt: now) == nil)
    #expect(ledger.journey.snapshot?.transactions.count == 2)

    try ledger.journey.tombstoneAccount(ledger.card.id)
    fields = TransferFields(day: day(3, 10))
    fields.sourceAccountID = ledger.bank.id
    fields.destinationAccountID = ledger.card.id
    fields.sent = "10"
    let late = try saved(fields.reading(submissionID: "two", accounts: ledger.accounts))
    let refused = ledger.journey.saveNew(late, createdAt: now)
    #expect(refused?.hasPrefix("Card is closed.") == true)
    #expect(ledger.journey.snapshot?.transactions.count == 2)
  }
}

// MARK: - Weekly budgets, goals and card statements (#174)

@MainActor
@Test func aBudgetCanStartAgainEveryWeekOrAfterSomeDays() throws {
  try withFixture { ledger in
    var fields = BudgetFields(
      unit: "INR", today: day(12, 26), rule: LedgerPeriodRule(firstWeekday: 2))
    fields.categoryID = ledger.food.id
    fields.amount = "700"
    fields.cycle = .week
    // 26 December 2026 is a Saturday; the week began on Monday the 21st.
    #expect(fields.start == day(12, 21))
    let weekly = try saved(fields.reading(categories: ledger.categories))
    #expect(weekly.cycleDays == 7 && weekly.period == .monthly && weekly.cycleLabel == "Weekly")
    fields.cycle = .twoWeeks
    #expect(try saved(fields.reading(categories: ledger.categories)).cycleLabel == "Every 2 weeks")
    fields.cycle = .days
    for wrong in ["", "0", "367", "ten"] {
      fields.dayCount = wrong
      #expect(
        problem(fields.reading(categories: ledger.categories))
          == "Enter how many days each period lasts, from 1 to 366.")
    }
    fields.dayCount = " 10 "
    let tenDays = try saved(fields.reading(categories: ledger.categories))
    #expect(tenDays.cycleLabel == "Every 10 days" && tenDays.start == day(12, 26))
    #expect(ledger.journey.saveNew(tenDays) == nil)
    // Closing, restoring and editing keep the days.
    #expect(tenDays.changing(lifecycle: .tombstoned)?.cycleDays == 10)
    var edit = BudgetFields(tenDays, hidesAmounts: false)
    #expect(edit.cycle == .days && edit.dayCount == "10")
    edit.cycle = .month
    #expect(
      try saved(edit.reading(changing: tenDays, categories: ledger.categories)).cycleDays == nil)
  }
}

@MainActor
@Test func aGoalIsMadeChangedAndMovedInTheList() throws {
  try withFixture { ledger in
    let journey = ledger.journey
    @MainActor func goals() -> [LedgerGoal] {
      (journey.snapshot?.goals ?? []).sorted(by: LedgerGoal.areInOrder)
    }
    var fields = GoalFields(accountID: "", today: day(12, 26))
    @MainActor func reading() -> FormReading<LedgerGoal> {
      fields.reading(goals: goals(), accounts: ledger.accounts)
    }
    #expect(problem(reading()) == "Name what you are saving for.")
    fields.name = "Laptop"
    #expect(problem(reading()) == "Choose the account you save in.")
    fields.accountID = ledger.bank.id
    #expect(problem(reading()) == EntryAmount.problem)
    fields.amount = "60,000"
    let laptop = try saved(reading())
    #expect(laptop.target == nil && laptop.amount.unitCode == "INR")
    #expect(journey.saveNew(laptop) == nil)

    fields = GoalFields(accountID: ledger.bank.id, today: day(12, 26))
    fields.name = "Trip"
    fields.amount = "900"
    fields.hasTarget = true
    let trip = try saved(fields.reading(goals: goals(), accounts: ledger.accounts))
    #expect(trip.displayOrder == 1 && trip.target != nil)
    #expect(journey.saveNew(trip) == nil)
    #expect(journey.saveChanged(LedgerGoal.reordered(goals(), moving: trip.id, by: -1)) == nil)
    #expect(goals().map(\.name) == ["Trip", "Laptop"])
    #expect(LedgerGoal.reordered(goals(), moving: trip.id, by: -1).isEmpty)

    let stored = try #require(goals().last)
    let hidden = GoalFields(stored, today: day(12, 26), hidesAmounts: true)
    #expect(hidden.amount.isEmpty)
    let accounts = ledger.accounts
    let kept = try saved(
      hidden.reading(changing: stored, goals: goals(), accounts: accounts, hidesAmounts: true))
    #expect(kept == stored)
    let closed = try #require(stored.changing(lifecycle: .tombstoned))
    #expect(journey.saveChanged([closed]) == nil)
    #expect(goals().filter { $0.lifecycle == .active }.map(\.name) == ["Trip"])
  }
}

@MainActor
@Test func aCardsStatementDaysFillInItsPayment() throws {
  try withFixture { ledger in
    let journey = ledger.journey
    #expect(CardStatementText.isOffered(for: ledger.card, statement: nil))
    #expect(!CardStatementText.isOffered(for: ledger.bank, statement: nil))
    var fields = CardStatementFields()
    fields.closingDay = 5
    fields.dueDay = 25
    fields.paymentAccountID = ledger.bank.id
    let statement = try saved(fields.reading(accountID: ledger.card.id))
    #expect(journey.save(statement, for: ledger.card.id) == nil)
    #expect(journey.snapshot?.accountStatements == [statement])

    _ = try journey.createNativeTransaction(
      amountLiteral: "400", kind: .expense, accountID: ledger.card.id, categoryID: ledger.food.id,
      note: nil, day: day(3, 2), createdAt: now)
    let transactions = try #require(journey.snapshot?.transactions)
    let status = try #require(
      try statement.status(on: day(3, 10), account: ledger.card, transactions: transactions))
    #expect(!status.isPaid)
    #expect(CardStatementText.headline(status, formatter: plain).hasPrefix("Pay "))
    let payment = TransferFields.payment(
      of: status, from: ledger.bank.id, accounts: ledger.accounts, day: day(3, 10),
      hidesAmounts: false)
    #expect(payment.sourceAccountID == ledger.bank.id)
    #expect(payment.destinationAccountID == ledger.card.id)
    let transfer = try saved(payment.reading(submissionID: "pay", accounts: ledger.accounts))
    #expect(transfer.sourceAmount == "400")
    #expect(
      TransferFields.payment(
        of: status, from: nil, accounts: ledger.accounts, day: day(3, 10), hidesAmounts: true
      ).sent.isEmpty)
    #expect(journey.saveNew(transfer, createdAt: now) == nil)
    let paid = try #require(journey.snapshot?.transactions)
    let after = try #require(
      try statement.status(on: day(3, 10), account: ledger.card, transactions: paid))
    #expect(after.isPaid)

    #expect(journey.save(nil, for: ledger.card.id) == nil)
    #expect(journey.snapshot?.accountStatements.isEmpty == true)
  }
}
