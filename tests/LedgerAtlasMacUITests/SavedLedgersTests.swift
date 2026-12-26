import Foundation
import Testing

@testable import LedgerAtlasMacUI

@Suite("Finding saved ledgers and time zones")
struct SavedLedgersTests {
  private func folder() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return try LedgerLocations.ledgersDirectory(base: base)
  }

  private func write(_ name: String, in directory: URL, changed: TimeInterval) throws {
    let file = directory.appendingPathComponent(name)
    try Data("ledger".utf8).write(to: file)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: changed)], ofItemAtPath: file.path)
  }

  @Test("Saved ledgers are listed newest first, without the files kept beside them")
  func listsLedgersOnly() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: 1_000)
    try write("Money Manager import.sqlite", in: directory, changed: 3_000)
    try write("Trip.sqlite", in: directory, changed: 2_000)
    try write("Home.sqlite-journal", in: directory, changed: 4_000)
    try write("Notes.txt", in: directory, changed: 5_000)
    let unfinished = LedgerLocations.importInProgressURL(in: directory)
    try Data("half".utf8).write(to: unfinished)
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("Folder.sqlite"), withIntermediateDirectories: false)

    let ledgers = SavedLedgers.list(in: directory)

    #expect(ledgers.map(\.name) == ["Money Manager import", "Trip", "Home"])
    #expect(ledgers.allSatisfy { LedgerLocations.isInside($0.url, directory) })
  }

  @MainActor
  @Test("The list is empty while the app is locked, and comes back when it is unlocked")
  func locking() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: 1_000)
    let saved = SavedLedgers()
    saved.refresh(locked: false, directory: directory)
    #expect(saved.ledgers.map(\.name) == ["Home"])
    saved.refresh(locked: true, directory: directory)
    #expect(saved.ledgers.isEmpty)
    saved.refresh(locked: false, directory: directory)
    #expect(saved.ledgers.map(\.name) == ["Home"])
  }

  /// A Mac in India says Asia/Kolkata while Foundation lists only Asia/Calcutta, which left the
  /// backup's time zone blank on the first screen of v1.0.1.
  @Test("The Mac's own time zone and the chosen one are always among the choices")
  func timeZones() {
    let known = ["Asia/Calcutta", "Europe/London"]
    #expect(
      TimeZoneChoices.identifiers(including: "Asia/Kolkata", current: "Asia/Kolkata", known: known)
        == ["Asia/Calcutta", "Asia/Kolkata", "Europe/London"])
    #expect(
      TimeZoneChoices.identifiers(including: "Etc/UTC", current: "Asia/Calcutta", known: known)
        == ["Asia/Calcutta", "Etc/UTC", "Europe/London"])
    // An empty choice is the "Choose…" row, not a zone.
    #expect(TimeZoneChoices.identifiers(including: "", current: "Europe/London", known: known) == known)
    #expect(TimeZoneChoices.identifiers(including: nil, current: "Europe/London", known: known) == known)
    #expect(TimeZoneChoices.identifiers().contains(TimeZone.current.identifier))
  }
}
