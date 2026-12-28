import Foundation
import Testing

@testable import LedgerAtlasMacUI

@Test func ledgerStorageIsOwnerOnlyAndNamesAreSafeAndUnique() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  #expect(directory.path.hasSuffix("Ledger Atlas/Ledgers"))
  let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
  #expect((mode as? NSNumber)?.intValue == 0o700)

  #expect(LedgerLocations.fileStem(for: "  Household 2026 ") == "Household 2026")
  #expect(LedgerLocations.fileStem(for: "../../etc/passwd") == "etcpasswd")
  #expect(LedgerLocations.fileStem(for: "///") == "Ledger")

  let first = LedgerLocations.availableURL(named: "Home", in: directory)
  #expect(first.lastPathComponent == "Home.sqlite")
  try Data("x".utf8).write(to: first)
  let second = LedgerLocations.availableURL(named: "Home", in: directory)
  #expect(second.lastPathComponent == "Home 2.sqlite")
  #expect(LedgerLocations.isInside(second, directory))
  #expect(!LedgerLocations.isInside(base.appendingPathComponent("Home.sqlite"), directory))
  // Files in app storage need no security scope.
  #expect(LedgerLocations.startAccess(first, ledgersDirectory: directory))
}

@Test func openingALedgerFromElsewhereCopiesItAndLeavesTheOriginal() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  let outside = base.appendingPathComponent("Downloads", isDirectory: true)
  try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
  let source = outside.appendingPathComponent("Shared ledger.sqlite")
  let bytes = Data((0..<4096).map { UInt8($0 % 251) })
  try bytes.write(to: source)

  let copy = try LedgerLocations.importCopy(of: source, into: directory)

  #expect(copy.lastPathComponent == "Shared ledger.sqlite")
  #expect(LedgerLocations.isInside(copy, directory))
  #expect(try Data(contentsOf: copy) == bytes)
  #expect(try Data(contentsOf: source) == bytes)
  let mode = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions]
  #expect((mode as? NSNumber)?.intValue == 0o600)
  // A second copy of the same file gets a new name instead of replacing the first.
  #expect(
    try LedgerLocations.importCopy(of: source, into: directory).lastPathComponent
      == "Shared ledger 2.sqlite")
}

/// A published import leaves nothing under its hidden name: the store's journal binding and any
/// SQLite companions go with it (#178).
@Test func publishingAnImportLeavesNoHiddenCompanions() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  let hidden = LedgerLocations.importInProgressURL(in: directory)
  try Data("ledger".utf8).write(to: hidden)
  try Data("binding".utf8).write(to: URL(fileURLWithPath: hidden.path + "-journal.ledger-atlas-binding"))
  for suffix in ["-wal", "-shm"] {
    try Data("companion".utf8).write(to: URL(fileURLWithPath: hidden.path + suffix))
  }

  let published = try LedgerLocations.publishImport(
    hidden, as: directory.appendingPathComponent("Home.sqlite"))

  #expect(published.lastPathComponent == "Home.sqlite")
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Home.sqlite"])
}

/// A copy that can't be finished leaves nothing behind, and its name stays free (#196).
@Test func aFailedCopyLeavesNothingInStorage() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  // What a crash in an earlier copy left.
  try Data("half".utf8).write(
    to: directory.appendingPathComponent(LedgerLocations.copyInProgressPrefix + "old.sqlite"))
  let missing = base.appendingPathComponent("Unplugged.sqlite")

  #expect(throws: (any Error).self) {
    try LedgerLocations.importCopy(of: missing, into: directory)
  }

  let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  #expect(left == [])
}

/// A ledger copied without the journal of a half-made save would open with that save half there
/// (#311). An empty journal is what a finished save leaves, so it doesn't stop anything.
@Test func aLedgerWithAnUnfinishedSaveIsNotCopied() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  let source = base.appendingPathComponent("Shared.sqlite")
  let journal = URL(fileURLWithPath: source.path + "-journal")
  let half = Data("half a save".utf8)
  let undo = Data(repeating: 7, count: 512)
  try half.write(to: source)
  try undo.write(to: journal)

  #expect(throws: LedgerLocations.UnfinishedSave.self) {
    try LedgerLocations.importCopy(of: source, into: directory)
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [])
  #expect(try Data(contentsOf: source) == half)
  #expect(try Data(contentsOf: journal) == undo)
  #expect(LedgerUpgradeWording.unfinishedSave(source).contains("“Shared.sqlite” was not opened"))

  try Data().write(to: journal)
  let copy = try LedgerLocations.importCopy(of: source, into: directory)
  #expect(copy.lastPathComponent == "Shared.sqlite")
}

