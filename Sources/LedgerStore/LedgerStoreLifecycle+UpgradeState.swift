import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// The note an upgrade leaves beside the ledger, so one that was stopped halfway can be finished or
/// undone.
extension LedgerStoreLifecycle {
  struct UpgradeState: Codable {
    let replacementLeaf: String
    let currentDigest: String
    let recoveryDigest: String
    let replacementDevice: UInt64
    let replacementInode: UInt64
    let displacedDevice: UInt64
    let displacedInode: UInt64
  }

  struct ReconciledRecovery {
    let url: URL
    let identity: stat
    let digest: String
  }

  static func publishUpgradeState(
    current: TemporaryFile, recovery: PinnedFile, source: PinnedFile, destination: Destination,
    at url: URL, lease: LifecycleLease, hook: TestHook?
  ) throws -> PinnedFile {
    let stateURL = upgradeStateURL(for: url)
    let stateLeaf = stateURL.lastPathComponent
    let sourceIdentity = try identity(of: source.descriptor)
    let replacementIdentity = try identity(of: current.descriptor)
    let state = UpgradeState(
      replacementLeaf: current.leaf, currentDigest: try digest(current.descriptor),
      recoveryDigest: try digest(recovery.descriptor),
      replacementDevice: UInt64(replacementIdentity.st_dev),
      replacementInode: UInt64(replacementIdentity.st_ino),
      displacedDevice: UInt64(sourceIdentity.st_dev),
      displacedInode: UInt64(sourceIdentity.st_ino))
    let replacingInactiveState = entryExists(stateLeaf, in: destination.parentDescriptor)
    var inactiveState: PinnedFile?
    if replacingInactiveState {
      let existing = try openPinnedLeaf(
        stateLeaf, parentDescriptor: destination.parentDescriptor, url: stateURL)
      inactiveState = existing
      guard (try identity(of: existing.descriptor)).st_size == 0,
        existing.contentDigest == digest(Data())
      else {
        Darwin.close(existing.descriptor)
        throw Error.pathChanged
      }
    }
    defer { if let inactiveState { Darwin.close(inactiveState.descriptor) } }
    let temporary = try TemporaryFile(
      parentDescriptor: destination.parentDescriptor,
      prefix: destination.temporaryPrefix("migration-state"))
    var published = false
    defer { temporary.closeAndNeutralizeUnlessPublished(published) }
    let encodedState = try encodeUpgradeState(state)
    try write(encodedState, to: temporary)
    try invoke(hook, .beforeUpgradeStatePublication)
    try requireNotCancelled()
    try lease.requireBound(destination)
    try requirePath(url, matches: source.identity)
    try requireSourceCompanionsStillSafe(source, at: url)
    try requireTemporaryFileStillSafe(temporary)
    guard try read(temporary.descriptor) == encodedState else { throw Error.pathChanged }
    if let inactiveState {
      try requirePinnedFileStillSafe(
        inactiveState, leaf: stateLeaf, parentDescriptor: destination.parentDescriptor)
      guard (try identity(of: inactiveState.descriptor)).st_size == 0 else {
        throw Error.pathChanged
      }
    }
    // The state bytes and source/recovery identities were read above; rebind all of them and
    // the lease after those checks, immediately before replacing the inactive state pathname.
    try requireNotCancelled()
    try requirePath(url, matches: source.identity)
    try requireSourceCompanionsStillSafe(source, at: url)
    try requireTemporaryFileStillSafe(current)
    try requireRecoveryStillSafe(
      recovery, source: source, leaf: recovery.url.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    try requireTemporaryFileStillSafe(temporary)
    guard try read(temporary.descriptor) == encodedState else { throw Error.pathChanged }
    if let inactiveState {
      try requirePinnedFileStillSafe(
        inactiveState, leaf: stateLeaf, parentDescriptor: destination.parentDescriptor)
      guard (try identity(of: inactiveState.descriptor)).st_size == 0 else {
        throw Error.pathChanged
      }
    }
    try requireFileBinding(
      source.descriptor, expectedIdentity: source.identity, leaf: destination.leaf,
      parentDescriptor: destination.parentDescriptor)
    try requireTemporaryFileBinding(current)
    try requirePinnedFileBinding(
      recovery, leaf: recovery.url.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    try requireTemporaryFileBinding(temporary)
    if let inactiveState {
      try requirePinnedFileBinding(
        inactiveState, leaf: stateLeaf, parentDescriptor: destination.parentDescriptor)
    }
    // Lease binding is last; the rename below performs no further content traversal.
    try lease.requireBound(destination)
    guard
      Darwin.renameatx_np(
        destination.parentDescriptor, temporary.leaf, destination.parentDescriptor,
        stateLeaf, UInt32(replacingInactiveState ? RENAME_SWAP : RENAME_EXCL)) == 0,
      fsync(destination.parentDescriptor) == 0
    else { throw Error.publicationFailed }
    published = true
    let descriptor = dup(temporary.descriptor)
    guard descriptor >= 0 else { throw Error.publicationFailed }
    do {
      let value = try identity(of: descriptor)
      return PinnedFile(
        descriptor: descriptor, identity: value, url: stateURL,
        contentDigest: try digest(descriptor))
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }

  private static func encodeUpgradeState(_ state: UpgradeState) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(state)
  }

  /// Whether the active upgrade record says that this file is the finished ledger it put in place.
  static func isPublishedReplacement(_ file: PinnedFile, at url: URL) throws -> Bool {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let stateURL = upgradeStateURL(for: url)
    let (state, record) = try openUpgradeState(
      at: stateURL, leaf: stateURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor, namespace: destination.namespace)
    Darwin.close(state.descriptor)
    return UInt64(file.identity.st_dev) == record.replacementDevice
      && UInt64(file.identity.st_ino) == record.replacementInode
  }

  /// `madeByThisVersion` is false for a ledger an earlier version upgraded to its own format.
  /// That can't be made again here to compare, so the digest in the record vouches for it.
  static func reconcilePublishedUpgrade(
    _ current: PinnedFile, at url: URL, lease: LifecycleLease, hook: TestHook?,
    madeByThisVersion: Bool = true
  ) throws -> ReconciledRecovery? {
    let stateURL = upgradeStateURL(for: url)
    let stateLeaf = stateURL.lastPathComponent
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    guard entryExists(stateLeaf, in: destination.parentDescriptor) else {
      try lease.requireBound(destination)
      guard !(try hasNonemptyUpgradeArtifacts(in: destination)) else { throw Error.pathChanged }
      try lease.requireBound(destination)
      return nil
    }
    if try inactiveUpgradeState(stateLeaf, parentDescriptor: destination.parentDescriptor) {
      try lease.requireBound(destination)
      guard !(try hasNonemptyUpgradeArtifacts(in: destination)) else { throw Error.pathChanged }
      try lease.requireBound(destination)
      return nil
    }
    // An active state owns the recorded upgrade temporary; any separate migration-state temp
    // is unbound and must fail closed rather than being mistaken for state recovery.
    guard !(try hasNonemptyLifecycleTemporaries(in: destination, kinds: ["migration-state"]))
    else { throw Error.pathChanged }
    let (state, record) = try openUpgradeState(
      at: stateURL, leaf: stateLeaf, parentDescriptor: destination.parentDescriptor,
      namespace: destination.namespace, writable: true)
    defer { Darwin.close(state.descriptor) }
    try requireStateBound(state, destination: destination)
    let currentIdentity = try identity(of: current.descriptor)
    guard UInt64(currentIdentity.st_dev) == record.replacementDevice,
      UInt64(currentIdentity.st_ino) == record.replacementInode
    else { throw Error.pathChanged }
    guard try digest(current.descriptor) == record.currentDigest else { throw Error.pathChanged }
    let recoveryURL = recoveryImageURL(for: url)
    let recovery = try openValidatedLegacyRecovery(
      at: recoveryURL, leaf: recoveryURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(recovery.descriptor) }
    guard try digest(recovery.descriptor) == record.recoveryDigest else { throw Error.pathChanged }
    let displaced = try openDisplaced(
      record, destination: destination, recovery: recovery)
    defer { Darwin.close(displaced.descriptor) }
    try requirePinnedFileStillSafe(current, parentDescriptor: destination.parentDescriptor)
    if madeByThisVersion {
      let expected = try migratedImage(from: recovery.descriptor, at: url)
      guard try expected.digest() == current.contentDigest else {
        throw Error.pathChanged
      }
    }
    try reconcilePublishedUpgradeCompanions(
      current: current, displaced: displaced, at: url, destination: destination, lease: lease)
    try requirePublishedRecoveryStillSafe(
      recovery, expectedDigest: record.recoveryDigest,
      leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor)
    try requireNotCancelled()
    try invoke(hook, .beforeReconciliationMutation)
    try requireNotCancelled()
    try lease.requireBound(destination)
    try requireStateBound(state, destination: destination)
    do {
      try requirePublishedRecoveryStillSafe(
        recovery, expectedDigest: record.recoveryDigest,
        leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor,
          expectedDigest: record.recoveryDigest, expectedIdentity: recovery.identity))
    }
    do {
      try requirePinnedFileStillSafe(
        current, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileStillSafe(
        displaced, leaf: record.replacementLeaf, parentDescriptor: destination.parentDescriptor)
      let displacedSize = try identity(of: displaced.descriptor).st_size
      guard filesEqual(displaced.descriptor, recovery.descriptor) || displacedSize == 0
      else { throw Error.pathChanged }
    } catch let error as Error where error == .pathChanged {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor,
          expectedDigest: record.recoveryDigest, expectedIdentity: recovery.identity))
    }
    // Rebind every mutation authority after the final displaced-content comparison and
    // immediately before truncation.  In particular, a replaced lock pathname must not let a
    // second actor acquire a new lease while this reconciliation is still deciding.
    do {
      try requirePublishedRecoveryStillSafe(
        recovery, expectedDigest: record.recoveryDigest,
        leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileStillSafe(current, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileStillSafe(
        displaced, leaf: record.replacementLeaf, parentDescriptor: destination.parentDescriptor)
      let displacedSize = try identity(of: displaced.descriptor).st_size
      guard filesEqual(displaced.descriptor, recovery.descriptor) || displacedSize == 0
      else { throw Error.pathChanged }
      try requirePinnedFileBinding(current, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileBinding(
        displaced, leaf: record.replacementLeaf, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileBinding(state, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileBinding(
        recovery, leaf: recoveryURL.lastPathComponent,
        parentDescriptor: destination.parentDescriptor)
      // Lease binding is last; the ftruncate below performs no further content traversal.
      try lease.requireBound(destination)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor,
          expectedDigest: record.recoveryDigest, expectedIdentity: recovery.identity))
    }
    guard ftruncate(displaced.descriptor, 0) == 0, fsync(displaced.descriptor) == 0 else {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor,
          expectedDigest: record.recoveryDigest, expectedIdentity: recovery.identity))
    }
    try lease.requireBound(destination)
    try requireStateBound(state, destination: destination)
    do {
      try removeUpgradeState(state, destination: destination, lease: lease)
    } catch {
      throw Error.publicationCompleted(
        phase: .reconciledCurrent,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryURL.lastPathComponent, parentDescriptor: destination.parentDescriptor,
          expectedDigest: record.recoveryDigest, expectedIdentity: recovery.identity))
    }
    return ReconciledRecovery(
      url: recoveryURL, identity: recovery.identity, digest: recovery.contentDigest)
  }

