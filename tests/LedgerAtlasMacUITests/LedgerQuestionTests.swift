import Foundation
import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

/// Asking the ledger in plain words: the reading (`LedgerQuestionReader`) and the exact answer
/// (`LedgerAnswer`). Today is Friday 5 November 2027.
@Suite("Asking the ledger")
struct LedgerQuestionTests {
  private static let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
  private static func id(_ character: Character) -> String { String(repeating: character, count: 64) }
  private static let cash = id("a")
  private static let card = id("b")
  private static let food = id("c")
  private static let eatingOut = id("d")
  private static let rent = id("e")
  private static let salary = id("f")
  private static let trip = id("2")
  private static let today = try! SourceLocalDate(year: 2027, month: 11, day: 5)

  private static let accounts = [
    try! LedgerAccount(id: cash, name: "Cash", currencyUnit: "INR", origin: origin),
    try! LedgerAccount(
      id: card, name: "HDFC Card", currencyUnit: "INR", origin: origin, includeInTotals: false),
  ]
  private static let categories = [
    try! LedgerCategory(id: food, name: "🍜 Food & Dining", kind: .expense, origin: origin),
    try! LedgerCategory(id: eatingOut, name: "Eating out", kind: .expense, origin: origin, parentID: food),
    try! LedgerCategory(id: rent, name: "Rent", kind: .expense, origin: origin),
    try! LedgerCategory(id: salary, name: "Salary", kind: .income, origin: origin),
  ]
  private static let tags = [try! LedgerTag(id: trip, name: "Goa trip", origin: origin)]
  private static let names = LedgerQuestionNames(categories: categories, tags: tags, accounts: accounts)

  private static func date(_ year: Int, _ month: Int, _ day: Int) -> SourceLocalDate {
    try! SourceLocalDate(year: year, month: month, day: day)
  }

  private static func read(_ text: String, rule: LedgerPeriodRule = .init(firstWeekday: 2))
    -> LedgerQuestion?
  {
    if case .question(let question) = LedgerQuestionReader.read(
      text, names: names, today: today, rule: rule)
    {
      return question
    }
    return nil
  }

  private static func reading(_ text: String) -> LedgerQuestionReader.Reading {
    LedgerQuestionReader.read(text, names: names, today: today, rule: .init())
  }

  private static func entry(
    _ n: Int, _ amount: String, on day: SourceLocalDate, _ category: String?, note: String? = nil,
    account: String = cash, unit: String = "INR", kind: LedgerTransactionKind = .expense,
    lifecycle: LedgerLifecycleState = .active
  ) -> LedgerTransactionSnapshot {
    let id = try! StableLedgerID.transaction(origin: origin, localKey: String(format: "%064x", n))
    let draft = try! LedgerTransactionDraft(
      effects: [
        .init(
          accountID: account, direction: kind == .income ? .increase : .decrease,
          amount: CurrencyAmount(unitCode: unit, amount: ExactDecimal(amount)))
      ], categoryID: category, kind: kind,
      occurredAt: SourceTemporal(startOf: day, in: SourceTimeZone(fixedOffsetSeconds: 0)), note: note,
      origin: origin)
    return try! LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
        predecessorID: nil, draft: draft, lifecycle: lifecycle,
        createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static let entries = [
    entry(1, "100.25", on: date(2027, 10, 2), food, note: "Swiggy dinner"),
    entry(2, "50.25", on: date(2027, 10, 9), eatingOut, note: "Lunch"),
    entry(3, "24000", on: date(2027, 10, 1), rent),
    entry(4, "24000", on: date(2027, 9, 1), rent),
    entry(5, "80", on: date(2027, 9, 12), food, note: "SWIGGY"),
    entry(6, "10", on: date(2027, 11, 3), food),
    entry(7, "90000", on: date(2027, 10, 1), salary, kind: .income),
    entry(8, "999", on: date(2027, 10, 3), food, account: card),
    entry(9, "7", on: date(2027, 10, 3), food, unit: "USD"),
    entry(10, "5", on: date(2027, 10, 4), food, lifecycle: .tombstoned),
    entry(11, "300", on: date(2026, 12, 24), nil, note: "Gift"),
  ]

  private static func answer(_ text: String) throws -> LedgerAnswer {
    let question = try #require(read(text))
    return try #require(
      LedgerAnswer(
        question, accounts: accounts, categories: categories, tags: tags, transactions: entries,
        revisionTags: [entries[1].currentRevision.id: LedgerTagLinks([trip])], today: today))
  }

