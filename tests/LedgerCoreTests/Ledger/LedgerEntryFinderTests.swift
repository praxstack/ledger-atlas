import Foundation
import Testing

@testable import LedgerCore

/// #355: picking the entry a receipt belongs to, by what its row in Transactions shows and by date.
@Suite("Ledger entry finder")
struct LedgerEntryFinderTests {
  private static let origin = try! LedgerOrigin(id: String(repeating: "7", count: 64), label: "local")
  private static let card = String(repeating: "a", count: 64)
  private static let food = String(repeating: "c", count: 64)

  /// Made-up entry `n`; its ID ends in `n`.
  private static func entry(
    _ n: Int, _ year: Int, _ month: Int, _ day: Int, _ amount: String, note: String? = nil,
    lifecycle: LedgerLifecycleState = .active, purchase: String? = nil
  ) throws -> LedgerTransactionSnapshot {
    let id = try StableLedgerID.transaction(origin: origin, localKey: String(format: "%064x", n))
    let draft = try LedgerTransactionDraft(
      effects: [
        .init(
          accountID: card, direction: .decrease,
          amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount)))
      ], categoryID: food, kind: .expense,
      occurredAt: SourceTemporal(
        startOf: SourceLocalDate(year: year, month: month, day: day),
        in: SourceTimeZone(fixedOffsetSeconds: 0)), note: note,
      sourceLiterals: purchase.map { [try .init(field: "split.purchaseID", literal: $0)] } ?? [],
      origin: origin)
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
        predecessorID: nil, draft: draft, lifecycle: lifecycle,
        createdAt: UTCInstant(epochMilliseconds: 0)))
  }

  private static func finder(
    _ entries: [LedgerTransactionSnapshot], lines: Set<String> = [], locale: String = "en_IN"
  ) -> LedgerEntryFinder {
    LedgerEntryFinder(
      LedgerBrowser(
        transactions: entries, countingWithoutRows: lines, accountNames: [card: "Axis Card"],
        categoryNames: [food: "Eating out"]),
      locale: Locale(identifier: locale))
  }

  private static func amounts(_ found: [LedgerBrowseEntry]) -> [String] {
    found.map(\.amount.amount.rawLiteral)
  }

  @Test("finds by name, category, account and amount, newest first, never a deleted entry")
  func findsWhatTheRowShows() throws {
    let finder = Self.finder([
      try Self.entry(1, 2026, 8, 5, "120.50", note: "Café Blue"),
      try Self.entry(2, 2026, 9, 1, "75", note: "Taxi"),
      try Self.entry(3, 2026, 9, 2, "99", note: "Cafe Red", lifecycle: .tombstoned),
    ])
    func found(_ typed: String) -> [String] { Self.amounts(finder.matches(typed)) }
    #expect(found("cafe") == ["120.50"])
    #expect(found("eating") == ["75", "120.50"])
    #expect(found("axis taxi") == ["75"])
    #expect(found("₹120.5") == ["120.50"])
    for typed in ["", "  ", "red", "99", "active", "closed", "·", "rent"] {
      #expect(found(typed).isEmpty, "\(typed)")
    }
  }

  @Test("finds the day however it is written, and only that day")
  func findsTheDay() throws {
    let finder = Self.finder([
      try Self.entry(1, 2026, 8, 5, "510", note: "Coffee"),
      try Self.entry(2, 2026, 8, 5, "11", note: "Taxi"),
      try Self.entry(3, 2026, 8, 15, "512", note: "Coffee"),
      try Self.entry(4, 2025, 9, 5, "13"),
    ])
    func found(_ typed: String) -> Set<String> { Set(Self.amounts(finder.matches(typed))) }
    for typed in [
      "5 aug", "aug 5", "5 August 2026", "Aug 5, 2026", "5 au", "2026-08-05", "5/8/2026", "05/08/26",
      "05.08.2026",
    ] {
      #expect(found(typed) == ["510", "11"], "\(typed)")
    }
    #expect(found("coffee 5 aug") == ["510"])
    #expect(found("5 aug 11") == ["11"])
    #expect(found("paid for coffee on the 5 aug").isEmpty)
    #expect(found("coffee axis eating out expense inr 5 aug 2026") == ["510"])
    #expect(found("august") == ["510", "11", "512"])
    #expect(found("aug 2026") == ["510", "11", "512"])
    #expect(found("2025") == ["13"])
    #expect(found("sep") == ["13"] && found("sept") == ["13"] && found("sep 2025") == ["13"])
    // No entry on the 1st, so the 1 is part of an amount in August, not of the 10th or the 15th.
    #expect(found("taxi aug 1") == ["11"])
    #expect(found("8 may").isEmpty)
    // A number alone is an amount.
    #expect(found("51") == ["510", "512"])
  }

  @Test("the month comes first where the locale writes it first")
  func followsTheLocale() throws {
    let entries = [
      try Self.entry(1, 2026, 8, 5, "1.50", note: "x"),
      try Self.entry(2, 2026, 5, 8, "2.50", note: "y"),
    ]
    #expect(Self.amounts(Self.finder(entries).matches("5/8/2026")) == ["1.50"])
    #expect(Self.amounts(Self.finder(entries, locale: "en_US").matches("5/8/2026")) == ["2.50"])
    #expect(Self.amounts(Self.finder(entries, locale: "fr_FR").matches("5 août")) == ["1.50"])
  }

  @Test("the words of an entry come before days, and the list stops at its limit")
  func ordersAndStops() throws {
    let march = try (1...30).map { try Self.entry($0, 2026, 3, $0, "\($0)", note: "Rent") }
    let shop = try Self.entry(40, 2024, 1, 1, "400", note: "Market")
    let found = Self.finder(march + [shop]).matches("mar")
    #expect(found.count == 20)
    #expect(Self.amounts(found).prefix(3) == ["400", "30", "29"])
    #expect(Self.finder(march).matches("rent", limit: 5).count == 5)
  }

  @Test("what a split purchase cost in all finds its lines")
  func findsASplitByItsTotal() throws {
    let lines = [
      try Self.entry(1, 2026, 3, 1, "100", note: "Milk", purchase: Self.food),
      try Self.entry(2, 2026, 3, 1, "250", note: "Soap", purchase: Self.food),
      try Self.entry(3, 2026, 3, 1, "35", note: "Taxi"),
    ]
    let finder = Self.finder(lines, lines: [lines[0].id, lines[1].id])
    #expect(Set(Self.amounts(finder.matches("350"))) == ["100", "250"])
    #expect(Self.amounts(finder.matches("350 soap")) == ["250"])
  }
}
