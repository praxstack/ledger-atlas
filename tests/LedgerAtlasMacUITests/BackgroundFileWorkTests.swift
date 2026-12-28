import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

// #189, #224: backup, restore, merge, reset and workbook work runs off the main thread.
// Synthetic data only.

private func key(_ character: Character) -> String { String(repeating: character, count: 64) }

/// A ledger with one account and one entry, opened the way the app's lifecycle opens it.
@MainActor
private func openLedger(at url: URL, note: String) throws -> LedgerJourney {
  let created = try LedgerStoreLifecycle.create(at: url)
  let journey = LedgerJourney()
  _ = try journey.openValidatedLedger(created.store, at: url)
  try journey.performBeginEditing()
  let origin = try LedgerOrigin.macNative()
  let wallet = try LedgerAccount(
    id: try StableLedgerID.account(origin: origin, localKey: key("a")), name: "Wallet",
    currencyUnit: "INR", origin: origin)
  try journey.createAccount(wallet)
  let saved = journey.saveNativeEntry(
    amountLiteral: "42", kind: .expense, accountID: wallet.id, categoryID: nil, note: note,
    createdAt: UTCInstant(epochMilliseconds: 1), submissionID: note, tags: .empty)
  guard case .saved = saved else { throw LedgerApplication.Error.invalidCommand }
  return journey
}

private func withDirectory(_ body: @MainActor (URL) async throws -> Void) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try await body(directory)
}

/// Editing goes on with the store the lifecycle checked, so its saves keep the file's stamp and
/// the next open is quick (#189).
@MainActor
@Test func editingKeepsTheStoreTheLifecycleOpened() async throws {
  try await withDirectory { directory in
    let url = directory.appendingPathComponent("ledger.sqlite")
    weak var opened: LedgerStore?
    let journey = LedgerJourney()
    do {
      let created = try LedgerStoreLifecycle.create(at: url)
      opened = created.store
      _ = try journey.openValidatedLedger(created.store, at: url)
    }

    try journey.performBeginEditing()

    #expect(opened != nil)
    #expect(journey.isEditing)
  }
}

@MainActor
@Test func aBackupIsWrittenOffTheMainThreadWhileEditsWait() async throws {
  try await withDirectory { directory in
    let journey = try openLedger(at: directory.appendingPathComponent("a.sqlite"), note: "Tea")
    let backup = directory.appendingPathComponent("backup.sqlite")
    let ranOnMain = LockedFlag()
    // Held until the edit below was tried.
    let gate = DispatchSemaphore(value: 0)
    journey.beforeBackgroundWrite = {
      ranOnMain.set(Thread.isMainThread)
      _ = gate.wait(timeout: .now() + 10)
    }

    let writing = Task { try await journey.backUpInBackground(to: backup) }
    while journey.backgroundWork == nil { await Task.yield() }
    #expect(journey.backgroundWork == .workingOnFile("Saving the backup…"))
    let account = journey.snapshot?.accounts.first
    let refused = account.map { account in (try? journey.updateAccount(account)) == nil }
    #expect(refused == true)
    gate.signal()
    let digest = try await writing.value

    #expect(digest?.count == 64)
    #expect(ranOnMain.value == false)
    #expect(journey.backgroundWork == nil)
    gate.signal()
    let contents = try await journey.checkBackupInBackground(backup)
    journey.beforeBackgroundWrite = {}
    #expect(contents == .init(accounts: 1, transactions: 1, categories: 0))
    let restored = directory.appendingPathComponent("restored.sqlite")
    let finished = try await journey.restoreBackupInBackground(from: backup, to: restored)
    #expect(finished)
    let copied = try LedgerStore.openReadOnly(at: restored).readSnapshot()
    #expect(copied.transactions.count == 1)
  }
}

@MainActor
@Test func savingABackupExplainsWhyReplaceDidNothing() async throws {
  try await withDirectory { directory in
    let journey = try openLedger(at: directory.appendingPathComponent("ledger.sqlite"), note: "Tea")
    let backup = directory.appendingPathComponent("backup.sqlite")
    let original = Data("keep this file".utf8)
    try original.write(to: backup)

    do {
      _ = try await journey.backUpInBackground(to: backup)
      Issue.record("Expected the backup to refuse an existing file")
    } catch {
      #expect(error as? LedgerStore.Error == .backupDestinationExists)
      #expect(
        LedgerAtlasRootView.backupFailureMessage(for: error)
          == "A file with that name is already there, and it wasn't replaced. Choose another name.")
    }
    #expect(try Data(contentsOf: backup) == original)
  }
}

