import Foundation
import LedgerCore
import Testing

@Suite("Ledger browser")
struct LedgerBrowserTests {
  private static let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
  private static let cash = String(repeating: "a", count: 64)
  private static let bank = String(repeating: "b", count: 64)
  private static let food = String(repeating: "c", count: 64)
  private static let salary = String(repeating: "d", count: 64)

  /// Synthetic entry `n`: a fixed day/time, kind and amount, with no real data.
  private static func transaction(
    _ n: Int, year: Int = 2026, month: Int = 1, day: Int = 1, hour: Int = 9,
    kind: LedgerTransactionKind = .expense, amount: String = "1.00", unit: String = "USD",
    note: String? = nil, account: String = cash, category: String? = food, revision: Int = 1,
    lifecycle: LedgerLifecycleState = .active, literals: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionSnapshot {
    let transactionID = try StableLedgerID.transaction(
      origin: origin, localKey: String(format: "%064x", n))
    let money = try CurrencyAmount(unitCode: unit, amount: ExactDecimal(amount))
    let effects: [LedgerTransactionEffect]
    switch kind {
    case .income:
      effects = [try .init(accountID: account, direction: .increase, amount: money)]
    case .expense, .adjustment:
      effects = [try .init(accountID: account, direction: .decrease, amount: money)]
    case .transfer:
      effects = [
        try .init(accountID: account, direction: .decrease, amount: money),
        try .init(accountID: account == cash ? bank : cash, direction: .increase, amount: money),
      ]
    }
    let when = try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: year, month: month, day: day), hour: hour),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute)
    let draft = try LedgerTransactionDraft(
      effects: effects, categoryID: kind == .transfer ? nil : category, kind: kind,
      occurredAt: when, note: note, sourceLiterals: literals, origin: origin)
    let revisionRecord = try LedgerTransactionRevision(
      id: StableLedgerID.revision(transactionID: transactionID, revision: revision),
      transactionID: transactionID, revision: revision,
      predecessorID: revision > 1
        ? try StableLedgerID.revision(transactionID: transactionID, revision: revision - 1) : nil,
      draft: draft, lifecycle: lifecycle, createdAt: UTCInstant(epochMilliseconds: 0))
    return try LedgerTransactionSnapshot(id: transactionID, currentRevision: revisionRecord)
  }

  private static func sample() throws -> [LedgerTransactionSnapshot] {
    [
      try transaction(1, day: 1, amount: "4.50", note: "Coffee beans"),
      try transaction(2, day: 1, hour: 18, kind: .income, amount: "100", category: salary),
      try transaction(3, day: 2, amount: "2.25", account: bank),
      try transaction(4, month: 2, day: 3, kind: .transfer, amount: "10"),
      try transaction(5, month: 2, day: 3, amount: "7", revision: 2),
      try transaction(6, month: 2, day: 4, amount: "3", note: "Taxi", lifecycle: .tombstoned),
      try transaction(7, month: 2, day: 4, kind: .expense, amount: "5", unit: "EUR"),
    ]
  }

  @Test("entries are newest first with a stable order and indicators")
  func ordersAndMarksEntries() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let dates = browser.entries.map { $0.occurredAt }
    #expect(dates == dates.sorted(by: >))
    let edited = try #require(browser.entries.first { $0.revision == 2 })
    #expect(edited.indicators == [.edited])
    let closed = try #require(browser.entries.first { $0.lifecycle == .tombstoned })
    #expect(closed.indicators == [.note, .closed])
    #expect(browser.entries.first { $0.kind == .transfer }?.indicators == [.transfer])
    // Same input in another order gives the same order.
    let shuffled = LedgerBrowser(transactions: try Self.sample().reversed())
    #expect(shuffled.entries.map(\.id) == browser.entries.map(\.id))
  }

  @Test("a cross-currency transfer shows what arrived and the rate")
  func showsConversionDetail() throws {
    let usd = try CurrencyAmount(unitCode: "USD", amount: ExactDecimal("100"))
    let inr = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("8325.50"))
    let conversion = try LedgerConversion(
      sourceAmount: usd, convertedAmount: inr, rate: ExactDecimal("0.0120112906"),
      rateScale: 10, rounding: .halfEven)
    let transactionID = try StableLedgerID.transaction(
      origin: Self.origin, localKey: String(format: "%064x", 99))
    let when = try SourceTemporal(
      resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 3, day: 1), hour: 9),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute)
    let draft = try LedgerTransactionDraft(
      effects: [
        try .init(accountID: Self.cash, direction: .decrease, amount: usd),
        try .init(accountID: Self.bank, direction: .increase, amount: inr),
      ], categoryID: nil, kind: .transfer, occurredAt: when,
      roundingPolicy: conversion.rounding, sourceLiterals: try conversion.literals,
      origin: Self.origin)
    let revision = try LedgerTransactionRevision(
      id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
      transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
      createdAt: UTCInstant(epochMilliseconds: 0))
    let fx = try LedgerTransactionSnapshot(id: transactionID, currentRevision: revision)

    let browser = LedgerBrowser(transactions: try Self.sample() + [fx])

    let entry = try #require(browser.entry(id: transactionID))
    #expect(entry.indicators == [.transfer, .conversion])
    #expect(
      entry.conversion
        == "received 8325.50 INR, rate 0.0120112906 USD per INR")
    // Same-currency transfers and everything else carry no conversion line.
    #expect(browser.entries.filter { $0.id != transactionID }.allSatisfy { $0.conversion == nil })
  }

  /// A draft keeps its effects sorted by account ID, which says nothing about direction, so both
  /// ID orders have to read the same way.
  @Test("a transfer lists the account the money left first", arguments: [true, false])
  func transferFollowsTheMoney(leavesLowerID: Bool) throws {
    let from = leavesLowerID ? Self.cash : Self.bank
    let to = leavesLowerID ? Self.bank : Self.cash
    let sent = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("41625"))
    let received = try CurrencyAmount(unitCode: "USD", amount: ExactDecimal("500.00"))
    let transactionID = try StableLedgerID.transaction(
      origin: Self.origin, localKey: String(format: "%064x", 98))
    let draft = try LedgerTransactionDraft(
      effects: [
        try .init(accountID: from, direction: .decrease, amount: sent),
        try .init(accountID: to, direction: .increase, amount: received),
      ], categoryID: nil, kind: .transfer,
      occurredAt: try SourceTemporal(
        resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 3, day: 1), hour: 9),
        in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute),
      origin: Self.origin)
    let transfer = try LedgerTransactionSnapshot(
      id: transactionID,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: 1),
        transactionID: transactionID, revision: 1, predecessorID: nil, draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 0)))

    let browser = LedgerBrowser(transactions: [transfer])

    let entry = try #require(browser.entries.first)
    #expect(entry.accountIDs == [from, to])
    #expect(entry.amount == sent)
    // Both amounts are on screen, so searching for either finds the transfer.
    for text in ["41625", "500.00"] {
      #expect(browser.matches(mode: .daily, filter: .init(text: text)) == [0])
    }
  }

  @Test("five modes group by day, month, everything, or notes only")
  func groupsByMode() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    #expect(
      browser.page(mode: .daily, pageIndex: 0).sections.map(\.id)
        == ["2026-02-04", "2026-02-03", "2026-01-02", "2026-01-01"])
    #expect(
      browser.page(mode: .calendar, pageIndex: 0).sections.map(\.id)
        == ["2026-02-04", "2026-02-03", "2026-01-02", "2026-01-01"])
    #expect(browser.page(mode: .monthly, pageIndex: 0).sections.map(\.id) == ["2026-02", "2026-01"])
    #expect(browser.page(mode: .total, pageIndex: 0).sections.map(\.id) == ["total"])
    let notes = browser.page(mode: .note, pageIndex: 0)
    #expect(notes.matchCount == 2)
    #expect(notes.entries.allSatisfy { $0.note != nil })
  }

  @Test("totals count active income and expense per currency, across pages")
  func totalsAreExactAndPerCurrency() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let page = browser.page(mode: .monthly, pageIndex: 0, pageSize: 1)
    #expect(page.pageCount == 7)
    #expect(page.sections.count == 1)
    let january = try LedgerBrowser(transactions: Self.sample())
      .page(mode: .monthly, pageIndex: 3, pageSize: 2)
    // Page 3 holds January entries; its section total covers all of January, not just the page.
    let section = try #require(january.sections.first { $0.id == "2026-01" })
    #expect(section.totals.map(\.unitCode) == ["USD"])
    #expect(section.totals.first?.income?.rawLiteral == "100")
    #expect(section.totals.first?.expense?.rawLiteral == "6.75")
    // Overall: closed entries and transfers do not count; EUR stays separate.
    let overall = browser.totals(mode: .total)
    #expect(overall.map(\.unitCode) == ["EUR", "USD"])
    #expect(overall.first?.expense?.rawLiteral == "5")
    #expect(overall.last?.expense?.rawLiteral == "13.75")
  }

  @Test("a selection totals its own entries: per currency, transfers and closed ones excluded")
  func selectionTotals() throws {
    let sample = try Self.sample()
    let browser = LedgerBrowser(transactions: sample)
    let ids = sample.map(\.id)
    // Coffee 4.50, salary 100, bank 2.25, a transfer, a closed taxi, EUR 5; one id twice and
    // one the browser doesn't hold.
    let picked = [ids[0], ids[1], ids[2], ids[3], ids[5], ids[6], ids[0], "not-an-entry"]
    let totals = browser.totals(of: picked)
    #expect(totals.map(\.unitCode) == ["EUR", "USD"])
    #expect(totals[0].income?.rawLiteral == "0")
    #expect(totals[0].expense?.rawLiteral == "5")
    #expect(totals[1].income?.rawLiteral == "100")
    #expect(totals[1].expense?.rawLiteral == "6.75")
    // Only a transfer: nothing in or out, so no currency at all.
    #expect(browser.totals(of: [ids[3]]).isEmpty)
    #expect(browser.totals(of: []).isEmpty)
    // Selecting everything matches the whole-ledger total.
    #expect(browser.totals(of: ids) == browser.totals(mode: .total))
  }

  @Test("filters narrow by text, account, category, kind, closed and day")
  func filtersNarrow() throws {
    let browser = LedgerBrowser(
      transactions: try Self.sample(), accountNames: [Self.bank: "Bank"],
      categoryNames: [Self.salary: "Salary"])
    func count(_ filter: LedgerBrowseFilter) -> Int {
      browser.page(mode: .daily, filter: filter, pageIndex: 0).matchCount
    }
    #expect(!LedgerBrowseFilter().isActive)
    #expect(count(.init(text: "coffee")) == 1)
    #expect(count(.init(text: "  COFFEE beans ")) == 1)
    #expect(count(.init(text: "salary")) == 1)
    #expect(count(.init(text: "bank")) == 2)  // the bank expense and the transfer into bank
    #expect(count(.init(text: "eur")) == 1)
    #expect(count(.init(accountID: Self.bank)) == 2)
    #expect(count(.init(categoryID: Self.salary)) == 1)
    #expect(count(.init(kinds: [.income, .transfer])) == 2)
    // A main category stands for its subcategories too, and only for its own.
    var main = LedgerBrowseFilter(categoryID: Self.food)
    let alone = count(main)
    main.subcategoryIDs = [Self.salary]
    #expect(count(main) == alone + 1)
    #expect(count(.init(includesClosed: false)) == 6)
    #expect(count(.init(day: try SourceLocalDate(year: 2026, month: 2, day: 4))) == 2)
    // The first and last day belong to a stretch of days, such as a budget's week.
    var week = LedgerBrowseFilter()
    week.dates = try SourceLocalDate(year: 2026, month: 2, day: 3)...SourceLocalDate(
      year: 2026, month: 2, day: 4)
    #expect(week.isActive)
    let inWeek = browser.matches(mode: .daily, filter: week).map { browser.entries[$0] }
    #expect(Set(inWeek.map(\.occurredAt.date.day)) == [3, 4])
    #expect(inWeek.allSatisfy { $0.occurredAt.date.month == 2 })
    let none = browser.page(mode: .daily, filter: .init(text: "nothing-like-this"), pageIndex: 0)
    #expect(none.matchCount == 0)
    #expect(none.sections.isEmpty)
    #expect(none.pageCount == 1)
  }

  /// #285: a long installment plan must not push today's entries down the list.
  @Test("the list can stop at a day, and says nothing is filtered")
  func stopsAtADay() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let shown = LedgerBrowseFilter(through: try SourceLocalDate(year: 2026, month: 2, day: 3))
    #expect(!shown.isActive)
    let matches = browser.matches(mode: .daily, filter: shown).map { browser.entries[$0] }
    #expect(matches.count == 5)
    #expect(matches.first?.occurredAt.date == (try SourceLocalDate(year: 2026, month: 2, day: 3)))
    #expect(browser.totals(mode: .daily, filter: shown).map(\.unitCode) == ["USD"])
  }

  @Test("an edited entry is found again on its page")
  func editReturnsToTheSamePosition() throws {
    var transactions = try (0..<250).map {
      try Self.transaction($0, day: 1 + $0 % 28, hour: $0 % 24)
    }
    let browser = LedgerBrowser(transactions: transactions)
    let target = browser.entries[173].id
    #expect(browser.pageIndex(of: target, mode: .daily, pageSize: 100) == 1)
    // The edit bumps the revision and amount; position stays the same.
    let index = try #require(transactions.firstIndex { $0.id == target })
    transactions[index] = try Self.transaction(
      index, day: 1 + index % 28, hour: index % 24, amount: "9.99", revision: 2)
    let after = LedgerBrowser(transactions: transactions)
    #expect(after.pageIndex(of: target, mode: .daily, pageSize: 100) == 1)
    #expect(after.entry(id: target)?.indicators.contains(.edited) == true)
    #expect(after.pageIndex(of: target, mode: .note) == nil)
    #expect(after.pageIndex(of: String(repeating: "0", count: 64), mode: .daily) == nil)
    // Out-of-range pages clamp instead of showing nothing.
    #expect(after.page(mode: .daily, pageIndex: 99).pageIndex == 2)
    #expect(after.page(mode: .daily, pageIndex: -4).pageIndex == 0)
  }

  @Test("calendar summarizes each day of a month")
  func calendarDays() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let days = browser.calendar(.init(year: 2026, month: 2))
    #expect(days.map(\.date.day) == [3, 4])
    #expect(days.map(\.count) == [2, 2])
    #expect(days.first?.totals.first?.expense?.rawLiteral == "7")
    #expect(browser.calendar(.init(year: 2026, month: 3)).isEmpty)
  }

  @Test("the calendar's month limits its entries and totals, and is not an active filter")
  func calendarMonthLimitsEntries() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let february = LedgerBrowseFilter(month: .init(year: 2026, month: 2))
    #expect(!february.isActive)
    let shown = browser.page(mode: .calendar, filter: february, pageIndex: 0)
    let days = browser.calendar(.init(year: 2026, month: 2))
    #expect(shown.matchCount == days.reduce(0) { $0 + $1.count })
    #expect(shown.entries.allSatisfy { $0.occurredAt.date.year == 2026 && $0.occurredAt.date.month == 2 })
    // The strip of days is the whole month whichever month or day is being looked at.
    #expect(browser.calendar(.init(year: 2026, month: 2), filter: .init(month: .init(year: 2025, month: 1))) == days)
    let empty = LedgerBrowseFilter(month: .init(year: 2026, month: 3))
    #expect(browser.page(mode: .calendar, filter: empty, pageIndex: 0).matchCount == 0)
    #expect(browser.totals(mode: .calendar, filter: empty).isEmpty)
  }

  @Test("a 100,000-entry ledger stays paged and fast")
  func largeLedgerStaysPaged() throws {
    let units = ["USD", "EUR", "INR"]
    let transactions = try (0..<100_000).map { n in
      try Self.transaction(
        n, year: 2016 + n % 10, month: 1 + n % 12, day: 1 + n % 28, hour: n % 24,
        kind: n % 5 == 0 ? .income : .expense, amount: "\(1 + n % 997).\(n % 100)",
        unit: units[n % 3], note: n % 7 == 0 ? "note \(n)" : nil,
        account: n % 2 == 0 ? Self.cash : Self.bank)
    }
    var browser: LedgerBrowser?
    let build = try Self.workingTime { browser = LedgerBrowser(transactions: transactions) }
    let ledger = try #require(browser)
    var page: LedgerBrowsePage?
    let firstPage = try Self.workingTime { page = ledger.page(mode: .daily, pageIndex: 0) }
    let filtered = try Self.workingTime {
      _ = ledger.page(mode: .monthly, filter: .init(text: "note 7"), pageIndex: 3)
    }
    let totals = try Self.workingTime { _ = ledger.totals(mode: .daily, filter: .init(kinds: [.income])) }
    let target = ledger.entries[87_654].id
    var position: Int?
    let locate = try Self.workingTime { position = ledger.pageIndex(of: target, mode: .daily) }

    #expect(page?.entries.count == LedgerBrowser.defaultPageSize)
    #expect(page?.pageCount == 1_000)
    #expect(position == 876)
    // Generous ceilings for a debug build on a shared CI runner; a regression to quadratic work
    // would blow far past them. Only this test's own work counts, so tests that run beside it on a
    // busy Mac can't push it over.
    #expect(build < .seconds(5), "build took \(build)")
    #expect(firstPage < .seconds(1), "first page took \(firstPage)")
    #expect(filtered < .seconds(1), "filtered page took \(filtered)")
    #expect(locate < .seconds(1), "locating an entry took \(locate)")
    #expect(totals < .seconds(2), "totals took \(totals)")
  }

  /// How long this thread worked on `body`, without the time it waited for a processor.
  private static func workingTime(_ body: () throws -> Void) throws -> Duration {
    func now() throws -> Duration {
      var time = timespec()
      try #require(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0, "no processor clock")
      return .seconds(Int64(time.tv_sec)) + .nanoseconds(Int64(time.tv_nsec))
    }
    let start = try now()
    try body()
    return try now() - start
  }

  @Test("a split purchase is one row on its day, and every line counts in the totals")
  func splitPurchaseIsOneRowOnItsDay() throws {
    let split = [
      try LedgerSourceLiteral(field: "split.purchaseID", literal: Self.bank),
      try LedgerSourceLiteral(field: "split.note", literal: "Weekly market"),
    ]
    let lines = [
      try Self.transaction(11, day: 2, hour: 23, amount: "100", note: "Rice", literals: split),
      try Self.transaction(
        12, day: 2, hour: 1, amount: "20", category: Self.salary, literals: split),
    ]
    let paid = try Self.transaction(13, day: 2, amount: "7")
    let later = try Self.transaction(14, day: 5, amount: "3")
    let browser = LedgerBrowser(
      transactions: lines + [paid, later], countingWithoutRows: Set(lines.map(\.id)))
    func spent(_ totals: [LedgerBrowseTotal]) -> String? { totals.first?.expense?.description }

    #expect(browser.rowCount == 2)
    #expect(spent(browser.totals(mode: .daily)) == "130")
    let page = browser.page(mode: .daily, pageIndex: 0)
    #expect(page.matchCount == 3)
    #expect(page.entries.map(\.id) == [later.id, lines[0].id, paid.id])
    #expect(page.entries.map(\.splitPurchaseID) == [nil, Self.bank, nil])
    #expect(page.sections.map { spent($0.totals) } == ["3", "127"])
    #expect(
      browser.page(mode: .monthly, pageIndex: 1, pageSize: 1).sections.map { spent($0.totals) }
        == ["130"])
    // Every page's day total is the whole day's, whichever of its rows the page holds.
    for index in 1...2 {
      let one = browser.page(mode: .daily, pageIndex: index, pageSize: 1)
      #expect(one.pageCount == 3 && one.sections.map { spent($0.totals) } == ["127"])
      // It holds one of the day's two rows, so the day's total doesn't just repeat that row.
      #expect(one.sections.map(\.entries.count) == [1] && one.sections.map(\.rowCount) == [2])
    }
    #expect(browser.pageIndex(of: paid.id, mode: .daily, pageSize: 1) == 2)
    #expect(browser.pageIndex(ofSplitPurchase: Self.bank, mode: .daily, pageSize: 1) == 1)
    #expect(browser.pageIndex(ofLastOf: [later.id, paid.id], mode: .daily, pageSize: 1) == 2)
    #expect(browser.pageIndex(ofLastOf: [], mode: .daily) == nil)
    // Its lines can't be selected one by one.
    #expect(browser.pageIndex(of: lines[0].id, mode: .daily) == nil)
    #expect(
      browser.matches(mode: .daily, filter: .init()).map { browser.entries[$0].id }
        == [later.id, paid.id])
    let days = browser.calendar(.init(year: 2026, month: 1))
    #expect(days.map { spent($0.totals) } == ["127", "3"])
    // What a CSV file lists.
    #expect(browser.counted(mode: .daily, filter: .init()).count == 4)

    // A purchase dated later is one entry, also when it is the only one.
    let new = try SourceLocalDate(year: 2026, month: 1, day: 1)
    let all = browser.count(after: new, mode: .daily, filter: .init())
    #expect(all.later == 3 && all.all == 3)
    let onlySplit = LedgerBrowser(
      transactions: lines + [try Self.transaction(15)], countingWithoutRows: Set(lines.map(\.id)))
      .count(after: new, mode: .daily, filter: .init())
    #expect(onlySplit.later == 1 && onlySplit.all == 2)

    // The purchase's own note finds its lines, whatever each one says.
    #expect(spent(browser.totals(mode: .daily, filter: .init(text: "weekly"))) == "120")

    // A filter counts only the line that matches, and says which purchase it is part of.
    let filter = LedgerBrowseFilter(categoryID: Self.salary)
    #expect(spent(browser.totals(mode: .daily, filter: filter)) == "20")
    let filtered = browser.page(mode: .daily, filter: filter, pageIndex: 0)
    #expect(filtered.entries.map(\.splitPurchaseID) == [Self.bank])
    #expect(filtered.entries.map(\.id) == [lines[1].id])
    #expect(
      browser.pageIndex(ofSplitPurchase: Self.bank, mode: .daily, filter: .init(kinds: [.income]))
        == nil)

    // What was paid in all finds it, although no line has that amount.
    let byAmount = browser.page(mode: .daily, filter: .init(text: "120.00"), pageIndex: 0)
    #expect(byAmount.entries.map(\.splitPurchaseID) == [Self.bank])
  }

  @Test("months are summed newest first, whichever month is on show")
  func summarizesMonths() throws {
    let browser = LedgerBrowser(transactions: try Self.sample())
    let months = browser.months()
    #expect(months.map(\.month) == [.init(year: 2026, month: 2), .init(year: 2026, month: 1)])
    #expect(months.map(\.count) == [4, 3])
    #expect(months[1].totals.first?.income?.rawLiteral == "100")
    #expect(months[1].totals.first?.expense?.rawLiteral == "6.75")
    let looking = LedgerBrowseFilter(
      day: try SourceLocalDate(year: 2026, month: 1, day: 1), month: .init(year: 2026, month: 1))
    #expect(browser.months(filter: looking) == months)
    #expect(browser.months(filter: .init(text: "coffee")).map(\.count) == [1])
    #expect(LedgerBrowser(transactions: []).months().isEmpty)
    for summary in months {
      #expect(browser.totals(mode: .daily, filter: .init(month: summary.month)) == summary.totals)
    }
  }

  @Test("a month is compared with the same days of the one before")
  func comparesWithTheMonthBefore() throws {
    let browser = LedgerBrowser(
      transactions: [
        try Self.transaction(1, year: 2025, month: 12, day: 3, amount: "10"),
        try Self.transaction(2, year: 2025, month: 12, day: 31, amount: "5"),
        try Self.transaction(3, year: 2026, month: 1, day: 30, amount: "8"),
        try Self.transaction(4, year: 2026, month: 2, day: 28, amount: "4"),
      ])
    func spent(_ month: LedgerBrowseMonth, _ day: Int?) -> String? {
      let today = day.flatMap {
        try? SourceLocalDate(year: month.year, month: month.month, day: $0)
      }
      return browser.totalsOfMonth(before: month, through: today).first?.expense?.rawLiteral
    }
    let january = LedgerBrowseMonth(year: 2026, month: 1)
    #expect(spent(january, nil) == "15")
    #expect(spent(january, 20) == "10")
    // February is shorter: its last day stands for all of it.
    #expect(spent(.init(year: 2026, month: 3), 31) == "4")
    #expect(spent(.init(year: 2025, month: 12), nil) == nil)
  }

  @Test("a month can start on another day, and short months never lose or repeat one")
  func monthsStartOnTheChosenDay() throws {
    for startDay in [1, 15, 29, 30, 31] {
      // Every day from January 2027 to February 2029, a leap year among them, is in one month.
      var month = LedgerBrowseMonth(year: 2027, month: 1, startDay: startDay)
      var last = try #require(month.moved(by: -1).dates.last)
      while month < LedgerBrowseMonth(year: 2029, month: 2) {
        for date in month.dates {
          #expect(try date == LedgerSchedule.addingDays(1, to: last), "start day \(startDay)")
          #expect(month.contains(date) && !month.moved(by: 1).contains(date))
          last = date
        }
        month = month.moved(by: 1)
      }
    }
    let late = LedgerBrowseMonth(year: 2027, month: 2, startDay: 31)
    #expect(late.dates.first == (try SourceLocalDate(year: 2027, month: 2, day: 28)))
    #expect(late.dates.last == (try SourceLocalDate(year: 2027, month: 3, day: 30)))
    #expect(late.moved(by: -2) == LedgerBrowseMonth(year: 2026, month: 12, startDay: 31))
  }

  @Test("the list, Months and the calendar cover the same days of a month from the 15th")
  func summarizesShiftedMonths() throws {
    let browser = LedgerBrowser(
      transactions: [
        try Self.transaction(1, year: 2026, month: 1, day: 14, amount: "1"),
        try Self.transaction(2, year: 2026, month: 1, day: 15, amount: "2"),
        try Self.transaction(3, year: 2026, month: 2, day: 14, amount: "4"),
        try Self.transaction(4, year: 2026, month: 2, day: 15, amount: "8"),
      ])
    let months = browser.months(startDay: 15)
    #expect(months.map(\.month.month) == [2, 1, 12])
    #expect(months.map { $0.totals.first?.expense?.rawLiteral } == ["8", "6", "1"])
    for summary in months {
      #expect(browser.totals(mode: .daily, filter: .init(month: summary.month)) == summary.totals)
      #expect(browser.calendar(summary.month).reduce(0) { $0 + $1.count } == summary.count)
    }
    #expect(browser.calendar(months[1].month).map(\.date.day) == [15, 14])
  }

  @Test("a month from the 31st is compared with as much of the one before")
  func comparesShiftedMonths() throws {
    let browser = LedgerBrowser(
      transactions: [
        try Self.transaction(1, year: 2026, month: 1, day: 30, amount: "1"),
        try Self.transaction(2, year: 2026, month: 1, day: 31, amount: "2"),
        try Self.transaction(3, year: 2026, month: 2, day: 5, amount: "4"),
        try Self.transaction(4, year: 2026, month: 2, day: 6, amount: "8"),
      ])
    let month = LedgerBrowseMonth(year: 2026, month: 2, startDay: 31)
    func spent(_ month_: Int, _ day: Int) throws -> String? {
      let today = try SourceLocalDate(year: 2026, month: month_, day: day)
      #expect(month.contains(today))
      return browser.totalsOfMonth(before: month, through: today).first?.expense?.rawLiteral
    }
    // Its first day is 28 February, and the month before began on 31 January.
    #expect(try spent(2, 28) == "2")
    #expect(try spent(3, 5) == "6")
    #expect(try spent(3, 30) == "14")
    #expect(browser.totalsOfMonth(before: month).first?.expense?.rawLiteral == "14")
  }

  @Test("notes, split payments and a set of entries can be filtered")
  func filtersNotesSplitsAndIDs() throws {
    let split = [try LedgerSourceLiteral(field: "split.purchaseID", literal: Self.bank)]
    let line = try Self.transaction(11, day: 2, amount: "100", literals: split)
    let sample = try Self.sample()
    let browser = LedgerBrowser(transactions: sample + [line], countingWithoutRows: [line.id])
    func ids(_ change: (inout LedgerBrowseFilter) -> Void) -> [String] {
      var filter = LedgerBrowseFilter()
      change(&filter)
      #expect(filter.isActive)
      return browser.page(mode: .daily, filter: filter, pageIndex: 0).entries.map(\.id)
    }
    #expect(Set(ids { $0.withNote = true }) == [sample[0].id, sample[5].id])
    #expect(ids { $0.splitsOnly = true } == [line.id])
    #expect(ids { $0.onlyIDs = [sample[2].id, "gone"] } == [sample[2].id])
    #expect(ids { $0.onlyIDs = [] }.isEmpty)
  }

  @Test func tagFilterAndSearchUseTheCurrentRevisionsTags() throws {
    let transactions = try Self.sample()
    let trip = String(repeating: "e", count: 64)
    let shared = String(repeating: "f", count: 64)
    let first = transactions[0].currentRevision.id
    let third = transactions[2].currentRevision.id
    let browser = LedgerBrowser(
      transactions: transactions,
      revisionTags: [first: try LedgerTagLinks([trip, shared]), third: try LedgerTagLinks([trip])],
      tagNames: [trip: "Goa trip", shared: "Shared"])

    #expect(browser.entry(id: transactions[0].id)?.tagIDs == [trip, shared].sorted())
    #expect(browser.entry(id: transactions[1].id)?.tagIDs == [])

    let byTag = LedgerBrowseFilter(tagID: trip)
    #expect(byTag.isActive)
    #expect(
      Set(browser.page(mode: .total, filter: byTag, pageIndex: 0).entries.map(\.id))
        == [transactions[0].id, transactions[2].id])
    #expect(
      browser.page(mode: .total, filter: .init(tagID: shared), pageIndex: 0).entries.map(\.id)
        == [transactions[0].id])

    // Tag names are searchable like category and account names.
    #expect(
      browser.page(mode: .total, filter: .init(text: "goa"), pageIndex: 0).matchCount == 2)
  }
}
