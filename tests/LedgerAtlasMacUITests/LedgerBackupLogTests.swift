import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #289: the app never said when the ledger was last backed up. Synthetic data only.

private let ledger = URL(fileURLWithPath: "/ledgers/Home.sqlite")

private func day(_ month: Int, _ day: Int) throws -> SourceLocalDate {
  try SourceLocalDate(year: 2026, month: month, day: day)
}

private func entry(writtenAt milliseconds: Int64) throws -> LedgerTransactionSnapshot {
  let origin = try LedgerOrigin.macNative()
  let id = try StableLedgerID.transaction(origin: origin, localKey: String(repeating: "2", count: 64))
  let account = try StableLedgerID.account(origin: origin, localKey: String(repeating: "1", count: 64))
  let draft = try LedgerTransactionDraft(
    effects: [
      LedgerTransactionEffect(
        accountID: account, direction: .decrease,
        amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("40")))
    ], categoryID: nil, kind: .expense,
    occurredAt: SourceTemporal(
      startOf: day(10, 1), in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
    note: nil, origin: origin)
  let revision = try LedgerTransactionRevision(
    id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
    predecessorID: nil, draft: draft, lifecycle: .active,
    createdAt: UTCInstant(epochMilliseconds: milliseconds))
  return try LedgerTransactionSnapshot(id: id, currentRevision: revision, links: [])
}

@Test func aLedgerNeverBackedUpIsSaidSoAfterItsFirstMonth() throws {
  let entries = [try entry(writtenAt: 1_000)]
  var log = LedgerBackupLog()
  func check(_ day: SourceLocalDate, _ entries: [LedgerTransactionSnapshot], _ expected: Bool) {
    #expect(log.isDue(ledger, on: day, transactions: entries) == expected, "\(day)")
  }
  try check(day(12, 27), entries, false)
  log.watch(ledger, on: try day(11, 1))
  log.watch(ledger, on: try day(11, 20))  // Seen again: the month still counts from the first.
  try check(day(11, 30), entries, false)
  try check(day(12, 1), entries, true)
  try check(day(12, 1), [], false)

  log.later(ledger, on: try day(12, 1))
  try check(day(12, 7), entries, false)
  try check(day(12, 8), entries, true)
}

@Test func aBackupIsDueAgainOnlyOnceSomethingChanged() throws {
  var log = LedgerBackupLog()
  func check(_ day: SourceLocalDate, _ entries: [LedgerTransactionSnapshot], _ expected: Bool) {
    #expect(log.isDue(ledger, on: day, transactions: entries) == expected, "\(day)")
  }
  log.watch(ledger, on: try day(10, 1))
  let november = try day(11, 1)
  log.saved(ledger, on: try day(11, 1), at: UTCInstant(epochMilliseconds: 5_000))
  #expect(log.lastBackup(of: ledger) == november)
  let old = [try entry(writtenAt: 1_000)]
  let new = [try entry(writtenAt: 9_000)]
  try check(day(11, 30), new, false)
  try check(day(12, 1), new, true)
  try check(day(12, 1), old, false)
}

@Test func theBackupLogIsKeptBetweenLaunches() throws {
  let name = "ledger-atlas.tests.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: name))
  defer { defaults.removePersistentDomain(forName: name) }
  #expect(LedgerBackupLog.load(from: defaults) == LedgerBackupLog())
  var log = LedgerBackupLog()
  log.saved(ledger, on: try day(11, 1), at: UTCInstant(epochMilliseconds: 5_000))
  log.save(to: defaults)
  #expect(LedgerBackupLog.load(from: defaults) == log)
}
