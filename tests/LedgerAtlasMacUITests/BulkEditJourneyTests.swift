import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

// #246: a bulk change and its revert are written off the main thread. Synthetic data only.

@MainActor
private func bulkLedger(in directory: URL) throws -> (
  journey: LedgerJourney, food: LedgerCategory, ids: [String]
) {
  let url = directory.appendingPathComponent("bulk.sqlite")
  _ = try LedgerStoreLifecycle.create(at: url)
  let journey = LedgerJourney()
  try journey.beginEditing(url)
  let origin = try LedgerOrigin.macNative()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "4", count: 64)),
    name: "Synthetic wallet", currencyUnit: "INR", origin: origin)
  try journey.createAccount(account)
  let food = try LedgerCategory(
    id: StableLedgerID.category(origin: origin, localKey: String(repeating: "5", count: 64)),
    name: "Synthetic food", kind: .expense, origin: origin)
  try journey.createCategory(food)
  for index in 1...3 {
    let saved = journey.saveNativeEntry(
      amountLiteral: "\(index)0", kind: .expense, accountID: account.id, categoryID: nil,
      note: nil, createdAt: UTCInstant(epochMilliseconds: Int64(index)),
      submissionID: UUID().uuidString, tags: .empty)
    guard case .saved = saved else { throw LedgerApplication.Error.invalidCommand }
  }
  let ids = journey.snapshot?.transactions.map(\.id) ?? []
  return (journey, food, ids)
}

private func temporaryDirectory() throws -> URL {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return directory
}

@MainActor
@Test func aBulkChangeAndItsRevertAreWrittenOffTheMainThread() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  #expect(ids.count == 3)

  let plan = try journey.planBulkEdit(.category(food.id), transactionIDs: ids)
  try await journey.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 10))
  #expect(journey.backgroundWork == nil)
  #expect(journey.isEditing)
  #expect(journey.lastBulkEdit?.entries.count == 3)
  let changed = journey.snapshot?.transactions.map(\.currentRevision.draft.categoryID)
  #expect(changed == [food.id, food.id, food.id])

  try await journey.revertLastBulkEdit(createdAt: UTCInstant(epochMilliseconds: 11))
  #expect(journey.backgroundWork == nil)
  #expect(journey.lastBulkEdit == nil)
  let reverted = journey.snapshot?.transactions.map(\.currentRevision.draft.categoryID)
  #expect(reverted == [nil, nil, nil])
}

/// The suggested category goes on as a bulk change of one entry. Undo brings the suggestion back,
/// and neither makes the entry the later of two that look alike.
@MainActor
@Test func filingUnderASuggestionAndUndoingItBringsTheSuggestionBack() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, _) = try bulkLedger(in: directory)
  let accountID = try #require(journey.snapshot?.accounts.first?.id)
  func add(_ amount: String, in category: LedgerCategory?, at time: Int64) throws -> String {
    let before = Set(journey.snapshot?.transactions.map(\.id) ?? [])
    _ = journey.saveNativeEntry(
      amountLiteral: amount, kind: .expense, accountID: accountID, categoryID: category?.id,
      note: "Chai", createdAt: UTCInstant(epochMilliseconds: time),
      submissionID: UUID().uuidString, tags: .empty)
    return try #require(journey.snapshot?.transactions.first { !before.contains($0.id) }).id
  }
  func hints() throws -> LedgerEntryHints {
    let snapshot = try #require(journey.snapshot)
    return LedgerEntryHints(
      transactions: snapshot.transactions, history: snapshot.revisionHistory,
      categories: snapshot.categories)
  }
  _ = try add("5", in: food, at: 4)
  _ = try add("6", in: food, at: 5)
  let first = try add("7", in: nil, at: 6)
  let second = try add("7", in: nil, at: 7)
  let start = try hints()
  #expect(Set(start.categories.keys) == [first, second])
  #expect(start.repeats == [second: first])

  let suggested = try #require(start.categories[first]).categoryID
  #expect(suggested == food.id)
  let plan = try journey.planBulkEdit(.category(suggested), transactionIDs: [first])
  try await journey.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 10))
  let filed = try hints()
  #expect(Set(filed.categories.keys) == [second])
  #expect(filed.repeats == [second: first])

  try await journey.revertLastBulkEdit(createdAt: UTCInstant(epochMilliseconds: 11))
  #expect(try hints() == start)
}

