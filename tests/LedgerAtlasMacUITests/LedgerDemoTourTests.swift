import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

@Test func demoLedgerIsComplete() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = try #require(try LedgerDemoTour.demoLedgerURL(in: directory))
  try LedgerDemoTour.makeDemoLedger(at: url)

  let snapshot = try LedgerStoreLifecycle.open(at: url).store.readSnapshot()
  #expect(snapshot.accounts.count == 7)
  #expect(snapshot.accountGroups.count == 3)
  #expect(snapshot.accounts.filter(\.hidden).count == 1)
  #expect(snapshot.categories.filter { $0.parentID != nil }.count == 1)
  #expect(snapshot.categories.count == 7)
  #expect(snapshot.tags.count == 3)
  #expect(snapshot.memos.count == 2)
  #expect(snapshot.recurrenceRules.count == 1)
  #expect(snapshot.budgets.count == 1)
  // Two opening balances, three months of 16 entries and a transfer, then a currency
  // transfer and its fee.
  #expect(snapshot.transactions.count == 3 * 17 + 2 + 2)
  #expect(
    snapshot.transactions.contains {
      $0.currentRevision.draft.sourceLiterals.contains { $0.field == "conversion.rate" }
    })
  #expect(Set(snapshot.accounts.map(\.currencyUnit)) == ["INR", "USD"])
}

/// "Try sample data" on any day shows a ledger that is in use now: this month has entries, and
/// nothing is dated later than today.
@Test(arguments: ["2026-12-27", "2027-01-01", "2027-02-02", "2028-03-31"])
func theSampleLedgerRunsUpToToday(_ text: String) throws {
  let parts = text.split(separator: "-").compactMap { Int($0) }
  let today = try SourceLocalDate(year: parts[0], month: parts[1], day: parts[2])
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("Sample Household.sqlite")
  try LedgerDemoTour.makeDemoLedger(at: url, withBalanceReceipt: false, today: today)

  let snapshot = try LedgerStoreLifecycle.open(at: url).store.readSnapshot()
  let dates = snapshot.transactions.map { $0.currentRevision.draft.occurredAt.localDateTime.date }
  let latest = try #require(dates.max())
  #expect(latest <= today)
  #expect(snapshot.memos.allSatisfy { $0.date <= today }, "a sample memo is dated later")
  #expect(latest.year == today.year && latest.month == today.month)
  // Two whole months before this one, whatever the day.
  #expect(Set(dates.map { $0.year * 12 + $0.month }).count == 3)
  let rent = try #require(snapshot.recurrenceRules.first)
  #expect(rent.start > today, "the sample's rent must not start out overdue")
  let model = try OverviewModel(snapshot: snapshot, today: today, rule: LedgerPeriodRule())
  #expect(model.otherUnits == ["USD"])
  #expect(!model.hasLaterEntries)
}

@Test func demoTourRefusesWhereLedgersExistAndCleansUp() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = try #require(try LedgerDemoTour.demoLedgerURL(in: directory))
  try LedgerDemoTour.makeDemoLedger(at: url)
  // A ledger is now present, so a second tour refuses.
  #expect(try LedgerDemoTour.demoLedgerURL(in: directory) == nil)
  LedgerDemoTour.removeDemoLedger(at: url)
  // Only the store's hidden lifecycle lock may stay behind.
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter { !$0.hasPrefix(".") }.isEmpty)
  #expect(try LedgerDemoTour.demoLedgerURL(in: directory) != nil)
}

@Test func demoTourIsOffUnlessRequested() {
  // CI and normal launches don't set the variable, so the tour never runs.
  #expect(ProcessInfo.processInfo.environment["LEDGER_ATLAS_DEMO_TOUR"] == nil)
  #expect(!LedgerDemoTour.isRequested)
}