@MainActor
@Test func aSavedBackupClearsAnOlderFailure() async throws {
  try await withDirectory { directory in
    let journey = try openLedger(at: directory.appendingPathComponent("ledger.sqlite"), note: "Tea")
    journey.recordFailure("Backup could not be saved.")

    let backup = directory.appendingPathComponent("backup.sqlite")
    let digest = try await journey.backUpInBackground(to: backup)

    #expect(digest != nil)
    #expect(journey.lastFailure == nil)
  }
}

@MainActor
@Test func aFileThatIsNoBackupIsRefusedAndNothingIsMade() async throws {
  try await withDirectory { directory in
    let journey = LedgerJourney()
    let source = directory.appendingPathComponent("notes.sqlite")
    try Data("not a ledger".utf8).write(to: source)
    let target = directory.appendingPathComponent("restored.sqlite")

    await #expect(throws: (any Error).self) { try await journey.checkBackupInBackground(source) }
    await #expect(throws: (any Error).self) {
      try await journey.restoreBackupInBackground(from: source, to: target)
    }

    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(journey.backgroundWork == nil)
  }
}

/// Locking closes the ledger. What finishes afterwards must not bring its contents back.
@MainActor
@Test func aResetThatFinishesAfterTheLedgerClosedIsNotOpened() async throws {
  try await withDirectory { directory in
    let journey = try openLedger(at: directory.appendingPathComponent("a.sqlite"), note: "Tea")
    let target = directory.appendingPathComponent("reset.sqlite")
    let gate = DispatchSemaphore(value: 0)
    journey.beforeBackgroundWrite = { _ = gate.wait(timeout: .now() + 10) }
    let resetting = Task { try await journey.resetInBackground(.contentsOnly, at: target) }
    while journey.backgroundWork == nil { await Task.yield() }
    journey.closeLedger()
    gate.signal()

    let opened = try await resetting.value

    #expect(!opened)
    #expect(journey.snapshot == nil)
    #expect(journey.ledgerURL == nil)
  }
}

@MainActor
@Test func aMergeOffTheMainThreadSendsWhatIsNewToReview() async throws {
  try await withDirectory { directory in
    let other = try openLedger(at: directory.appendingPathComponent("b.sqlite"), note: "Bus")
    let package = directory.appendingPathComponent("b.ledgerpackage")
    let history = try await other.exportPackageInBackground(to: package)
    #expect(history == false)
    let journey = try openLedger(at: directory.appendingPathComponent("a.sqlite"), note: "Tea")

    let read = try await journey.previewMergeInBackground(from: package)
    let preview = try #require(read)
    #expect(preview.summary.addedTransactions == 1)
    let merged = directory.appendingPathComponent("merged.sqlite")
    let finished = try await journey.mergeInBackground(preview, at: merged)

    #expect(finished)
    #expect(journey.ledgerURL == merged)
    #expect(journey.snapshot?.transactions.count == 2)
    #expect(journey.waitingReviewIDs.count == 1)
  }
}

@MainActor
@Test func aWorkbookMovesALedgerOffTheMainThread() async throws {
  try await withDirectory { directory in
    let source = try openLedger(at: directory.appendingPathComponent("a.sqlite"), note: "Tea")
    let workbook = directory.appendingPathComponent("a.xlsx")
    let exported = try await source.exportXLSXInBackground(to: workbook)
    #expect(exported)
    let url = directory.appendingPathComponent("b.sqlite")
    let target = LedgerJourney()
    _ = try target.openValidatedLedger(try LedgerStoreLifecycle.create(at: url).store, at: url)
    try target.performBeginEditing()

    let read = try await target.planXLSXImportInBackground(from: workbook)
    let plan = try #require(read)
    try await target.applyXLSXImportInBackground(
      plan, createdAt: UTCInstant(epochMilliseconds: 2))

    #expect(target.snapshot?.transactions.count == 1)
    #expect(target.waitingReviewIDs.count == 1)
    #expect(target.backgroundWork == nil)
  }
}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Bool?
  var value: Bool? { lock.withLock { stored } }
  func set(_ value: Bool) { lock.withLock { stored = value } }
}
