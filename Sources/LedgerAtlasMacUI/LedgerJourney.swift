import CryptoKit
import Darwin
import Foundation
import LedgerCore
import LedgerStore
package import MMImport
import Observation

@MainActor
@Observable
public final class LedgerJourney {
  public enum Phase: Equatable, Sendable {
    case idle
    case reviewing
    case blocked
    case imported
    case failed
  }

  public struct SurfaceRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
  }

  /// Slow import work running off the main thread. The UI shows progress and disables the
  /// import buttons while it is set.
  public enum BackgroundWork: Equatable, Sendable {
    case preparingImport
    case importing
    /// A newer backup being compared with the open ledger (#174).
    case preparingUpdate
    case updating
    /// A bulk change, or its revert, being written (#246). Every other change waits for it.
    case bulkEditing(count: Int)
    case revertingBulkEdit(count: Int)
    case deleting(count: Int)
    case restoring(count: Int)
    /// A backup, package or workbook being read or written (#189). The words say which.
    case workingOnFile(String)

    /// The backup was approved and is taking its place as the open ledger.
    var writesApprovedImport: Bool { self == .importing || self == .updating }

    /// The work may be using the open ledger's connection, so nothing else does until it ends.
    var holdsLedger: Bool {
      switch self {
      case .bulkEditing, .revertingBulkEdit, .deleting, .restoring, .workingOnFile: true
      case .preparingImport, .importing, .preparingUpdate, .updating: false
      }
    }
  }

  /// The three parts of building a new ledger. On a real backup each takes half a minute or more.
  package enum ImportStep: Int, CaseIterable, Sendable {
    case reading = 1
    case writing
    case checking
  }

  public private(set) var phase: Phase = .idle
  public private(set) var backgroundWork: BackgroundWork? {
    didSet { if backgroundWork == nil { importStep = nil } }
  }
  /// How far the running import is. Nil for every other work.
  package private(set) var importStep: ImportStep?
  /// Bumped whenever the journey lets go of its ledger or import. Background work started under
  /// an older value finished for a journey that has moved on, so its result is dropped.
  private var generation = 0
  private var review: ImportWorkspace.Review?
  public private(set) var summary: ImportReviewSummary = .awaitingSyntheticMetadata
  public private(set) var snapshot: LedgerStore.LedgerReadSnapshot? {
    didSet {
      snapshotGeneration &+= 1
      splitCategories =
        snapshot.map {
          LedgerCategoryColours.splits(in: $0.transactions, categories: $0.categories)
        } ?? []
      categoryColours =
        snapshot.map { LedgerCategoryColours(categories: $0.categories, splits: splitCategories) }
        ?? LedgerCategoryColours()
      syncReview()
      noteEntryChange(since: oldValue)
    }
  }
  /// The categories each split divides over, for `LedgerCategoryColours`.
  private(set) var splitCategories: Set<Set<String>> = []
  /// The open ledger's category colours, worked out once per snapshot.
  private(set) var categoryColours = LedgerCategoryColours()
  /// Changes whenever `snapshot` is replaced, so views can react without comparing snapshots.
  public private(set) var snapshotGeneration = 0
  public private(set) var ledgerURL: URL? {
    didSet { syncReview() }
  }
  /// To Review (#238): entries the app added for the person, kept beside the ledger in app
  /// storage, never in it.
  package private(set) var reviewQueue = LedgerReviewQueue()
  /// The entries waiting in To Review now: active and unchanged since they arrived.
  package private(set) var waitingReviewIDs: Set<String> = []
  /// Entries that look written twice and that the person said are two payments, kept beside the
  /// ledger like To Review.
  package private(set) var distinctEntries = LedgerDistinctEntries()
  /// The ledger `reviewQueue` and `distinctEntries` were read for.
  private var reviewLedgerPath: String?
  /// The balance-match receipt of the import that created the open ledger (#172), read from
  /// its sidecar file. Nil for a ledger that was not imported or whose receipt is missing.
  package private(set) var balanceReceipt: ImportBalanceReceipt?
  public private(set) var searchQuery = LedgerSearchQuery()
  public private(set) var lastFailure: String?
  /// The last bulk change (#168), until it is reverted, another replaces it or the ledger
  /// closes. The notice under the ledger reverts it.
  public private(set) var lastBulkEdit: LedgerBulkEditReceipt?
  /// What the last command did to the entries, for Edit › Undo (#174). The window registers each
  /// new one; the number tells two alike apart. Nil once another ledger is open.
  package private(set) var lastEntryChange: (number: Int, change: LedgerEntryChange)?
  private var entryChangeCount = 0
  /// The change being written is itself an undo or redo, which registers its own way back.
  private var isUndoing = false
  public var reduceMotion: Bool = false
  public var isEditing: Bool { editingApplication != nil }
  public var isSourceTimeZoneSelectionLocked: Bool { phase == .reviewing || phase == .imported }
  private var canonicalURL: URL?

  /// The new ledger a backup makes, complete under a hidden name and waiting to be approved, so
  /// the review can show every balance first (#204). A quit or crash leaves no ledger under a
  /// real name (#178).
  package private(set) var pendingImport: LedgerNewImport?
  /// The open ledger with a newer backup's changes, complete under a hidden name and waiting to
  /// be approved (#174). Nil while an import makes a new ledger.
  package private(set) var pendingUpdate: LedgerUpdate?
  /// Why the last update stopped, for the window to explain. The ledger itself is unchanged.
  package private(set) var updateFailure: (any Error)?
  /// Set when a new import stopped because other time zones fit more entries than the chosen one.
  package private(set) var betterTimeZones: MoneyManagerV19AdapterError.BetterTimeZones?
  /// Where the last update that worked keeps the ledger as it was. Nil after any other approval.
  package private(set) var keptByUpdate: URL?

  private var prepared: ImportWorkspace.PreparedHandle?
  private let workspace = ImportWorkspace()
  private var editingApplication: LedgerApplication?
  /// The ledger to write to. Nil while a bulk change or a file is written off the main thread,
  /// so no other change shares the connection with it and every edit is refused until it ends
  /// (#246, #189).
  private var application: LedgerApplication? {
    isWritingInBackground ? nil : editingApplication
  }
  /// A bulk change, its revert or work on a file is using the ledger's connection off the main
  /// thread. Nothing else reads or writes through that connection until it ends (#246, #189).
  private var isWritingInBackground: Bool { backgroundWork?.holdsLedger == true }
  /// The open ledger's store for reading. Nil while a bulk change is written, so no backup,
  /// export or receipt read shares the connection with it or sees its uncommitted rows.
  private var readableStore: LedgerStore? {
    isWritingInBackground ? nil : mutableStore ?? openedStore
  }
  /// Runs on the background task just before a bulk write. Tests hold the write here.
  package var beforeBackgroundWrite: @Sendable () -> Void = {}
  /// Runs on the same background task as the write.
  package var readAfterBackgroundWrite: @Sendable (LedgerApplication) throws
    -> LedgerStore.LedgerReadSnapshot = { try $0.snapshot() }
  /// Reads the ledger after a command. Tests swap it to make a read fail.
  package var readSnapshot: (LedgerApplication) throws -> LedgerStore.LedgerReadSnapshot = {
    try $0.snapshot()
  }
  private var mutableStore: LedgerStore? {
    didSet { refreshImportedHistory() }
  }
  private var openedStore: LedgerStore? {
    didSet { refreshImportedHistory() }
  }
  /// `openedStore` came from the lifecycle, which opens ledgers for writing, so editing can go
  /// on with it instead of opening and checking the whole file again (#189).
  private var openedStoreIsWritable = false
  /// The Backup screen's package row and the snapshot it was worked out for. Working it out
  /// exports the whole ledger, so it isn't done again until the ledger changes.
  @ObservationIgnored private var exportRow: (snapshotGeneration: Int, row: SurfaceRow)?
  /// The open ledger was made by importing a backup (it has an import receipt). False for an
  /// empty or hand-made ledger, so Get Started doesn't mark the import step done for those.
  /// Follows whichever store is active, so it holds when editing swaps the read-only store
  /// for a writable one.
  package private(set) var hasImportedHistory = false

  private func refreshImportedHistory() {
    hasImportedHistory = (mutableStore ?? openedStore)?.latestImportID() != nil
  }

  public init() {}

  public func selectSource(
    _ sourceURL: URL, stagingDatabaseURL: URL, canonicalDatabaseURL: URL,
    sourceTimeZone: SourceTimeZone
  ) throws {
    disconnectLedger()
    lastFailure = nil
    let preparation = try workspace.prepare(
      .init(
        sourceURL: sourceURL, stagingDatabaseURL: stagingDatabaseURL,
        canonicalDatabaseURL: canonicalDatabaseURL, sourceTimeZone: sourceTimeZone))
    try adopt(preparation, canonicalDatabaseURL: canonicalDatabaseURL, sourceTimeZone: sourceTimeZone)
  }

  /// `selectSource` with the slow preparation (reading and staging the whole backup) off the
  /// main thread, so the window stays responsive and can show progress.
  ///
  /// With `updating`, `canonicalDatabaseURL` is a ledger already in use, and the review is about
  /// bringing the backup's changes into it. `keepingTimeZone` is the person's answer when another
  /// time zone fits more entries (`betterTimeZones`).
  public func selectSourceInBackground(
    _ sourceURL: URL, stagingDatabaseURL: URL, canonicalDatabaseURL: URL,
    sourceTimeZone: SourceTimeZone, updating: Bool = false, keepingTimeZone: Bool = false
  ) async {
    guard backgroundWork == nil else { return }
    // The list on screen, not the one saved beside the ledger: a save of it may have failed.
    let waiting =
      ledgerURL?.path == canonicalDatabaseURL.path
      ? reviewQueue : LedgerReviewQueue.read(besideLedgerAt: canonicalDatabaseURL)
    let distinct =
      ledgerURL?.path == canonicalDatabaseURL.path
      ? distinctEntries : LedgerDistinctEntries.read(besideLedgerAt: canonicalDatabaseURL)
    disconnectLedger()
    lastFailure = nil
    backgroundWork = updating ? .preparingUpdate : .preparingImport
    importStep = updating ? nil : .reading
    defer { backgroundWork = nil }
    let started = generation
    let work = LedgerQuitGuard.shared.begin("Reading a Money Manager backup")
    defer { work.end() }
    let workspace = workspace
    let directory = canonicalDatabaseURL.deletingLastPathComponent()
    // No import is running (`backgroundWork` was nil), so anything hidden there is left over.
    LedgerLocations.removeUnfinishedImports(in: directory)
    let inProgressURL = LedgerLocations.importInProgressURL(in: directory)
    let request = ImportWorkspace.Request(
      sourceURL: sourceURL, stagingDatabaseURL: stagingDatabaseURL,
      canonicalDatabaseURL: inProgressURL, sourceTimeZone: sourceTimeZone,
      zoneIsSettled: updating || keepingTimeZone)
    do {
      let preparation = try await Task.detached(priority: .userInitiated) {
        try workspace.prepare(request)
      }.value
      guard generation == started else { return }
      guard let prepared = preparation.preparedHandle else {
        return try adopt(
          preparation, canonicalDatabaseURL: inProgressURL, sourceTimeZone: sourceTimeZone)
      }
      guard updating else {
        importStep = .writing
        let written: @Sendable () -> Void = { [weak self] in
          Task { @MainActor in
            guard let self, self.generation == started, self.importStep == .writing else { return }
            self.importStep = .checking
          }
        }
        let new = try await Task.detached(priority: .userInitiated) {
          try LedgerNewImport.prepare(
            prepared, workspace: workspace, at: inProgressURL, for: canonicalDatabaseURL,
            written: written)
        }.value
        guard generation == started else { return new.discard() }
        try adopt(preparation, canonicalDatabaseURL: inProgressURL, sourceTimeZone: sourceTimeZone)
        self.prepared = nil
        pendingImport = new
        return
      }
      let update = try await Task.detached(priority: .userInitiated) {
        try LedgerUpdate.prepare(
          prepared, workspace: workspace, at: inProgressURL, for: canonicalDatabaseURL,
          waitingForReview: waiting, distinctEntries: distinct)
      }.value
      guard generation == started else { return update.discard() }
      try adopt(preparation, canonicalDatabaseURL: inProgressURL, sourceTimeZone: sourceTimeZone)
      // The import is already written; only the update can be approved now.
      self.prepared = nil
      pendingUpdate = update
      phase = .reviewing
    } catch {
      guard generation == started else { return }
      guard updating else {
        failClosed(
          message: Self.failureMessage(for: error, otherwise: "The backup could not be read, so nothing was imported."))
        if case MoneyManagerV19AdapterError.otherTimeZonesFitMore(let better) = error {
          betterTimeZones = better
        }
        return
      }
      stopUpdate(of: canonicalDatabaseURL, for: error)
    }
  }

  private func stopUpdate(of ledger: URL, for error: any Error) {
    updateFailure = error
    failClosed(
      message: LedgerUpdateWording.failure(
        error, ledger: ledger.deletingPathExtension().lastPathComponent))
  }

  /// The open ledger, when a newer backup can update it: one made by an import, in the app's
  /// own storage. With it, the time zone its backup was read in.
  package var updatableLedger: (ledger: URL, timeZone: SourceTimeZone)? {
    guard hasImportedHistory, let ledgerURL, let snapshot,
      let directory = try? LedgerLocations.ledgersDirectory(),
      LedgerLocations.isInside(ledgerURL, directory),
      let timeZone = LedgerReimport.sourceTimeZone(of: snapshot)
    else { return nil }
    return (ledgerURL, timeZone)
  }

  /// Puts the reviewed update in place of the ledger it was made from and opens it in `session`.
  private func approveUpdate(_ update: LedgerUpdate, into session: LedgerSession) async -> Bool {
    lastFailure = nil
    backgroundWork = .updating
    defer { backgroundWork = nil }
    let started = generation
    let work = LedgerQuitGuard.shared.begin("Updating a ledger from a Money Manager backup")
    defer { work.end() }
    // The hidden file is the update's from here on: published, or removed below.
    pendingUpdate = nil
    do {
      let today = try Self.localDate(
        for: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()), in: .current)
      let (opened, kept) = try await Task.detached(priority: .userInitiated) {
        let kept = try update.publish(on: today)
        do {
          let store = try LedgerStore.openReadOnly(at: update.ledger)
          let opened = OpenedImport(
            store: store, snapshot: try store.readSnapshot(), balanceReceipt: update.receipt,
            url: update.ledger)
          return (opened, kept)
        } catch {
          throw LedgerUpdate.Failure.updatedButNotOpened
        }
      }.value
      guard generation == started else { return false }
      adoptImported(opened, into: session)
      keptByUpdate = kept
      return true
    } catch {
      update.discard()
      guard generation == started else { return false }
      stopUpdate(of: update.ledger, for: error)
      return false
    }
  }

  private func adoptImported(_ opened: OpenedImport, into session: LedgerSession) {
    editingApplication = nil
    mutableStore = nil
    snapshot = opened.snapshot
    balanceReceipt = opened.balanceReceipt
    openedStore = opened.store
    ledgerURL = opened.url
    canonicalURL = opened.url
    phase = .imported
    // Present the snapshot just read instead of loading the ledger again (#143).
    session.openValidated(opened.url, snapshot: opened.snapshot)
  }

  /// Whether `url` is a Money Manager backup the importer would accept, so Open Ledger can
  /// offer to import it instead of failing to open it as a ledger.
  ///
  /// The classifier reads the whole file, which takes seconds on a large one. So a Ledger Atlas
  /// file (its SQLite header carries the ledger's application id) and anything far larger than
  /// a phone backup is answered without it.
  nonisolated package static func isMoneyManagerBackup(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url), LedgerLocations.isLedger(url) != true
    else { return false }
    defer { try? handle.close() }
    guard let size = try? handle.seekToEnd(), size <= maximumBackupBytes else { return false }
    return SourceClassifier().classify(url).status.admitsImportPreparation
  }

  /// Phone backups are a few megabytes; this leaves plenty of room.
  nonisolated static let maximumBackupBytes: UInt64 = 256 * 1024 * 1024

  private func adopt(
    _ preparation: ImportWorkspace.Preparation, canonicalDatabaseURL: URL,
    sourceTimeZone: SourceTimeZone
  ) throws {
    review = preparation.review
    let data = try JSONEncoder().encode(preparation.review)
    summary = ImportReviewSummary(
      workspaceReviewJSON: data, sourceTimeZoneIdentifier: sourceTimeZone.ianaIdentifier)
    prepared = preparation.preparedHandle
    canonicalURL = requestCanonicalURL(canonicalDatabaseURL)
    ledgerURL = nil
    editingApplication = nil
    mutableStore = nil
    openedStore = nil
    phase = preparation.preparedHandle == nil ? .blocked : .reviewing
  }

  public func performSelectSource(
    _ sourceURL: URL, stagingDatabaseURL: URL, canonicalDatabaseURL: URL,
    sourceTimeZone: SourceTimeZone
  ) {
    do {
      try selectSource(
        sourceURL, stagingDatabaseURL: stagingDatabaseURL,
        canonicalDatabaseURL: canonicalDatabaseURL, sourceTimeZone: sourceTimeZone)
    } catch {
      failClosed(message: "The backup could not be read, so nothing was imported.")
    }
  }

  private func requestCanonicalURL(_ url: URL) -> URL { url }

  public func approvePreparedImport() throws {
    guard let canonicalURL else {
      failClosed(message: "Import could not be approved.")
      throw LedgerApplication.Error.invalidCommand
    }
    try approveAndOpen(canonicalDatabaseURL: canonicalURL)
  }

  public func approveAndOpen(canonicalDatabaseURL: URL) throws {
    guard let prepared else {
      failClosed(message: "Import could not be approved.")
      throw LedgerApplication.Error.invalidCommand
    }
    // The import commits to the ledger it was prepared for; opening another one here would
    // compare the source with the wrong ledger and save the receipt beside it.
    if let canonicalURL, canonicalURL.standardizedFileURL != canonicalDatabaseURL.standardizedFileURL {
      failClosed(message: "Import could not be approved.")
      throw LedgerApplication.Error.invalidCommand
    }
    let url = canonicalDatabaseURL
    _ = try workspace.commit(prepared, approval: workspace.approve(prepared))
    editingApplication = nil
    mutableStore = nil
    let store = try LedgerStore.openReadOnly(at: url)
    let read = try store.readSnapshot()
    let receipt = LedgerNewImport.receipt(
      for: read, sourceBalances: workspace.sourceBalances(prepared), importID: store.latestImportID())
    LedgerNewImport.save(receipt, besideLedgerAt: url)
    snapshot = read
    balanceReceipt = receipt
    openedStore = store
    ledgerURL = url
    canonicalURL = url
    phase = .imported
  }

  /// The receipt saved beside `url`, kept only when it was made for `store`'s newest import
  /// and describes `snapshot`'s accounts.
  private static func savedReceipt(
    at url: URL, store: LedgerStore?, snapshot: LedgerStore.LedgerReadSnapshot?
  ) -> ImportBalanceReceipt? {
    guard let store, let snapshot else { return nil }
    return ImportBalanceReceipt.read(
      besideLedgerAt: url, accounts: snapshot.accounts, latestImportID: store.latestImportID())
  }

  /// Opens the reviewed import under its own name, or puts the reviewed update in place. The slow
  /// part, writing the ledger, was done before the review. Returns true only when this call
  /// opened the new ledger in `session`.
  @discardableResult
  package func approveInBackground(into session: LedgerSession) async -> Bool {
    guard backgroundWork == nil else { return false }
    keptByUpdate = nil
    if let pendingUpdate { return await approveUpdate(pendingUpdate, into: session) }
    guard let new = pendingImport else {
      failClosed(message: "Import could not be approved.")
      return false
    }
    lastFailure = nil
    backgroundWork = .importing
    defer { backgroundWork = nil }
    let started = generation
    let work = LedgerQuitGuard.shared.begin("Importing a Money Manager backup")
    defer { work.end() }
    // The hidden file is the import's from here on: published, or removed below. Approving again
    // must not import a second time.
    pendingImport = nil
    do {
      let opened = try await Task.detached(priority: .userInitiated) {
        let url = try new.publish()
        let store = try LedgerStore.openReadOnly(at: url)
        return OpenedImport(
          store: store, snapshot: try store.readSnapshot(), balanceReceipt: new.receipt, url: url)
      }.value
      // The ledger was closed, replaced or locked while this ran. The new file stays in the
      // ledgers folder, where Open Ledger finds it, but this journey doesn't adopt it.
      guard generation == started else { return false }
      adoptImported(opened, into: session)
      return true
    } catch {
      new.discard()
      guard generation == started else { return false }
      failClosed(
        message: Self.failureMessage(for: error, otherwise: "Import could not be approved."))
      return false
    }
  }

  public func openLedger(_ url: URL) {
    disconnectLedger()
    lastFailure = nil
    do {
      let store = try LedgerStore.openReadOnly(at: url)
      snapshot = try store.readSnapshot()
      balanceReceipt = Self.savedReceipt(at: url, store: store, snapshot: snapshot)
      openedStore = store
      ledgerURL = url
      canonicalURL = url
      phase = snapshot == nil ? .failed : .imported
    } catch {
      disconnectLedger()
      lastFailure = Self.failureMessage(for: error, otherwise: "Ledger could not be opened.")
      phase = .failed
    }
  }

  package func openValidatedLedger(_ store: LedgerStore, at url: URL) throws
    -> LedgerStore.LedgerReadSnapshot
  {
    do {
      let snapshot = try store.readSnapshot()
      adoptValidatedLedger(store, snapshot: snapshot, at: url)
      return snapshot
    } catch {
      disconnectLedger()
      lastFailure = Self.failureMessage(for: error, otherwise: "Ledger could not be opened.")
      phase = .failed
      throw error
    }
  }

  package func adoptValidatedLedger(
    _ store: LedgerStore, snapshot: LedgerStore.LedgerReadSnapshot, at url: URL
  ) {
    disconnectLedger()
    lastFailure = nil
    self.snapshot = snapshot
    balanceReceipt = Self.savedReceipt(at: url, store: store, snapshot: snapshot)
    openedStore = store
    openedStoreIsWritable = true
    ledgerURL = url
    canonicalURL = url
    phase = .imported
  }

  public func beginEditing(_ url: URL) throws {
    // Swapping the connection mid-write would drop the bulk change's result on the floor.
    guard !isWritingInBackground else { throw LedgerApplication.Error.invalidCommand }
    // The lifecycle's store is already checked and open for writing. Keeping it also keeps its
    // trust in the file, so saves are remembered and the next open is quick (#189).
    let store: LedgerStore
    if openedStoreIsWritable, let openedStore, ledgerURL == url {
      store = openedStore
    } else {
      store = try LedgerStore.openForMutation(at: url)
    }
    mutableStore = store
    openedStore = nil
    editingApplication = LedgerApplication(store: store)
    snapshot = try store.readSnapshot()
    // Read again even for the same file: the receipt must still match what is now on disk.
    balanceReceipt = Self.savedReceipt(at: url, store: store, snapshot: snapshot)
    canonicalURL = url
    ledgerURL = url
    phase = .imported
  }

  package func performApprove(into session: LedgerSession) {
    do {
      lastFailure = nil
      try LedgerShell.approve(self, into: session)
    } catch {
      failClosed(message: "Import could not be approved.")
    }
  }

  public func performBeginEditing() throws {
    guard let url = ledgerURL ?? canonicalURL else {
      failClosed(message: "Editing could not begin.")
      throw LedgerApplication.Error.invalidCommand
    }
    do {
      lastFailure = nil
      try LedgerShell.beginEditing(self)
      if ledgerURL == nil { ledgerURL = url }
    } catch {
      failClosed(message: "Editing could not begin.")
      throw error
    }
  }

  public func performCorrectAmount(
    transactionID: String, amountLiteral: String, createdAt: UTCInstant
  ) {
    let entry = snapshot?.transactions.first { $0.id == transactionID }
    if let entry, LedgerEntryEdit.isSplitLine(entry) {
      return failClosed(message: Self.editSplitInstead)
    }
    guard let amountLiteral = AmountInput.literal(amountLiteral) else {
      return failClosed(message: EntryAmount.problem)
    }
    do {
      lastFailure = nil
      // Saving the amount as it was filled in changes nothing: a phone's binary tail stays.
      let stored = entry?.currentRevision.draft.movement.first?.amount.amount
      if let stored, amountLiteral == EntryAmount.text(stored) { return }
      try correctAmount(
        transactionID: transactionID, amountLiteral: amountLiteral, createdAt: createdAt)
    } catch {
      failClosed(message: Self.editFailureMessage(for: error, otherwise: "Amount could not be saved."))
    }
  }

  public func performCorrectDate(
    transactionID: String, day: SourceLocalDate, createdAt: UTCInstant
  ) {
    do {
      lastFailure = nil
      try correctDate(transactionID: transactionID, day: day, createdAt: createdAt)
    } catch {
      failClosed(message: Self.editFailureMessage(for: error, otherwise: "Date could not be saved."))
    }
  }

  /// A stale edit is not a failure of the ledger: say what happened and show the latest version.
  package static func editFailureMessage(for error: Error, otherwise message: String) -> String {
    if case LedgerStore.Error.revisionConflict = error {
      return "This transaction changed since you opened it. The latest version is shown; edit it again."
    }
    return failureMessage(for: error, otherwise: message)
  }

  /// `message`, plus the reason when the Mac stopped the work rather than the ledger (#190).
  nonisolated package static func failureMessage(for error: Error, otherwise message: String)
    -> String
  {
    if error is SavedButNotShown {
      return "Your change was saved, but the ledger could not be read again, so this screen is behind. Open the ledger again to see it."
    }
    if case MoneyManagerV19AdapterError.daysInNoTimeZone(let impossible, let entries) = error {
      return ImportReviewWording.daysInNoTimeZone(impossible, of: entries)
    }
    if case MoneyManagerV19AdapterError.otherTimeZonesFitMore(let better) = error {
      return ImportReviewWording.otherTimeZonesFitMore(better)
    }
    if let failure = error as? StagingError, let reason = ImportReviewWording.reason(failure) {
      return "\(message) \(reason)"
    }
    return switch error as? LedgerStore.Error {
    case .busy:
      "\(message) Something else is using this ledger. Wait a moment, then try again."
    case .storageFull:
      "\(message) The disk is full. Free some space, then try again."
    case .ioFailure:
      "\(message) The disk could not be read or written. Check that it is still connected and has free space, then try again."
    case .refundOverLimit:
      "\(message) That is more than is left to refund."
    case .refundedMoreThanCost:
      "\(message) More than that has already been refunded. Change or delete the refund first."
    case .expenseHasRefund:
      "\(message) This expense has a refund. Delete the refund first."
    default:
      message
    }
  }

  public func checksum() throws -> String {
    guard let url = ledgerURL ?? canonicalURL else {
      throw LedgerApplication.Error.invalidCommand
    }
    return try Self.checksum(url)
  }

  public func recordFailure(_ message: String) {
    failClosed(message: message)
  }

  /// Records `message` with the reason in `error`, when it is one the person can act on.
  package func recordFailure(_ message: String, for error: any Error) {
    failClosed(message: Self.failureMessage(for: error, otherwise: message))
  }

  func closeLedger() {
    disconnectLedger()
  }

  private func failClosed(message: String) {
    lastFailure = message
    if phase == .idle || phase == .reviewing { phase = .failed }
  }

  private func disconnectLedger() {
    generation &+= 1
    phase = .idle
    prepared = nil
    review = nil
    summary = .awaitingSyntheticMetadata
    editingApplication = nil
    mutableStore = nil
    openedStore = nil
    openedStoreIsWritable = false
    exportRow = nil
    snapshot = nil
    balanceReceipt = nil
    lastBulkEdit = nil
    ledgerURL = nil
    canonicalURL = nil
    pendingImport?.discard()
    pendingImport = nil
    pendingUpdate?.discard()
    pendingUpdate = nil
    updateFailure = nil
    betterTimeZones = nil
  }

  // MARK: To Review (#238)

  private var transactionIDs: Set<String> { Set(snapshot?.transactions.map(\.id) ?? []) }

  /// Reads the review list when another ledger opens, and works out what is waiting.
  private func syncReview() {
    let path = ledgerURL?.path
    if path != reviewLedgerPath {
      reviewLedgerPath = path
      reviewQueue = ledgerURL.map { LedgerReviewQueue.read(besideLedgerAt: $0) } ?? .init()
      distinctEntries = ledgerURL.map { LedgerDistinctEntries.read(besideLedgerAt: $0) } ?? .init()
    }
    let waiting = snapshot.map { reviewQueue.waitingIDs(in: $0.transactions) } ?? []
    if waiting != waitingReviewIDs { waitingReviewIDs = waiting }
  }

  /// After a command that adds entries has committed: reads the ledger and puts what is new
  /// in To Review (#244). A failed read is tried once more; the command already succeeded, so
  /// only a second failure is thrown, and entries that were written still reach the list.
  private func refreshSendingAddedToReview(
    _ application: LedgerApplication, since before: Set<String>
  ) throws {
    defer { sendAddedEntriesToReview(since: before) }
    do {
      snapshot = try readSnapshot(application)
    } catch {
      guard let retried = try? readSnapshot(application) else { throw error }
      snapshot = retried
    }
  }

  /// Puts the entries an action added (they weren't in `before`) in To Review.
  private func sendAddedEntriesToReview(since before: Set<String>) {
    guard let snapshot else { return }
    let added = LedgerReviewQueue.added(since: before, in: snapshot.transactions)
    guard !added.isEmpty else { return }
    reviewQueue.add(added)
    saveReviewQueue()
  }

  /// Saves the list beside the ledger, without the entries that no longer wait. A list that
  /// can't be saved still shows until the ledger closes; the ledger itself is never written.
  private func saveReviewQueue() {
    let waiting = snapshot.map { reviewQueue.waitingIDs(in: $0.transactions) } ?? []
    reviewQueue.prune(keeping: waiting)
    if let ledgerURL { try? reviewQueue.write(besideLedgerAt: ledgerURL) }
    if waiting != waitingReviewIDs { waitingReviewIDs = waiting }
  }

  private func clearReviewQueue() {
    reviewQueue.markAllReviewed()
    saveReviewQueue()
  }

  /// Mark Reviewed: the entries leave To Review. Nothing is written to the ledger.
  package func markReviewed(_ transactionIDs: some Sequence<String>) {
    reviewQueue.markReviewed(transactionIDs)
    saveReviewQueue()
  }

  /// Mark All Reviewed. Nothing is written to the ledger.
  package func markAllReviewed() {
    clearReviewQueue()
  }

  /// Keep Both: two entries that look alike are two payments, and the app doesn't ask again.
  /// Nothing is written to the ledger. An answer that can't be saved lasts until it closes.
  package func keepBoth(_ one: String, _ other: String) {
    distinctEntries.add(one, other)
    if let ledgerURL { try? distinctEntries.write(besideLedgerAt: ledgerURL) }
  }

  // MARK: Bulk edit (#168)

  /// Works out a bulk change against the open ledger. Nothing is written.
  public func planBulkEdit(_ change: LedgerBulkChange, transactionIDs: [String]) throws
    -> LedgerBulkEditPlan
  {
    guard let snapshot, application != nil else { throw LedgerApplication.Error.invalidCommand }
    return try LedgerBulkEditPlan.make(change, transactionIDs: transactionIDs, in: snapshot)
  }

  /// Writes a planned bulk change in one step and keeps its receipt for Revert. The write and
  /// the read after it run off the main thread, so a large selection doesn't freeze the
  /// window (#246); the bulk bar shows progress and Quit waits for the write.
  public func applyBulkEdit(_ plan: LedgerBulkEditPlan, createdAt: UTCInstant) async throws {
    let deletes = plan.change == .delete
    try await writeInBackground(
      deletes ? .deleting(count: plan.changeCount) : .bulkEditing(count: plan.changeCount),
      deletes ? "Deleting entries" : "Changing entries",
      write: { try $0.applyBulkEdit(plan, createdAt: createdAt) },
      written: { self.lastBulkEdit = $0 })
  }

  /// Reverts the last bulk change in one step: every entry it touched gets back the category
  /// and tags it had. Refused, with nothing changed, when one of them was edited since. Runs
  /// off the main thread like the change itself.
  public func revertLastBulkEdit(createdAt: UTCInstant) async throws {
    guard let receipt = lastBulkEdit else { throw LedgerApplication.Error.invalidCommand }
    let count = receipt.entries.count
    let deleted = receipt.change == .delete
    try await writeInBackground(
      deleted ? .restoring(count: count) : .revertingBulkEdit(count: count),
      deleted ? "Restoring entries" : "Reverting a bulk change",
      write: { try $0.revertBulkEdit(receipt, createdAt: createdAt) },
      written: { _ in self.lastBulkEdit = nil })
  }

  /// Deletes one entry the way a bulk delete does, so it can be taken back in one step: a transfer
  /// goes with its fee, a split line with its purchase.
  public func deleteTransaction(_ transactionID: String, createdAt: UTCInstant) async throws {
    try await applyBulkEdit(
      planBulkEdit(.delete, transactionIDs: [transactionID]), createdAt: createdAt)
  }

  /// Deletes a split purchase with every line, so it can be taken back in one step.
  public func deleteSplit(purchaseID: String, createdAt: UTCInstant) async throws {
    guard
      let line = snapshot?.transactions.first(where: { entry in
        // A line taken out of the split earlier keeps its mark, but it is no longer the purchase.
        entry.currentRevision.lifecycle == .active
          && (entry.id == purchaseID
            || entry.currentRevision.draft.sourceLiterals.contains {
              $0.field == "split.purchaseID" && $0.literal == purchaseID
            })
      })
    else { throw LedgerApplication.Error.invalidCommand }
    try await deleteTransaction(line.id, createdAt: createdAt)
  }

  /// Brings deleted entries back with everything they had (#236). When that covers the last
  /// bulk delete, its Undo Delete has nothing left to do and goes away.
  public func reopenTransactions(_ transactionIDs: [String], createdAt: UTCInstant) async throws {
    guard !transactionIDs.isEmpty else { return }
    try await writeInBackground(
      .restoring(count: transactionIDs.count), "Restoring entries",
      write: { try $0.reopenTransactions(transactionIDs, createdAt: createdAt) },
      written: { reopened in
        let ids = Set(reopened.map(\.transactionID))
        if let last = self.lastBulkEdit, last.change == .delete,
          last.entries.contains(where: { ids.contains($0.transactionID) })
        {
          self.lastBulkEdit = nil
        }
      })
  }

  /// Runs one write and the read after it off the main thread, with `work` showing and Quit
  /// waiting, then hands a successful write's result to `written`. Changes nothing when the
  /// ledger was closed or replaced meanwhile. A failed write is thrown with the ledger read
  /// again; a failed read is tried once more, and thrown after the write is recorded.
  private func writeInBackground<Value: Sendable>(
    _ work: BackgroundWork, _ quitReason: String,
    write: @escaping @Sendable (LedgerApplication) throws -> Value,
    written: (Value) -> Void
  ) async throws {
    guard backgroundWork == nil, let application else {
      throw LedgerApplication.Error.invalidCommand
    }
    backgroundWork = work
    defer { backgroundWork = nil }
    let started = generation
    let token = LedgerQuitGuard.shared.begin(quitReason)
    defer { token.end() }
    let writer = BackgroundWriter(application: application, read: readAfterBackgroundWrite)
    let hold = beforeBackgroundWrite
    let outcome = await Task.detached(priority: .userInitiated) {
      hold()
      return writer.run(write)
    }.value
    guard generation == started else { return }
    if let read = outcome.snapshot { snapshot = read }
    written(try outcome.value.get())
    guard outcome.snapshot != nil else { throw SavedButNotShown() }
    lastFailure = nil
  }

  // MARK: Undo (#174)

  /// Every command reads the ledger again when it is done, so comparing the two readings says
  /// what it did, whichever command it was.
  private func noteEntryChange(since old: LedgerStore.LedgerReadSnapshot?) {
    guard let snapshot else {
      lastEntryChange = nil
      return
    }
    guard let old, isEditing, !isUndoing,
      let change = try? LedgerEntryChange.between(old, snapshot)
    else { return }
    entryChangeCount += 1
    lastEntryChange = (entryChangeCount, change)
  }

  /// Takes a change back, or does it again when given its reverse. Off the main thread, because
  /// it can be an import of thousands of entries.
  package func undo(_ change: LedgerEntryChange, createdAt: UTCInstant) async throws {
    if !isEditing { try performBeginEditing() }
    isUndoing = true
    defer { isUndoing = false }
    try await writeInBackground(
      .revertingBulkEdit(count: change.entries.count), "Undoing a change",
      write: { try $0.undo(change, createdAt: createdAt) }, written: { _ in })
    // The notice offers to revert a bulk change only while that still stands.
    if let last = lastBulkEdit, let snapshot {
      let current = Set(snapshot.transactions.map(\.currentRevision.id))
      if !last.entries.allSatisfy({ current.contains($0.afterRevisionID) }) { lastBulkEdit = nil }
    }
  }

  package static func undoMessage(for error: any Error) -> String {
    if case LedgerEntryChangeRefusal.changedSince(let count) = error {
      return count == 1
        ? "Not undone: the entry was changed again since, so nothing was touched."
        : "Not undone: \(count) of the entries were changed again since, so nothing was touched."
    }
    return failureMessage(
      for: error,
      otherwise: "Not undone, and nothing was changed. The account or category it used may be closed now.")
  }

  package static func restoreMessage(for error: any Error) -> String {
    if case LedgerEntryChangeRefusal.refundNeedsExpense = error {
      return "The refund was not restored: the expense it pays back is deleted. Restore the expense first, or select both."
    }
    if case LedgerEntryChangeRefusal.splitWasUndone = error {
      return "Not restored: this line belongs to a split that was undone, so its money is already in the entry it came from."
    }
    return editFailureMessage(
      for: error, otherwise: "The entries could not be restored. Nothing was changed.")
  }

  /// Lets go of the last bulk change's receipt: the person dismissed the notice.
  public func forgetLastBulkEdit() { lastBulkEdit = nil }

  /// Says in words why a bulk change or its revert was not made. Nothing was written in any case.
  package static func bulkEditMessage(for error: Error) -> String {
    switch error {
    case LedgerBulkEditRefusal.nothingSelected:
      return "Select the entries to change first."
    case LedgerBulkEditRefusal.transfersHaveNoCategory(let count):
      return count == 1
        ? "1 of these is a transfer, which has no category. Nothing was changed."
        : "\(count) of these are transfers, which have no category. Nothing was changed."
    case LedgerBulkEditRefusal.splitLinesKeepTheirCategories:
      return "A split's lines keep their own categories; edit the split instead. Nothing was changed."
    case LedgerBulkEditRefusal.categoryDoesNotFit(let count):
      return count == 1
        ? "1 of these entries is a different kind from this category. Nothing was changed."
        : "\(count) of these entries are a different kind from this category. Nothing was changed."
    case LedgerBulkEditRefusal.unavailableCategoryOrTag:
      return "That category or tag is closed or no longer in this ledger. Nothing was changed."
    case LedgerBulkEditRefusal.closedAccount(let count):
      return count == 1
        ? "1 entry is on a closed account; reopen the account to change it. Nothing was changed."
        : "\(count) entries are on a closed account; reopen it to change them. Nothing was changed."
    case LedgerBulkEditRefusal.closedEntries(let count):
      return count == 1
        ? "1 of these entries is deleted. Restore it first to change it. Nothing was changed."
        : "\(count) of these entries are deleted. Restore them first to change them. Nothing was changed."
    case LedgerBulkEditRefusal.nothingToChange:
      return "Every selected entry is already like that. Nothing was changed."
    case LedgerBulkEditRefusal.changedSince(let count):
      return count == 1
        ? "1 entry was edited after the bulk change, so it can't be reverted in one step. Nothing was changed."
        : "\(count) entries were edited after the bulk change, so it can't be reverted in one step. Nothing was changed."
    case LedgerBulkEditRefusal.tooManyTags(let count):
      let most = LedgerTagLinks.maximumCount
      return count == 1
        ? "1 entry already has \(most) tags, the most an entry can have. Nothing was changed."
        : "\(count) entries already have \(most) tags, the most an entry can have. Nothing was changed."
    case LedgerBulkEditRefusal.expensesHaveRefunds(let count):
      return count == 1
        ? "1 expense has a refund. Delete the refund first, or select it too. Nothing was changed."
        : "\(count) expenses have refunds. Delete the refunds first, or select them too. Nothing was changed."
    case LedgerStore.Error.revisionConflict:
      return "Some of these entries changed while you were choosing. Nothing was changed; try again."
    default:
      return failureMessage(
        for: error, otherwise: "The change could not be saved. Nothing was changed.")
    }
  }

  public func correctAmount(
    transactionID: String, amountLiteral: String, createdAt: UTCInstant
  ) throws {
    guard
      let current = snapshot?.transactions.first(where: { $0.id == transactionID })?
        .currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    // Only the amount changes. Note, rounding policy, category, kind, dates and user-level literals
    // (tags, split/recurrence/installment ids) carry over; import provenance literals stay on the
    // original revision only (see the filter below).
    // Multi-effect drafts are edited only when every leg shares one currency (same-unit transfer),
    // since the new amount would otherwise be ambiguous.
    let unit = current.draft.effects[0].amount.unitCode
    guard current.draft.effects.allSatisfy({ $0.amount.unitCode == unit }) else {
      throw LedgerApplication.Error.invalidCommand
    }
    let newAmount = try CurrencyAmount(unitCode: unit, amount: ExactDecimal(amountLiteral))
    let draft = try LedgerTransactionDraft(
      effects: try current.draft.effects.map {
        try LedgerTransactionEffect(
          accountID: $0.accountID, direction: $0.direction, amount: newAmount)
      }, categoryID: current.draft.categoryID, kind: current.draft.kind,
      occurredAt: current.draft.occurredAt, note: current.draft.note,
      roundingPolicy: current.draft.roundingPolicy,
      sourceLiterals: current.draft.sourceLiterals.filter {
        // Import receipt markers are owned by the import health proof and must not be duplicated
        // onto a correction; user-level literals (tags, split/recurrence/installment ids) carry over.
        // `conversion.` is defensive: conversion literals only occur on cross-currency transfers,
        // which the guard above already refuses.
        !$0.field.hasPrefix("import.") && !$0.field.hasPrefix("conversion.")
      },
      origin: current.draft.origin)
    try edit(
      ledgerURL: ledgerURL ?? canonicalURL ?? URL(fileURLWithPath: "/"),
      transactionID: transactionID, expectedRevisionID: current.id, draft: draft,
      createdAt: createdAt)
  }

  /// Moves an entry to another day (#188), with a transfer's fee or a split's other lines.
  public func correctDate(
    transactionID: String, day: SourceLocalDate, createdAt: UTCInstant
  ) throws {
    guard let application,
      let current = snapshot?.transactions.first(where: { $0.id == transactionID })?.currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    do {
      _ = try application.correctDate(
        transactionID: transactionID, expectedCurrentRevisionID: current.id, day: day,
        createdAt: createdAt)
      try showSaved(application)
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  /// Corrects a whole entry as one new revision (#271). `saveEdit` says in words why it can't.
  package func editEntry(
    transactionID: String, expectedRevisionID: String, to edit: LedgerEntryEdit,
    createdAt: UTCInstant
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      _ = try application.editEntry(
        transactionID: transactionID, expectedCurrentRevisionID: expectedRevisionID, to: edit,
        createdAt: createdAt)
      try showSaved(application)
      lastFailure = nil
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  /// Closes an entry. Closing a transfer closes its fee with it.
  public func tombstoneTransaction(transactionID: String, createdAt: UTCInstant) throws {
    guard let application,
      let current = snapshot?.transactions.first(where: { $0.id == transactionID })?.currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    do {
      if current.draft.kind == .transfer {
        _ = try application.tombstoneTransfer(
          transactionID: transactionID, expectedCurrentRevisionID: current.id, createdAt: createdAt)
      } else {
        _ = try application.tombstoneTransaction(
          transactionID: transactionID, expectedCurrentRevisionID: current.id, createdAt: createdAt)
      }
      try showSaved(application)
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  /// A new entry with the same amounts, category, note and tags. A currency transfer keeps the
  /// rate it was made at and a refund stays one, but a copy is never part of the split, plan or
  /// repeating rule the original belongs to.
  public func copyTransaction(transactionID: String, createdAt: UTCInstant) throws
    -> LedgerTransactionRevision
  {
    guard let application,
      let current = snapshot?.transactions.first(where: { $0.id == transactionID })?.currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    let draft = try LedgerTransactionDraft(
      effects: current.draft.effects, categoryID: current.draft.categoryID,
      kind: current.draft.kind, occurredAt: current.draft.occurredAt,
      note: current.draft.note, roundingPolicy: current.draft.roundingPolicy,
      // What the copy itself is: a refund, or a transfer at a rate. Not which rule, plan or
      // expense the first one belongs to.
      sourceLiterals: current.draft.sourceLiterals.filter {
        $0.field == LedgerTransactionDraft.refundCategoryField || $0.field.hasPrefix("conversion.")
      },
      origin: try LedgerOrigin.macNative())
    let active = Set(snapshot?.tags.filter { $0.lifecycle == .active }.map(\.id) ?? [])
    let tags = try LedgerTagLinks(
      snapshot?.tags(forRevision: current.id).tagIDs.filter(active.contains) ?? [])
    let key = SHA256.hash(
      data: Data("mac-native-copy:\(transactionID):\(createdAt.epochMilliseconds)".utf8)
    ).map { String(format: "%02x", $0) }.joined()
    let revision = try application.createTransaction(
      idempotencyKey: key, draft: draft, createdAt: createdAt, tags: tags)
    try showSaved(application)
    return revision
  }

  public func setSearch(_ query: LedgerSearchQuery) {
    searchQuery = query
  }

  public var insightTable: String {
    guard let snapshot else { return "" }
    return (try? LedgerStatement(snapshot: snapshot))?.text ?? ""
  }

  public func performCreateMacTransaction(amountLiteral: String, createdAt: UTCInstant) {
    do {
      lastFailure = nil
      _ = try createMacNativeTransaction(
        amountLiteral: AmountInput.literal(amountLiteral) ?? amountLiteral, createdAt: createdAt)
    } catch {
      failClosed(message: "Mac transaction could not be saved.")
    }
  }

  public func createMacNativeTransaction(
    amountLiteral: String, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    // The account the entry form would start on: never a closed or hidden one.
    let last = UserDefaults.standard.string(forKey: NativeTransactionForm.lastAccountKey)
    guard application != nil, let snapshot else { throw LedgerApplication.Error.invalidCommand }
    let open = EntryAccounts.choices(snapshot.accounts)
    guard
      let accountID = LedgerEntrySuggestion.startingAccountID(
        lastUsed: last, choices: open, transactions: snapshot.transactions,
        today: EntryDateField.today())
    else { throw LedgerApplication.Error.invalidCommand }
    return try createNativeTransaction(
      amountLiteral: amountLiteral, kind: .expense, accountID: accountID,
      categoryID: nil, note: nil, createdAt: createdAt)
  }

  nonisolated package static let entryAmountNotANumberMessage =
    "Not saved. Write the amount as a number, like 1,250 or 1250.50."
  // A failure can come after the write (reading the ledger back), so the words promise only
  // what is true either way: Save again is the same submission and never enters it twice.
  nonisolated package static let entryNotSavedMessage =
    "Ledger Atlas couldn't confirm this entry was saved. Everything you typed is still here; Save again finishes it without entering it twice."
  /// An earlier Save of this entry had in fact been written, with what was typed then.
  nonisolated package static let entrySavedEarlierMessage =
    "An earlier Save had already recorded this entry as first typed, so your later changes weren't added. Edit it in Transactions to change it."
  private static let entrySaveFailure = "Transaction could not be saved."

  /// The entry form's Save (#169). The form stays open after a save, so it, not the window
  /// behind it, says when nothing was written.
  package func saveNativeEntry(
    amountLiteral: String, kind: LedgerTransactionKind, accountID: String, categoryID: String?,
    note: String?, day: SourceLocalDate? = nil, createdAt: UTCInstant, submissionID: String,
    tags: LedgerTagLinks, isRefund: Bool = false
  ) -> NativeEntrySaveResult {
    // "1,250" is read as people write it; anything that could mean two amounts is refused.
    guard let amountLiteral = AmountInput.literal(amountLiteral) else {
      return .notSaved(Self.entryAmountNotANumberMessage)
    }
    do {
      _ = try createNativeTransaction(
        amountLiteral: amountLiteral, kind: kind, accountID: accountID, categoryID: categoryID,
        note: note, day: day, createdAt: createdAt, submissionID: submissionID, tags: tags,
        isRefund: isRefund)
      clearEntrySaveFailure()
      return .saved
    } catch {
      // The write may have landed on an earlier try (or on this one, before reading the ledger
      // back failed). A retry that differs, by a changed field or a later day, is refused as
      // a different submission, so look for the stored entry before saying it isn't saved.
      if let stored = storedNativeEntry(submissionID: submissionID) {
        clearEntrySaveFailure()
        let same = storedEntry(
          stored, matchesAmount: amountLiteral, kind: kind, accountID: accountID,
          categoryID: categoryID, note: note, day: day, tags: tags, isRefund: isRefund)
        return same ? .saved : .savedEarlier(Self.entrySavedEarlierMessage)
      }
      failClosed(message: Self.entrySaveFailure)
      return .notSaved(Self.failureMessage(for: error, otherwise: Self.entryNotSavedMessage))
    }
  }

  /// Whether the stored entry holds what the form now says; the day only when one was picked.
  private func storedEntry(
    _ stored: LedgerTransactionSnapshot, matchesAmount amountLiteral: String,
    kind: LedgerTransactionKind, accountID: String, categoryID: String?, note: String?,
    day: SourceLocalDate?, tags: LedgerTagLinks, isRefund: Bool
  ) -> Bool {
    let draft = stored.currentRevision.draft
    guard draft.reportKind == kind, draft.isRefund == isRefund,
      draft.reportCategoryID == categoryID, draft.note == note,
      day == nil || draft.occurredAt.localDay == day,
      draft.effects.count == 1, draft.effects[0].accountID == accountID,
      let account = snapshot?.accounts.first(where: { $0.id == accountID }),
      let amount = try? CurrencyAmount(
        unitCode: account.currencyUnit, amount: ExactDecimal(amountLiteral))
    else { return false }
    let storedTags = snapshot?.revisionTags[stored.currentRevision.id] ?? .empty
    return draft.effects[0].amount == amount && storedTags == tags
  }

  /// Clears only the window's message this Save left, never another operation's.
  private func clearEntrySaveFailure() {
    if lastFailure == Self.entrySaveFailure { lastFailure = nil }
  }

  static func nativeSubmissionKey(_ submissionID: String) -> String {
    SHA256.hash(data: Data("mac-native-submission:\(submissionID)".utf8))
      .map { String(format: "%02x", $0) }.joined()
  }

  /// The entry a form submission wrote, read fresh from the ledger, or nil.
  private func storedNativeEntry(submissionID: String) -> LedgerTransactionSnapshot? {
    guard let application, let fresh = try? application.snapshot(),
      let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.transaction(
        origin: origin, localKey: Self.nativeSubmissionKey(submissionID))
    else { return nil }
    snapshot = fresh
    return fresh.transactions.first { $0.id == id }
  }

  /// `day` is when it happened; nil means the day of `createdAt`.
  public func createNativeTransaction(
    amountLiteral: String, kind: LedgerTransactionKind, accountID: String,
    categoryID: String?, note: String?, day: SourceLocalDate? = nil, createdAt: UTCInstant,
    submissionID: String? = nil, tags: LedgerTagLinks = .empty, isRefund: Bool = false
  ) throws -> LedgerTransactionRevision {
    guard application != nil, let snapshot,
      let account = snapshot.accounts.first(where: { $0.id == accountID }),
      kind == .income || kind == .expense, !isRefund || kind == .expense
    else { throw LedgerApplication.Error.invalidCommand }
    let origin = try LedgerOrigin.macNative()
    let amount = try CurrencyAmount(
      unitCode: account.currencyUnit, amount: ExactDecimal(amountLiteral))
    let when = try Self.nativeTemporal(on: day, orFor: createdAt)
    // A form submission keys on its own ID, so pressing Save twice records one transaction.
    let key =
      submissionID.map(Self.nativeSubmissionKey)
      ?? SHA256.hash(
        data: Data(
          "mac-native:\(createdAt.epochMilliseconds):\(amountLiteral):\(isRefund ? "refund" : kind.rawValue):\(accountID):\(categoryID ?? ""):\(note ?? "")"
            .utf8)
      ).map { String(format: "%02x", $0) }.joined()
    let draft =
      isRefund
      ? try LedgerTransactionDraft.refund(
        amount, into: account.id, categoryID: categoryID, occurredAt: when, note: note,
        origin: origin)
      : try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: account.id,
            direction: kind == .income ? .increase : .decrease, amount: amount)
        ], categoryID: categoryID, kind: kind, occurredAt: when, note: note, origin: origin)
    return try createTransaction(
      idempotencyKey: key, draft: draft, createdAt: createdAt, tags: tags)
  }

  public func createNativeTransfer(
    sourceAccountID: String, destinationAccountID: String,
    sourceAmountLiteral: String, destinationAmountLiteral: String?, rateLiteral: String?,
    rateScale: Int = 10, feeAmountLiteral: String?, feeAccountID: String?,
    feeCategoryID: String? = nil, day: SourceLocalDate? = nil, createdAt: UTCInstant,
    submissionID: String? = nil
  ) throws -> (transfer: LedgerTransactionRevision, fee: LedgerTransactionRevision?) {
    guard application != nil, let snapshot,
      sourceAccountID != destinationAccountID,
      let source = snapshot.accounts.first(where: { $0.id == sourceAccountID }),
      let destination = snapshot.accounts.first(where: { $0.id == destinationAccountID }),
      source.lifecycle == .active, destination.lifecycle == .active
    else { throw LedgerApplication.Error.invalidCommand }
    let sourceAmount = try CurrencyAmount(
      unitCode: source.currencyUnit, amount: ExactDecimal(sourceAmountLiteral))
    let destinationAmount: CurrencyAmount
    let conversion: LedgerConversion?
    if source.currencyUnit == destination.currencyUnit {
      let literal = destinationAmountLiteral?.trimmingCharacters(in: .whitespacesAndNewlines)
      destinationAmount = try CurrencyAmount(
        unitCode: destination.currencyUnit,
        amount: ExactDecimal(literal?.isEmpty == false ? literal! : sourceAmountLiteral))
      guard destinationAmount == sourceAmount else { throw LedgerApplication.Error.invalidCommand }
      conversion = nil
    } else {
      guard let destinationLiteral = destinationAmountLiteral,
        !destinationLiteral.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw LedgerApplication.Error.invalidCommand }
      destinationAmount = try CurrencyAmount(
        unitCode: destination.currencyUnit, amount: ExactDecimal(destinationLiteral))
      // The two amounts are the truth (what left, what arrived); the rate is derived from them
      // unless a caller supplies one explicitly.
      let trimmedRate = rateLiteral?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let rate =
        trimmedRate.isEmpty
        ? try LedgerConversion.impliedRate(
          sourceAmount: sourceAmount, convertedAmount: destinationAmount, scale: rateScale)
        : try ExactDecimal(trimmedRate)
      conversion = try LedgerConversion(
        sourceAmount: sourceAmount, convertedAmount: destinationAmount,
        rate: rate, rateScale: rateScale, rounding: .halfEven)
    }
    let fee: CurrencyAmount?
    if let feeLiteral = feeAmountLiteral,
      !feeLiteral.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      guard let feeAccountID,
        let feeAccount = snapshot.accounts.first(where: { $0.id == feeAccountID }),
        feeAccount.lifecycle == .active,
        // The fee is spending, so it needs a category to count in.
        snapshot.categories.contains(where: {
          $0.id == feeCategoryID && $0.kind.accepts(.expense) && $0.lifecycle == .active
        })
      else { throw LedgerApplication.Error.invalidCommand }
      fee = try CurrencyAmount(
        unitCode: feeAccount.currencyUnit, amount: ExactDecimal(feeLiteral))
    } else {
      guard feeAccountID == nil || feeAccountID?.isEmpty == true else {
        throw LedgerApplication.Error.invalidCommand
      }
      fee = nil
    }
    let keyMaterial =
      submissionID.map { "mac-native-transfer-submission:\($0)" }
      ?? "mac-native-transfer:\(createdAt.epochMilliseconds):\(sourceAccountID):\(destinationAccountID):\(sourceAmountLiteral):\(destinationAmountLiteral ?? ""):\(rateLiteral ?? ""):\(feeAmountLiteral ?? ""):\(feeAccountID ?? ""):\(feeCategoryID ?? "")"
    let key = SHA256.hash(data: Data(keyMaterial.utf8)).map { String(format: "%02x", $0) }
      .joined()
    return try createTransfer(
      idempotencyKey: key, sourceAccountID: sourceAccountID,
      destinationAccountID: destinationAccountID, sourceAmount: sourceAmount,
      destinationAmount: destinationAmount, conversion: conversion, fee: fee,
      feeAccountID: fee == nil ? nil : feeAccountID,
      feeCategoryID: fee == nil ? nil : feeCategoryID,
      occurredAt: try Self.nativeTemporal(on: day, orFor: createdAt),
      origin: try LedgerOrigin.macNative(), createdAt: createdAt)
  }

  /// "1 USD = 83.25 INR" for the transfer form, from the two typed amounts; nil until both parse.
  nonisolated package static func conversionPreview(
    sourceLiteral: String, sourceUnit: String, destinationLiteral: String, destinationUnit: String
  ) -> String? {
    guard
      let source = EntryAmount.value(sourceLiteral),
      let destination = EntryAmount.value(destinationLiteral),
      let perUnit = try? destination.divided(by: source, scale: 6, rounding: .halfEven)
    else { return nil }
    return "1 \(sourceUnit) = \(perUnit.rawLiteral) \(destinationUnit)"
  }

  package static func localDate(for instant: UTCInstant, in timeZone: TimeZone) throws
    -> SourceLocalDate
  {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let date = Date(timeIntervalSince1970: TimeInterval(instant.epochMilliseconds) / 1_000)
    let components = calendar.dateComponents(
      [.year, .month, .day], from: date)
    guard let year = components.year, let month = components.month, let day = components.day else {
      throw LedgerApplication.Error.invalidCommand
    }
    return try SourceLocalDate(year: year, month: month, day: day)
  }

  package static func nativeTemporal(for instant: UTCInstant) throws -> SourceTemporal {
    try nativeTemporal(on: localDate(for: instant, in: .current))
  }

  /// `day` in this Mac's time zone.
  package static func nativeTemporal(on day: SourceLocalDate) throws -> SourceTemporal {
    // Day precision: a zone whose clocks change at midnight (Havana, Beirut, Santiago,
    // Asunción) has no or two midnights on that day; `startOf` picks the first instant either way.
    try SourceTemporal(
      startOf: day, in: SourceTimeZone(ianaIdentifier: TimeZone.current.identifier))
  }

  private static func nativeTemporal(on day: SourceLocalDate?, orFor instant: UTCInstant) throws
    -> SourceTemporal
  {
    try day.map { try nativeTemporal(on: $0) } ?? nativeTemporal(for: instant)
  }

  /// Shown before any plaintext copy of the ledger leaves the app (LA-004).
  nonisolated package static let plaintextExportWarning = (
    title: "This copy is not encrypted",
    message:
      "Anyone who can open the file can read every account, amount, and note in it. Store it somewhere only you can reach, such as an encrypted disk."
  )

  /// Writes an exact 1:1 backup and returns the SHA-256 hex digest of its bytes.
  @discardableResult
  public func backupCanonicalLedger(to destination: URL) throws -> String {
    guard let source = ledgerURL ?? canonicalURL else {
      throw LedgerApplication.Error.invalidCommand
    }
    guard source.standardizedFileURL != destination.standardizedFileURL else {
      throw LedgerApplication.Error.invalidCommand
    }
    do {
      guard let store = readableStore else {
        throw LedgerApplication.Error.invalidCommand
      }
      let digest = try store.backupCanonicalDatabase(to: destination)
      lastFailure = nil
      return digest
    } catch LedgerStore.Error.backupPublicationCompleted {
      throw LedgerStore.Error.backupPublicationCompleted
    } catch let error as LedgerStore.Error where error.isStorageFailure {
      throw error
    } catch {
      throw LedgerApplication.Error.invalidCommand
    }
  }

  /// Returns true when the package carries imported Money Manager history.
  @discardableResult
  public func exportPortablePackage(to destination: URL) throws -> Bool {
    guard destination.isFileURL, !FileManager.default.fileExists(atPath: destination.path) else {
      throw LedgerApplication.Error.invalidCommand
    }
    guard let store = readableStore else { throw LedgerApplication.Error.invalidCommand }
    return try Self.writePackage(of: store, to: destination)
  }

  nonisolated private static func writePackage(of store: LedgerStore, to destination: URL) throws
    -> Bool
  {
    let exported = try LedgerApplication(store: store).exportPackage()
    let data = try LedgerPortablePackageFile.encode(
      manifest: exported.manifest, payload: exported.payload)
    do {
      try LedgerPortablePackageFile.publish(data, to: destination)
    } catch {
      throw LedgerApplication.Error.invalidCommand
    }
    let object = try? JSONSerialization.jsonObject(with: exported.payload) as? [String: Any]
    return object?["importGraph"].map { !($0 is NSNull) } ?? false
  }

  /// The Backup screen's portable-package row. An export that can't be made here (too large, or
  /// otherwise not representable) is a known limit with a 1:1 backup as the answer, so it
  /// is never shown as a failed integrity check.
  private func backupExportRow() -> SurfaceRow {
    if isWritingInBackground {
      return exportRow?.row
        ?? SurfaceRow(id: "manifest-limit", title: "Portable package", detail: "Checking…")
    }
    func limit(_ detail: String) -> SurfaceRow {
      SurfaceRow(id: "manifest-limit", title: "Portable package", detail: detail)
    }
    if let exportRow, exportRow.snapshotGeneration == snapshotGeneration { return exportRow.row }
    let row: SurfaceRow
    do {
      _ = try exportPackage()
      row = SurfaceRow(id: "manifest", title: "Portable package", detail: "Ready to export")
    } catch LedgerApplication.Error.packageTooLarge {
      row = limit("Too large · use Save 1:1 backup")
    } catch {
      row = limit("Not available · use Save 1:1 backup")
    }
    exportRow = (snapshotGeneration, row)
    return row
  }

  package static func packageExportFailureMessage(for error: any Swift.Error) -> String {
    switch error as? LedgerApplication.Error {
    case .packageTooLarge:
      return
        "This ledger is too large for a portable package: its imported Money Manager history or its receipts take up too much. Use Save 1:1 backup instead; it keeps everything. Nothing was exported."
    default:
      return "Portable package export failed."
    }
  }

  package static func packageExportSuccessMessage(includesImportHistory: Bool) -> String {
    guard includesImportHistory else { return "Portable package exported." }
    return
      "Portable package exported with its imported Money Manager history. Another Mac needs this version of Ledger Atlas and this ledger's receipt key to import it: choose Save recovery key… once and take that file along. Keep the original Money Manager backup (.mmbak) and an XLSX export as fallbacks."
  }

  // MARK: XLSX exchange (LA-040)

  /// Largest workbook the import reads, matching the archive reader's total limit.
  nonisolated static let maximumXLSXImportBytes = 256 << 20

  /// Writes the open ledger as an XLSX workbook, deleted records included and marked.
  /// The save panel has already asked before replacing an existing file.
  public func exportXLSX(to destination: URL) throws {
    guard destination.isFileURL,
      let snapshot = try application?.snapshot() ?? readableStore?.readSnapshot()
    else { throw LedgerApplication.Error.invalidCommand }
    let data = try LedgerXLSXExchange.xlsxData(LedgerXLSXExchange.Content(snapshot: snapshot))
    try SavedFile.write(data, to: destination, replacing: true)
    lastFailure = nil
  }

  /// Reads and checks a workbook, then works out what importing it would add. Nothing is
  /// written. Throws `LedgerXLSXExchange.Error.invalid` with the problems a person can fix.
  public func planXLSXImport(from source: URL) throws -> LedgerXLSXImportPlan {
    // Planning only reads, so it works on a ledger that is open but not yet being edited.
    guard source.isFileURL, let store = readableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    let data = try Self.readRegularFile(source, maximumBytes: Self.maximumXLSXImportBytes)
    return try (application ?? LedgerApplication(store: store))
      .planXLSXImport(LedgerXLSXExchange.content(fromXLSX: data))
  }

  /// Reads a picked file without following a symlink, refusing anything that is not a regular
  /// file. The size limit applies to the bytes actually read, so a file that grows after it
  /// was chosen is still refused.
  nonisolated package static func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else { throw LedgerApplication.Error.invalidCommand }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = Darwin.stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      throw LedgerApplication.Error.invalidCommand
    }
    let data: Data
    do { data = try handle.read(upToCount: maximumBytes + 1) ?? Data() } catch {
      throw LedgerApplication.Error.invalidCommand
    }
    guard data.count <= maximumBytes else { throw LedgerApplication.Error.invalidCommand }
    return data
  }

  /// Adds everything in the plan in one step, or nothing.
  public func applyXLSXImport(_ plan: LedgerXLSXImportPlan, createdAt: UTCInstant) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    let before = transactionIDs
    do {
      try application.applyXLSXImport(plan, createdAt: createdAt)
    } catch {
      snapshot = try? readSnapshot(application)
      throw error
    }
    try refreshSendingAddedToReview(application, since: before)
    lastFailure = nil
  }

  /// Counts only, for the confirmation before an import.
  nonisolated public static func xlsxImportPreview(_ plan: LedgerXLSXImportPlan) -> String {
    if !plan.canApply {
      let shown = plan.conflicts.prefix(5).map { "• \($0.message)" }
      let more = plan.conflicts.count > shown.count
        ? ["…and \(plan.conflicts.count - shown.count) more."] : []
      return (["Nothing was imported. This workbook differs from the open ledger:"] + shown + more)
        .joined(separator: "\n")
    }
    if plan.isEmpty {
      return "Everything in this workbook is already in the open ledger. Nothing to add."
    }
    func count(_ value: Int, _ one: String, _ many: String? = nil) -> String? {
      value == 0 ? nil : "\(value) \(value == 1 ? one : many ?? one + "s")"
    }
    let parts = [
      count(plan.transactions.count, "transaction"), count(plan.accounts.count, "account"),
      count(plan.accountGroups.count, "account group"),
      count(plan.categories.count, "category", "categories"), count(plan.tags.count, "tag"),
    ].compactMap { $0 }
    var lines = ["Importing adds " + parts.joined(separator: ", ") + "."]
    let unchanged = plan.summary.values.reduce(0) { $0 + $1.unchanged }
    if unchanged > 0 { lines.append("\(unchanged) already in this ledger and skipped.") }
    if plan.skippedDeletedTransactions > 0 {
      let skipped = plan.skippedDeletedTransactions
      lines.append(
        skipped == 1
          ? "1 deleted transaction is not imported."
          : "\(skipped) deleted transactions are not imported.")
    }
    lines.append("Existing records are never changed.")
    return lines.joined(separator: " ")
  }

  public func restoreCanonicalBackup(from source: URL, to destination: URL) throws {
    try Self.copyBackup(from: source, to: destination)
    openLedger(destination)
  }

  nonisolated private static func copyBackup(from source: URL, to destination: URL) throws {
    guard source.standardizedFileURL != destination.standardizedFileURL,
      !FileManager.default.fileExists(atPath: destination.path)
    else { throw LedgerApplication.Error.invalidCommand }
    try LedgerStore.openReadOnly(at: source).backupCanonicalDatabase(to: destination)
  }

  public func restorePortablePackage(from source: URL, to destination: URL) throws {
    adopt(try Self.buildLedger(fromPackageAt: source, at: destination), at: destination)
  }

  nonisolated private static func buildLedger(fromPackageAt source: URL, at destination: URL)
    throws -> BuiltLedger
  {
    guard source.isFileURL, destination.isFileURL,
      source.standardizedFileURL != destination.standardizedFileURL,
      !FileManager.default.fileExists(atPath: destination.path)
    else { throw LedgerApplication.Error.invalidCommand }
    let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw LedgerApplication.Error.invalidCommand
    }
    let data: Data
    do { data = try Data(contentsOf: source, options: .mappedIfSafe) }
    catch { throw LedgerApplication.Error.invalidCommand }
    let package: (manifest: LedgerExportManifest, payload: Data)
    do { package = try LedgerPortablePackageFile.decode(data) }
    catch { throw LedgerApplication.Error.invalidCommand }
    return try buildLedger(from: package, at: destination)
  }

  /// Switches to a ledger `buildLedger` made.
  private func adopt(_ built: BuiltLedger, at url: URL) {
    adoptValidatedLedger(built.store, snapshot: built.snapshot, at: url)
  }

  /// Builds a new ledger at `destination` from a package. If any step fails, the half-made file
  /// is removed; the open ledger isn't touched.
  nonisolated private static func buildLedger(
    from package: (manifest: LedgerExportManifest, payload: Data), at destination: URL
  ) throws -> BuiltLedger {
    guard destination.isFileURL, !FileManager.default.fileExists(atPath: destination.path) else {
      throw LedgerApplication.Error.invalidCommand
    }
    let created = try LedgerStoreLifecycle.create(at: destination)
    do {
      let application = LedgerApplication(store: created.store)
      try application.importPackage(manifest: package.manifest, payload: package.payload)
      return BuiltLedger(store: created.store, snapshot: try created.store.readSnapshot())
    } catch {
      _ = LedgerStoreLifecycle.discardCreated(created, at: destination)
      switch error as? LedgerApplication.Error {
      case .packageReceiptKeyMissing, .packageSchemaMismatch, .packageTampered:
        throw error
      default:
        throw LedgerApplication.Error.invalidCommand
      }
    }
  }

  /// What to tell the person when a portable package could not be restored. Each imported
  /// history failure points at the SQLite backup, which restores without these checks.
  package static func packageRestoreFailureMessage(for error: any Swift.Error) -> String {
    switch error as? LedgerApplication.Error {
    case .packageReceiptKeyMissing:
      return
        "This package holds imported Money Manager history signed with a key this Mac doesn't have. Import it again and choose the recovery key saved on the Mac that made it (Backup > Save recovery key…). Nothing was changed."
    case .packageSchemaMismatch:
      return
        "This package's imported history was written by a different version of Ledger Atlas. Update Ledger Atlas on both Macs, or restore the SQLite backup instead. Nothing was changed."
    case .packageTampered:
      return
        "This package's imported history doesn't match the ledger it was exported from, so it may be damaged or edited. Restore the SQLite backup instead. Nothing was changed."
    default:
      return failureMessage(
        for: error, otherwise: "The portable package could not be imported without changing the source.")
    }
  }

  /// Reads a backup the person picked as a package: either an exact SQLite backup or a
  /// portable package file. The picked file is never changed; a backup from an earlier version
  /// is read from an upgraded copy, which is deleted again.
  nonisolated public static func incomingPackage(from source: URL) throws
    -> (manifest: LedgerExportManifest, payload: Data)
  {
    if let store = try? LedgerStore.openReadOnly(at: source) {
      return try LedgerApplication(store: store).exportPackage()
    }
    if let size = LedgerStoreLifecycle.sizeIfUpgradeNeeded(at: source) {
      return try packageOfOlderBackup(at: source, size: size)
    }
    let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw LedgerApplication.Error.invalidCommand
    }
    do {
      return try LedgerPortablePackageFile.decode(
        try Data(contentsOf: source, options: .mappedIfSafe))
    } catch {
      throw LedgerApplication.Error.invalidCommand
    }
  }

  nonisolated private static func packageOfOlderBackup(at source: URL, size: UInt64) throws
    -> (manifest: LedgerExportManifest, payload: Data)
  {
    // A merge refuses imported history. Say so before minutes of upgrading.
    guard !LedgerStoreLifecycle.holdsImportedHistory(at: source) else {
      throw LedgerMergeError.importedHistory
    }
    let folder = try LedgerLocations.makePrivateBackupFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    guard LedgerStoreLifecycle.missingSpace(toCopyAndUpgrade: size, in: folder) == nil else {
      throw LedgerStoreLifecycle.Error.insufficientSpace
    }
    let copy = try LedgerLocations.importCopy(of: source, into: folder)
    return try LedgerApplication(store: LedgerStoreLifecycle.open(at: copy).store).exportPackage()
  }

  /// What merging `incoming` into the open ledger would add. Nothing is written.
  public func previewMerge(
    _ incoming: (manifest: LedgerExportManifest, payload: Data)
  ) throws -> LedgerMergeSummary {
    guard !isWritingInBackground else { throw LedgerApplication.Error.invalidCommand }
    return try LedgerApplication.mergedPackage(current: try exportPackage(), incoming: incoming)
      .summary
  }

  /// Merges `incoming` into a copy of the open ledger at `destination` and switches to it.
  /// The previous ledger file is left unchanged, so it can be reopened to undo the merge.
  @discardableResult
  public func mergeIntoNewLedger(
    _ incoming: (manifest: LedgerExportManifest, payload: Data), at destination: URL
  ) throws -> LedgerMergeSummary {
    guard !isWritingInBackground else { throw LedgerApplication.Error.invalidCommand }
    let merged = try LedgerApplication.mergedPackage(
      current: try exportPackage(), incoming: incoming)
    let before = transactionIDs
    adopt(
      try Self.buildLedger(from: (merged.manifest, merged.payload), at: destination),
      at: destination)
    // Entries keep their IDs through a merge, so what is new came from the backup.
    sendAddedEntriesToReview(since: before)
    return merged.summary
  }

  /// Starts a replacement ledger at `destination` and switches to it. Contents-only keeps the
  /// accounts, categories, tags and templates; complete keeps nothing. The previous ledger file
  /// is left unchanged, so it can be reopened to undo the reset.
  public func resetLedger(_ scope: LedgerResetScope, at destination: URL) throws {
    guard let snapshot else { throw LedgerApplication.Error.invalidCommand }
    adopt(
      try Self.buildLedger(
        from: try LedgerApplication.resetPackage(from: snapshot, scope: scope), at: destination),
      at: destination)
  }

  /// The words shown before a merge, from counts only.
  package static func mergePreviewMessage(_ summary: LedgerMergeSummary) -> String {
    if summary.isEmpty { return "The open ledger already has everything in this backup." }
    func count(_ value: Int, _ noun: String) -> String? {
      value == 0 ? nil : "\(value) \(noun)\(value == 1 ? "" : "s")"
    }
    let parts = [
      count(summary.addedAccounts, "account"), count(summary.addedCategories, "category"),
      count(summary.addedTransactions, "new transaction"),
      count(summary.addedRevisions - summary.addedTransactions, "edit"),
      count(summary.addedOther, "other record"),
    ].compactMap { $0 }
    return "Merging adds \(parts.joined(separator: ", ")). Where both ledgers changed the same account, category or other record, the open ledger's version is kept."
  }

  package static func mergeFailureMessage(for error: any Swift.Error) -> String {
    if case LedgerMergeError.conflictingHistory(let revisions) = error {
      return
        "The backup and the open ledger edited \(revisions) of the same transactions in different ways, so nothing was merged. Restore the backup as a separate ledger instead."
    }
    if case LedgerApplication.Error.packageTooLarge = error {
      return
        "One of these ledgers is too large to merge. Restore the backup as a separate ledger instead. Nothing was changed."
    }
    if case LedgerMergeError.importedHistory = error {
      return
        "One of these ledgers holds imported Money Manager history, which can be restored but not merged. Restore the backup as a separate ledger instead. Nothing was changed."
    }
    if let storage = error as? LedgerStore.Error, storage.isStorageFailure {
      return failureMessage(for: storage, otherwise: "Nothing was merged.")
    }
    // A backup from an earlier version is copied and upgraded before it is merged.
    if error is LedgerLocations.UnfinishedSave {
      return
        "The last save to this backup never finished, so nothing was merged. Open it in Ledger Atlas on the Mac where it was last used, which undoes that save, then copy it from there again."
    }
    let noRoom =
      "There isn't enough free space on this Mac to upgrade a copy of this backup for the merge. Free some space, then try again. Nothing was changed."
    if (error as? CocoaError)?.code == .fileWriteOutOfSpace { return noRoom }
    switch error as? LedgerStoreLifecycle.Error {
    case .insufficientSpace, .storageFull: return noRoom
    case .ioFailure:
      return failureMessage(
        for: LedgerStore.Error.ioFailure(code: 0), otherwise: "Nothing was merged.")
    case .publicationFailed:
      return
        "A copy of this backup could not be written for the merge. Check that there is enough free space on this Mac, then try again. Nothing was changed."
    case .some:
      return
        "This backup is from an earlier version of Ledger Atlas, and a copy of it couldn't be upgraded for the merge. It may be damaged. Nothing was changed."
    case nil: break
    }
    return
      "This backup can't be merged. Merging needs ledgers made in Ledger Atlas; imported ledgers can be restored as a separate ledger. Nothing was changed."
  }

  public func createTransaction(
    idempotencyKey: String, draft: LedgerTransactionDraft, createdAt: UTCInstant,
    tags: LedgerTagLinks = .empty
  ) throws -> LedgerTransactionRevision {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    let revision = try application.createTransaction(
      idempotencyKey: idempotencyKey, draft: draft, createdAt: createdAt, tags: tags)
    try showSaved(application)
    return revision
  }

  /// The change is in the ledger, but the ledger could not be read again to show it.
  struct SavedButNotShown: Error {}

  /// Shows the ledger as it is after a save. A save that went in must never be reported as
  /// "Nothing was changed" because the read after it failed.
  private func showSaved(_ application: LedgerApplication) throws {
    do { snapshot = try application.snapshot() } catch {
      guard let again = try? application.snapshot() else { throw SavedButNotShown() }
      snapshot = again
    }
  }

  /// Reads the open ledger again, for work that must not start from a stale screen.
  func reloadSnapshot() throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    // Reading is no command, so nothing it finds becomes something to undo.
    let read = try application.snapshot()
    let wasUndoing = isUndoing
    isUndoing = true
    defer { isUndoing = wasUndoing }
    snapshot = read
  }

  public func createAccount(_ account: LedgerAccount) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createAccount(account)
    try showSaved(application)
  }

  func createAccount(
    _ account: LedgerAccount, openingKey: String, opening: LedgerTransactionDraft,
    createdAt: UTCInstant
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createAccount(
      account, openingKey: openingKey, opening: opening, createdAt: createdAt)
    try showSaved(application)
  }

  public func createAccountGroup(_ group: LedgerAccountGroup) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createAccountGroup(group)
    try showSaved(application)
  }

  public func updateAccount(_ account: LedgerAccount) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateAccount(account)
    try showSaved(application)
  }

  public func updateAccountGroup(_ group: LedgerAccountGroup) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateAccountGroup(group)
    try showSaved(application)
  }

  public func tombstoneAccount(_ accountID: String) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.tombstoneAccount(accountID)
    try showSaved(application)
  }

  public func createCategory(_ category: LedgerCategory) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createCategory(category)
    try showSaved(application)
  }

  public func updateCategory(_ category: LedgerCategory) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateCategory(category)
    try showSaved(application)
  }

  public func tombstoneCategory(_ categoryID: String) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.tombstoneCategory(categoryID)
    try showSaved(application)
  }

  /// Files everything in one category under another and closes the first. Off the main thread,
  /// because it can be thousands of entries.
  func mergeCategory(_ plan: LedgerCategoryMergePlan, createdAt: UTCInstant) async throws {
    try await writeInBackground(
      .bulkEditing(count: plan.entryCount), "Merging categories",
      write: { try $0.mergeCategory(plan.sourceID, into: plan.targetID, createdAt: createdAt) },
      written: { _ in })
  }

  public func createTag(_ tag: LedgerTag) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createTag(tag)
    try showSaved(application)
    lastFailure = nil
  }

  public func updateTag(_ tag: LedgerTag) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateTag(tag)
    try showSaved(application)
    lastFailure = nil
  }

  public func saveTransactionTemplate(_ template: LedgerTransactionTemplate) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.saveTransactionTemplate(template)
    try showSaved(application)
    lastFailure = nil
  }

  public func saveMemo(_ memo: LedgerMemo) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.saveMemo(memo)
    try showSaved(application)
    lastFailure = nil
  }

  // MARK: Receipts

  /// The open ledger's receipts, newest first. Metadata only; bytes load on demand.
  public func receiptAttachments() throws -> [LedgerReceiptAttachment] {
    guard let store = readableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    return try store.receiptAttachments().sorted {
      ($0.createdAt.epochMilliseconds, $0.id) > ($1.createdAt.epochMilliseconds, $1.id)
    }
  }

  /// One receipt's bytes, checked against its stored digest.
  public func receiptBytes(_ receiptID: String) throws -> Data {
    guard let store = readableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    return try store.receiptBytes(receiptID)
  }

  /// Copies a picked file into the ledger. The same image added twice is one receipt, and it
  /// is never moved here from another transaction: that takes `linkReceipt`.
  @discardableResult
  public func addReceipt(
    from source: URL, linkedTo transactionID: String? = nil, createdAt: UTCInstant
  ) throws -> LedgerReceiptAttachment {
    guard application != nil, let store = mutableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    let data = ReceiptFiles.withoutLocation(try ReceiptFiles.read(source))
    let origin = try LedgerOrigin.macNative()
    if let transactionID {
      let id = LedgerReceiptAttachment.id(
        origin: origin, sha256: LedgerReceiptAttachment.digest(data))
      let stored = try store.receiptAttachments().first { $0.id == id && $0.lifecycle == .active }
      if let other = stored?.transactionID, other != transactionID {
        throw ReceiptAttachmentError.linkedToAnotherTransaction(other)
      }
    }
    exportRow = nil
    return try store.addReceipt(
      data, origin: origin, linkedTo: transactionID, createdAt: createdAt)
  }

  /// Links a receipt to a transaction, or unlinks it with nil.
  public func linkReceipt(_ receiptID: String, to transactionID: String?) throws {
    guard application != nil, let store = mutableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    try store.linkReceipt(receiptID, to: transactionID)
  }

  /// Removes a receipt and erases its bytes from the ledger.
  public func removeReceipt(_ receiptID: String) throws {
    guard application != nil, let store = mutableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    exportRow = nil
    try store.tombstoneReceipt(receiptID)
  }

  /// Receipts removed by an earlier version of the app, whose files are still in the ledger (#120).
  func removedReceiptsStillStored() throws -> (count: Int, byteCount: Int) {
    try readableStore?.removedReceiptsStillStored() ?? (0, 0)
  }

  func eraseRemovedReceipts() throws {
    guard application != nil, let store = mutableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    exportRow = nil
    try store.eraseRemovedReceipts()
  }

  /// The only path from a receipt to ledger data. The person reviews the amount, account and
  /// category (text recognition may have suggested the amount) and confirms. This records one
  /// expense and links the receipt to it. The submission ID keys the write, so confirming
  /// twice records one expense. Without a `day` it is dated today.
  public func createExpense(
    fromReceipt receiptID: String, amountLiteral: String, accountID: String,
    categoryID: String?, note: String? = nil, day: SourceLocalDate? = nil, createdAt: UTCInstant,
    submissionID: String
  ) throws -> LedgerTransactionRevision {
    guard application != nil, let store = mutableStore,
      try store.receiptAttachments().contains(where: {
        $0.id == receiptID && $0.lifecycle == .active
      })
    else { throw LedgerApplication.Error.invalidCommand }
    let revision = try createNativeTransaction(
      amountLiteral: AmountInput.literal(amountLiteral) ?? amountLiteral,
      kind: .expense, accountID: accountID, categoryID: categoryID, note: note, day: day,
      createdAt: createdAt, submissionID: "receipt:\(submissionID)")
    do {
      try store.linkReceipt(receiptID, to: revision.transactionID)
    } catch {
      throw ReceiptAttachmentError.expenseRecordedButNotLinked
    }
    lastFailure = nil
    return revision
  }

  /// Records one transaction from a template, dated today, carrying the template's tags.
  /// The submission ID keys the write, so pressing Use twice records one transaction.
  public func createTransaction(
    fromTemplate templateID: String, createdAt: UTCInstant, submissionID: String
  ) throws -> LedgerTransactionRevision {
    guard application != nil, let snapshot,
      let template = snapshot.transactionTemplates.first(where: { $0.id == templateID })
    else { throw LedgerApplication.Error.invalidCommand }
    let draft = try template.instantiate(
      occurredAt: Self.nativeTemporal(for: createdAt), origin: LedgerOrigin.macNative())
    let activeTagIDs = template.tags.tagIDs.filter { id in
      snapshot.tags.contains { $0.id == id && $0.lifecycle == .active }
    }
    let key = SHA256.hash(data: Data("mac-native-template:\(submissionID)".utf8))
      .map { String(format: "%02x", $0) }.joined()
    let revision = try createTransaction(
      idempotencyKey: key, draft: draft, createdAt: createdAt,
      tags: LedgerTagLinks(activeTagIDs))
    lastFailure = nil
    return revision
  }

  /// Replaces the tags on a transaction by recording a correction with an unchanged draft.
  /// Import receipt markers stay on the original revision, as for any correction.
  public func setTags(
    _ tags: LedgerTagLinks, onTransaction transactionID: String, createdAt: UTCInstant
  ) throws {
    guard let snapshot,
      let current = snapshot.transactions.first(where: { $0.id == transactionID })?
        .currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    guard snapshot.tags(forRevision: current.id) != tags else { return }
    let draft = try LedgerTransactionDraft(
      effects: current.draft.effects, categoryID: current.draft.categoryID,
      kind: current.draft.kind, occurredAt: current.draft.occurredAt, note: current.draft.note,
      roundingPolicy: current.draft.roundingPolicy,
      sourceLiterals: current.draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") },
      origin: current.draft.origin)
    try edit(
      ledgerURL: ledgerURL ?? canonicalURL ?? URL(fileURLWithPath: "/"),
      transactionID: transactionID, expectedRevisionID: current.id, draft: draft,
      createdAt: createdAt, tags: tags)
    lastFailure = nil
  }

  /// Saves a recorded income, expense or one-to-one transfer as a new Mac-native template,
  /// with the transaction's active tags. The transaction itself is not changed.
  public func saveTemplate(fromTransaction transactionID: String, name: String) throws {
    guard let snapshot,
      let current = snapshot.transactions.first(where: { $0.id == transactionID })?
        .currentRevision
    else { throw LedgerApplication.Error.invalidCommand }
    let active = Set(snapshot.tags.filter { $0.lifecycle == .active }.map(\.id))
    let tags = try LedgerTagLinks(
      snapshot.tags(forRevision: current.id).tagIDs.filter(active.contains))
    let origin = try LedgerOrigin.macNative()
    let key = SHA256.hash(data: Data("ledger-atlas/template/\(UUID().uuidString)".utf8))
      .map { String(format: "%02x", $0) }.joined()
    let template = try LedgerTransactionTemplate(
      capturing: current.draft, tags: tags,
      id: StableLedgerID.transactionTemplate(origin: origin, localKey: key), name: name,
      origin: origin)
    try saveTransactionTemplate(template)
  }

  /// Plain-language message for an annotation save that the store refused.
  package static func annotationFailureMessage(for error: Error, otherwise message: String)
    -> String
  {
    if case LedgerStore.Error.duplicateTagName = error {
      return "Another tag already has that name."
    }
    return failureMessage(for: error, otherwise: message)
  }

  public func createTransfer(
    idempotencyKey: String, sourceAccountID: String, destinationAccountID: String,
    sourceAmount: CurrencyAmount, destinationAmount: CurrencyAmount, conversion: LedgerConversion?,
    fee: CurrencyAmount?, feeAccountID: String?, feeCategoryID: String?,
    occurredAt: SourceTemporal, origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> (transfer: LedgerTransactionRevision, fee: LedgerTransactionRevision?) {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      let result = try application.createTransfer(
        idempotencyKey: idempotencyKey, sourceAccountID: sourceAccountID,
        destinationAccountID: destinationAccountID, sourceAmount: sourceAmount,
        destinationAmount: destinationAmount, conversion: conversion, fee: fee,
        feeAccountID: feeAccountID, feeCategoryID: feeCategoryID, occurredAt: occurredAt,
        origin: origin, createdAt: createdAt)
      try showSaved(application)
      return result
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  public func createSplit(
    idempotencyKey: String, accountID: String, parentAmount: CurrencyAmount,
    components: [(amount: CurrencyAmount, categoryID: String)], occurredAt: SourceTemporal,
    origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      let result = try application.createSplit(
        idempotencyKey: idempotencyKey, accountID: accountID, parentAmount: parentAmount,
        components: components, occurredAt: occurredAt, origin: origin, createdAt: createdAt)
      try showSaved(application)
      return result
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  public func createSplit(
    _ draft: LedgerSplitDraft, createdAt: UTCInstant
  ) throws -> LedgerSplitPurchase {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      let purchase = try application.createSplit(draft, createdAt: createdAt)
      try showSaved(application)
      return purchase
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  public func editSplit(
    _ draft: LedgerSplitDraft, createdAt: UTCInstant
  ) throws -> LedgerSplitPurchase {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      let purchase = try application.editSplit(draft, createdAt: createdAt)
      try showSaved(application)
      lastFailure = nil
      return purchase
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  /// Splits an entry over several categories; what it was paid with and when stay as they are.
  func splitEntry(
    _ entry: LedgerTransactionRevision, as split: LedgerSplitDraft, createdAt: UTCInstant
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      _ = try application.splitEntry(
        transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
        purchaseID: split.id, lines: split.lines, createdAt: createdAt)
      try showSaved(application)
      lastFailure = nil
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  public func closeSplit(purchaseID: String, createdAt: UTCInstant) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      try application.closeSplit(purchaseID: purchaseID, createdAt: createdAt)
      try showSaved(application)
      lastFailure = nil
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  public func createInstallmentPlan(
    _ plan: LedgerInstallmentPlan, occurredAt: SourceTemporal, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    let before = transactionIDs
    let result = try application.createInstallmentPlan(
      plan, occurredAt: occurredAt, createdAt: createdAt)
    try refreshSendingAddedToReview(application, since: before)
    return result
  }

  public func createRecurrence(_ rule: LedgerRecurrenceRule) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createRecurrence(rule)
    try showSaved(application)
  }

  public func createBudget(_ budget: LedgerBudget) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createBudget(budget)
    try showSaved(application)
  }

  public func updateBudget(_ budget: LedgerBudget) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateBudget(budget)
    try showSaved(application)
  }

  public func createGoal(_ goal: LedgerGoal) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.createGoal(goal)
    try showSaved(application)
  }

  public func updateGoals(_ goals: [LedgerGoal]) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateGoals(goals)
    try showSaved(application)
  }

  public func saveAccountStatement(_ statement: LedgerAccountStatement) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.saveAccountStatement(statement)
    try showSaved(application)
  }

  public func removeAccountStatement(accountID: String) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.removeAccountStatement(accountID: accountID)
    try showSaved(application)
  }

  /// Cancels a plan and closes its payments dated after `today` (#266).
  public func cancelInstallmentPlan(
    id: String, after today: SourceLocalDate, createdAt: UTCInstant
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.cancelInstallmentPlan(id: id, after: today, createdAt: createdAt)
    try showSaved(application)
  }

  /// Makes a cancelled plan active again, with the payments cancelling it closed.
  public func restoreInstallmentPlan(id: String, createdAt: UTCInstant) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.restoreInstallmentPlan(id: id, createdAt: createdAt)
    try showSaved(application)
  }

  public func updateRecurrence(_ rule: LedgerRecurrenceRule, scope: LedgerEditScope) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    try application.updateRecurrence(rule, scope: scope)
    try showSaved(application)
  }

  public func generateOccurrences(
    _ rule: LedgerRecurrenceRule, through end: SourceLocalDate, createdAt: UTCInstant
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    let before = transactionIDs
    // Batches that were written stay written when a later one fails, so they go to review too.
    defer {
      snapshot = (try? application.snapshot()) ?? snapshot
      sendAddedEntriesToReview(since: before)
    }
    guard !rule.paused, rule.lifecycle == .active else { return }
    // LA-028: a long catch-up (a daily rule started years ago) runs as several bounded batches.
    // Each batch is all-or-nothing and repeating one adds nothing, so a failure part-way can
    // simply be retried.
    let dates = try LedgerSchedule.dates(for: rule, through: end)
    let batch = LedgerApplication.maximumOccurrencesPerBatch
    var last = batch - 1
    while last < dates.count - 1 {
      _ = try application.generateOccurrences(rule, through: dates[last], createdAt: createdAt)
      last += batch
    }
    _ = try application.generateOccurrences(rule, through: end, createdAt: createdAt)
  }

  public func exportPackage() throws -> (manifest: LedgerExportManifest, payload: Data) {
    if let application { return try application.exportPackage() }
    guard let store = readableStore else { throw LedgerApplication.Error.invalidCommand }
    return try LedgerApplication(store: store).exportPackage()
  }

  public func restorePackage(
    manifest: LedgerExportManifest, payload: Data, into url: URL
  ) throws {
    // Restoring writes to the ledger, so it waits for a bulk change being written.
    guard !isWritingInBackground else { throw LedgerApplication.Error.invalidCommand }
    if let application, ledgerURL == url {
      try application.importPackage(manifest: manifest, payload: payload)
      try showSaved(application)
      balanceReceipt = Self.savedReceipt(
        at: url, store: readableStore, snapshot: snapshot)
      clearReviewQueue()
      phase = .imported
      return
    }
    let store = try LedgerStore.openForMutation(at: url)
    let application = LedgerApplication(store: store)
    try application.importPackage(manifest: manifest, payload: payload)
    mutableStore = store
    self.editingApplication = application
    try showSaved(application)
    balanceReceipt = Self.savedReceipt(at: url, store: store, snapshot: snapshot)
    canonicalURL = url
    ledgerURL = url
    // A restored ledger starts with nothing to review.
    clearReviewQueue()
    phase = .imported
  }

  public func edit(
    ledgerURL: URL, transactionID: String, expectedRevisionID: String,
    draft: LedgerTransactionDraft,
    createdAt: UTCInstant, tags: LedgerTagLinks? = nil
  ) throws {
    guard let application else { throw LedgerApplication.Error.invalidCommand }
    do {
      _ = try application.correctTransaction(
        transactionID: transactionID, expectedCurrentRevisionID: expectedRevisionID, draft: draft,
        createdAt: createdAt, tags: tags)
      try showSaved(application)
    } catch {
      snapshot = try? application.snapshot()
      throw error
    }
  }

  private static func preservedRows(
    _ records: [LedgerPreservedSourceRecord], tables: Set<String>, title: String
  ) -> [SurfaceRow] {
    var seen: Set<String> = []
    var rows: [SurfaceRow] = []
    for record in records where tables.contains(record.table) {
      let key = record.recordKey.isEmpty ? record.table : "\(record.table):\(record.recordKey)"
      guard seen.insert(key).inserted else { continue }
      rows.append(
        SurfaceRow(
          id: key, title: title,
          detail: record.reasonCode.isEmpty ? "unmapped source" : record.reasonCode))
    }
    return rows
  }

  private static func checksum(_ url: URL) throws -> String {
    let reader = try LedgerStore.openReadOnly(at: url)
    return try LedgerApplication(store: reader).checksum()
  }

  /// The rows a simple surface lists. With `hidesAmounts`, every amount in them is bullets
  /// (#173); counts and dates are left as they are.
  public func rows(for destination: AppDestination, hidesAmounts: Bool = false) -> [SurfaceRow] {
    guard let snapshot else { return [] }
    let money = LedgerDisplayFormatter(locale: Locale(identifier: "en_US_POSIX"), hidesAmounts: hidesAmounts)
    switch destination {
    case .overview:
      return [
        SurfaceRow(
          id: "overview", title: "Overview",
          detail:
            "\(ledgerCount(snapshot.accounts.count, "account", "accounts")) · \(ledgerCount(snapshot.transactions.count, "transaction", "transactions"))")
      ]
    case .accounts:
      let accounts = snapshot.accounts.map {
        SurfaceRow(
          id: $0.id, title: $0.name, detail: "\($0.currencyUnit) · \($0.lifecycle.rawValue)")
      }
      if !accounts.isEmpty { return accounts }
      return Self.preservedRows(
        snapshot.preservedSource, tables: ["ASSETS", "ZASSETS", "ZASSET"], title: "Preserved account")
    case .onboarding:
      return [
        SurfaceRow(
          id: "workspace", title: "Local workspace",
          detail:
            "\(ledgerCount(snapshot.accounts.count, "account", "accounts")) · \(ledgerCount(snapshot.transactions.count, "transaction", "transactions"))")
      ]
    case .ledger:
      return snapshot.transactions.map {
        let draft = $0.currentRevision.draft
        let amount = draft.movement.first.map { money.plain($0.amount) } ?? money.figure("0")
        return SurfaceRow(
          id: $0.id, title: draft.kindName,
          detail: "\(amount) · \($0.currentRevision.lifecycle.rawValue)")
      }
    case .toReview:
      return snapshot.transactions.filter { waitingReviewIDs.contains($0.id) }.map {
        let draft = $0.currentRevision.draft
        let amount = draft.movement.first.map { money.plain($0.amount) } ?? money.figure("0")
        return SurfaceRow(id: $0.id, title: draft.kindName, detail: amount)
      }
    case .receipts:
      return []
    case .localAccess, .about:
      return []
    case .categories:
      let categories = snapshot.categories.map {
        SurfaceRow(id: $0.id, title: $0.name, detail: $0.kind.rawValue)
      }
      let preserved = Self.preservedRows(
        snapshot.preservedSource, tables: ["ZCATEGORY", "CATEGORY"], title: "Preserved category")
      return categories + preserved
    case .tags:
      return snapshot.tags.map {
        SurfaceRow(id: $0.id, title: $0.name, detail: $0.lifecycle.rawValue)
      }
    case .transfers:
      let transfers = snapshot.transactions.filter { $0.currentRevision.draft.kind == .transfer }
        .map {
          SurfaceRow(id: $0.id, title: "Transfer", detail: $0.currentRevision.draft.kind.rawValue)
        }
      let preserved = Self.preservedRows(
        snapshot.preservedSource, tables: ["INOUTCOME", "ZINOUTCOME"],
        title: "Preserved source record")
      return transfers + preserved
    case .recurrence:
      return snapshot.recurrenceRules.map {
        SurfaceRow(
          id: $0.id, title: $0.frequency.rawValue,
          detail: $0.paused ? "paused" : $0.lifecycle.rawValue)
      }
    case .installments:
      return snapshot.installmentPlans.map {
        SurfaceRow(
          id: $0.id, title: money.plain($0.principal.amount),
          detail: "\($0.completedCount)/\($0.occurrenceCount) · \($0.lifecycle.rawValue)")
      }
    case .budgets:
      return snapshot.budgets.map {
        SurfaceRow(
          id: $0.id, title: $0.name, detail: money.plain($0.amount))
      }
    case .insights:
      let unit =
        snapshot.accounts.first?.currencyUnit
        ?? snapshot.transactions.first?.currentRevision.draft.effects.first?.amount.unitCode
        ?? "USD"
      let report = (try? LedgerApplication.report(from: snapshot, unitCode: unit))
      let activity = (report?.rows ?? []).map {
        SurfaceRow(
          id: $0.id, title: $0.label,
          detail: "\(money.figure("\($0.amountLiteral) \($0.unitCode)")) (\($0.count))")
      }
      let inventory = (report?.inventory ?? []).map {
        SurfaceRow(id: $0.id, title: $0.label, detail: "\($0.count)")
      }
      let importedCount = snapshot.transactions.filter {
        $0.currentRevision.draft.origin.label == LedgerOrigin.importedLabel
      }.count
      let nativeCount = snapshot.transactions.filter {
        $0.currentRevision.draft.origin.label == LedgerOrigin.macNativeLabel
      }.count
      let unresolved = review?.unresolvedSemanticCount ?? 0
      let certificationBlocked = review?.losslessCertificationBlocked ?? false
      var analysis = [
        SurfaceRow(id: "origin-imported", title: "Imported", detail: "\(importedCount)"),
        SurfaceRow(id: "origin-mac-native", title: "Mac-native", detail: "\(nativeCount)"),
        SurfaceRow(
          id: "accounts-count", title: "Accounts", detail: "\(snapshot.accounts.count)"),
        SurfaceRow(
          id: "categories-count", title: "Categories", detail: "\(snapshot.categories.count)"),
        SurfaceRow(
          id: "transactions-count", title: "Transactions",
          detail: "\(snapshot.transactions.count)"),
        SurfaceRow(
          id: "unresolved-types", title: "Rows Ledger Atlas doesn't know",
          detail: certificationBlocked
            ? "\(unresolved) (kept in the import record, not shown as entries)" : "\(unresolved)"),
      ]
      if let income = report?.rows.first(where: { $0.id == "income" }),
        let expense = report?.rows.first(where: { $0.id == "expense" }),
        let net = try? ExactDecimal(income.amountLiteral).subtracting(
          ExactDecimal(expense.amountLiteral))
      {
        analysis.append(
          SurfaceRow(
            id: "net-activity", title: "Net (income − expense)",
            detail: money.plain(net, unitCode: unit)))
      }
      return activity + inventory + analysis
    case .search:
      return LedgerApplication.search(searchQuery, in: snapshot).map {
        SurfaceRow(
          id: $0.id, title: $0.currentRevision.draft.kindName,
          detail: $0.currentRevision.draft.note ?? $0.currentRevision.lifecycle.rawValue)
      }
    case .backupRestore:
      return [
        SurfaceRow(
          id: "schema", title: "Contents",
          detail:
            "\(ledgerCount(snapshot.accounts.count, "account", "accounts")) · \(ledgerCount(snapshot.transactions.count, "transaction", "transactions"))"),
        backupExportRow(),
      ]
    case .importReview:
      return summary.rows.map { SurfaceRow(id: $0.label, title: $0.label, detail: $0.value) }
    case .settings:
      return [
        SurfaceRow(
          id: "motion", title: "Reduced motion", detail: reduceMotion ? "on" : "off"),
        SurfaceRow(id: "privacy", title: "Privacy redaction", detail: "enabled"),
      ]
    }
  }
}

