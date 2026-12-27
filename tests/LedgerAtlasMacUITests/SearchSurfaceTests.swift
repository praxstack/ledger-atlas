import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #288: Search opened on every entry in the ledger, so its question examples never showed and a
/// large ledger was listed whole for nothing. Synthetic data only.
@MainActor
@Test func searchWithNothingTypedListsNothing() throws {
  let origin = try LedgerOrigin.macNative()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "1", count: 64)),
    name: "Cash", currencyUnit: "INR", origin: origin)
  let id = try StableLedgerID.transaction(
    origin: origin, localKey: String(repeating: "2", count: 64))
  let draft = try LedgerTransactionDraft(
    effects: [
      LedgerTransactionEffect(
        accountID: account.id, direction: .decrease,
        amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("40")))
    ], categoryID: nil, kind: .expense,
    occurredAt: SourceTemporal(
      startOf: SourceLocalDate(year: 2026, month: 12, day: 1),
      in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
    note: "Chai", origin: origin)
  let revision = try LedgerTransactionRevision(
    id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
    predecessorID: nil, draft: draft, lifecycle: .active,
    createdAt: UTCInstant(epochMilliseconds: 0))
  let snapshot = LedgerStore.LedgerReadSnapshot(
    accounts: [account],
    transactions: [try LedgerTransactionSnapshot(id: id, currentRevision: revision, links: [])],
    revisionHistory: [], undisplayedImportedEventCount: 0)

  #expect(SearchResult.matching(LedgerSearchQuery(), in: snapshot).isEmpty)
  let found = SearchResult.matching(LedgerSearchQuery(textContains: "chai"), in: snapshot)
  #expect(found.map(\.id) == ["entry-\(id)"])
}

@MainActor
@Test func aValueIsWorkedOutOncePerKey() {
  let last = LastValue<Int, String>()
  var made = 0
  func value(_ key: Int) -> String {
    last.value(for: key) {
      made += 1
      return "\(key)"
    }
  }
  #expect([value(1), value(1), value(2), value(2), value(1)] == ["1", "1", "2", "2", "1"])
  #expect(made == 3)
}