@MainActor
@Test func aBulkChangeForAClosedLedgerChangesNothingOnScreen() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  let plan = try journey.planBulkEdit(.category(food.id), transactionIDs: ids)
  let writing = Task {
    try await journey.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 10))
  }
  // Whether the write had started or not, closing the ledger means its result is dropped.
  await Task.yield()
  journey.closeLedger()
  _ = try? await writing.value
  #expect(journey.snapshot == nil)
  #expect(journey.lastBulkEdit == nil)
  #expect(journey.backgroundWork == nil)
}

@MainActor
@Test func nothingElseUsesTheLedgerWhileABulkChangeIsWritten() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  let package = try journey.exportPackage()
  let plan = try journey.planBulkEdit(.category(food.id), transactionIDs: ids)
  // The write waits here until every other use of the ledger has been tried.
  let gate = DispatchSemaphore(value: 0)
  journey.beforeBackgroundWrite = { gate.wait() }
  let writing = Task {
    try await journey.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 10))
  }
  while journey.backgroundWork == nil { await Task.yield() }

  let refused = LedgerApplication.Error.invalidCommand
  #expect(throws: refused) {
    _ = try journey.backupCanonicalLedger(to: directory.appendingPathComponent("copy.sqlite"))
  }
  #expect(throws: refused) {
    try journey.exportXLSX(to: directory.appendingPathComponent("out.xlsx"))
  }
  #expect(throws: refused) {
    _ = try journey.planXLSXImport(from: directory.appendingPathComponent("in.xlsx"))
  }
  #expect(throws: refused) { _ = try journey.receiptAttachments() }
  #expect(throws: refused) { _ = try journey.receiptBytes("receipt") }
  #expect(throws: refused) { _ = try journey.exportPackage() }
  #expect(throws: refused) {
    try journey.restorePackage(
      manifest: package.manifest, payload: package.payload,
      into: directory.appendingPathComponent("bulk.sqlite"))
  }
  #expect(throws: refused) {
    try journey.beginEditing(directory.appendingPathComponent("bulk.sqlite"))
  }

  gate.signal()
  try await writing.value
  #expect(journey.backgroundWork == nil)
  #expect(journey.snapshot?.transactions.map(\.currentRevision.draft.categoryID)
    == [food.id, food.id, food.id])
  #expect(try journey.receiptAttachments().isEmpty)
}

@MainActor
@Test func theBulkProgressSaysWhatIsBeingWritten() {
  #expect(BulkEditWording.working(.bulkEditing(count: 1)) == "Changing 1 entry…")
  #expect(BulkEditWording.working(.bulkEditing(count: 1_200)) == "Changing 1200 entries…")
  #expect(BulkEditWording.working(.revertingBulkEdit(count: 3)) == "Reverting 3 entries…")
  #expect(BulkEditWording.working(.deleting(count: 1)) == "Deleting 1 entry…")
  #expect(BulkEditWording.working(.restoring(count: 2)) == "Restoring 2 entries…")
  #expect(BulkEditWording.working(.importing) == nil)
}

// MARK: Deleting and restoring (#236)

@MainActor
@Test func deletedEntriesComeBackWithUndoDeleteOrOneByOne() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  try await journey.applyBulkEdit(
    journey.planBulkEdit(.category(food.id), transactionIDs: ids),
    createdAt: UTCInstant(epochMilliseconds: 10))
  let before = try #require(journey.snapshot).transactions
  func open() -> Set<String> {
    Set((journey.snapshot?.transactions ?? []).filter { $0.currentRevision.lifecycle == .active }
      .map(\.id))
  }

  let plan = try journey.planBulkEdit(.delete, transactionIDs: ids)
  #expect(BulkEditWording.question(plan, categories: [], tags: []) == "Delete 3 entries?")
  #expect(BulkEditWording.details(plan).last?.contains("Edit › Undo") == true)
  try await journey.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 11))
  #expect(open().isEmpty)
  let receipt = try #require(journey.lastBulkEdit)
  #expect(BulkEditWording.done(receipt, categories: [], tags: []) == "3 entries deleted.")
  try await journey.revertLastBulkEdit(createdAt: UTCInstant(epochMilliseconds: 12))
  #expect(open() == Set(ids))
  #expect(
    journey.snapshot?.transactions.map(\.currentRevision.draft)
      == before.map(\.currentRevision.draft))

  // One entry, deleted from the list: the notice offers to undo it too, and restoring it by hand
  // takes the offer away.
  try await journey.deleteTransaction(ids[0], createdAt: UTCInstant(epochMilliseconds: 13))
  #expect(open() == Set(ids.dropFirst()))
  #expect(journey.lastBulkEdit?.entries.count == 1)
  try await journey.reopenTransactions([ids[0]], createdAt: UTCInstant(epochMilliseconds: 14))
  #expect(open() == Set(ids))
  #expect(journey.lastBulkEdit == nil)

  // An open entry can't be restored; nothing changes.
  await #expect(throws: LedgerApplication.Error.invalidCommand) {
    try await journey.reopenTransactions([ids[1]], createdAt: UTCInstant(epochMilliseconds: 15))
  }
  #expect(open() == Set(ids))
  #expect(journey.backgroundWork == nil)
}