// MARK: Work on files off the main thread (#189, #224)

extension LedgerJourney {
  /// Runs `body` off the main thread, with `title` showing, edits refused and Quit waiting. Nil
  /// when the ledger was closed, replaced or locked meanwhile: the caller stops without a word,
  /// and a file the work finished stays.
  package func workOnFile<Value: Sendable>(
    _ title: String, _ body: @escaping @Sendable () throws -> Value
  ) async throws -> Value? {
    guard backgroundWork == nil else { throw LedgerApplication.Error.invalidCommand }
    backgroundWork = .workingOnFile(title)
    defer { backgroundWork = nil }
    let started = generation
    let token = LedgerQuitGuard.shared.begin(title)
    defer { token.end() }
    let hold = beforeBackgroundWrite
    let result = await Task.detached(priority: .userInitiated) {
      hold()
      return Result { try body() }
    }.value
    guard generation == started else { return nil }
    return try result.get()
  }

  /// `backupCanonicalLedger` off the main thread.
  package func backUpInBackground(to destination: URL) async throws -> String? {
    guard let store = readableStore, let source = ledgerURL ?? canonicalURL,
      source.standardizedFileURL != destination.standardizedFileURL
    else { throw LedgerApplication.Error.invalidCommand }
    let open = OpenStore(store: store)
    // An older failure would hide the message that this backup was saved.
    lastFailure = nil
    return try await workOnFile("Saving the backup…") {
      try open.store.backupCanonicalDatabase(to: destination)
    }
  }

