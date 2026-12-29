import Foundation
import LedgerCore
import LedgerStore
import LedgerWeb
import MMImport
import Testing

@testable import LedgerAtlasMacUI

/// Updating the open ledger from a newer phone backup (#174): review first, replace second, and
/// always keep the ledger as it was.
@MainActor
struct LedgerUpdateTests {
  private static let newerBackup =
    "INSERT INTO INOUTCOME VALUES ('second', 'asset', 'currency', '1', 'category', '4.00', '2025-02-04', '1738633600000', 'lunch');"

  /// After a trip another zone may fit every entry. An update still uses the ledger's own (#296).
  @Test func anUpdateAfterATripIsNotAskedForAnotherTimeZone() async throws {
    let home = try await Home()
    defer { home.remove() }
    await home.importBackup(
      changes: Self.newerBackup
        + "UPDATE INOUTCOME SET ZDATE='1738706400000', WDATE='2025-02-05' WHERE uid='second';")
    #expect(home.journey.lastFailure == nil)
    #expect(home.journey.pendingUpdate?.summary.newEntries == 1)
  }

  @Test func anUpdateIsReviewedThenReplacesTheLedgerAndKeepsTheOldOne() async throws {
    let home = try await Home()
    defer { home.remove() }
    try home.addMacEntry("typed on the Mac")
    let before = try home.revisions()

    await home.importBackup(changes: Self.newerBackup)
    #expect(home.journey.phase == .reviewing)
    #expect(home.journey.lastFailure == nil)
    let update = try #require(home.journey.pendingUpdate)
    #expect(update.ledgerName == "Home")
    #expect(update.summary.newEntries == 1)
    #expect(update.summary.macEntriesKept == 1)
    #expect(update.changedBalances.count == 1)
    #expect(update.unchangedAccountCount == 0)
    // Nothing is replaced before the person says so.
    #expect(try home.revisions() == before)

    let session = LedgerSession()
    let journey = home.journey
    let updating = Task { await journey.approveInBackground(into: session) }
    let deadline = Date().addingTimeInterval(10)
    while journey.backgroundWork != .updating, Date() < deadline { await Task.yield() }
    // While it runs, the page is about the update, not about a backup to approve (#318).
    #expect(
      ImportReviewWording.status(
        of: journey.summary, imported: false, work: journey.backgroundWork) == .working(.updating))
    #expect(await updating.value)
    #expect(home.journey.phase == .imported)
    #expect(home.journey.ledgerURL == home.ledger)
    #expect(home.journey.pendingUpdate == nil)
    let after = try #require(home.journey.snapshot)
    #expect(after.transactions.count == 3)
    #expect(after.transactions.contains { $0.currentRevision.draft.note == "typed on the Mac" })
    // The receipt compares Money Manager with the import alone, so the Mac's entry is no
    // difference.
    #expect(home.journey.balanceReceipt?.allMatch == true)

    let names = try home.names()
    let kept = try #require(names.first { $0.hasPrefix("Home before ") && $0.hasSuffix(".sqlite") })
    #expect(!names.contains { $0.hasPrefix(".") })
    #expect(try home.revisions(in: kept) == before)
    // The window offers to clear older copies, never this one.
    #expect(home.journey.keptByUpdate?.lastPathComponent == kept)

