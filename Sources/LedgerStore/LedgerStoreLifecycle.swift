import CSQLite
import CryptoKit
import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// The only path-based boundary for creating, opening, and upgrading canonical ledgers.
public enum LedgerStoreLifecycle {
  /// Room an upgrade leaves free on the disk beyond the files it writes.
  static let migrationSpaceMargin: UInt64 = 64 * 1024 * 1024

  public enum Inspection: Equatable, Sendable { case current, upgradeRequired }
  public enum Disposition: Equatable, Sendable { case created, opened, upgraded }
  public enum PublicationPhase: Equatable, Sendable {
    case recoveryPublished, currentPublished, reconciledCurrent
  }

  public struct Result {
    public let store: LedgerStore
    public let disposition: Disposition
    public let recoveryImageURL: URL?
    package let createdIdentity: FileIdentity?
    /// True when a save cut off by a crash or a kill was rolled back while opening, so the
    /// ledger is at its last complete save.
    public var rolledBackInterruptedSave = false
  }

  package struct FileIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64

    init(_ value: stat) {
      device = UInt64(value.st_dev)
      inode = UInt64(value.st_ino)
    }

    func matches(_ value: stat) -> Bool {
      device == UInt64(value.st_dev) && inode == UInt64(value.st_ino)
    }
  }

  public enum Error: Swift.Error, Equatable, Sendable {
    case unsafePath
    case pathChanged
    case companionPresent
    case invalidStore
    case unsupportedStore
    case destinationExists
    case recoveryImageExists
    case busy
    case publicationFailed
    case publicationCompleted(phase: PublicationPhase, recoveryImageExists: Bool)
    case interrupted
    /// The ledger holds imported history and its receipt key isn't on this Mac. Nothing is
    /// damaged; installing the key (or the Keys folder) lets it open (#182).
    case receiptKeyMissing
    /// The receipt key on this Mac isn't the one that signed the ledger's import record, and
    /// nothing else is wrong. The recovery key saved for the ledger tells which it is (#226).
    case receiptKeyMismatch
    /// The disk hasn't room for the files an upgrade writes. Nothing was changed (#180).
    case insufficientSpace
    /// The ledger was made by an earlier version, and the caller didn't allow an upgrade. Nothing
    /// was upgraded.
    case upgradeNotAllowed
    /// The disk filled up while the ledger was being opened.
    case storageFull
    /// Reading or writing the disk failed. The code is SQLite's extended result code.
    case ioFailure(code: Int32)
  }

  package enum TestPhase: Equatable, Sendable {
    case afterLeaseAcquired
    case afterSourceInspected
    case beforeCreatePublication
    case beforeCreateRename
    case afterCreateRenameBeforeDirectorySync
    case afterTemporaryCreated
    case afterTemporaryWriteBeforeRecord
    case afterTemporaryValidated
    case afterSourceAuthenticated
    case afterRecoveryCreated
    case afterRecoveryValidated
    case afterRecoveryRenameBeforeDirectorySync
    case afterRecoveryPublished
    case beforeRecoveryDescriptorDup
    case afterReplacementCreated
    case afterReplacementMigrated
    case afterReplacementValidated
    case beforeUpgradeStatePublication
    case afterUpgradeStatePublished
    case beforeReplacementReproduced
    case afterSwapBeforeJournalRetarget
    case afterSwapBeforeValidation
    case afterPublication
    case afterPublishedStoreOpened
    case beforeDisplacedTruncate
    case afterDisplacedSourceDigestBeforeTruncate
    case beforeReconciliationMutation
    case beforeUnpublishedReplacementTruncate

    package static let creationPhases: [Self] = [
      .afterTemporaryCreated, .afterTemporaryWriteBeforeRecord, .afterTemporaryValidated,
      .beforeCreateRename, .afterPublication,
    ]
    package static let upgradePhases: [Self] = [
      .afterSourceAuthenticated, .afterRecoveryCreated, .afterRecoveryValidated,
      .afterRecoveryPublished, .beforeRecoveryDescriptorDup, .afterReplacementCreated,
      .afterReplacementMigrated,
      .afterReplacementValidated, .beforeUpgradeStatePublication, .afterUpgradeStatePublished,
      .beforeReplacementReproduced,
      .afterPublication,
      .afterSwapBeforeValidation, .afterPublishedStoreOpened, .beforeDisplacedTruncate,
    ]
  }

  package typealias TestHook = (TestPhase) throws -> Void

  public static func inspect(at url: URL) throws -> Inspection {
    let source = try openPinned(at: url)
    defer { Darwin.close(source.descriptor) }
    let result = try inspect(source, trustKey: try LedgerReceiptTrust.key(for: url, create: false))
    try requirePath(url, matches: source.identity)
    switch result {
    case .current:
      try requireInspectableCompanions(at: url, databaseDescriptor: source.descriptor)
    case .upgradeRequired: try requireSourceCompanionsStillSafe(source, at: url)
    }
    try requirePath(url, matches: source.identity)
    return result
  }

  /// The size in bytes of a ledger that `open` would upgrade, or nil when it wouldn't or the file
  /// can't be read. Only the file's own version is looked at, so this is quick for a ledger of
  /// any size. The files beside it are not judged: `open` repairs a leftover journal and then
  /// upgrades, so that ledger counts too. It is for telling the person beforehand; `open` makes
  /// every check, and `allowingUpgrade` holds it to the answer.
  public static func sizeIfUpgradeNeeded(at url: URL) -> UInt64? {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return nil }
    defer { Darwin.close(descriptor) }
    guard let value = try? identity(of: descriptor), safeFile(value),
      let database = try? openReadOnlyDatabase(descriptor)
    else { return nil }
    defer { sqlite3_close(database) }
    guard let release = legacyRelease(of: database),
      CanonicalLedgerSchema.lifecycleUpgradePath(from: release) != nil
    else { return nil }
    return UInt64(max(value.st_size, 0))
  }

  /// Whether a ledger from an earlier version holds an import. Nothing else is judged.
  package static func holdsImportedHistory(at url: URL) -> Bool {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { return false }
    defer { Darwin.close(descriptor) }
    guard let database = try? openReadOnlyDatabase(descriptor) else { return false }
    defer { sqlite3_close(database) }
    return scalarInt(database, "SELECT EXISTS(SELECT 1 FROM import_receipt)") == 1
  }

  /// The free space an upgrade of a ledger this size asks for at most: the recovery copy, the
  /// finished replacement, and the scratch copy that is packed and compared with it before the
  /// swap. Packing writes the scratch copy out twice.
  public static func upgradeSpace(ledgerBytes: UInt64) -> UInt64 {
    ledgerBytes.multipliedReportingOverflow(
      by: migrationCopiesOnLedgerVolume(recoveryExists: false, scratchSharesVolume: true)
    ).partialValue &+ migrationSpaceMargin
  }

  /// How much more free space the volume of `directory` needs before a ledger this size can be
  /// copied there and the copy upgraded. Nil when there is enough, or macOS doesn't say.
  package static func missingSpace(
    toCopyAndUpgrade ledgerBytes: UInt64, in directory: URL
  ) -> UInt64? {
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    defer { Darwin.close(descriptor) }
    var volume = statfs()
    guard fstatfs(descriptor, &volume) == 0 else { return nil }
    return missingSpace(
      toCopyAndUpgrade: ledgerBytes,
      availableBytes: UInt64(volume.f_bavail) &* UInt64(volume.f_bsize))
  }

  package static func missingSpace(
    toCopyAndUpgrade ledgerBytes: UInt64, availableBytes: UInt64
  ) -> UInt64? {
    let needed = copyAndUpgradeSpace(ledgerBytes: ledgerBytes)
    return needed > availableBytes ? needed - availableBytes : nil
  }

  /// `upgradeSpace` and the copy that is upgraded.
  package static func copyAndUpgradeSpace(ledgerBytes: UInt64) -> UInt64 {
    let (needed, overflow) = upgradeSpace(ledgerBytes: ledgerBytes)
      .addingReportingOverflow(ledgerBytes)
    return overflow ? .max : needed
  }

  public static func create(at url: URL) throws -> Result {
    try create(at: url, testing: nil)
  }

  package static func create(at url: URL, testing hook: TestHook?) throws -> Result {
    do { return try createImpl(at: url, hook: hook) } catch let error as Error { throw error } catch
    { throw Error.interrupted }
  }

  /// With `allowingUpgrade` false, a ledger that needs one is refused with `upgradeNotAllowed`,
  /// so nobody's ledger is upgraded without being asked, whatever `sizeIfUpgradeNeeded` saw.
  public static func open(at url: URL, allowingUpgrade: Bool = true) throws -> Result {
    try open(at: url, testing: nil, allowingUpgrade: allowingUpgrade)
  }

  /// `verifiedFiles` lets a test use its own stamps instead of the process-wide ones.
  package static func open(
    at url: URL, testing hook: TestHook?, allowingUpgrade: Bool = true,
    verifiedFiles: CanonicalLedgerHealth.VerifiedImportGraphs = CanonicalLedgerHealth.verifiedFiles
  ) throws -> Result {
    do {
      return try openImpl(
        at: url, hook: hook, allowingUpgrade: allowingUpgrade, verifiedFiles: verifiedFiles)
    } catch let error as Error { throw error } catch { throw Error.interrupted }
  }

  /// Where an upgrade keeps the untouched pre-upgrade ledger.  The `.v10-recovery` suffix is
  /// kept from the first upgrade path so recovery images from earlier builds are still found;
  /// the file holds whichever older release was upgraded.
  public static func recoveryImageURL(for url: URL) -> URL {
    URL(fileURLWithPath: url.path + ".v10-recovery")
  }

  static func upgradeStateURL(for url: URL) -> URL {
    URL(fileURLWithPath: url.path + ".upgrade-state")
  }

  private static func createImpl(at url: URL, hook: TestHook?) throws -> Result {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let lease = try LifecycleLease(destination)
    defer { lease.release() }
    try invoke(hook, .afterLeaseAcquired)
    guard !entryExists(destination.leaf, in: destination.parentDescriptor) else {
      throw Error.destinationExists
    }
    let image = try currentImage()
    try lease.requireBound(destination)
    let temporary = try TemporaryFile(
      parentDescriptor: destination.parentDescriptor, prefix: destination.temporaryPrefix("create"))
    var published = false
    defer { temporary.closeAndNeutralizeUnlessPublished(published) }

    try invoke(hook, .afterTemporaryCreated)
    try lease.requireBound(destination)
    try write(image, to: temporary) {
      try invoke(hook, .afterTemporaryWriteBeforeRecord)
    }
    try validate(temporary.descriptor, as: .current)
    try invoke(hook, .afterTemporaryValidated)
    try requireNotCancelled()
    try requireTemporaryFileStillSafe(temporary)
    try requireNoCompanions(at: url)
    try requireTemporaryFileBinding(temporary)
    try requireNoCompanions(at: url)
    // Lease binding is intentionally last: all preceding checks are bounded to identity/path
    // metadata after the full temp-content authentication above.
    try lease.requireBound(destination)
    try invoke(hook, .beforeCreatePublication)
    let publishedIdentity = try publishTemporaryCopy(temporary, to: destination, hook: hook)
    do {
      try temporary.unlinkAfterPublication()
    } catch {
      throw Error.publicationCompleted(phase: .currentPublished, recoveryImageExists: false)
    }
    published = true
    do { try invoke(hook, .afterCreateRenameBeforeDirectorySync) } catch {
      throw Error.publicationCompleted(phase: .currentPublished, recoveryImageExists: false)
    }
    guard fsync(destination.parentDescriptor) == 0 else {
      throw Error.publicationCompleted(phase: .currentPublished, recoveryImageExists: false)
    }
    do { try invoke(hook, .afterPublication) } catch {
      throw Error.publicationCompleted(phase: .currentPublished, recoveryImageExists: false)
    }
    let store: LedgerStore
    do {
      try lease.requireBound(destination)
      try requirePath(url, matches: publishedIdentity)
      try requireNoCompanions(at: url)
      try lease.requireBound(destination)
      store = try openPublished(at: url, expected: publishedIdentity)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished, recoveryImageExists: false)
    }
    return Result(
      store: store, disposition: .created, recoveryImageURL: nil,
      createdIdentity: FileIdentity(publishedIdentity))
  }

  /// Publish from the already-authenticated descriptor. A pathname can be replaced after the
  /// final check on macOS, so rename-by-path would publish an attacker-supplied inode. O_EXCL plus
  /// descriptor-bound copying makes the published bytes come only from the pinned temporary.
  /// The copy is written under a hidden name and renamed, never replacing a file, once it is
  /// complete, so a crash part way leaves nothing under the ledger's own name (#196). The
  /// renamed file must be the one still open here; anything else is reported, not used.
  private static func publishTemporaryCopy(
    _ temporary: TemporaryFile, to target: Destination, hook: TestHook?
  ) throws -> stat {
    let parentDescriptor = target.parentDescriptor
    try requireTemporaryFileStillSafe(temporary)
    let hiddenLeaf = target.temporaryPrefix("publish") + UUID().uuidString + ".tmp"
    let destination = Darwin.openat(
      parentDescriptor, hiddenLeaf,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard destination >= 0 else { throw Error.publicationFailed }
    var destinationIdentity = stat()
    guard fstat(destination, &destinationIdentity) == 0,
      safeFile(destinationIdentity)
    else {
      Darwin.close(destination)
      _ = unlinkat(parentDescriptor, hiddenLeaf, 0)
      _ = fsync(parentDescriptor)
      throw Error.publicationFailed
    }
    do {
      let sourceIdentity = try identity(of: temporary.descriptor)
      guard sourceIdentity.st_size >= 0 else { throw Error.pathChanged }
      var offset: off_t = 0
      var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
      while offset < sourceIdentity.st_size {
        let amount = min(buffer.count, Int(sourceIdentity.st_size - offset))
        let readCount = pread(temporary.descriptor, &buffer, amount, offset)
        guard readCount == amount else { throw Error.pathChanged }
        var written = 0
        while written < amount {
          let count = buffer.withUnsafeBytes {
            Darwin.write(destination, $0.baseAddress!.advanced(by: written), amount - written)
          }
          guard count > 0 else { throw writeFailure(errno, "write a new ledger") }
          written += count
        }
        offset += off_t(amount)
      }
      guard fsync(destination) == 0 else { throw writeFailure(errno, "sync a new ledger") }
      try requireTemporaryFileStillSafe(temporary)
      destinationIdentity = try identity(of: destination)
      guard safeFile(destinationIdentity), destinationIdentity.st_size == sourceIdentity.st_size,
        try digest(destination) == temporary.lastAuthoredState.digest
      else { throw Error.pathChanged }
      try invoke(hook, .beforeCreateRename)
      try requireFileBinding(
        destination, expectedIdentity: destinationIdentity, leaf: hiddenLeaf,
        parentDescriptor: parentDescriptor)
      guard
        Darwin.renameatx_np(
          parentDescriptor, hiddenLeaf, parentDescriptor, target.leaf, UInt32(RENAME_EXCL)) == 0
      else { throw errno == EEXIST ? Error.destinationExists : Error.publicationFailed }
      // Renaming moves the change time, so the published identity is read again, and it must
      // be the file written above.
      destinationIdentity = try identity(of: destination)
      try requireFileBinding(
        destination, expectedIdentity: destinationIdentity, leaf: target.leaf,
        parentDescriptor: parentDescriptor)
      guard fsync(parentDescriptor) == 0 else { throw Error.pathChanged }
      Darwin.close(destination)
      return destinationIdentity
    } catch {
      for leaf in [hiddenLeaf, target.leaf] {
        var atPath = stat()
        if fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
          sameInode(atPath, destinationIdentity)
        {
          _ = unlinkat(parentDescriptor, leaf, 0)
          _ = fsync(parentDescriptor)
        }
      }
      Darwin.close(destination)
      throw error
    }
  }

  private static func openImpl(
    at url: URL, hook: TestHook?, allowingUpgrade: Bool,
    verifiedFiles: CanonicalLedgerHealth.VerifiedImportGraphs
  ) throws -> Result {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let lease = try LifecycleLease(destination)
    defer { lease.release() }
    try invoke(hook, .afterLeaseAcquired)
    try lease.requireBound(destination)
    let stateLeaf = upgradeStateURL(for: url).lastPathComponent
    let stateExists = entryExists(stateLeaf, in: destination.parentDescriptor)
    let allowsUpgradeTransitionCompanions =
      stateExists
      ? !(try inactiveUpgradeState(stateLeaf, parentDescriptor: destination.parentDescriptor))
      : false
    // A crash mid-save or a restore from backup leaves the journal in a shape the checks below
    // refuse. Repair the cases that are provably safe first (#178, #181). An upgrade in flight
    // keeps its own companion rules, so it is left alone. A finished upgrade leaves an empty
    // state file behind, which is not in flight.
    let repair: LedgerStore.CompanionRepair
    if allowsUpgradeTransitionCompanions {
      repair = .none
    } else {
      do { repair = try LedgerStore.repairCompanions(at: url) } catch {
        throw Error.companionPresent
      }
      try lease.requireBound(destination)
    }
    let firstRead = try openPinned(
      at: url, allowingUpgradeTransitionCompanions: allowsUpgradeTransitionCompanions)
    defer { Darwin.close(firstRead.descriptor) }
    let trustKey = try LedgerReceiptTrust.key(for: url, create: false)
    // A current-schema file is fully checked once, by `openPublished` on the pinned connection
    // the store keeps. Checking it here as well doubled the time to open a large ledger.
    let inspection = try inspect(firstRead, trustKey: trustKey, checkingCurrent: false)
    try invoke(hook, .afterSourceInspected)
    let secondRead = try readAgainIfOnlyTouched(
      firstRead, at: url, allowingUpgradeTransitionCompanions: allowsUpgradeTransitionCompanions)
    defer { if let secondRead { Darwin.close(secondRead.descriptor) } }
    let source = secondRead ?? firstRead
    switch inspection {
    case .current:
      // Finishing an interrupted upgrade checks the receipts, so a missing key is said as such
      // and not as a damaged ledger.
      if allowsUpgradeTransitionCompanions {
        try requireReceiptKey(trustKey, for: source.descriptor)
      }
      let recovered = try reconcilePublishedUpgrade(source, at: url, lease: lease, hook: hook)
      try lease.requireBound(destination)
      try requirePath(url, matches: source.identity)
      try requireInspectableCompanions(at: url, databaseDescriptor: source.descriptor)
      try lease.requireBound(destination)
      let store: LedgerStore
      do {
        store = try openPublished(
          at: url, expected: source.identity, contentDigest: source.identityBoundDigest,
          verifiedFiles: verifiedFiles)
      } catch {
        if recovered != nil {
          let recoveryLeaf = recovered!.url.lastPathComponent
          throw Error.publicationCompleted(
            phase: .reconciledCurrent,
            recoveryImageExists: hasValidRecoveryImage(
              leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
              expectedDigest: recovered!.digest, expectedIdentity: recovered!.identity))
        }
        throw error
      }
      try lease.requireBound(destination)
      try requireInspectableCompanions(at: url, databaseDescriptor: source.descriptor)
      try requirePath(url, matches: source.identity)
      return Result(
        store: store, disposition: .opened, recoveryImageURL: recovered?.url,
        createdIdentity: nil, rolledBackInterruptedSave: repair == .rolledBackInterruptedSave)
    case .upgradeRequired:
      guard allowingUpgrade else { throw Error.upgradeNotAllowed }
      try invoke(hook, .afterSourceAuthenticated)
      try requirePath(url, matches: source.identity)
      try requireLegacyMigrationSupported(source.descriptor)
      try requireReceiptKey(trustKey, for: source.descriptor)
      // Before the journal is checked: right after the swap it still names the older ledger, which
      // finishing that upgrade puts right.
      if allowsUpgradeTransitionCompanions, try isPublishedReplacement(source, at: url) {
        // An earlier version of the app put this ledger in place and was stopped before it had
        // tidied up. Do that first, then open it again: only this upgrade is left then.
        _ = try reconcilePublishedUpgrade(
          source, at: url, lease: lease, hook: hook, madeByThisVersion: false)
        lease.release()
        return try openImpl(
          at: url, hook: hook, allowingUpgrade: allowingUpgrade, verifiedFiles: verifiedFiles)
      }
      try requireSourceCompanionsStillSafe(source, at: url)
      try clearUnpublishedUpgradeState(source, at: url, lease: lease, hook: hook)
      let recoveryLeaf = recoveryImageURL(for: url).lastPathComponent
      let hadRecovery = entryExists(recoveryLeaf, in: destination.parentDescriptor)
      var upgraded: Result
      do {
        upgraded = try upgrade(source, at: url, lease: lease, hook: hook)
      } catch let error as Error where error == .insufficientSpace || error == .publicationFailed {
        // A record that couldn't be finished would keep the recovery copy until the next try.
        try? clearUnpublishedUpgradeState(source, at: url, lease: lease, hook: nil)
        if !hadRecovery {
          removeUnneededRecovery(of: source, at: url, lease: lease, destination: destination)
        }
        throw error
      }
      upgraded.rolledBackInterruptedSave = repair == .rolledBackInterruptedSave
      return upgraded
    }
  }

  /// Takes back the recovery copy of an upgrade that ran out of room or couldn't write, so that nothing was changed
  /// and the space is free again. Only while the ledger is still the untouched one that the copy
  /// was made of, byte for byte, and no upgrade under way needs it. Otherwise the copy stays.
  private static func removeUnneededRecovery(
    of source: PinnedFile, at url: URL, lease: LifecycleLease, destination: Destination
  ) {
    let parent = destination.parentDescriptor
    let recoveryURL = recoveryImageURL(for: url)
    let stateLeaf = upgradeStateURL(for: url).lastPathComponent
    do {
      if entryExists(stateLeaf, in: parent) {
        guard try inactiveUpgradeState(stateLeaf, parentDescriptor: parent) else { return }
      }
      let recovery = try openValidatedRecovery(
        source: source, url: recoveryURL, leaf: recoveryURL.lastPathComponent,
        parentDescriptor: parent)
      defer { Darwin.close(recovery.descriptor) }
      try requireFileStillSafe(
        source.descriptor, expectedIdentity: source.identity,
        expectedDigest: source.contentDigest, leaf: destination.leaf, parentDescriptor: parent)
      try requireFileBinding(
        recovery.descriptor, expectedIdentity: recovery.identity,
        leaf: recoveryURL.lastPathComponent, parentDescriptor: parent)
      try lease.requireBound(destination)
      if unlinkat(parent, recoveryURL.lastPathComponent, 0) == 0 { _ = fsync(parent) }
    } catch {
      // The copy is one more way back, so it stays when any of this isn't certain.
    }
  }

  /// Removes only a just-created destination whose inode is still the one published by `create`.
  /// A path replacement or unsafe file is left untouched.
  package static func discardCreated(_ result: Result, at url: URL) -> Bool {
    guard result.disposition == .created, let expected = result.createdIdentity,
      let destination = try? Destination(url)
    else { return false }
    defer { Darwin.close(destination.parentDescriptor) }
    guard let lease = try? LifecycleLease(destination) else { return false }
    defer { lease.release() }
    guard (try? lease.requireBound(destination)) != nil else { return false }
    var current = stat()
    guard
      fstatat(destination.parentDescriptor, destination.leaf, &current, AT_SYMLINK_NOFOLLOW) == 0,
      safeFile(current), expected.matches(current),
      (try? lease.requireBound(destination)) != nil,
      unlinkat(destination.parentDescriptor, destination.leaf, 0) == 0,
      fsync(destination.parentDescriptor) == 0
    else { return false }
    return true
  }
}
