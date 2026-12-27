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
  private static let goingOut = id("3")
  private static let tax = id("4")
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
    try! LedgerCategory(id: goingOut, name: "Going out", kind: .expense, origin: origin),
    try! LedgerCategory(id: tax, name: "Income tax", kind: .expense, origin: origin),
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

  private static func asker(_ transactions: [LedgerTransactionSnapshot]) -> LedgerAsker {
    LedgerAsker(
      accounts: accounts, categories: categories, tags: tags, transactions: transactions,
      revisionTags: [:], today: today, rule: .init(firstWeekday: 2))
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
    "a word the rules can't honour is never skipped",
    arguments: [
      // Money that is still there, or may be spent.
      "how much money do I have", "how much do I have left", "how much do I have left for food",
      "how much can I spend today", "how much do I have to spend this month", "how much should I spend on food",
      "what is my balance",
      // Yes or no.
      "is it paid?", "is my rent paid this month?", "am I saving money this month",
      // Two of something.
      "how much did I spend on food last month and this month", "how much did I spend on food and rent",
      "how much did I spend between September and October", "how much did I spend from June to August",
      "how much did I earn and spend last month", "how much did I spend in 2026 and 2027",
      // Comparing and leaving out.
      "how much more did I spend on food last month", "did I spend less than last month",
      "how much did I spend on food without swiggy", "what was my smallest expense",
      // Other times.
      "how much did I spend since last month", "how much did I spend before October",
      "how much did I spend on 5 October", "how much will I spend next month", "how much did I spend a week",
      "when did I last pay rent", "which month did I spend the most", "how many days did I eat Swiggy",
      // Not a sum over entries.
      "how much did I save on food", "how much", "how much time did I spend", "how much of my income goes to rent",
      "how much did I spend over 500", "how much did I transfer to savings", "what was my first expense",
    ])
  func neverSkipped(text: String) {
    #expect(Self.reading(text) == .unclear)
  }

  @Test("asking politely is still asking")
  func polite() {
    #expect(
      Self.read("could you tell me how much I spent on rent last month")
        == Self.read("how much I spent on rent last month"))
    #expect(Self.read("can you show my spending last month?")?.measure == .spent)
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
      ("how much was I paid last month", .received, true),
      ("how much did I get paid in October", .received, true),
      ("how much has Swiggy paid me", .received, true),
      ("how much did Dad give me last month", .received, true),
      ("how much did they pay us this year", .received, true),
      ("how much did I pay", .spent, false),
      ("how much did I pay Swiggy back last month", .spent, false),
      ("how much has Swiggy been paid", .spent, false),
      ("give me my spending last month", .spent, false),
      ("how much was paid for rent last month", .spent, false),
      ("how much income tax did I pay last month", .spent, false),
      ("how much did I spend in the food category last month", .spent, false),
      ("what were my top expenses last month", .largest, false),
      ("how many expenses last month", .count, false),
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
    // A name made of everyday words is still a name, and part of an account's name finds it.
    let everyday = try #require(Self.read("how much did I spend on going out last month"))
    #expect(everyday.category?.ids == [Self.goingOut])
    let part2 = try #require(Self.read("how much did I spend with my HDFC card account"))
    #expect(part2.account?.name == "HDFC Card")
    #expect(part2.words.isEmpty)
    let hdfc = try #require(Self.read("how much did I spend with HDFC last month"))
    #expect(hdfc.account?.name == "HDFC Card")
    let gifts = try #require(Self.read("how much did I spend on gift cards"))
    #expect(gifts.account == nil)
    #expect(gifts.words == ["gift", "cards"])
  }

  @Test("a word is found in its longer forms, not inside unrelated ones")
  func mentions() {
    let text = ["hdfc", "card", "parents", "electricity", "upizomato", "coffees"]
    #expect(["electric", "zomato", "coffee", "card"].allSatisfy { LedgerQuestionReader.mentions($0, in: text) })
    #expect(!["car", "rent", "hd"].contains { LedgerQuestionReader.mentions($0, in: text) })
    #expect(LedgerQuestionReader.mentions("\u{5BB6}\u{8CC3}", in: ["\u{6771}\u{4EAC}\u{5BB6}\u{8CC3}"]))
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
      ("in October of 2026", date(2026, 10, 1), date(2026, 11, 1)),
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
    // Not the closed entry, not the dollars. The card left out of totals still counts as spending.
    let expected = try Self.inr("1149.50")
    let before = try Self.inr("80")
    #expect(answer.amount == expected)
    #expect(answer.count == 3)
    #expect(answer.hasOtherCurrencies)
    #expect(answer.previous == before)
    #expect(answer.question.period.previous?.words == "the month before")
    #expect(Set(answer.transactionIDs) == Set([0, 1, 7].map { Self.entries[$0].id }))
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

  @Test("a count that mixes income and spending says its sum is a difference")
  func mixedCount() throws {
    let both = try Self.answer("how many transactions did I make last month")
    let net = try Self.inr("64850.50")
    #expect(both.count == 5)
    #expect(both.isNet)
    #expect(both.amount == net)
    // "Expenses" and "pay" name one direction, so their sum is plain spending.
    let expenses = try Self.answer("how many expenses last month")
    let spent = try Self.inr("25149.50")
    #expect(expenses.count == 4)
    #expect(!expenses.isNet)
    #expect(expenses.amount == spent)
  }

  @Test("the lines of a split purchase count as one, and are as large as they are together")
  func splitPurchase() throws {
    let first = Self.entry(21, "300", on: Self.date(2027, 10, 5), Self.food)
    let second = Self.entry(22, "250", on: Self.date(2027, 10, 5), Self.rent)
    let link = try LedgerTransactionLink(
      id: StableLedgerID.link(fromTransactionID: first.id, toTransactionID: second.id, kind: .split),
      fromTransactionID: first.id, toTransactionID: second.id, kind: .split)
    let lines = try [first, second].map {
      try LedgerTransactionSnapshot(id: $0.id, currentRevision: $0.currentRevision, links: [link])
    }
    let other = Self.entry(23, "400", on: Self.date(2027, 10, 6), Self.food)
    let asker = Self.asker(lines + [other])
    guard case .answer(let count, _) = asker.ask("how many expenses last month"),
      case .answer(let largest, _) = asker.ask("biggest expense last month")
    else {
      Issue.record("not answered")
      return
    }
    #expect(count.count == 2)
    #expect(count.transactionIDs.count == 3)
    let whole = try Self.inr("550")
    #expect(largest.amount == whole)
  }

  @Test("a word nothing mentions is said so; one that is only absent from this period is not")
  func unknownWords() {
    let asker = Self.asker(Self.entries)
    guard case .unclear(_, let unknown) = asker.ask("how much did I spend at starbucks last month") else {
      Issue.record("not unclear")
      return
    }
    #expect(unknown == ["starbucks"])
    guard case .answer(let answer, _) = asker.ask("how much did I spend at swiggy today") else {
      Issue.record("not answered")
      return
    }
    #expect(answer.count == 0)
  }

  @Test("text matches come before the help screen and before a rewording, never after an answer")
  func textMatches() throws {
    let answer = try Self.answer("how much did I spend last month")
    #expect(Self.reading("What a Burger") != .search)
    #expect(Self.reading("When in Rome dinner") == .unclear)
    #expect(!LedgerAsked.unclear(isRewording: false).isShown(whenTextMatches: true))
    #expect(!LedgerAsked.unclear(isRewording: true).isShown(whenTextMatches: true))
    #expect(LedgerAsked.unclear(isRewording: false).isShown(whenTextMatches: false))
    #expect(!LedgerAsked.answer(answer, reworded: "x").isShown(whenTextMatches: true))
    #expect(LedgerAsked.answer(answer, reworded: nil).isShown(whenTextMatches: true))
    #expect(!LedgerAsked.search.isShown(whenTextMatches: false))
  }

  @Test("an average over part of a year counts the months without spending")
  func averageFromTheStart() throws {
    // Food began in September, and this ledger in December 2026: ten whole months of 2027.
    let year = try Self.answer("average spending on food this year")
    let expected = try Self.inr("123")
    #expect(year.amount == expected)
    #expect(year.averagedMonths == 10)
    // Only this month has entries: their sum, and no average.
    guard
      case .answer(let answer, _) = Self.asker([Self.entries[5]]).ask("average spending on food this year")
    else {
      Issue.record("not answered")
      return
    }
    let ten = try Self.inr("10")
    #expect(answer.amount == ten)
    #expect(answer.averagedMonths == nil)
  }

  @Test("an average counts whole months only and says it is rounded")
  func average() throws {
    // September 80 and October 1,149.50; November is not over.
    let answer = try Self.answer("how much do I spend a month on food")
    let expected = try Self.inr("615")
    #expect(answer.amount == expected)
    #expect(answer.isRounded)
    #expect(answer.count == 4)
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