    // The same backup once more brings nothing and loses nothing.
    await home.importBackup(changes: Self.newerBackup)
    let again = try #require(home.journey.pendingUpdate)
    #expect(LedgerUpdateWording.bringsNothing(again.summary))
    #expect(again.changedBalances.isEmpty)
    #expect(await home.journey.approveInBackground(into: session))
    #expect(home.journey.snapshot?.transactions.count == 3)
  }

  /// One or two marked accounts are too few to tell from the ledger alone who changed them, so the
  /// receipt beside it says whether the import wrote the phone's marks.
  @Test(arguments: [1, 2])
  func accountMarksAreCorrectedOnceAndAChoiceOnTheMacIsKept(_ marked: Int) async throws {
    let home = try await Home()
    defer { home.remove() }
    let changes =
      Self.newerBackup
      + "ALTER TABLE ASSETS ADD COLUMN ZDATA2 TEXT; UPDATE ASSETS SET ZDATA2='1';"
      + (marked == 1
        ? ""
        : """
        INSERT INTO ASSETS VALUES ('asset2', '1');
        INSERT INTO INOUTCOME VALUES ('third', 'asset2', 'currency', '1', 'category', '4.00', '2025-02-04', '1738633600000', 'lunch');
        """)
    func update() async throws -> LedgerReimport.Summary {
      await home.importBackup(changes: changes)
      let summary = try #require(home.journey.pendingUpdate).summary
      try #require(await home.journey.approveInBackground(into: LedgerSession()))
      return summary
    }
    func leftOut() throws -> Int {
      try #require(home.journey.snapshot).accounts.count { !$0.includeInTotals }
    }
    func countAgain(_ limit: Int) throws {
      let store = try LedgerStore.openForMutation(at: home.ledger)
      for account in try store.readSnapshot().accounts.filter({ !$0.includeInTotals }).prefix(limit) {
        try LedgerApplication(store: store).updateAccount(
          try #require(account.changing(includeInTotals: true)))
      }
    }
    _ = try await update()
    #expect(try leftOut() == marked)

    // Counted again by hand: the same backup doesn't undo that, however often it comes.
    try countAgain(1)
    for _ in 1...2 {
      #expect(try await update().accountMarksChanged == 0)
      #expect(try leftOut() == marked - 1)
    }

    // What v1.1.0 leaves: every account counted, and a receipt that doesn't mention marks.
    try countAgain(marked)
    let url = ImportBalanceReceipt.sidecarURL(forLedgerAt: home.ledger)
    var receipt = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    #expect(receipt.removeValue(forKey: "accountMarksApplied") as? Bool == true)
    try JSONSerialization.data(withJSONObject: receipt).write(to: url)
    #expect(try await update().accountMarksChanged == marked)
    #expect(try leftOut() == marked)
  }

  /// What waits in To Review is only written in the list beside the ledger.
  @Test func anUpdateThatCannotSaveToReviewReplacesNothing() async throws {
    let home = try await Home()
    defer { home.remove() }
    try home.addMacEntry("typed on the Mac")
    let added = try #require(
      try LedgerStore.openReadOnly(at: home.ledger).readSnapshot().transactions.first {
        $0.currentRevision.draft.note == "typed on the Mac"
      })
    var queue = LedgerReviewQueue()
    queue.add([added])
    try queue.write(besideLedgerAt: home.ledger)
    let before = try home.revisions()

    // Something in the way of the list stops the update.
    await home.importBackup(changes: Self.newerBackup)
    let blocked = try #require(home.journey.pendingUpdate)
    let list = LedgerReviewQueue.sidecarURL(forLedgerAt: blocked.hidden)
    try FileManager.default.createDirectory(
      at: list.appendingPathComponent("folder"), withIntermediateDirectories: true)
    #expect(!(await home.journey.approveInBackground(into: LedgerSession())))
    #expect(home.journey.keptByUpdate == nil)
    #expect(home.journey.lastFailure != nil)
    #expect(try home.revisions() == before)
    #expect(LedgerReviewQueue.read(besideLedgerAt: home.ledger) == queue)
    #expect(try !home.names().contains { $0.contains(" before ") })

    // Without it, the entry still waits in the updated ledger.
    await home.importBackup(changes: Self.newerBackup)
    #expect(await home.journey.approveInBackground(into: LedgerSession()))
    #expect(home.journey.waitingReviewIDs.count == 1)
    #expect(!LedgerReviewQueue.read(besideLedgerAt: home.ledger).isEmpty)
  }

  @Test func leavingTheReviewWritesNothing() async throws {
    let home = try await Home()
    defer { home.remove() }
    let names = try home.names()
    let bytes = try Data(contentsOf: home.ledger)
    await home.importBackup(changes: Self.newerBackup)
    #expect(home.journey.pendingUpdate != nil)
    home.journey.closeLedger()
    #expect(home.journey.phase == .idle)
    #expect(home.journey.pendingUpdate == nil)
    #expect(try home.names() == names)
    #expect(try Data(contentsOf: home.ledger) == bytes)
  }

  @Test func aLedgerChangedDuringTheReviewIsNotReplaced() async throws {
    let home = try await Home()
    defer { home.remove() }
    await home.importBackup(changes: Self.newerBackup)
    try home.addMacEntry("added meanwhile")
    let before = try home.revisions()

    #expect(!(await home.journey.approveInBackground(into: LedgerSession())))
    #expect(home.journey.updateFailure as? LedgerUpdate.Failure == .ledgerChanged)
    #expect(home.journey.lastFailure?.contains("was changed while") == true)
    #expect(try home.revisions() == before)
    #expect(try !home.names().contains { $0.hasPrefix(".") || $0.contains(" before ") })
  }

  @Test func aBackupFromAnotherPhoneIsRefusedAndOffersANewLedger() async throws {
    let home = try await Home()
    defer { home.remove() }
    let bytes = try Data(contentsOf: home.ledger)
    await home.importBackup(changes: "UPDATE INOUTCOME SET uid='somebody else';")
    #expect(home.journey.phase == .failed)
    #expect(home.journey.pendingUpdate == nil)
    let failure = try #require(home.journey.updateFailure)
    #expect(failure as? LedgerReimport.Refusal == .notTheSamePhone)
    #expect(LedgerUpdateWording.suggestsNewLedger(failure))
    #expect(home.journey.lastFailure?.contains("another phone") == true)
    #expect(try Data(contentsOf: home.ledger) == bytes)
    #expect(try !home.names().contains { $0.hasPrefix(".") })
  }

  @Test func theUpdateReadsTimesTheWayTheFirstImportDid() async throws {
    let home = try await Home()
    defer { home.remove() }
    let snapshot = try #require(home.journey.snapshot)
    #expect(LedgerReimport.sourceTimeZone(of: snapshot) == home.timeZone)
    // The person's own ledgers are in app storage; this one isn't, so it is never replaced.
    #expect(home.journey.updatableLedger == nil)
  }

  @Test func publishingAnUpdateMovesWhatBelongsToTheOldLedger() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    func write(_ text: String, _ name: String) throws -> URL {
      let url = directory.appendingPathComponent(name)
      try Data(text.utf8).write(to: url)
      return url
    }
    func read(_ name: String) throws -> String {
      try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }
    let ledger = try write("old", "Home.sqlite")
    _ = try write("receipt", "Home.sqlite" + ImportBalanceReceipt.sidecarSuffix)
    _ = try write("old list", "Home.sqlite" + LedgerReviewQueue.sidecarSuffix)
    _ = try write("old answers", "Home.sqlite" + LedgerDistinctEntries.sidecarSuffix)
    _ = try write("recovery", "Home.sqlite.v10-recovery")
    // On a Mac every saved ledger keeps an empty journal and the file that binds it.
    for name in ["Home.sqlite", ".importing-1.sqlite"] {
      _ = try write("", name + "-journal")
      _ = try write("binding", name + "-journal.ledger-atlas-binding")
    }
    let hidden = try write("new", ".importing-1.sqlite")
    _ = try write("waiting", ".importing-1.sqlite" + LedgerReviewQueue.sidecarSuffix)
    _ = try write("answers", ".importing-1.sqlite" + LedgerDistinctEntries.sidecarSuffix)

    let kept = try LedgerLocations.publishUpdate(
      hidden, replacing: ledger, keepingItAs: "Home before 26 Dec 2026")
    #expect(kept.lastPathComponent == "Home before 26 Dec 2026.sqlite")
    #expect(try read("Home.sqlite") == "new")
    #expect(try read(kept.lastPathComponent) == "old")
    #expect(try read(kept.lastPathComponent + ImportBalanceReceipt.sidecarSuffix) == "receipt")
    #expect(try read(kept.lastPathComponent + LedgerReviewQueue.sidecarSuffix) == "old list")
    #expect(try read(kept.lastPathComponent + LedgerDistinctEntries.sidecarSuffix) == "old answers")
    #expect(try read("Home.sqlite" + LedgerDistinctEntries.sidecarSuffix) == "answers")
    #expect(try read(kept.lastPathComponent + ".v10-recovery") == "recovery")
    #expect(try read("Home.sqlite" + LedgerReviewQueue.sidecarSuffix) == "waiting")
    // Nothing else is left: no journal, no hidden file, and no receipt of the backup before.
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 8)
    // No ledger with a second name opens, so neither file may have one, not even for a moment.
    for url in [ledger, kept] {
      let links = try FileManager.default.attributesOfItem(atPath: url.path)[.referenceCount]
      #expect((links as? NSNumber)?.intValue == 1)
    }

    // A ledger with a write in progress is left alone, and so is everything beside it.
    let next = try write("newer", ".importing-2.sqlite")
    _ = try write("journal", "Home.sqlite-journal")
    #expect(throws: CocoaError.self) {
      try LedgerLocations.publishUpdate(next, replacing: ledger, keepingItAs: "Home again")
    }
    #expect(try read("Home.sqlite") == "new")
    try FileManager.default.removeItem(at: directory.appendingPathComponent("Home.sqlite-journal"))

    // When the new ledger can't take the name, everything is as it was.
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    let missing = directory.appendingPathComponent(".importing-3.sqlite")
    _ = try write("newer list", ".importing-3.sqlite" + LedgerReviewQueue.sidecarSuffix)
    #expect(throws: CocoaError.self) {
      try LedgerLocations.publishUpdate(missing, replacing: ledger, keepingItAs: "Home again")
    }
    #expect(try read("Home.sqlite" + LedgerReviewQueue.sidecarSuffix) == "waiting")
    let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    #expect(left.filter { !$0.hasPrefix(".importing-3") } == names)
  }

  @Test func theReviewNamesOnlyWhatChanges() throws {
    let day = try SourceLocalDate(year: 2026, month: 12, day: 26)
    #expect(LedgerUpdate.keptName("Home", on: day) == "Home before 26 Dec 2026")
    #expect(LedgerUpdateWording.rows(.init()).isEmpty)
    #expect(LedgerUpdateWording.bringsNothing(.init()))
    // The same backup again can correct accounts an older import counted (v1.1.0 and before).
    var marks = LedgerReimport.Summary()
    marks.accountMarksChanged = 2
    #expect(!LedgerUpdateWording.bringsNothing(marks))
    #expect(LedgerUpdateWording.rows(marks).map(\.label) == ["Accounts set as on the phone"])
    #expect(
      LedgerUpdateWording.failure(LedgerStore.Error.storageFull, ledger: "Home")
        .contains("The disk is full"))
    #expect(!LedgerUpdateWording.suggestsNewLedger(LedgerReimport.Refusal.olderBackup))
    #expect(LedgerUpdateWording.warning(.init(), ledger: "Home") == nil)
    #expect(
      LedgerUpdateWording.mayMissEntries(1).hasPrefix("1 entry of this ledger isn't in this backup"))
    #expect(LedgerUpdateWording.mayMissEntries(3).contains("the update removes them"))
  }

  /// An entry the phone still has isn't called deleted there, and one left out for its amount is
  /// named before the update is approved (#302).
  @Test func theReviewNamesEntriesLeftOutForTheirAmount() async throws {
    let home = try await Home()
    defer { home.remove() }
    await home.importBackup(changes: Self.newerBackup)
    #expect(await home.journey.approveInBackground(into: LedgerSession()))
    await home.importBackup(
      changes: Self.newerBackup
        + "UPDATE INOUTCOME SET ZMONEY='-12.30' WHERE uid='transaction';")
    #expect(home.journey.lastFailure == nil)
    let update = try #require(home.journey.pendingUpdate)
    let rows = LedgerUpdateWording.rows(update.summary, receipt: update.receipt)
    let labels = rows.map(\.label)
    #expect(labels == ["Can't be imported any more", "Left out of asset"])
    #expect(rows.last?.detail?.contains("“synthetic” on 3 Feb 2025") == true)
    #expect(!LedgerUpdateWording.bringsNothing(update.summary))
  }

  @Test(arguments: ["0", "-12.30"])
  func reviewKeepsMacEditWhenPhoneAmountIsNotPositive(_ amount: String) async throws {
    let home = try await Home()
    defer { home.remove() }
    await home.importBackup(changes: Self.newerBackup)
    #expect(await home.journey.approveInBackground(into: LedgerSession()))
    let store = try LedgerStore.openForMutation(at: home.ledger)
    let entry = try #require(try store.readSnapshot().transactions.first {
      $0.currentRevision.draft.note == "synthetic"
    })
    var edit = LedgerEntryEdit(entry.currentRevision.draft)
    edit.note = "kept here"
    _ = try LedgerApplication(store: store).editEntry(
      transactionID: entry.id, expectedCurrentRevisionID: entry.currentRevision.id, to: edit,
      createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
    for _ in 1...2 {
      await home.importBackup(
        changes: Self.newerBackup
          + "UPDATE INOUTCOME SET ZMONEY='\(amount)' WHERE uid='transaction';")
      let update = try #require(home.journey.pendingUpdate)
      let rows = LedgerUpdateWording.rows(update.summary, receipt: update.receipt)
      let row = try #require(rows.first { $0.detail?.contains("“synthetic” on 3 Feb 2025") == true })
      #expect(!row.label.contains("Left out"))
      #expect(row.detail?.contains("kept") == true)
      #expect(row.detail?.contains("yourself") == false)
      #expect(await home.journey.approveInBackground(into: LedgerSession()))
      #expect(home.journey.snapshot?.transactions.contains {
        $0.currentRevision.draft.note == "kept here"
      } == true)
    }
  }

  @Test func preciseMacAmountAndZeroBalanceSurviveTwoUpdates() async throws {
    let home = try await Home()
    defer { home.remove() }
    let store = try LedgerStore.openForMutation(at: home.ledger)
    let expense = try #require(try store.readSnapshot().transactions.first?.currentRevision)
    let app = LedgerApplication(store: store)
    let at = UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds())
    var edit = LedgerEntryEdit(expense.draft)
    edit.amount = try #require(EntryAmount.value("12.123456789"))
    _ = try app.editEntry(
      transactionID: expense.transactionID, expectedCurrentRevisionID: expense.id,
      to: edit, createdAt: at)
    _ = try app.createTransaction(
      idempotencyKey: String(repeating: "b", count: 64),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: edit.accountID, direction: .increase,
            amount: CurrencyAmount(unitCode: "USD", amount: ExactDecimal("12.12345678899418")))
        ], categoryID: nil, kind: .income, occurredAt: expense.draft.occurredAt,
        note: "Offset", origin: .macNative()), createdAt: at)
    for _ in 1...2 {
      await home.importBackup(changes: "")
      #expect(await home.journey.approveInBackground(into: LedgerSession()))
      let snapshot = try #require(home.journey.snapshot)
      let input = LedgerWebPages.Input(
        snapshot: snapshot, ledgerName: "Home",
        settings: LedgerProductSettings(localeIdentifier: "en_US", timeZoneIdentifier: "UTC"),
        now: Date(timeIntervalSince1970: 1_738_800_000))
      guard case let .overview(page) = LedgerWebPages.page(for: .overview, input: input) else {
        Issue.record("Missing overview")
        return
      }
      #expect(page.netWorth.text == "$0.00")
      #expect(page.netWorth.tone == .plain)
      #expect(page.groups.first?.accounts.first?.balance.tone == .plain)
      #expect(page.recent.contains { $0.amount.text.contains("12.123456789") })
    }
  }

  /// A ledger called Home, imported from the first synthetic backup and open in a journey.
  @MainActor
  private struct Home {
    let directory: URL
    let scratch: URL
    let ledger: URL
    let journey = LedgerJourney()
    let timeZone: SourceTimeZone

    init() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      directory = root.appendingPathComponent("Ledgers")
      scratch = root.appendingPathComponent("Scratch")
      for folder in [directory, scratch] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      ledger = directory.appendingPathComponent("Home.sqlite")
      timeZone = try SourceTimeZone(fixedOffsetSeconds: 0)
      let source = scratch.appendingPathComponent("first.sqlite")
      try writeSyntheticV19(to: source)
      await journey.selectSourceInBackground(
        source, stagingDatabaseURL: scratch.appendingPathComponent("first-stage.sqlite"),
        canonicalDatabaseURL: ledger, sourceTimeZone: timeZone)
      try #require(await journey.approveInBackground(into: LedgerSession()))
    }

    func remove() { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

    func names() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func revisions(in name: String = "Home.sqlite") throws -> [LedgerTransactionRevision] {
      try LedgerStore.openReadOnly(at: directory.appendingPathComponent(name)).readSnapshot()
        .revisionHistory
    }

    func importBackup(changes: String) async {
      let source = scratch.appendingPathComponent(UUID().uuidString + ".sqlite")
      do {
        try writeSyntheticV19(to: source, changes: changes)
      } catch {
        Issue.record(error)
      }
      await journey.selectSourceInBackground(
        source, stagingDatabaseURL: scratch.appendingPathComponent(UUID().uuidString),
        canonicalDatabaseURL: ledger, sourceTimeZone: timeZone, updating: true)
    }

    func addMacEntry(_ note: String) throws {
      let store = try LedgerStore.openForMutation(at: ledger)
      let account = try #require(try store.readSnapshot().accounts.first)
      _ = try LedgerApplication(store: store).createTransaction(
        idempotencyKey: String(repeating: "a", count: 64),
        draft: LedgerTransactionDraft(
          effects: [
            LedgerTransactionEffect(
              accountID: account.id, direction: .decrease,
              amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("7.25")))
          ], categoryID: nil, kind: .expense,
          occurredAt: SourceTemporal(
            startOf: SourceLocalDate(year: 2025, month: 2, day: 5), in: timeZone),
          note: note, origin: .macNative()),
        createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
    }
  }
}