  static func clearUnpublishedUpgradeState(
    _ source: PinnedFile, at url: URL, lease: LifecycleLease, hook: TestHook?
  ) throws {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let stateURL = upgradeStateURL(for: url)
    let stateLeaf = stateURL.lastPathComponent
    guard entryExists(stateLeaf, in: destination.parentDescriptor) else {
      try lease.requireBound(destination)
      try scavengeOrphanedTemporaries(in: destination, authenticatingAgainst: source)
      return
    }
    if try inactiveUpgradeState(stateLeaf, parentDescriptor: destination.parentDescriptor) {
      try lease.requireBound(destination)
      try scavengeOrphanedTemporaries(in: destination, authenticatingAgainst: source)
      return
    }
    let (state, record) = try openUpgradeState(
      at: stateURL, leaf: stateLeaf, parentDescriptor: destination.parentDescriptor,
      namespace: destination.namespace, writable: true)
    defer { Darwin.close(state.descriptor) }
    guard !(try hasNonemptyLifecycleTemporaries(in: destination, kinds: ["migration-state"]))
    else { throw Error.pathChanged }
    guard UInt64(source.identity.st_dev) == record.displacedDevice,
      UInt64(source.identity.st_ino) == record.displacedInode
    else {
      throw Error.pathChanged
    }
    try requireFileStillSafe(
      source.descriptor, expectedIdentity: source.identity,
      expectedDigest: source.contentDigest, leaf: destination.leaf,
      parentDescriptor: destination.parentDescriptor)
    let recoveryURL = recoveryImageURL(for: url)
    let recovery = try openValidatedRecovery(
      source: source, url: recoveryURL, leaf: recoveryURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(recovery.descriptor) }
    guard try digest(source.descriptor) == record.recoveryDigest,
      try digest(recovery.descriptor) == record.recoveryDigest
    else { throw Error.pathChanged }
    // An upgrade cancelled right after it wrote its record removes its unfinished ledger, and the
    // record is all that is left. The ledger and its copy were checked above.
    guard entryExists(record.replacementLeaf, in: destination.parentDescriptor) else {
      try requireStateBound(state, destination: destination)
      try requireSourceCompanionsStillSafe(source, at: url)
      try removeUpgradeState(state, destination: destination, lease: lease)
      try lease.requireBound(destination)
      try scavengeOrphanedTemporaries(in: destination, authenticatingAgainst: source)
      return
    }
    let replacement = try openPinnedLeaf(
      record.replacementLeaf, parentDescriptor: destination.parentDescriptor, writable: true)
    defer { Darwin.close(replacement.descriptor) }
    let replacementIdentity = try identity(of: replacement.descriptor)
    guard UInt64(replacementIdentity.st_dev) == record.replacementDevice,
      UInt64(replacementIdentity.st_ino) == record.replacementInode
    else {
      throw Error.pathChanged
    }
    if replacementIdentity.st_size == 0 {
      try lease.requireBound(destination)
      try requireFileStillSafe(
        source.descriptor, expectedIdentity: source.identity,
        expectedDigest: source.contentDigest, leaf: destination.leaf,
        parentDescriptor: destination.parentDescriptor)
      try requireStateBound(state, destination: destination)
      try requirePinnedFileStillSafe(
        replacement, leaf: record.replacementLeaf,
        parentDescriptor: destination.parentDescriptor)
      try requireSourceCompanionsStillSafe(source, at: url)
      try removeUpgradeState(state, destination: destination, lease: lease)
      try lease.requireBound(destination)
      try scavengeOrphanedTemporaries(in: destination, authenticatingAgainst: source)
      return
    }
    // An earlier version of the app leaves a ledger in its own, now older, format.
    let madeByThisVersion =
      try inspect(
        replacement, trustKey: try LedgerReceiptTrust.key(for: url, create: false)) == .current
    guard try digest(replacement.descriptor) == record.currentDigest else {
      throw Error.pathChanged
    }
    try requirePath(url, matches: source.identity)
    try requirePinnedFileStillSafe(
      recovery, leaf: recoveryURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileStillSafe(
      replacement, leaf: record.replacementLeaf,
      parentDescriptor: destination.parentDescriptor)
    if madeByThisVersion {
      let expected = try migratedImage(from: source.descriptor, at: url)
      guard try expected.digest() == replacement.contentDigest else {
        throw Error.pathChanged
      }
    }
    try requirePath(url, matches: source.identity)
    try requirePinnedFileStillSafe(
      recovery, leaf: recoveryURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileStillSafe(
      replacement, leaf: record.replacementLeaf,
      parentDescriptor: destination.parentDescriptor)
    try lease.requireBound(destination)
    try requireFileStillSafe(
      source.descriptor, expectedIdentity: source.identity,
      expectedDigest: source.contentDigest, leaf: destination.leaf,
      parentDescriptor: destination.parentDescriptor)
    try requireStateBound(state, destination: destination)
    try requireSourceCompanionsStillSafe(source, at: url)
    try requirePinnedFileStillSafe(
      recovery, leaf: recoveryURL.lastPathComponent,
      parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileStillSafe(
      replacement, leaf: record.replacementLeaf,
      parentDescriptor: destination.parentDescriptor)
    try invoke(hook, .beforeUnpublishedReplacementTruncate)
    try unlinkPinnedReplacement(
      replacement, state: state, destination: destination, lease: lease)
    try lease.requireBound(destination)
    try requireFileStillSafe(
      source.descriptor, expectedIdentity: source.identity,
      expectedDigest: source.contentDigest, leaf: destination.leaf,
      parentDescriptor: destination.parentDescriptor)
    try requireStateBound(state, destination: destination)
    try requireSourceCompanionsStillSafe(source, at: url)
    try removeUpgradeState(state, destination: destination, lease: lease)
    try lease.requireBound(destination)
    try scavengeOrphanedTemporaries(in: destination, authenticatingAgainst: source)
  }

  private static func openUpgradeState(
    at url: URL, leaf: String, parentDescriptor: Int32, namespace: String, writable: Bool = false
  ) throws -> (PinnedFile, UpgradeState) {
    let state = try openPinnedLeaf(
      leaf, parentDescriptor: parentDescriptor, url: url, writable: writable)
    do {
      let raw = try read(state.descriptor)
      let record = try JSONDecoder().decode(UpgradeState.self, from: raw)
      guard valid(record, namespace: namespace), try encodeUpgradeState(record) == raw else {
        throw Error.pathChanged
      }
      return (state, record)
    } catch {
      Darwin.close(state.descriptor)
      throw Error.pathChanged
    }
  }

  private static func openValidatedLegacyRecovery(
    at url: URL, leaf: String, parentDescriptor: Int32
  ) throws -> PinnedFile {
    try requireNoCompanions(leaf: leaf, in: parentDescriptor)
    let recovery = try openPinnedLeaf(leaf, parentDescriptor: parentDescriptor, url: url)
    do {
      try validate(recovery.descriptor, as: .legacy)
      return recovery
    } catch {
      Darwin.close(recovery.descriptor)
      throw error
    }
  }

  private static func openDisplaced(
    _ record: UpgradeState, destination: Destination, recovery: PinnedFile
  ) throws -> PinnedFile {
    let displaced = try openPinnedLeaf(
      record.replacementLeaf, parentDescriptor: destination.parentDescriptor, writable: true)
    do {
      let value = try identity(of: displaced.descriptor)
      guard UInt64(value.st_dev) == record.displacedDevice,
        UInt64(value.st_ino) == record.displacedInode,
        filesEqual(displaced.descriptor, recovery.descriptor) || value.st_size == 0
      else { throw Error.pathChanged }
      return displaced
    } catch {
      Darwin.close(displaced.descriptor)
      throw error
    }
  }

  static func removeUpgradeState(
    _ state: PinnedFile, destination: Destination, lease: LifecycleLease
  ) throws {
    try requirePinnedFileStillSafe(state, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileBinding(state, parentDescriptor: destination.parentDescriptor)
    try lease.requireBound(destination)
    guard ftruncate(state.descriptor, 0) == 0, fsync(state.descriptor) == 0,
      fsync(destination.parentDescriptor) == 0
    else { throw Error.pathChanged }
  }

  private static func unlinkPinnedReplacement(
    _ replacement: PinnedFile, state: PinnedFile, destination: Destination,
    lease: LifecycleLease
  ) throws {
    try requirePinnedFileStillSafe(replacement, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileStillSafe(state, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileBinding(replacement, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileBinding(state, parentDescriptor: destination.parentDescriptor)
    try lease.requireBound(destination)
    guard ftruncate(replacement.descriptor, 0) == 0, fsync(replacement.descriptor) == 0,
      fsync(destination.parentDescriptor) == 0
    else { throw Error.pathChanged }
  }

  static func inactiveUpgradeState(_ leaf: String, parentDescriptor: Int32) throws -> Bool {
    let state = try openPinnedLeaf(leaf, parentDescriptor: parentDescriptor)
    defer { Darwin.close(state.descriptor) }
    return try identity(of: state.descriptor).st_size == 0
  }

  static func valid(_ state: UpgradeState, namespace: String) -> Bool {
    state.replacementLeaf.hasPrefix(".ledger-atlas-\(namespace)-upgrade-")
      && state.replacementLeaf.hasSuffix(".tmp")
      && !state.replacementLeaf.contains("/")
      && state.currentDigest.count == 64 && state.recoveryDigest.count == 64
      && state.currentDigest.allSatisfy { $0.isHexDigit }
      && state.recoveryDigest.allSatisfy { $0.isHexDigit }
      && state.replacementDevice > 0 && state.replacementInode > 0
  }

  static func requireStateBound(_ state: PinnedFile, destination: Destination) throws {
    try requirePinnedFileStillSafe(state, parentDescriptor: destination.parentDescriptor)
  }

  private static func reconcilePublishedUpgradeCompanions(
    current: PinnedFile, displaced: PinnedFile, at url: URL, destination: Destination,
    lease: LifecycleLease
  ) throws {
    guard let companions = current.inactiveCompanions else {
      try requireNoCompanions(at: url)
      return
    }
    let journalLeaf = destination.leaf + "-journal"
    let bindingLeaf = journalLeaf + ".ledger-atlas-binding"
    let journal = try openPinnedLeaf(journalLeaf, parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(journal.descriptor) }
    let binding = try openPinnedLeaf(bindingLeaf, parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(binding.descriptor) }
    guard sameFile(journal.identity, companions.journalIdentity),
      sameFile(binding.identity, companions.bindingIdentity),
      binding.contentDigest == companions.bindingDigest
    else { throw Error.pathChanged }
    let bytes = try read(binding.descriptor)
    let currentPayload = Data(
      journalBindingPayload(database: current.identity, journal: journal.identity).utf8)
    if bytes == currentPayload {
      try requireInspectableCompanions(at: url, databaseDescriptor: current.descriptor)
      return
    }
    let displacedPayload = Data(
      journalBindingPayload(database: displaced.identity, journal: journal.identity).utf8)
    guard bytes == displacedPayload else { throw Error.pathChanged }
    try retargetInactiveJournal(
      companions: companions, fromDatabase: displaced, toDatabaseDescriptor: current.descriptor,
      at: url, destination: destination, lease: lease)
  }

  static func requireSourceCompanionsStillSafe(_ source: PinnedFile, at url: URL) throws {
    let captured = try captureInactiveCompanions(at: url, databaseDescriptor: source.descriptor)
    switch (source.inactiveCompanions, captured) {
    case (nil, nil): return
    case (.some(let expected), .some(let current)):
      guard sameFile(expected.journalIdentity, current.journalIdentity),
        sameFile(expected.bindingIdentity, current.bindingIdentity),
        expected.bindingDigest == current.bindingDigest
      else { throw Error.pathChanged }
    default: throw Error.pathChanged
    }
  }

  static func retargetInactiveJournal(
    from source: PinnedFile, to current: TemporaryFile, at url: URL, destination: Destination,
    lease: LifecycleLease
  ) throws {
    guard let companions = source.inactiveCompanions else {
      try requireNoCompanions(at: url)
      return
    }
    try retargetInactiveJournal(
      companions: companions, fromDatabase: source, toDatabaseDescriptor: current.descriptor,
      at: url, destination: destination, lease: lease)
  }

  static func retargetInactiveJournal(
    companions: InactiveCompanions, fromDatabase: PinnedFile, toDatabaseDescriptor: Int32,
    at url: URL, destination: Destination, lease: LifecycleLease
  ) throws {
    let captured = try captureInactiveCompanions(
      at: url, databaseDescriptor: fromDatabase.descriptor)
    guard let captured, sameFile(captured.journalIdentity, companions.journalIdentity),
      sameFile(captured.bindingIdentity, companions.bindingIdentity),
      captured.bindingDigest == companions.bindingDigest
    else { throw Error.pathChanged }
    let journalLeaf = destination.leaf + "-journal"
    let bindingLeaf = journalLeaf + ".ledger-atlas-binding"
    let journal = try openPinnedLeaf(journalLeaf, parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(journal.descriptor) }
    let binding = try openPinnedLeaf(
      bindingLeaf, parentDescriptor: destination.parentDescriptor, writable: true)
    defer { Darwin.close(binding.descriptor) }
    guard sameFile(journal.identity, companions.journalIdentity),
      sameFile(binding.identity, companions.bindingIdentity),
      binding.contentDigest == companions.bindingDigest
    else { throw Error.pathChanged }

    let payload = Data(
      journalBindingPayload(
        database: try identity(of: toDatabaseDescriptor), journal: journal.identity
      ).utf8)
    let temporary = try TemporaryFile(
      parentDescriptor: destination.parentDescriptor,
      prefix: destination.temporaryPrefix("journal-binding"))
    var published = false
    defer { temporary.closeAndNeutralizeUnlessPublished(published) }
    try write(payload, to: temporary)
    try requireFileBinding(
      binding.descriptor, expectedIdentity: binding.identity, leaf: bindingLeaf,
      parentDescriptor: destination.parentDescriptor)
    try requireTemporaryFileBinding(temporary)
    try lease.requireBound(destination)
    guard
      Darwin.renameatx_np(
        destination.parentDescriptor, temporary.leaf, destination.parentDescriptor, bindingLeaf,
        UInt32(RENAME_SWAP)) == 0,
      fsync(destination.parentDescriptor) == 0
    else { throw Error.publicationFailed }
    published = true
    try requireInspectableCompanions(at: url, databaseDescriptor: toDatabaseDescriptor)

    let displacedBindingIdentity = try identity(of: binding.descriptor)
    try requireFileStillSafe(
      binding.descriptor, expectedIdentity: displacedBindingIdentity,
      expectedDigest: companions.bindingDigest, leaf: temporary.leaf,
      parentDescriptor: destination.parentDescriptor)
    try requireFileBinding(
      binding.descriptor, expectedIdentity: displacedBindingIdentity, leaf: temporary.leaf,
      parentDescriptor: destination.parentDescriptor)
    try lease.requireBound(destination)
    guard ftruncate(binding.descriptor, 0) == 0, fsync(binding.descriptor) == 0,
      fsync(destination.parentDescriptor) == 0
    else { throw Error.publicationFailed }
  }

  private static func journalBindingPayload(database: stat, journal: stat) -> String {
    """
    ledger-atlas-journal-v3
    \(UInt64(bitPattern: Int64(database.st_dev)))
    \(database.st_ino)
    \(database.st_birthtimespec.tv_sec)
    \(database.st_birthtimespec.tv_nsec)
    \(UInt64(bitPattern: Int64(journal.st_dev)))
    \(journal.st_ino)
    \(journal.st_birthtimespec.tv_sec)
    \(journal.st_birthtimespec.tv_nsec)

    """
  }
}
