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

@Test func aLedgerNeverBackedUpIsSaidSoAfterItsFirstMonth() throws {
  var log = LedgerBackupLog()
  func check(_ day: SourceLocalDate, hasEntries: Bool = true, _ expected: Bool) {
    let due = log.isDue(ledger, on: day, hasEntries: hasEntries, writtenAt: Date())
    #expect(due == expected, "\(day)")
  }
  try check(day(12, 27), false)
  log.watch(ledger, on: try day(11, 1))
  log.watch(ledger, on: try day(11, 20))  // Seen again: the month still counts from the first.
  try check(day(11, 30), false)
  try check(day(12, 1), true)
  try check(day(12, 1), hasEntries: false, false)

  log.later(ledger, on: try day(12, 1))
  try check(day(12, 7), false)
  try check(day(12, 8), true)
}

/// Anything written counts, not only entries: a month of setting up budgets and accounts is
/// worth a backup too. Looking at the ledger, or backing it up, writes nothing.
@Test func aBackupIsDueAgainOnlyOnceSomethingWasWritten() throws {
  let folder = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
    .appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  let file = folder.appendingPathComponent("Home.sqlite")
  let origin = try LedgerOrigin.macNative()
  func account(_ digit: String) throws -> LedgerAccount {
    try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: String(repeating: digit, count: 64)),
      name: "Account \(digit)", currencyUnit: "INR", origin: origin)
  }
  _ = try LedgerStoreLifecycle.create(at: file)
  var store: LedgerStore? = try LedgerStore.openForMutation(at: file)
  try store?.createAccount(account("1"))
  _ = try store?.backupCanonicalDatabase(to: folder.appendingPathComponent("Backup.sqlite"))

  var log = LedgerBackupLog()
  log.saved(file, on: try day(11, 1), writtenAt: LedgerBackupLog.writtenAt(file))
  let december = try day(12, 1)
  func due(on day: SourceLocalDate) -> Bool {
    log.isDue(file, on: day, hasEntries: false, writtenAt: LedgerBackupLog.writtenAt(file))
  }
  store = nil
  store = try LedgerStore.openForMutation(at: file)
  _ = try store?.readSnapshot()
  #expect(!due(on: december))
  try store?.createAccount(account("2"))
  #expect(due(on: december))
  #expect(!due(on: try day(11, 30)))
}

@Test func theBackupLogIsKeptBetweenLaunches() throws {
  let name = "ledger-atlas.tests.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: name))
  defer { defaults.removePersistentDomain(forName: name) }
  #expect(LedgerBackupLog.load(from: defaults) == LedgerBackupLog())
  var log = LedgerBackupLog()
  log.saved(ledger, on: try day(11, 1), writtenAt: Date(timeIntervalSinceReferenceDate: 812_345_678.123456))
  log.save(to: defaults)
  #expect(LedgerBackupLog.load(from: defaults) == log)
}