/// A ledger must not inherit the recovery copy or journal of one that is gone (#196).
@Test func aNameWithLeftoverCompanionsIsNotFree() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  for suffix in LedgerLocations.companionSuffixes {
    let leftover = directory.appendingPathComponent("Home.sqlite" + suffix)
    try Data("old".utf8).write(to: leftover)
    let name = LedgerLocations.availableURL(named: "Home", in: directory).lastPathComponent
    #expect(name == "Home 2.sqlite")
    try FileManager.default.removeItem(at: leftover)
  }
}

@Test func theLedgerListShowsNamesSizesAndRecoveryCopies() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  func write(_ name: String, _ count: Int, changed: TimeInterval) throws {
    let url = directory.appendingPathComponent(name)
    try Data(count: count).write(to: url)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: changed)], ofItemAtPath: url.path)
  }
  try write("Home.sqlite", 100, changed: 1_000)
  try write("Home.sqlite.v10-recovery", 40, changed: 1_000)
  try write("Trip.sqlite", 10, changed: 2_000)
  try write(".copying-1.sqlite", 5, changed: 3_000)

  let ledgers = LedgerLocations.ledgers(in: directory)

  #expect(ledgers.map(\.name) == ["Trip", "Home"])
  #expect(ledgers.map(\.bytes) == [10, 140])
  #expect(ledgers.map(\.recoveryBytes) == [nil, 40])
}

@Test func onlyALedgerThatIsNotOpenGoesToTheTrashWithItsCompanions() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  let home = directory.appendingPathComponent("Home.sqlite")
  let other = directory.appendingPathComponent("Home 2.sqlite")
  let outside = base.appendingPathComponent("Outside.sqlite")
  for url in [home, other, outside] { try Data("ledger".utf8).write(to: url) }
  for suffix in LedgerLocations.companionSuffixes {
    try Data("beside".utf8).write(to: URL(fileURLWithPath: home.path + suffix))
  }
  var trashed: [String] = []
  let trash = { (url: URL) throws in
    trashed.append(url.lastPathComponent)
    try FileManager.default.removeItem(at: url)
  }

  #expect(throws: LedgerLocations.TrashError.notRemovable) {
    try LedgerLocations.moveToTrash(home, in: directory, openLedger: home, trash: trash)
  }
  #expect(throws: LedgerLocations.TrashError.notRemovable) {
    try LedgerLocations.moveToTrash(outside, in: directory, openLedger: nil, trash: trash)
  }
  #expect(trashed.isEmpty)

  try LedgerLocations.moveRecoveryImageToTrash(of: home, in: directory, trash: trash)
  #expect(trashed == ["Home.sqlite.v10-recovery"])

  try LedgerLocations.moveToTrash(home, in: directory, openLedger: other, trash: trash)
  let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  #expect(left == ["Home 2.sqlite"])
}

/// Removing a ledger after a change to it leaves nothing behind, and leaves other ledgers alone.
/// The journal binding, which the store writes at the first change, used to stay.
@Test func removingAnEditedLedgerLeavesNoFiles() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: base) }
  let directory = try LedgerLocations.ledgersDirectory(base: base)
  let ledger = directory.appendingPathComponent("Home.sqlite")
  let other = directory.appendingPathComponent("Home 2.sqlite")
  try LedgerDemoTour.makeDemoLedger(at: ledger, withBalanceReceipt: true)
  try Data("other".utf8).write(to: other)
  let binding = URL(fileURLWithPath: ledger.path + "-journal.ledger-atlas-binding")
  #expect(FileManager.default.fileExists(atPath: binding.path), "nothing to remove any more")

  LedgerLocations.removeLedgerFiles(at: ledger)

  // The store's hidden lifecycle lock is shared by every ledger in the folder.
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
      .filter { !$0.hasPrefix(".") } == ["Home 2.sqlite"])
}
