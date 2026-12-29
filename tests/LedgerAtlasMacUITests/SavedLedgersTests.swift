import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

@Suite("Finding saved ledgers and time zones")
struct SavedLedgersTests {
  private func folder() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return try LedgerLocations.ledgersDirectory(base: base)
  }

  /// The first 100 bytes of a ledger, or of another app's database.
  private func header(isLedger: Bool = true) -> Data {
    var header = Data("SQLite format 3\0".utf8) + Data(count: 84)
    let id = UInt32(bitPattern: isLedger ? CanonicalLedgerSchema.applicationID : 0)
    withUnsafeBytes(of: id.bigEndian) { header.replaceSubrange(68..<72, with: $0) }
    return header
  }

  private func write(
    _ name: String, in directory: URL, changed: TimeInterval, isLedger: Bool = true
  ) throws {
    let file = directory.appendingPathComponent(name)
    try header(isLedger: isLedger).write(to: file)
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

  /// Two phone databases copied in by hand were offered as ledgers and could never open.
  @MainActor
  @Test("Another app's database isn't offered to open, but is listed so it can go to the Trash")
  func notALedger() throws {
    let directory = try folder()
    try write("Phone.sqlite", in: directory, changed: 1_000, isLedger: false)
    let saved = SavedLedgers()
    saved.refresh(locked: false, directory: directory)
    #expect(saved.ledgers.isEmpty)
    #expect(saved.hasFiles)
    let phone = try #require(LedgerLocations.ledgers(in: directory).first)
    #expect(phone.isLedger == false)
    #expect(LedgerFilesCard.detail(phone, isOpen: false).hasPrefix("Not a Ledger Atlas ledger · "))

    try write("Home.sqlite", in: directory, changed: 2_000)
    let home = try #require(LedgerLocations.ledgers(in: directory).first)
    #expect(home.isLedger == true)
    #expect(
      LedgerFilesCard.detail(home, isOpen: false, isLast: true).hasPrefix("Your last ledger · "))
  }

  @MainActor
  @Test("A file that can't be read isn't called something else, and can still be opened")
  func unreadable() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: 1_000)
    let file = directory.appendingPathComponent("Home.sqlite").path
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file) }

    let home = try #require(LedgerLocations.ledgers(in: directory).first)
    #expect(home.isLedger == nil)
    #expect(LedgerFilesCard.detail(home, isOpen: false).hasPrefix("Couldn't be read · "))
    #expect(SavedLedgers.list(in: directory).map(\.name) == ["Home"])
  }

  @MainActor
  @Test("Moving the only ledger to the Trash says that it is the only one")
  func onlyLedger() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: 2_000)
    try write("Phone.sqlite", in: directory, changed: 1_000, isLedger: false)
    func explanation() throws -> String {
      let ledgers = LedgerLocations.ledgers(in: directory)
      let home = try #require(ledgers.first { $0.name == "Home" })
      return LedgerFilesCard.trashExplanation(of: home, among: ledgers)
    }
    #expect(try explanation().hasPrefix("This is the only ledger"))
    try write("Trip.sqlite", in: directory, changed: 3_000)
    #expect(try explanation().hasPrefix("The whole ledger goes"))
  }

  @Test("A ledger's name says what the app made it for")
  func origins() {
    let expected: [(String, LedgerFileOrigin?)] = [
      ("Money Manager import", .imported), ("Money Manager import 2", .imported),
      ("Sample Household", .sample), ("Home restored", .restored), ("Home restored 3", .restored),
      ("Home merged", .merged), ("Home reset", .reset), ("Home", nil), ("Trip 2", nil),
      ("Home before cleanup", nil), ("Home before 26 Foo 2026", nil), ("restored", nil),
    ]
    for (name, origin) in expected { #expect(LedgerFileOrigin(name: name) == origin, "\(name)") }
    for name in ["Home before 26 Dec 2026", "Home before 26 Dec 2026 2"] {
      #expect(LedgerFileOrigin(name: name) == .keptByUpdate(ledger: "Home", day: 20_261_126))
    }
    #expect(
      LedgerFileOrigin(name: "Home restored before 3 Jan 2027")
        == .keptByUpdate(ledger: "Home restored", day: 20_270_003))
  }

  @MainActor
  @Test("After an update only that ledger's older update copies are offered, never the newest")
  func olderCopies() throws {
    let directory = try folder()
    let home = directory.appendingPathComponent("Home.sqlite")
    try write("Home.sqlite", in: directory, changed: 9_000)
    // The dates in the names decide, not when a file was last touched.
    try write("Home before 2 Jan 2027.sqlite", in: directory, changed: 1_000)
    try write("Home before 26 Dec 2026.sqlite", in: directory, changed: 8_000)
    try write("Home before 26 Dec 2026 2.sqlite", in: directory, changed: 8_500)
    try write("Home before 3 Nov 2026.sqlite", in: directory, changed: 3_000)
    for name in ["Home restored", "Home before cleanup", "Trip before 1 Nov 2026"] {
      try write("\(name).sqlite", in: directory, changed: 500)
    }
    try write("Home before 1 Nov 2026.sqlite", in: directory, changed: 100, isLedger: false)
    func older() -> [LedgerFile] {
      LedgerLocations.olderUpdateCopies(of: home, among: LedgerLocations.ledgers(in: directory))
    }
    #expect(
      older().map(\.name)
        == ["Home before 26 Dec 2026 2", "Home before 26 Dec 2026", "Home before 3 Nov 2026"])
    let explanation = LedgerFilesCard.olderCopiesExplanation(older())
    #expect(explanation.contains("• Home before 3 Nov 2026 ("))
    #expect(!explanation.contains("2 Jan 2027"))

    let result = LedgerFilesCard.moveToTrash(older(), in: directory, keeping: home) {
      try FileManager.default.removeItem(at: $0)
    }
    #expect(result.status == "3 ledgers are in the Trash.")
    #expect(result.failure == nil)
    #expect(older().isEmpty)
    #expect(LedgerLocations.ledgers(in: directory).count == 6)
  }

  @Test("Ledgers whose long names start alike never have each other's copies offered")
  func longNames() throws {
    let directory = try folder()
    let start = String(repeating: "a", count: LedgerUpdate.keptNameLength)
    for (index, day) in ["3 Nov 2026", "26 Dec 2026"].enumerated() {
      try write("\(start) before \(day).sqlite", in: directory, changed: Double(index))
    }
    for name in [start, start + " one", start + " two"] {
      try write("\(name).sqlite", in: directory, changed: 9_000)
      let older = LedgerLocations.olderUpdateCopies(
        of: directory.appendingPathComponent("\(name).sqlite"),
        among: LedgerLocations.ledgers(in: directory))
      #expect(older.isEmpty)
    }
  }

  @MainActor
  @Test("Moving several says what went when one can't, and never takes the ledger in use")
  func severalLedgers() throws {
    let directory = try folder()
    for (index, name) in ["Home", "Old", "Older"].enumerated() {
      try write("\(name).sqlite", in: directory, changed: 3_000 - Double(index))
    }
    let ledgers = LedgerLocations.ledgers(in: directory)
    #expect(ledgers.map(\.name) == ["Home", "Old", "Older"])
    #expect(LedgerFilesCard.trashExplanation(of: ledgers, among: ledgers).contains("No ledger would stay"))
    let two = Array(ledgers.dropFirst())
    #expect(!LedgerFilesCard.trashExplanation(of: two, among: ledgers).contains("No ledger would stay"))

    let result = LedgerFilesCard.moveToTrash(
      [ledgers[1], ledgers[0], ledgers[2]], in: directory, keeping: ledgers[0].url
    ) { try FileManager.default.removeItem(at: $0) }
    #expect(result.status == "“Old” is in the Trash.")
    #expect(result.failure?.hasPrefix("“Home” could not be moved") == true)
    #expect(LedgerLocations.ledgers(in: directory).map(\.name) == ["Home", "Older"])
  }

  @MainActor
  @Test("With no ledger open, the one the app opens next is the one that stays")
  func keptLedger() throws {
    let directory = try folder()
    let (last, other) = (
      directory.appendingPathComponent("Last.sqlite"), directory.appendingPathComponent("Other.sqlite"))
    func access(open: URL?) -> LedgerFilesAccess {
      LedgerFilesAccess(
        directory: directory, openLedger: open, lastLedger: last, canRemoveRecoveryCopy: false,
        open: { _ in })
    }
    #expect(access(open: nil).keptLedger == last)
    #expect(access(open: other).keptLedger == other)
    #expect(throws: LedgerLocations.TrashError.notRemovable) {
      try LedgerLocations.moveToTrash(
        last, in: directory, openLedger: access(open: nil).keptLedger, trash: { _ in })
    }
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