  /// What a picked backup holds, for the question before it is restored.
  package struct BackupContents: Equatable, Sendable {
    package let accounts: Int
    package let transactions: Int
    package let categories: Int
  }

  /// Opens and checks a backup without changing it.
  package func checkBackupInBackground(_ source: URL) async throws -> BackupContents? {
    try await workOnFile("Checking the backup…") {
      let snapshot = try LedgerStore.openReadOnly(at: source).readSnapshot()
      return BackupContents(
        accounts: snapshot.accounts.count, transactions: snapshot.transactions.count,
        categories: snapshot.categories.count)
    }
  }

  /// Copies a backup to a new ledger at `destination`. The caller opens it. False when the
  /// ledger was closed or locked meanwhile.
  package func restoreBackupInBackground(from source: URL, to destination: URL) async throws
    -> Bool
  {
    let finished: Void? = try await workOnFile("Restoring the backup…") {
      try Self.copyBackup(from: source, to: destination)
    }
    return finished != nil
  }

  /// `exportPortablePackage` off the main thread.
  package func exportPackageInBackground(to destination: URL) async throws -> Bool? {
    guard let store = readableStore, destination.isFileURL,
      !FileManager.default.fileExists(atPath: destination.path)
    else { throw LedgerApplication.Error.invalidCommand }
    let open = OpenStore(store: store)
    return try await workOnFile("Exporting the package…") {
      try Self.writePackage(of: open.store, to: destination)
    }
  }

