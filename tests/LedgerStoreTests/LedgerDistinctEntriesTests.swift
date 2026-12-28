import Foundation
import Testing

@testable import LedgerStore

@Test func twoPaymentsStayTwoAfterReopening() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let ledger = directory.appendingPathComponent("Home.sqlite")
  let sidecar = LedgerDistinctEntries.sidecarURL(forLedgerAt: ledger)
  #expect(LedgerDistinctEntries.read(besideLedgerAt: ledger).pairs.isEmpty)

  var answers = LedgerDistinctEntries()
  answers.add("b", "a")
  answers.add("a", "b")
  #expect(answers.pairs.count == 1)
  try answers.write(besideLedgerAt: ledger)
  #expect(LedgerDistinctEntries.read(besideLedgerAt: ledger) == answers)

  // A phone update can give an entry a new ID, or lose it.
  answers.add("a", "gone")
  let moved = answers.moved(to: ["a": "z", "b": "b"])
  #expect(moved == LedgerDistinctEntries(pairs: ["b z"]))

  // A damaged file, or one of a newer app, holds no answers.
  try Data(#"{"formatVersion":2,"pairs":["a b"]}"#.utf8).write(to: sidecar)
  #expect(LedgerDistinctEntries.read(besideLedgerAt: ledger).pairs.isEmpty)

  try LedgerDistinctEntries().write(besideLedgerAt: ledger)
  #expect(!FileManager.default.fileExists(atPath: sidecar.path))
}