@MainActor
@Test func aSplitDeletedWholeComesBackWhole() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, _) = try bulkLedger(in: directory)
  let account = try #require(journey.snapshot?.accounts.first)
  func inr(_ literal: String) throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal))
  }
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 10, day: 1)),
    in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .day)
  let purchase = try journey.createSplit(
    LedgerSplitDraft(
      id: String(repeating: "7", count: 64), accountID: account.id, parentAmount: inr("50"),
      lines: [
        LedgerSplitLine(
          id: String(repeating: "8", count: 64), amount: inr("20"), categoryID: food.id),
        LedgerSplitLine(
          id: String(repeating: "9", count: 64), amount: inr("30"), categoryID: food.id,
          displayOrder: 1),
      ], occurredAt: when, origin: account.origin),
    createdAt: UTCInstant(epochMilliseconds: 20))
  func purchases() -> Int {
    journey.snapshot.map { LedgerApplication.splitPurchaseListing(from: $0).purchases.count } ?? 0
  }
  #expect(purchases() == 1)
  try await journey.deleteSplit(
    purchaseID: purchase.id, createdAt: UTCInstant(epochMilliseconds: 21))
  #expect(purchases() == 0)
  #expect(journey.lastBulkEdit?.entries.count == 2)
  try await journey.revertLastBulkEdit(createdAt: UTCInstant(epochMilliseconds: 22))
  #expect(purchases() == 1)
}

/// The line that is first in the ledger may be the one taken out of the split earlier.
@MainActor
@Test func aSplitThatLostItsFirstLineCanStillBeDeleted() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, _) = try bulkLedger(in: directory)
  let account = try #require(journey.snapshot?.accounts.first)
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 10, day: 1)),
    in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .day)
  func draft(_ marks: [String]) throws -> LedgerSplitDraft {
    try LedgerSplitDraft(
      id: String(repeating: "7", count: 64), accountID: account.id,
      parentAmount: CurrencyAmount(
        unitCode: "INR", amount: ExactDecimal(String(20 * marks.count))),
      lines: marks.enumerated().map { index, mark in
        try LedgerSplitLine(
          id: String(repeating: mark, count: 64),
          amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("20")), categoryID: food.id,
          displayOrder: index)
      }, occurredAt: when, origin: account.origin)
  }
  let purchase = try journey.createSplit(
    draft(["8", "9", "a"]), createdAt: UTCInstant(epochMilliseconds: 20))
  func lines() -> [LedgerTransactionSnapshot] {
    (journey.snapshot?.transactions ?? []).filter {
      $0.currentRevision.draft.sourceLiterals.contains {
        $0.field == "split.purchaseID" && $0.literal == purchase.id
      }
    }
  }
  // Take out whichever line the ledger lists first.
  let first = try #require(
    lines().first?.currentRevision.draft.sourceLiterals.first { $0.field == "split.lineID" }?
      .literal.first.map(String.init))
  _ = try journey.editSplit(
    draft(["8", "9", "a"].filter { $0 != first }), createdAt: UTCInstant(epochMilliseconds: 21))
  #expect(lines().first?.currentRevision.lifecycle == .tombstoned)
  try await journey.deleteSplit(
    purchaseID: purchase.id, createdAt: UTCInstant(epochMilliseconds: 22))
  #expect(lines().allSatisfy { $0.currentRevision.lifecycle == .tombstoned })
}

