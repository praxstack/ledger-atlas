import CSQLite
import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

// Synthetic data only: every name, amount and date here is made up.

private func key(_ character: Character) -> String { String(repeating: character, count: 64) }

/// The rows of `source` in a ledger file of format 13, as v1.4.0 and earlier save a backup. With
/// `importedHistory`, it also says that a phone backup was imported into it.
private func writeV13Copy(of source: URL, to url: URL, importedHistory: Bool = false) throws {
  var database: OpaquePointer?
  try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
  defer { sqlite3_close(database) }
  func run(_ sql: String) throws {
    let status = sqlite3_exec(database, sql, nil, nil, nil)
    try #require(
      status == SQLITE_OK, Comment(rawValue: String(cString: sqlite3_errmsg(database))))
  }
  try run("PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)")
  try run("ATTACH '\(source.path)' AS new")
  let objects = CanonicalLedgerSchema.legacyV13Objects
  // The triggers and indexes come last, because they would refuse rows added one table at a time.
  for table in objects where table.type == "table" {
    try run(table.ddl)
    try run("INSERT INTO main.\(table.name) SELECT * FROM new.\(table.name)")
  }
  if importedHistory {
    try run(
      """
      INSERT INTO main.import_receipt VALUES(
        '\(key("1"))', '\(key("2"))', '\(key("3"))', 'synthetic', 'synthetic', '\(key("4"))',
        '\(key("5"))', 0, 8)
      """)
  }
  for object in objects where object.type != "table" { try run(object.ddl) }
  try run(
    """
    UPDATE main.ledger_meta SET value='13' WHERE key='schema_version';
    UPDATE main.ledger_meta SET value='\(CanonicalLedgerSchema.legacyV13Fingerprint)'
      WHERE key='schema_fingerprint';
    DETACH new;
    """)
  try #require(chmod(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0)
}

/// Every backup saved before v1.5.0 is in an older format. Restore and Merge take it through an
/// upgraded copy, and never change the backup itself.
@MainActor
@Test func aBackupFromAnEarlierVersionIsRestoredAndMergedThroughACopy() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let original = directory.appendingPathComponent("original.sqlite")
  _ = try LedgerStoreLifecycle.create(at: original)
  let journey = LedgerJourney()
  try journey.beginEditing(original)
  let origin = try LedgerOrigin.macNative()
  let wallet = try LedgerAccount(
    id: try StableLedgerID.account(origin: origin, localKey: key("a")), name: "Wallet",
    currencyUnit: "INR", origin: origin)
  try journey.createAccount(wallet)
  let start = directory.appendingPathComponent("start.sqlite")
  try journey.backupCanonicalLedger(to: start)
  _ = try journey.createNativeTransaction(
    amountLiteral: "120", kind: .expense, accountID: wallet.id, categoryID: nil,
    note: "Synthetic tea",
    createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
    submissionID: "one")
  let checksum = try journey.checksum()
  let backup = directory.appendingPathComponent("backup.sqlite")
  try journey.backupCanonicalLedger(to: backup)
  let older = directory.appendingPathComponent("older.sqlite")
  try writeV13Copy(of: backup, to: older)
  let olderBytes = try Data(contentsOf: older)

  // What tells Restore that this backup needs the longer way.
  await #expect(throws: LedgerStore.Error.schemaMismatch) {
    try await journey.checkBackupInBackground(older)
  }
  let size = try #require(LedgerStoreLifecycle.sizeIfUpgradeNeeded(at: older))
  #expect(size == UInt64(olderBytes.count))
  #expect(LedgerUpgradeWording.olderBackup(size: size).contains("the original backup stays unchanged"))
  let ledgers = directory.appendingPathComponent("Ledgers")
  try FileManager.default.createDirectory(at: ledgers, withIntermediateDirectories: true)
  let copy = try LedgerLocations.importCopy(of: older, into: ledgers, named: "older restored")
  #expect(copy.lastPathComponent == "older restored.sqlite")
  let restored = try LedgerStoreLifecycle.open(at: copy)
  #expect(restored.disposition == .upgraded)
  #expect(try LedgerApplication(store: restored.store).checksum() == checksum)

  // Merging into the ledger from before the expense adds that expense.
  try journey.beginEditing(start)
  let leftovers = { () -> [String] in
    try FileManager.default.contentsOfDirectory(
      atPath: FileManager.default.temporaryDirectory.path
    ).filter { $0.hasPrefix("ledger-atlas-backup-copy-") }
  }
  let before = try leftovers()
  let preview = try #require(try await journey.previewMergeInBackground(from: older))
  #expect(preview.summary.addedTransactions == 1 && preview.summary.addedAccounts == 0)
  #expect(try leftovers() == before)
  let merged = directory.appendingPathComponent("merged.sqlite")
  #expect(try await journey.mergeInBackground(preview, at: merged))
  #expect(journey.snapshot?.transactions.count == 1)
  #expect(try Data(contentsOf: older) == olderBytes)
}

