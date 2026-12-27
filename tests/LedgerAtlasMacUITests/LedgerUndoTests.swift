import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #174: the window's undo manager and the ledger go back and forward together.
@MainActor
@Test func editUndoAndRedoFollowTheUndoManager() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("undo.sqlite")
  _ = try LedgerStoreLifecycle.create(at: url)
  let journey = LedgerJourney()
  try journey.beginEditing(url)
  let origin = try LedgerOrigin.macNative()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "4", count: 64)),
    name: "Synthetic wallet", currencyUnit: "INR", origin: origin)
  try journey.createAccount(account)

  let manager = UndoManager()
  manager.groupsByEvent = false
  let undo = LedgerUndo(journey: journey)
  undo.use(manager)
  func open() -> Int {
    journey.snapshot?.transactions.filter { $0.currentRevision.lifecycle == .active }.count ?? -1
  }
  func register() throws {
    manager.beginUndoGrouping()
    undo.register(try #require(journey.lastEntryChange).change)
    manager.endUndoGrouping()
  }
  for index in 1...2 {
    let saved = journey.saveNativeEntry(
      amountLiteral: "\(index)0", kind: .expense, accountID: account.id, categoryID: nil,
      note: nil, createdAt: UTCInstant(epochMilliseconds: Int64(index)),
      submissionID: UUID().uuidString, tags: .empty)
    guard case .saved = saved else { throw LedgerApplication.Error.invalidCommand }
    try register()
  }
  #expect(manager.undoActionName == "Add Entry")

  // Twice quickly: the second waits for the first.
  manager.undo()
  manager.undo()
  await undo.settle()
  #expect(open() == 0)
  #expect(!manager.canUndo)
  #expect(manager.redoActionName == "Add Entry")
  manager.redo()
  await undo.settle()
  #expect(open() == 1)
  #expect(journey.lastFailure == nil)
  #expect(manager.canUndo && manager.canRedo)

  undo.forget()
  #expect(!manager.canUndo && !manager.canRedo)
}