  /// `restorePortablePackage` off the main thread. False when the ledger was closed meanwhile.
  package func restorePackageInBackground(from source: URL, to destination: URL) async throws
    -> Bool
  {
    let built = try await workOnFile("Importing the package…") {
      try Self.buildLedger(fromPackageAt: source, at: destination)
    }
    guard let built else { return false }
    adopt(built, at: destination)
    return true
  }

  /// Checks a recovery key file against the package at `source` and stores it (#225). Nil when
  /// the ledger was closed meanwhile.
  package func installRecoveryKeyInBackground(_ key: Data, forPackageAt source: URL) async throws
    -> Result<Void, any Error>?
  {
    try await workOnFile("Checking the recovery key…") {
      Result {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        try LedgerReceiptTrust.installRecoveryKey(
          key, forPackage: LedgerPortablePackageFile.decode(data).payload)
      }
    }
  }

  /// Reads the backup at `source` and works out what merging it would add.
  package func previewMergeInBackground(from source: URL) async throws -> MergePreview? {
    guard let store = readableStore else { throw LedgerApplication.Error.invalidCommand }
    let open = OpenStore(store: store)
    return try await workOnFile("Comparing the ledgers…") {
      let incoming = try Self.incomingPackage(from: source)
      let merged = try LedgerApplication.mergedPackage(
        current: try LedgerApplication(store: open.store).exportPackage(), incoming: incoming)
      return MergePreview(
        manifest: incoming.manifest, payload: incoming.payload, summary: merged.summary)
    }
  }