  private static func inr(_ amount: String) throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount))
  }

  // MARK: Reading

  @Test(
    "ordinary searches stay searches",
    arguments: [
      "", "swiggy", "food", "coffee with rahul", "paid rahul", "rent october", "income", "total", "HDFC card",
      "may be late", "trip photos 2025", "Total Wine receipts",
    ])
  func searches(text: String) {
    #expect(Self.reading(text) == .search)
  }

  @Test("a question the rules can't read says so")
  func unclear() {
    #expect(Self.reading("how is the weather looking tomorrow in Mumbai?") == .unclear)
    #expect(Self.reading("what should I do about these awful bills?") == .unclear)
  }

  @Test(
    "the measure comes from the words",
    arguments: [
      ("how much did I spend on food last month?", LedgerQuestion.Measure.spent, false),
      ("How much on rent this year", .spent, false),
      ("spent on food in october", .spent, false),
      ("what did I earn in 2027", .received, true),
      ("how much salary did I get last month", .received, true),
      ("how many times did I eat Swiggy", .count, false),
      ("how often did I pay rent this year?", .count, false),
      ("what was my biggest expense last month", .largest, false),
      ("largest income this year", .largest, true),
      ("how much do I spend a month on food", .monthlyAverage, false),
      ("average spending on rent this year", .monthlyAverage, false),
      ("which category did I spend the most on last month", .topCategories, false),
      ("where did my money go in October?", .topCategories, false),
      ("how much did I save last month", .net, false),
    ])
  func measures(text: String, measure: LedgerQuestion.Measure, isIncome: Bool) throws {
    let question = try #require(Self.read(text))
    #expect(question.measure == measure)
    #expect(question.isIncome == isIncome)
  }

  @Test("names are found whole, in part, and with their subcategories")
  func subjects() throws {
    let whole = try #require(Self.read("how much did I spend on food & dining"))
    #expect(whole.category?.ids == [Self.food, Self.eatingOut])
    #expect(whole.words.isEmpty)
    let part = try #require(Self.read("how much did I spend on food"))
    #expect(part.category?.name == "🍜 Food & Dining")
    let child = try #require(Self.read("how much on eating out with my HDFC card on the Goa trip?"))
    #expect(child.category?.ids == [Self.eatingOut])
    #expect(child.account?.name == "HDFC Card")
    #expect(child.tag?.name == "Goa trip")
    #expect(child.words.isEmpty)
    let free = try #require(Self.read("how much did I spend at Swiggy last month?"))
    #expect(free.category == nil)
    #expect(free.words == ["swiggy"])
  }

  @Test(
    "periods",
    arguments: [
      ("today", date(2027, 11, 5), date(2027, 11, 6)),
      ("yesterday", date(2027, 11, 4), date(2027, 11, 5)),
      ("this week", date(2027, 11, 1), date(2027, 11, 8)),
      ("last week", date(2027, 10, 25), date(2027, 11, 1)),
      ("this month", date(2027, 11, 1), date(2027, 12, 1)),
      ("last month", date(2027, 10, 1), date(2027, 11, 1)),
      ("last year", date(2026, 1, 1), date(2027, 1, 1)),
      ("in the last 7 days", date(2027, 10, 30), date(2027, 11, 6)),
      ("over the past three months", date(2027, 9, 1), date(2027, 12, 1)),
      ("in december", date(2026, 12, 1), date(2027, 1, 1)),
      ("in Oct 2026", date(2026, 10, 1), date(2026, 11, 1)),
      ("in may", date(2027, 5, 1), date(2027, 6, 1)),
      ("in november", date(2027, 11, 1), date(2027, 12, 1)),
      ("last november", date(2026, 11, 1), date(2026, 12, 1)),
      ("since september", date(2027, 9, 1), date(2027, 11, 6)),
      ("in 2026", date(2026, 1, 1), date(2027, 1, 1)),
    ])
  func periods(words: String, start: SourceLocalDate, end: SourceLocalDate) throws {
    let question = try #require(Self.read("how much did I spend on rent \(words)?"))
    #expect(question.period.range == LedgerLocalDateRange(start: start, end: end))
    #expect(question.category?.name == "Rent")
    #expect(question.words.isEmpty)
  }

  @Test("a month that starts on another day is honoured, and no period means the whole ledger")
  func otherPeriods() throws {
    let question = try #require(
      Self.read("how much did I spend last month", rule: .init(monthStartDay: 25)))
    #expect(
      question.period.range
        == LedgerLocalDateRange(start: Self.date(2027, 9, 25), end: Self.date(2027, 10, 25)))
    #expect(Self.read("how much did I spend on rent")?.period == .allTime)
    // "may" is only a month after a word like "in".
    #expect(Self.read("how much did I spend may")?.period == .allTime)
  }

  // MARK: Answering

  @Test("spending adds up exactly, by Insights' rules, next to the month before")
  func spent() throws {
    let answer = try Self.answer("how much did I spend on food last month?")
    // Not the closed entry, not the dollars, not the card left out of totals.
    let expected = try Self.inr("150.50")
    let before = try Self.inr("80")
    #expect(answer.amount == expected)
    #expect(answer.count == 2)
    #expect(answer.hasOtherCurrencies)
    #expect(answer.previous == before)
    #expect(answer.question.period.previous?.words == "the month before")
    #expect(answer.transactionIDs == [Self.entries[0].id, Self.entries[1].id])
    #expect(answer.months.isEmpty)
  }

  @Test("the figure is the one Insights shows")
  func agreesWithInsights() throws {
    let period = try LedgerStatisticsPeriod(start: Self.date(2027, 10, 1), end: Self.date(2027, 11, 1))
    let insights = try LedgerPeriodStatistics(
      accounts: Self.accounts, categories: Self.categories, transactions: Self.entries,
      unitCode: "INR", period: period)
    let spent = try Self.answer("how much did I spend last month")
    let earned = try Self.answer("how much did I earn last month")
    let saved = try Self.answer("how much did I save last month")
    #expect(spent.amount?.amount == insights.expense)
    #expect(earned.amount?.amount == insights.income)
    #expect(saved.amount?.amount == insights.net)
  }

  @Test("words that are no name are looked for in notes, whatever their case")
  func freeWords() throws {
    let answer = try Self.answer("how much did I spend at swiggy this year")
    let expected = try Self.inr("180.25")
    #expect(answer.amount == expected)
    #expect(answer.months.map(\.start) == [Self.date(2027, 9, 1), Self.date(2027, 10, 1)])
  }

  @Test("naming an account asks about it even when totals leave it out")
  func account() throws {
    let expected = try Self.inr("999")
    #expect(try Self.answer("how much did I spend with my HDFC card").amount == expected)
  }

  @Test("tags, counts and the largest entries")
  func others() throws {
    let tagged = try Self.answer("how much did the Goa trip cost?")
    let tripTotal = try Self.inr("50.25")
    #expect(tagged.amount == tripTotal)
    #expect(try Self.answer("how many times did I pay rent this year").count == 2)
    let largest = try Self.answer("what was my biggest expense this year")
    let rent = try Self.inr("24000")
    #expect(largest.amount == rent)
    #expect(largest.transactionIDs.count == 5)
  }

  @Test("an average counts whole months only and says it is rounded")
  func average() throws {
    // September 80 and October 150.50; November is not over.
    let answer = try Self.answer("how much do I spend a month on food")
    let expected = try Self.inr("115")
    #expect(answer.amount == expected)
    #expect(answer.isRounded)
    #expect(answer.count == 3)
  }

  @Test("categories come largest first with their share")
  func topCategories() throws {
    let answer = try Self.answer("which category did I spend the most on last month")
    #expect(answer.categories.map(\.categoryID) == [Self.rent, Self.food, Self.eatingOut])
    #expect(abs(answer.categories.map(\.share).reduce(0, +) - 1) < 1e-9)
  }

  @Test("a reworded question is one short line that goes back through the rules")
  func rewording() {
    #expect(
      LedgerQuestionModel.firstLine("“How much did I spend on Rent last month?”\nHere you go")
        == "How much did I spend on Rent last month?")
    #expect(LedgerQuestionModel.firstLine("None.") == nil)
    #expect(LedgerQuestionModel.firstLine("  \n") == nil)
    #expect(LedgerQuestionModel.firstLine(String(repeating: "word ", count: 80)) == nil)
    // The model is told the names it may use, and nothing about amounts or entries.
    let instructions = LedgerQuestionModel.instructions(names: ["Rent", "Two\nlines"])
    #expect(instructions.contains("Rent, Two lines"))
    // Every shape it is offered is one the rules can read.
    for line in instructions.split(separator: "\n") where line.hasSuffix("?") {
      let question = line.replacingOccurrences(of: "SUBJECT", with: "Rent")
        .replacingOccurrences(of: "PERIOD", with: "last month")
      #expect(Self.read(question) != nil, "\(question)")
    }
  }

  @Test("no entries is an answer too")
  func nothing() throws {
    let answer = try Self.answer("how much did I spend on rent today")
    #expect(answer.amount == nil)
    #expect(answer.count == 0)
    #expect(answer.transactionIDs.isEmpty)
  }
}