/// #174: every command says what it did, so Edit › Undo can take it back, whichever it was.
@MainActor
@Test func theJourneyNotesWhatEachCommandDidAndTakesItBack() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  #expect(journey.lastEntryChange?.number == 3)
  #expect(journey.lastEntryChange?.change.name == "Add Entry")
  func categories() -> [String?] {
    journey.snapshot?.transactions.map(\.currentRevision.draft.categoryID) ?? []
  }

  try await journey.applyBulkEdit(
    journey.planBulkEdit(.category(food.id), transactionIDs: ids),
    createdAt: UTCInstant(epochMilliseconds: 10))
  let change = try #require(journey.lastEntryChange)
  #expect(change.number == 4)
  #expect(change.change.name == "Edit 3 Entries")

  // Taking it back is not itself the last command, and the notice under the list goes.
  try await journey.undo(change.change, createdAt: UTCInstant(epochMilliseconds: 11))
  #expect(categories() == [nil, nil, nil])
  #expect(journey.lastEntryChange?.number == 4)
  #expect(journey.lastBulkEdit == nil)
  try await journey.undo(change.change.reversed, createdAt: UTCInstant(epochMilliseconds: 12))
  #expect(categories() == [food.id, food.id, food.id])

  // Changed since: refused in words, with nothing touched.
  try await journey.deleteTransaction(ids[0], createdAt: UTCInstant(epochMilliseconds: 13))
  await #expect(throws: LedgerEntryChangeRefusal.changedSince(count: 1)) {
    try await journey.undo(change.change, createdAt: UTCInstant(epochMilliseconds: 14))
  }
  #expect(categories() == [food.id, food.id, food.id])
  #expect(
    LedgerJourney.undoMessage(for: LedgerEntryChangeRefusal.changedSince(count: 1))
      == "Not undone: the entry was changed again since, so nothing was touched.")
}

@MainActor
@Test func undoingADeleteAcrossAMergeKeepsTheEarlierUndo() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let (journey, food, ids) = try bulkLedger(in: directory)
  let home = try LedgerCategory(
    id: StableLedgerID.category(origin: food.origin, localKey: String(repeating: "6", count: 64)),
    name: "Home", kind: .expense, origin: food.origin)
  try journey.createCategory(home)
  let manager = UndoManager()
  manager.groupsByEvent = false
  let undo = LedgerUndo(journey: journey)
  undo.use(manager)
  func register() throws {
    manager.beginUndoGrouping()
    undo.register(try #require(journey.lastEntryChange).change)
    manager.endUndoGrouping()
  }
  let id = try #require(ids.first)
  try await journey.applyBulkEdit(
    journey.planBulkEdit(.category(food.id), transactionIDs: [id]),
    createdAt: UTCInstant(epochMilliseconds: 10))
  try register()
  try await journey.deleteTransaction(id, createdAt: UTCInstant(epochMilliseconds: 11))
  try register()
  let plan = try LedgerCategoryMergePlan.make(
    merging: food.id, into: home.id, in: #require(journey.snapshot))
  try await journey.mergeCategory(plan, createdAt: UTCInstant(epochMilliseconds: 12))
  manager.undo()
  await undo.settle()
  manager.redo()
  await undo.settle()
  manager.undo()
  await undo.settle()
  #expect(journey.lastFailure == nil)
  #expect(manager.canUndo && manager.canRedo)
  #expect(manager.undoActionName == "Edit Entry")
  let current = try #require(journey.snapshot?.transactions.first { $0.id == id }?.currentRevision)
  #expect(current.lifecycle == .active && current.draft.categoryID == home.id)
}

@MainActor
@Test func refusedDeletesAndRestoresOfARefundSayWhatToDoFirst() {
  #expect(
    LedgerJourney.bulkEditMessage(for: LedgerBulkEditRefusal.expensesHaveRefunds(count: 1))
      == "1 expense has a refund. Delete the refund first, or select it too. Nothing was changed.")
  #expect(
    LedgerJourney.restoreMessage(for: LedgerEntryChangeRefusal.refundNeedsExpense)
      == "The refund was not restored: the expense it pays back is deleted. Restore the expense first, or select both.")
  #expect(
    LedgerJourney.restoreMessage(for: LedgerStore.Error.refundOverLimit)
      == "The entries could not be restored. Nothing was changed. That is more than is left to refund.")
}