  package struct MergePreview: Sendable {
    let manifest: LedgerExportManifest
    let payload: Data
    package let summary: LedgerMergeSummary
  }

  /// `mergeIntoNewLedger` off the main thread. False when the ledger was closed meanwhile.
  package func mergeInBackground(_ preview: MergePreview, at destination: URL) async throws
    -> Bool
  {
    guard let store = readableStore else { throw LedgerApplication.Error.invalidCommand }
    let open = OpenStore(store: store)
    let before = transactionIDs
    let built = try await workOnFile("Merging the backup…") {
      let merged = try LedgerApplication.mergedPackage(
        current: try LedgerApplication(store: open.store).exportPackage(),
        incoming: (preview.manifest, preview.payload))
      return try Self.buildLedger(from: (merged.manifest, merged.payload), at: destination)
    }
    guard let built else { return false }
    adopt(built, at: destination)
    sendAddedEntriesToReview(since: before)
    return true
  }

  /// `resetLedger` off the main thread. False when the ledger was closed meanwhile.
  package func resetInBackground(_ scope: LedgerResetScope, at destination: URL) async throws
    -> Bool
  {
    guard let snapshot else { throw LedgerApplication.Error.invalidCommand }
    let built = try await workOnFile("Making the new ledger…") {
      try Self.buildLedger(
        from: try LedgerApplication.resetPackage(from: snapshot, scope: scope), at: destination)
    }
    guard let built else { return false }
    adopt(built, at: destination)
    return true
  }