/// A merge refuses imported history. For an older backup it says so at once, not after an upgrade.
@MainActor
@Test func anOlderBackupWithImportedHistoryIsNotMerged() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let current = directory.appendingPathComponent("current.sqlite")
  _ = try LedgerStoreLifecycle.create(at: current)
  let older = directory.appendingPathComponent("older.sqlite")
  try writeV13Copy(of: current, to: older, importedHistory: true)
  do {
    _ = try LedgerJourney.incomingPackage(from: older)
    Issue.record("imported history was accepted")
  } catch {
    #expect(LedgerJourney.mergeFailureMessage(for: error).contains("imported Money Manager history"))
  }
}

/// A backup on an exFAT disk shows 700, and one from a cloud drive often has 644. The store takes
/// neither, so it reads a private copy, and the picked file keeps its permissions.
@MainActor
@Test(arguments: [mode_t(0o600), 0o644, 0o700], [false, true])
func aBackupWithOtherPermissionsIsRead(mode: mode_t, older: Bool) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let current = directory.appendingPathComponent("current.sqlite")
  _ = try LedgerStoreLifecycle.create(at: current)
  let picked = directory.appendingPathComponent("My backup.sqlite")
  if older {
    try writeV13Copy(of: current, to: picked)
  } else {
    try LedgerStore.openReadOnly(at: current).backupCanonicalDatabase(to: picked)
  }
  let bytes = try Data(contentsOf: picked)
  #expect(chmod(picked.path, mode) == 0)

  let folder = try LedgerLocations.makePrivateBackupFolder(in: directory)
  let backup = try LedgerLocations.readableBackup(picked, copyingInto: folder)
  #expect((backup == picked) == (mode == 0o600))
  if older {
    #expect(LedgerStoreLifecycle.sizeIfUpgradeNeeded(at: backup) != nil)
  } else {
    let contents = try #require(
      try await LedgerJourney().checkBackupInBackground(backup))
    #expect(contents.transactions == 0)
  }
  _ = try LedgerJourney.incomingPackage(from: backup)
  #expect(try Data(contentsOf: picked) == bytes)
  var value = stat()
  #expect(lstat(picked.path, &value) == 0 && value.st_mode & 0o777 == mode)
}

@Test func aBackupCopyLeftByACrashGoesADayLater() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let first = try LedgerLocations.makePrivateBackupFolder(in: directory, process: 1)
  let second = try LedgerLocations.makePrivateBackupFolder(in: directory, process: 1)
  // Still in use: its question can stay open for more than a day.
  let waiting = try LedgerLocations.makePrivateBackupFolder(in: directory)
  #expect(FileManager.default.fileExists(atPath: first.path))
  _ = try LedgerLocations.makePrivateBackupFolder(
    in: directory, now: Date(timeIntervalSinceNow: 90_000))
  #expect(FileManager.default.fileExists(atPath: waiting.path))
  #expect(!FileManager.default.fileExists(atPath: first.path))
  #expect(!FileManager.default.fileExists(atPath: second.path))
}

/// The room is checked before anything is copied, and the words say what to do.
@MainActor
@Test func anOlderBackupWithoutRoomSaysSo() {
  let size: UInt64 = 900_000_000
  let needed = LedgerStoreLifecycle.copyAndUpgradeSpace(ledgerBytes: size)
  #expect(needed == LedgerStoreLifecycle.upgradeSpace(ledgerBytes: size) + size)
  #expect(
    LedgerStoreLifecycle.missingSpace(toCopyAndUpgrade: size, availableBytes: needed) == nil)
  #expect(
    LedgerStoreLifecycle.missingSpace(toCopyAndUpgrade: size, availableBytes: needed - 5) == 5)
  #expect(
    LedgerStoreLifecycle.missingSpace(
      toCopyAndUpgrade: .max / 2, in: FileManager.default.temporaryDirectory) != nil)
  #expect(
    LedgerUpgradeWording.noRoomToRestore(missing: 2_000_000_000).contains("Nothing was changed"))

  #expect(
    LedgerUpgradeWording.backupNotRead(CocoaError(.fileWriteOutOfSpace)).contains("free space"))
  #expect(
    LedgerUpgradeWording.backupNotRead(CocoaError(.fileReadUnknown)).contains("could not be read"))

  let merge = LedgerJourney.mergeFailureMessage
  for error: any Error in [
    LedgerStoreLifecycle.Error.insufficientSpace, LedgerStoreLifecycle.Error.storageFull,
    LedgerStoreLifecycle.Error.publicationFailed, CocoaError(.fileWriteOutOfSpace),
  ] {
    #expect(merge(error).contains("enough free space"))
  }
  #expect(merge(LedgerLocations.UnfinishedSave()).contains("never finished"))
  #expect(merge(LedgerStoreLifecycle.Error.invalidStore).contains("may be damaged"))
  #expect(merge(LedgerStoreLifecycle.Error.ioFailure(code: 1)).contains("still connected"))
}
