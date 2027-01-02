import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #355: choosing the entry a receipt belongs to. Made-up entries only.
@Suite("Receipt entries")
struct ReceiptEntriesTests {
  private static let origin = try! LedgerOrigin.macNative()
  private static func key(_ n: Int) -> String { String(format: "%064x", n) }

  static func snapshot(
    _ entries: [(note: String?, day: Int, amount: String, lifecycle: LedgerLifecycleState)],
    purchase: String? = nil
  ) throws -> LedgerStore.LedgerReadSnapshot {
    let card = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key(1)), name: "Axis Card",
      currencyUnit: "INR", origin: origin)
    let food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key(2)), name: "Eating out",
      kind: .expense, origin: origin)
    let first = try SourceLocalDate(year: 2026, month: 8, day: 1)
    return LedgerStore.LedgerReadSnapshot(
      accounts: [card],
      transactions: try entries.enumerated().map { index, entry in
        let id = try StableLedgerID.transaction(origin: origin, localKey: key(index))
        let draft = try LedgerTransactionDraft(
          effects: [
            .init(
              accountID: card.id, direction: .decrease,
              amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(entry.amount)))
          ], categoryID: food.id, kind: .expense,
          occurredAt: SourceTemporal(
            startOf: LedgerSchedule.addingDays(entry.day - 1, to: first),
            in: SourceTimeZone(fixedOffsetSeconds: 0)), note: entry.note,
          sourceLiterals: purchase.map { [try .init(field: "split.purchaseID", literal: $0)] } ?? [],
          origin: origin)
        return try LedgerTransactionSnapshot(
          id: id,
          currentRevision: LedgerTransactionRevision(
            id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
            revision: 1, predecessorID: nil, draft: draft, lifecycle: entry.lifecycle,
            createdAt: UTCInstant(epochMilliseconds: 0)))
      }, revisionHistory: [], undisplayedImportedEventCount: 0, categories: [food])
  }

  private static func entries(
    _ snapshot: LedgerStore.LedgerReadSnapshot?, hidesAmounts: Bool = false
  ) -> ReceiptEntries {
    ReceiptEntries(
      snapshot,
      formatter: LedgerDisplayFormatter(
        locale: Locale(identifier: "en_IN"), hidesAmounts: hidesAmounts))
  }

  @Test("an entry reads like its row in Transactions, with its date")
  func saysWhatTheRowSays() throws {
    let snapshot = try Self.snapshot([
      ("Café Blue", 5, "120.50", .active), (nil, 6, "75", .active), ("Taxi", 7, "9", .tombstoned),
    ])
    let ids = snapshot.transactions.map(\.id)
    let entries = Self.entries(snapshot)
    #expect(
      entries.words(for: ids[0])?.line
        == "Café Blue · 5 Aug 2026 · Eating out · Axis Card · \u{2212}₹120.50")
    #expect(
      entries.words(for: ids[0])?.spoken
        == "Café Blue, 5 Aug 2026 · Eating out · Axis Card, \u{2212}₹120.50")
    // The category is the name here, so it isn't said twice.
    #expect(
      entries.words(for: ids[1])?.line
        == "Eating out · 6 Aug 2026 · Axis Card · \u{2212}₹75.00")
    // A receipt can still belong to an entry deleted later: it says so, and isn't offered again.
    #expect(entries.words(for: ids[2])?.detail.hasSuffix("· deleted") == true)
    #expect(entries.matches("taxi").isEmpty)
    #expect(entries.matches("cafe").map(\.id) == [ids[0]])
    #expect(entries.matches("6 aug").map(\.id) == [ids[1]])
    #expect(entries.words(for: "missing") == nil)
    #expect(Self.entries(nil).matches("cafe").isEmpty)
  }

  @Test("hidden amounts stay hidden in every line")
  func hidesAmounts() throws {
    let snapshot = try Self.snapshot([("Cafe 120", 5, "120.50", .active)])
    let words = try #require(
      Self.entries(snapshot, hidesAmounts: true).words(for: snapshot.transactions[0].id))
    #expect(!words.line.contains("120") && !words.spoken.contains("120"))
    #expect(words.line.contains("5 Aug 2026"))
    #expect(words.spoken.hasSuffix(LedgerDisplayFormatter.hiddenAmountLabel))
  }
}