  /// `exportXLSX` off the main thread. False when the ledger was closed meanwhile.
  package func exportXLSXInBackground(to destination: URL) async throws -> Bool {
    guard destination.isFileURL, let store = readableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    let open = OpenStore(store: store)
    let finished: Void? = try await workOnFile("Exporting the workbook…") {
      let content = LedgerXLSXExchange.Content(snapshot: try open.store.readSnapshot())
      try SavedFile.write(LedgerXLSXExchange.xlsxData(content), to: destination, replacing: true)
    }
    return finished != nil
  }

  /// `planXLSXImport` off the main thread.
  package func planXLSXImportInBackground(from source: URL) async throws
    -> LedgerXLSXImportPlan?
  {
    guard source.isFileURL, let store = readableStore else {
      throw LedgerApplication.Error.invalidCommand
    }
    let open = OpenStore(store: store)
    return try await workOnFile("Reading the workbook…") {
      let data = try Self.readRegularFile(source, maximumBytes: Self.maximumXLSXImportBytes)
      return try LedgerApplication(store: open.store)
        .planXLSXImport(LedgerXLSXExchange.content(fromXLSX: data))
    }
  }

  /// Reads a statement downloaded from a bank (#174). Nil when the ledger was closed meanwhile.
  package func readBankFileInBackground(from source: URL) async throws -> LedgerBankFile? {
    guard source.isFileURL else { throw LedgerBankFile.Error.unreadable }
    return try await workOnFile("Reading the bank file…") {
      try LedgerBankFile(
        data: Self.readRegularFile(source, maximumBytes: LedgerBankFile.maximumBytes))
    }
  }

