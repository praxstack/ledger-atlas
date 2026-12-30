import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// Upgrading a ledger of an earlier version in place.
extension LedgerStoreLifecycle {
  static func upgrade(
    _ source: PinnedFile, at url: URL, lease: LifecycleLease, hook: TestHook?
  ) throws -> Result {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let recoveryURL = recoveryImageURL(for: url)
    let recoveryLeaf = recoveryURL.lastPathComponent
    // The recovery image, the replacement and the scratch migration, which packing writes twice:
    // four copies at most, just before the swap, when the scratch is made again to check the
    // replacement. An upgrade resumed after its recovery image was published reuses that image (it is
    // validated below). The scratch copy counts here only when the temporary folder is on the
    // ledger's volume; otherwise its own volume is checked when it is made. Scratch copies a
    // killed upgrade left behind go first, so their space counts.
    removeAbandonedMigrations()
    try requireMigrationSpace(
      source.descriptor,
      copies: migrationCopiesOnLedgerVolume(
        recoveryExists: entryExists(recoveryLeaf, in: destination.parentDescriptor),
        scratchSharesVolume: sharesVolume(source.descriptor, with: scratchRoot())))
    var temporaryRecovery: TemporaryFile?
    var recoveryPublished = false
    var didPublishRecovery = false
    defer { temporaryRecovery?.closeAndNeutralizeUnlessPublished(recoveryPublished) }
    let recovery: PinnedFile
    if entryExists(recoveryLeaf, in: destination.parentDescriptor) {
      do {
        recovery = try openValidatedRecovery(
          source: source, url: recoveryURL, leaf: recoveryLeaf,
          parentDescriptor: destination.parentDescriptor)
      } catch {
        throw Error.recoveryImageExists
      }
    } else {
      try requireNotCancelled()
      try lease.requireBound(destination)
      let temporary = try TemporaryFile(
        parentDescriptor: destination.parentDescriptor,
        prefix: destination.temporaryPrefix("recovery"))
      temporaryRecovery = temporary
      try invoke(hook, .afterRecoveryCreated)
      try copy(source.descriptor, to: temporary)
      try requirePath(url, matches: source.identity)
      guard filesEqual(source.descriptor, temporary.descriptor) else { throw Error.pathChanged }
      try validate(temporary.descriptor, as: .legacy)
      try invoke(hook, .afterRecoveryValidated)
      try requireTemporaryRecoveryStillSafe(
        temporary, source: source, parentDescriptor: destination.parentDescriptor)
      try requireNotCancelled()
      try requirePath(url, matches: source.identity)
      try requireSourceCompanionsStillSafe(source, at: url)
      try requireTemporaryFileBinding(temporary)
      // Lease binding is the final check before the publication rename; no expensive digest or
      // file comparison follows it.
      try lease.requireBound(destination)
      guard
        Darwin.renameatx_np(
          destination.parentDescriptor, temporary.leaf, destination.parentDescriptor,
          recoveryLeaf, UInt32(RENAME_EXCL)) == 0
      else {
        let code = errno
        if code == EEXIST { throw Error.recoveryImageExists }
        throw writeFailure(code, "name the recovery copy")
      }
      recoveryPublished = true
      do { try invoke(hook, .afterRecoveryRenameBeforeDirectorySync) } catch {
        throw Error.publicationCompleted(
          phase: .recoveryPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: source.contentDigest,
            expectedIdentity: temporary.lastAuthoredState.identity))
      }
      guard fsync(destination.parentDescriptor) == 0 else {
        throw Error.publicationCompleted(
          phase: .recoveryPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: source.contentDigest,
            expectedIdentity: temporary.lastAuthoredState.identity))
      }
      do { try invoke(hook, .beforeRecoveryDescriptorDup) } catch {
        throw Error.publicationCompleted(
          phase: .recoveryPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: source.contentDigest,
            expectedIdentity: temporary.lastAuthoredState.identity))
      }
      let descriptor = dup(temporary.descriptor)
      guard descriptor >= 0 else {
        throw Error.publicationCompleted(
          phase: .recoveryPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: source.contentDigest,
            expectedIdentity: temporary.lastAuthoredState.identity))
      }
      do {
        let value = try identity(of: descriptor)
        recovery = PinnedFile(
          descriptor: descriptor, identity: value, url: recoveryURL,
          contentDigest: try digest(descriptor))
      } catch {
        Darwin.close(descriptor)
        throw error
      }
      didPublishRecovery = true
    }
    defer { Darwin.close(recovery.descriptor) }
    if didPublishRecovery {
      do { try invoke(hook, .afterRecoveryPublished) } catch {
        throw Error.publicationCompleted(
          phase: .recoveryPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
      }
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    }

    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireNotCancelled()
    }

    let replacement = try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try lease.requireBound(destination)
      return try TemporaryFile(
        parentDescriptor: destination.parentDescriptor,
        prefix: destination.temporaryPrefix("upgrade"))
    }
    var replacementPublished = false
    defer { replacement.closeAndNeutralizeUnlessPublished(replacementPublished) }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try invoke(hook, .afterReplacementCreated)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try migratedImage(from: source.descriptor, at: url).copy(to: replacement)
      try invoke(hook, .afterReplacementMigrated)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try validate(
        replacement.descriptor, as: .current,
        trustKey: try LedgerReceiptTrust.key(for: url, create: false))
      try invoke(hook, .afterReplacementValidated)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requirePath(url, matches: source.identity)
      try requireSourceCompanionsStillSafe(source, at: url)
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    }

    let writableSource = Darwin.openat(
      destination.parentDescriptor, destination.leaf, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard writableSource >= 0 else {
      throw Error.publicationCompleted(
        phase: .recoveryPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    defer { Darwin.close(writableSource) }
    let writableSourceIdentity = try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) { try identity(of: writableSource) }
    guard safeFile(writableSourceIdentity), sameFile(writableSourceIdentity, source.identity) else {
      throw Error.publicationCompleted(
        phase: .recoveryPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }

    let state = try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try lease.requireBound(destination)
      return try publishUpgradeState(
        current: replacement, recovery: recovery, source: source, destination: destination,
        at: url, lease: lease, hook: hook)
    }
    defer { Darwin.close(state.descriptor) }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireNotCancelled()
      try lease.requireBound(destination)
      try requireStateBound(state, destination: destination)
      try requirePath(url, matches: source.identity)
      try requireSourceCompanionsStillSafe(source, at: url)
      try requireTemporaryFileStillSafe(replacement)
    }
    replacementPublished = true
    do { try invoke(hook, .afterUpgradeStatePublished) } catch {
      throw Error.publicationCompleted(
        phase: .recoveryPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try requireNotCancelled()
      try lease.requireBound(destination)
      try requireStateBound(state, destination: destination)
      try requirePath(url, matches: source.identity)
      try requireSourceCompanionsStillSafe(source, at: url)
      try requireTemporaryFileStillSafe(replacement)
    }

    try reportingPublication(
      .recoveryPublished,
      recoveryImageExists: hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
    ) {
      try lease.requireBound(destination)
      try requireStateBound(state, destination: destination)
      try requirePath(url, matches: source.identity)
      try requireSourceCompanionsStillSafe(source, at: url)
      try requireTemporaryFileStillSafe(replacement)
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
      let expected: MigratedImage
      do {
        try invoke(hook, .beforeReplacementReproduced)
        expected = try migratedImage(from: source.descriptor, at: url)
      } catch let error as Error where error == .insufficientSpace || error == .publicationFailed {
        // The next opening would clear the upgraded copy, but only after making this copy, for
        // which there is no room. This upgrade made the copy and knows it, so it is withdrawn now:
        // first the record, then the file, which goes as soon as it doesn't count as published.
        try requirePath(url, matches: source.identity)
        try requireTemporaryFileStillSafe(replacement)
        try removeUpgradeState(state, destination: destination, lease: lease)
        replacementPublished = false
        throw error
      }
      guard try expected.digest() == replacement.lastAuthoredState.digest else {
        throw Error.pathChanged
      }
      try requirePath(url, matches: source.identity)
      try requireRecoveryStillSafe(
        recovery, source: source, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
      try requireTemporaryFileStillSafe(replacement)
    }
    // The migration digest above may have traversed the entire v10 database.  Bind the lease,
    // state, source, recovery, replacement, and companions again at the exact swap boundary.
    try requireNotCancelled()
    try requirePath(url, matches: source.identity)
    try requireSourceCompanionsStillSafe(source, at: url)
    try requireFileBinding(
      source.descriptor, expectedIdentity: source.identity, leaf: destination.leaf,
      parentDescriptor: destination.parentDescriptor)
    try requireTemporaryFileBinding(replacement)
    try requirePinnedFileBinding(
      recovery, leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileBinding(state, parentDescriptor: destination.parentDescriptor)
    // Lease binding is last; the swap below performs no further content traversal.
    try lease.requireBound(destination)
    guard
      Darwin.renameatx_np(
        destination.parentDescriptor, replacement.leaf, destination.parentDescriptor,
        destination.leaf, UInt32(RENAME_SWAP)) == 0
    else { throw Error.publicationFailed }
    do { try invoke(hook, .afterSwapBeforeJournalRetarget) } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do {
      try retargetInactiveJournal(
        from: source, to: replacement, at: url, destination: destination, lease: lease)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do { try invoke(hook, .afterSwapBeforeValidation) } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do {
      try requireFileStillSafe(
        replacement.descriptor, expectedIdentity: replacement.lastAuthoredState.identity,
        expectedDigest: replacement.lastAuthoredState.digest, leaf: destination.leaf,
        parentDescriptor: destination.parentDescriptor, allowRenameCtime: true)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    var displaced = stat()
    let displacedAtPath =
      fstatat(
        destination.parentDescriptor, replacement.leaf, &displaced, AT_SYMLINK_NOFOLLOW) == 0
    let displacedSafe = safeFile(displaced)
    let displacedIdentityMatches = sameContentIdentity(displaced, source.identity)
    let sourceRecoveryEqual = filesEqual(source.descriptor, recovery.descriptor)
    let directorySynced = fsync(destination.parentDescriptor) == 0
    guard displacedAtPath, displacedSafe, displacedIdentityMatches, sourceRecoveryEqual,
      directorySynced
    else {
      // The v11 replacement is already at the canonical path.  Never swap it back:
      // the displaced pathname may have been raced by another process.
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    replacementPublished = true
    do {
      try invoke(hook, .afterPublication)
    } catch {
      do {
        try requirePublishedRecoveryStillSafe(
          recovery, expectedDigest: recovery.contentDigest, leaf: recoveryLeaf,
          parentDescriptor: destination.parentDescriptor)
      } catch {
        throw Error.publicationCompleted(
          phase: .currentPublished,
          recoveryImageExists: hasValidRecoveryImage(
            leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
            expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
      }
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do {
      try requirePublishedRecoveryStillSafe(
        recovery, expectedDigest: recovery.contentDigest, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    let store: LedgerStore
    do {
      let expected = try identity(of: replacement.descriptor)
      try lease.requireBound(destination)
      try requirePath(url, matches: expected)
      try requireInspectableCompanions(at: url, databaseDescriptor: replacement.descriptor)
      try lease.requireBound(destination)
      store = try openPublished(at: url, expected: expected)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do { try invoke(hook, .afterPublishedStoreOpened) } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do {
      try requirePublishedRecoveryStillSafe(
        recovery, expectedDigest: recovery.contentDigest, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    do {
      try invoke(hook, .beforeDisplacedTruncate)
      try requireNotCancelled()
      try lease.requireBound(destination)
      try requireStateBound(state, destination: destination)
      try requireInspectableCompanions(at: url, databaseDescriptor: replacement.descriptor)
      try requirePublishedRecoveryStillSafe(
        recovery, expectedDigest: recovery.contentDigest, leaf: recoveryLeaf,
        parentDescriptor: destination.parentDescriptor)
      try requireFileStillSafe(
        replacement.descriptor, expectedIdentity: replacement.lastAuthoredState.identity,
        expectedDigest: replacement.lastAuthoredState.digest, leaf: destination.leaf,
        parentDescriptor: destination.parentDescriptor, allowRenameCtime: true)
      let displacedAuthenticatedIdentity = try requireFileStillSafe(
        writableSource, expectedIdentity: source.identity, expectedDigest: source.contentDigest,
        leaf: replacement.leaf, parentDescriptor: destination.parentDescriptor,
        allowRenameCtime: true)
      try invoke(hook, .afterDisplacedSourceDigestBeforeTruncate)
      // Rebind the lease and state after the final descriptor/digest reads and immediately
      // before truncating the displaced source.  The second binding closes the lock-path
      // replacement window opened by those O(file-size) checks.
      try requireFileBinding(
        replacement.descriptor, expectedIdentity: replacement.lastAuthoredState.identity,
        leaf: destination.leaf, parentDescriptor: destination.parentDescriptor,
        allowRenameCtime: true)
      try requireFileBinding(
        writableSource, expectedIdentity: displacedAuthenticatedIdentity, leaf: replacement.leaf,
        parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileBinding(
        recovery, leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor)
      try requirePinnedFileBinding(state, parentDescriptor: destination.parentDescriptor)
      try requireInspectableCompanions(at: url, databaseDescriptor: replacement.descriptor)
      // Lease binding is last; the ftruncate below performs no further content traversal.
      try lease.requireBound(destination)
      guard ftruncate(writableSource, 0) == 0, fsync(writableSource) == 0 else {
        throw Error.publicationFailed
      }
      try lease.requireBound(destination)
      try requireStateBound(state, destination: destination)
      try removeUpgradeState(state, destination: destination, lease: lease)
    } catch let error as Error where error == .pathChanged {
      // After publication the displaced source may have been renamed or repurposed.  Recovery
      // truth is independent: authenticate the retained v10 image by its own pinned digest and
      // schema instead of requiring equality with that potentially raced source descriptor.
      let recoveryIsValid = hasValidRecoveryImage(
        leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
        expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity)
      throw Error.publicationCompleted(
        phase: .currentPublished, recoveryImageExists: recoveryIsValid)
    } catch {
      throw Error.publicationCompleted(
        phase: .currentPublished,
        recoveryImageExists: hasValidRecoveryImage(
          leaf: recoveryLeaf, parentDescriptor: destination.parentDescriptor,
          expectedDigest: recovery.contentDigest, expectedIdentity: recovery.identity))
    }
    return Result(
      store: store, disposition: .upgraded, recoveryImageURL: recoveryURL,
      createdIdentity: nil)
  }
}
