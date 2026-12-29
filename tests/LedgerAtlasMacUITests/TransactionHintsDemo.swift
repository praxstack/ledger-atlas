import LedgerCore
import LedgerStore
import SwiftUI

@testable import LedgerAtlasMacUI

/// Transactions with what the app notices, for a photograph: a category suggested for an entry
/// without one, and a payment that may be written twice. Nothing is written.
@MainActor
struct TransactionHintsDemo {
  enum Question { case category, twice }

  let ledger: LedgerStore.LedgerReadSnapshot
  let entries: [LedgerTransactionSnapshot]

  init(in ledger: LedgerStore.LedgerReadSnapshot) throws {
    self.ledger = ledger
    let food = ledger.categories.first { $0.name == "Food" }
    let transport = ledger.categories.first { $0.name == "Transport" }
    guard let food, let transport, let account = ledger.accounts.first else {
      throw LedgerDomainError.invalidReference
    }
    entries = [
      try Self.entry("1", "Corner Cafe", food, day: 5, amount: "180", from: account),
      try Self.entry("2", "Corner Cafe", food, day: 9, amount: "220", from: account),
      try Self.entry("3", "Corner Cafe", nil, day: 14, amount: "240", from: account),
      try Self.entry("4", "Airport bus", transport, day: 12, amount: "300", from: account),
      try Self.entry("5", "Airport bus", transport, day: 12, amount: "300", from: account),
    ]
  }

  /// The list with the entry that `question` is about selected.
  func list(asking question: Question) -> some View {
    NavigationStack {
      LedgerBrowseList(
        transactions: entries, hiddenIDs: [], accounts: ledger.accounts,
        categories: ledger.categories, splitPurchases: [],
        selectedIDs: .constant([entries[question == .category ? 2 : 4].id]), copy: { _ in },
        tombstone: { _ in }, revisionHistory: entries.map(\.currentRevision),
        fileUnder: { _, _ in }, keepBoth: { _, _ in })
    }
  }

  private static func entry(
    _ digit: String, _ note: String, _ category: LedgerCategory?, day: Int, amount: String,
    from account: LedgerAccount
  ) throws -> LedgerTransactionSnapshot {
    let id = try StableLedgerID.transaction(
      origin: account.origin, localKey: String(repeating: digit, count: 64))
    let when = try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: 10, day: day), hour: 0),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .day)
    let money = try CurrencyAmount(
      unitCode: account.currencyUnit, amount: ExactDecimal(amount))
    let draft = try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(accountID: account.id, direction: .decrease, amount: money)
      ], categoryID: category?.id, kind: .expense, occurredAt: when, note: note,
      origin: account.origin)
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil, draft: draft,
        createdAt: UTCInstant(epochMilliseconds: Int64(digit) ?? 0)))
  }
}