  /// `applyXLSXImport` off the main thread.
  package func applyXLSXImportInBackground(
    _ plan: LedgerXLSXImportPlan, createdAt: UTCInstant, named title: String = "Importing the workbook…"
  ) async throws {
    let before = transactionIDs
    try await writeInBackground(
      .workingOnFile(title), "Importing a file",
      write: { try $0.applyXLSXImport(plan, createdAt: createdAt) },
      written: { self.sendAddedEntriesToReview(since: before) })
  }
}

/// The open ledger's store, handed to work off the main thread (#189). Sound for the same reason
/// as `BackgroundWriter`: `readableStore` and `application` are nil until that work ends.
private struct OpenStore: @unchecked Sendable {
  let store: LedgerStore
}

/// A ledger made off the main thread. Sound for the same reason as `OpenedImport`: the task that
/// made it is done with it when it hands it over.
private struct BuiltLedger: @unchecked Sendable {
  let store: LedgerStore
  let snapshot: LedgerStore.LedgerReadSnapshot
}

/// The ledger handed to a bulk write off the main thread (#246). Invariant that makes the
/// unchecked conformance sound: while the write runs, `LedgerJourney.application` is nil, so
/// the main actor doesn't touch this connection until the detached task has returned.
private struct BackgroundWriter: @unchecked Sendable {
  let application: LedgerApplication
  let read: @Sendable (LedgerApplication) throws -> LedgerStore.LedgerReadSnapshot

