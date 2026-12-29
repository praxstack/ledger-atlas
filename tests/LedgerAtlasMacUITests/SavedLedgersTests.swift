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
      #expect(LedgerFileOrigin(name: name) == .keptByUpdate(ledger: "Home", day: 20_261_226))
    }
    #expect(
      LedgerFileOrigin(name: "Home restored before 3 Jan 2027")
        == .keptByUpdate(ledger: "Home restored", day: 20_270_103))
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> TimeInterval {
    DateComponents(
      calendar: Calendar(identifier: .gregorian), timeZone: .gmt, year: year, month: month,
      day: day, hour: hour
    ).date!.timeIntervalSince1970
  }

  private func older(of name: String, keeping kept: String, in directory: URL) -> [LedgerFile] {
    func url(_ name: String) -> URL { directory.appendingPathComponent("\(name).sqlite") }
    return LedgerLocations.olderUpdateCopies(
      of: url(name), keeping: url(kept), among: LedgerLocations.ledgers(in: directory),
      timeZone: .gmt)
  }

  @MainActor
  @Test("After an update only copies from that ledger's earlier updates are offered")
  func olderCopies() throws {
    let directory = try folder()
    let kept = "Home before 2 Jan 2027"
    try write("Home.sqlite", in: directory, changed: date(2027, 1, 2))
    try write("\(kept).sqlite", in: directory, changed: date(2027, 1, 1))
    try write("Home before 26 Dec 2026.sqlite", in: directory, changed: date(2026, 12, 26))
    try write("Home before 3 Nov 2026.sqlite", in: directory, changed: date(2026, 11, 1))
    for name in ["Home restored", "Home before cleanup", "Trip before 1 Nov 2026"] {
      try write("\(name).sqlite", in: directory, changed: date(2026, 10, 1))
    }
    try write(
      "Home before 1 Nov 2026.sqlite", in: directory, changed: date(2026, 10, 1), isLedger: false)

    let offered = older(of: "Home", keeping: kept, in: directory)
    #expect(offered.map(\.name) == ["Home before 26 Dec 2026", "Home before 3 Nov 2026"])
    let explanation = LedgerFilesCard.olderCopiesExplanation(offered)
    #expect(explanation.contains("• Home before 3 Nov 2026 ("))
    #expect(explanation.contains(", changed "))
    #expect(!explanation.contains(kept))

    let result = LedgerFilesCard.moveToTrash(
      offered, in: directory, keeping: directory.appendingPathComponent("Home.sqlite")
    ) { try FileManager.default.removeItem(at: $0) }
    #expect(result.status == "2 ledgers are in the Trash.")
    #expect(result.failure == nil)
    #expect(older(of: "Home", keeping: kept, in: directory).isEmpty)
    #expect(LedgerLocations.ledgers(in: directory).count == 6)
  }

  @Test("The copy an update just made is never offered, whatever its name and date say")
  func justKept() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: date(2026, 12, 28, hour: 23))
    // Kept in India on the 29th, then again after flying west, where it was still the 28th.
    try write("Home before 29 Dec 2026.sqlite", in: directory, changed: date(2026, 12, 28, hour: 20))
    try write("Home before 28 Dec 2026.sqlite", in: directory, changed: date(2026, 12, 28, hour: 10))
    try write("Home before 28 Dec 2026 2.sqlite", in: directory, changed: date(2026, 12, 28, hour: 9))
    #expect(
      older(of: "Home", keeping: "Home before 28 Dec 2026 2", in: directory).map(\.name)
        == ["Home before 29 Dec 2026", "Home before 28 Dec 2026"])
  }

  @Test("A copy someone has worked in since is not offered")
  func changedSince() throws {
    let directory = try folder()
    try write("Home.sqlite", in: directory, changed: date(2026, 12, 28))
    try write("Home before 1 Dec 2026.sqlite", in: directory, changed: date(2026, 12, 2, hour: 0))
    try write("Home before 1 Nov 2026.sqlite", in: directory, changed: date(2026, 11, 1, hour: 23))
    // Marking an entry reviewed changes only the list beside the ledger.
    try write("Home before 5 Oct 2026.sqlite", in: directory, changed: date(2026, 10, 5))
    try write(
      "Home before 5 Oct 2026.sqlite" + LedgerReviewQueue.sidecarSuffix, in: directory,
      changed: date(2026, 10, 6))
    // Pressing Keep Both does the same with a list of its own.
    try write("Home before 5 Sep 2026.sqlite", in: directory, changed: date(2026, 9, 5))
    try write(
      "Home before 5 Sep 2026.sqlite" + LedgerDistinctEntries.sidecarSuffix, in: directory,
      changed: date(2026, 9, 6))
    #expect(
      older(of: "Home", keeping: "Home before 28 Dec 2026", in: directory).map(\.name)
        == ["Home before 1 Nov 2026"])
  }

  @Test("Ledgers whose long names start alike never have each other's copies offered")
  func longNames() throws {
    let directory = try folder()
    let start = String(repeating: "a", count: LedgerUpdate.keptNameLength)
    try write("\(start) before 3 Nov 2026.sqlite", in: directory, changed: date(2026, 11, 1))
    for name in [start, start + " one", start + " two"] {
      try write("\(name).sqlite", in: directory, changed: date(2026, 12, 28))
      #expect(older(of: name, keeping: "\(start) before 28 Dec 2026", in: directory).isEmpty)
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
  @Test("A file kept beside a moved ledger that can't follow it is named")
  func leftBehind() throws {
    let directory = try folder()
    try write("Old.sqlite", in: directory, changed: 1_000)
    let sidecar = directory.appendingPathComponent("Old.sqlite" + LedgerReviewQueue.sidecarSuffix)
    try Data("{}".utf8).write(to: sidecar)
    let result = LedgerFilesCard.moveToTrash(
      LedgerLocations.ledgers(in: directory), in: directory, keeping: nil
    ) {
      if $0.pathExtension == "json" { throw CocoaError(.fileWriteNoPermission) }
      try FileManager.default.removeItem(at: $0)
    }
    #expect(result.status == "“Old” is in the Trash.")
    #expect(result.failure?.contains("Old.sqlite.to-review.json") == true)
  }

  @MainActor
  @Test("The question names every ledger, in a list of its own when there are many")
  func longList() throws {
    let directory = try folder()
    for index in 1...13 { try write("Old \(index).sqlite", in: directory, changed: Double(index)) }
    let ledgers = LedgerLocations.ledgers(in: directory)
    let twelve = Array(ledgers.prefix(12))
    #expect(LedgerFilesCard.longList(twelve) == nil)
    #expect(
      twelve.allSatisfy {
        LedgerFilesCard.trashExplanation(of: twelve, among: ledgers).contains("• \($0.name) (")
      })
    let list = try #require(LedgerFilesCard.longList(ledgers))
    #expect(ledgers.allSatisfy { list.contains("• \($0.name) (") })
    #expect(
      LedgerFilesCard.trashExplanation(of: ledgers, among: ledgers).contains("All 13 are in the list below."))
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