  struct Outcome<Value: Sendable>: Sendable {
    let value: Result<Value, any Error>
    /// The ledger read after the write, or nil when two reads failed.
    let snapshot: LedgerStore.LedgerReadSnapshot?
  }

  func run<Value: Sendable>(_ write: (LedgerApplication) throws -> Value) -> Outcome<Value> {
    let value = Result { try write(application) }
    let snapshot = (try? read(application)) ?? (try? read(application))
    return Outcome(value: value, snapshot: snapshot)
  }
}

/// A store and its first snapshot, handed from the background import to the main actor.
/// Invariant that makes the unchecked conformance sound: the detached task creates the store,
/// reads the snapshot and returns; nothing on that task touches the store afterwards, so only
/// the main actor uses it from then on.
private struct OpenedImport: @unchecked Sendable {
  let store: LedgerStore
  let snapshot: LedgerStore.LedgerReadSnapshot
  let balanceReceipt: ImportBalanceReceipt?
  let url: URL
}

/// What the entry form's Save did (#169).
package enum NativeEntrySaveResult: Equatable, Sendable {
  case saved
  /// Written by an earlier Save of the same entry, with what was typed then; the words say so.
  case savedEarlier(String)
  /// Nothing new was written; the words say why.
  case notSaved(String)
}
