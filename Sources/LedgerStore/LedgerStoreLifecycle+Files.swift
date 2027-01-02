import CSQLite
import CryptoKit
import Foundation
import LedgerAdapterSemantics
import LedgerCore

#if canImport(os)
  import os
#endif

/// Pinned files, locks and temporary files.
extension LedgerStoreLifecycle {
  #if canImport(os)
    private static let log = Logger(subsystem: "com.praxstack.ledgeratlas", category: "ledger")
  #endif

  struct PinnedFile {
    let descriptor: Int32
    let identity: stat
    let url: URL
    let contentDigest: String
    let inactiveCompanions: InactiveCompanions?
    /// `contentDigest`, when the file's change time is old enough that an unchanged identity
    /// proves unchanged bytes (see `openPinned`); otherwise nil.
    let identityBoundDigest: String?

    init(
      descriptor: Int32, identity: stat, url: URL, contentDigest: String,
      inactiveCompanions: InactiveCompanions? = nil, identityBoundDigest: String? = nil
    ) {
      self.descriptor = descriptor
      self.identity = identity
      self.url = url
      self.contentDigest = contentDigest
      self.inactiveCompanions = inactiveCompanions
      self.identityBoundDigest = identityBoundDigest
    }
  }

  struct InactiveCompanions {
    let journalIdentity: stat
    let bindingIdentity: stat
    let bindingDigest: String
  }

  struct AuthoredState {
    let identity: stat
    let digest: String
  }

  static func openPinned(
    at url: URL, allowingUpgradeTransitionCompanions: Bool = false
  ) throws -> PinnedFile {
    guard url.isFileURL, url.path.hasPrefix("/"), !url.lastPathComponent.isEmpty else {
      throw Error.unsafePath
    }
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw Error.unsafePath }
    do {
      let value = try identity(of: descriptor)
      guard safeFile(value) else { throw Error.unsafePath }
      try requirePath(url, matches: value)
      let companions =
        try
        (allowingUpgradeTransitionCompanions
        ? captureInactiveCompanionFiles(at: url)
        : captureInactiveCompanions(at: url, databaseDescriptor: descriptor))
      try requirePath(url, matches: value)
      // The digest must be of the bytes the file had at `value`, the identity callers check
      // against later.
      let digestStarted = time(nil)
      let digested = try digestedState(descriptor)
      guard sameFile(value, digested.identity) else { throw Error.pathChanged }
      // An unchanged identity proves unchanged bytes only if any later write must move the
      // change time. A write lands at or after `digestStarted`, so it does on any volume whose
      // timestamps are finer than two seconds, once the file's change time is older than that.
      // This assumes the file's times come from this Mac's clock, as on a local volume.
      let identityBound =
        value.st_ctimespec.tv_sec + 2 < digestStarted ? digested.digest : nil
      return PinnedFile(
        descriptor: descriptor, identity: value, url: url, contentDigest: digested.digest,
        inactiveCompanions: companions, identityBoundDigest: identityBound)
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }

  /// Reads the ledger once more when only its change time moved since `source` was read, or
  /// returns nil when nothing moved. Another program, or macOS itself, can mark a file without
  /// touching its contents, and the first open after an app update was refused for that. Only the
  /// same file with the same bytes is accepted. Anything else is still refused.
  static func readAgainIfOnlyTouched(
    _ source: PinnedFile, at url: URL, allowingUpgradeTransitionCompanions: Bool
  ) throws -> PinnedFile? {
    var now = stat()
    guard lstat(url.path, &now) == 0, safeFile(now), sameContentIdentity(now, source.identity)
    else { throw Error.pathChanged }
    if sameFile(now, source.identity) { return nil }
    let again = try openPinned(
      at: url, allowingUpgradeTransitionCompanions: allowingUpgradeTransitionCompanions)
    guard sameContentIdentity(again.identity, source.identity),
      again.contentDigest == source.contentDigest
    else {
      Darwin.close(again.descriptor)
      throw Error.pathChanged
    }
    return again
  }

  static func openPinnedLeaf(
    _ leaf: String, parentDescriptor: Int32, url: URL? = nil, writable: Bool = false
  ) throws -> PinnedFile {
    guard !leaf.isEmpty, !leaf.contains("/") else { throw Error.unsafePath }
    let descriptor = Darwin.openat(
      parentDescriptor, leaf,
      (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW)
    guard descriptor >= 0 else { throw Error.pathChanged }
    do {
      let value = try identity(of: descriptor)
      var atPath = stat()
      guard safeFile(value),
        fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
        sameFile(value, atPath)
      else { throw Error.pathChanged }
      return PinnedFile(
        descriptor: descriptor, identity: value,
        url: url ?? URL(fileURLWithPath: leaf), contentDigest: try digest(descriptor))
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }

  struct Destination {
    let parentDescriptor: Int32
    let leaf: String
    let namespace: String

    init(_ url: URL) throws {
      guard url.isFileURL, url.path.hasPrefix("/"), !url.lastPathComponent.isEmpty,
        url.lastPathComponent != ".", url.lastPathComponent != ".."
      else { throw Error.unsafePath }
      leaf = url.lastPathComponent
      namespace = CanonicalReceiptDigest.hex(SHA256.hash(data: Data(leaf.utf8)))
      parentDescriptor = Darwin.open(
        url.deletingLastPathComponent().path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard parentDescriptor >= 0 else { throw Error.unsafePath }
    }

    func temporaryPrefix(_ kind: String) -> String {
      ".ledger-atlas-\(namespace)-\(kind)-"
    }

    var lockLeaf: String { ".ledger-atlas-\(namespace).lifecycle-lock" }
  }

  /// Serializes one ledger's lifecycle without exposing its name in the persistent lock artifact.
  final class LifecycleLease: @unchecked Sendable {
    private let key: String
    private let descriptor: Int32
    private var held = true

    init(_ destination: Destination) throws {
      var parent = stat()
      guard fstat(destination.parentDescriptor, &parent) == 0 else { throw Error.unsafePath }
      key = "\(parent.st_dev):\(parent.st_ino):\(destination.namespace)"
      guard LifecycleLocks.shared.acquire(key) else { throw Error.busy }
      do { descriptor = try openLifecycleLock(destination) } catch {
        LifecycleLocks.shared.release(key)
        throw error
      }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        Darwin.close(descriptor)
        LifecycleLocks.shared.release(key)
        throw Error.busy
      }
    }

    func release() {
      guard held else { return }
      held = false
      _ = flock(descriptor, LOCK_UN)
      Darwin.close(descriptor)
      LifecycleLocks.shared.release(key)
    }

    func requireBound(_ destination: Destination) throws {
      let value = try LedgerStoreLifecycle.identity(of: descriptor)
      var atPath = stat()
      guard
        LedgerStoreLifecycle.safeFile(value), value.st_size == 0,
        fstatat(destination.parentDescriptor, destination.lockLeaf, &atPath, AT_SYMLINK_NOFOLLOW)
          == 0,
        LedgerStoreLifecycle.sameFile(value, atPath)
      else { throw Error.pathChanged }
    }

    deinit { release() }
  }

  private static func openLifecycleLock(_ destination: Destination) throws -> Int32 {
    let descriptor = Darwin.openat(
      destination.parentDescriptor, destination.lockLeaf,
      O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
    guard descriptor >= 0 else { throw Error.unsafePath }
    do {
      let value = try identity(of: descriptor)
      var atPath = stat()
      guard
        safeFile(value), value.st_size == 0,
        fstatat(destination.parentDescriptor, destination.lockLeaf, &atPath, AT_SYMLINK_NOFOLLOW)
          == 0,
        sameFile(value, atPath)
      else { throw Error.unsafePath }
      return descriptor
    } catch {
      Darwin.close(descriptor)
      throw error
    }
  }

  private final class LifecycleLocks: @unchecked Sendable {
    static let shared = LifecycleLocks()
    private let lock = NSLock()
    private var keys = Set<String>()

    func acquire(_ key: String) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return keys.insert(key).inserted
    }

    func release(_ key: String) {
      lock.lock()
      keys.remove(key)
      lock.unlock()
    }
  }

  final class TemporaryFile {
    let parentDescriptor: Int32
    let leaf: String
    let descriptor: Int32
    var lastAuthoredState: AuthoredState
    private var expectedContent: ExpectedTemporaryContent?
    private var authoredLength = 0

    init(parentDescriptor: Int32, prefix: String) throws {
      self.parentDescriptor = parentDescriptor
      leaf = prefix + UUID().uuidString + ".tmp"
      descriptor = Darwin.openat(
        parentDescriptor, leaf, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
        mode_t(S_IRUSR | S_IWUSR))
      guard descriptor >= 0, fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
        let code = errno
        if descriptor >= 0 { Darwin.close(descriptor) }
        throw writeFailure(code, "create a file")
      }
      do { lastAuthoredState = try authoredState(of: descriptor) } catch {
        Darwin.close(descriptor)
        throw error
      }
    }

    func beginWrite(of data: Data) {
      releaseCopySource()
      expectedContent = .data(data)
      authoredLength = 0
    }

    /// Keeps its own descriptor for the source, so a copy cut short can still be checked against
    /// it and neutralized after the caller has closed the source (a scratch migration, #180).
    func beginCopy(from source: Int32) throws {
      releaseCopySource()
      let owned = dup(source)
      guard owned >= 0 else { throw writeFailure(errno, "keep the source open") }
      do {
        expectedContent = .descriptor(owned, identity: try LedgerStoreLifecycle.identity(of: owned))
      } catch {
        Darwin.close(owned)
        throw error
      }
      authoredLength = 0
    }

    /// The copy finished and its state is recorded: the file is exactly `lastAuthoredState`, so
    /// the source is no longer needed to recognise it, and its space can be freed.
    func finishCopy() {
      releaseCopySource()
      expectedContent = .complete
    }

    private func releaseCopySource() {
      if case .descriptor(let owned, _) = expectedContent { Darwin.close(owned) }
      expectedContent = nil
    }

    func recordAuthoredBytes(_ count: Int) {
      authoredLength += count
    }

    func recordAuthoredState() throws {
      lastAuthoredState = try LedgerStoreLifecycle.authoredState(of: descriptor)
    }

    func closeAndNeutralizeUnlessPublished(_ published: Bool) {
      if !published {
        do {
          try LedgerStoreLifecycle.requireTemporaryFileStillSafe(self)
          _ = ftruncate(descriptor, 0)
          _ = fsync(descriptor)
          try unlinkIfStillBoundAndEmpty()
        } catch {
          // A descriptor can fail after writing an authenticated prefix (for example, on
          // fsync).  Neutralize only that exact intended prefix while the original inode
          // remains bound at its lifecycle leaf; a renamed or repurposed inode is untouched.
          try? neutralizeAuthorizedPrefix()
          try? unlinkIfStillBoundAndEmpty()
        }
      }
      releaseCopySource()
      Darwin.close(descriptor)
    }

    func unlinkAfterPublication() throws {
      try LedgerStoreLifecycle.requireTemporaryFileStillSafe(self)
      guard unlinkat(parentDescriptor, leaf, 0) == 0, fsync(parentDescriptor) == 0 else {
        throw Error.pathChanged
      }
    }

    private func unlinkIfStillBoundAndEmpty() throws {
      let value = try LedgerStoreLifecycle.identity(of: descriptor)
      guard value.st_size == 0 else { throw Error.pathChanged }
      try LedgerStoreLifecycle.requireFileBinding(
        descriptor, expectedIdentity: value, leaf: leaf, parentDescriptor: parentDescriptor)
      guard unlinkat(parentDescriptor, leaf, 0) == 0, fsync(parentDescriptor) == 0 else {
        throw Error.pathChanged
      }
    }

    private func neutralizeAuthorizedPrefix() throws {
      guard let expectedContent else { throw Error.pathChanged }
      let value = try LedgerStoreLifecycle.identity(of: descriptor)
      var atPath = stat()
      guard
        LedgerStoreLifecycle.safeFile(value),
        LedgerStoreLifecycle.sameInode(value, lastAuthoredState.identity),
        fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
        LedgerStoreLifecycle.safeFile(atPath), LedgerStoreLifecycle.sameInode(value, atPath),
        value.st_size >= 0, Int(value.st_size) == authoredLength
      else { throw Error.pathChanged }
      switch expectedContent {
      case .data(let data):
        guard authoredLength <= data.count,
          try LedgerStoreLifecycle.prefixMatches(
            descriptor, expected: data, length: authoredLength)
        else { throw Error.pathChanged }
      case .descriptor(let source, let sourceIdentity):
        let currentSource = try LedgerStoreLifecycle.identity(of: source)
        guard LedgerStoreLifecycle.sameFile(currentSource, sourceIdentity),
          try LedgerStoreLifecycle.prefixMatches(
            descriptor, source: source, length: authoredLength)
        else { throw Error.pathChanged }
      case .complete:
        guard try LedgerStoreLifecycle.digest(descriptor) == lastAuthoredState.digest else {
          throw Error.pathChanged
        }
      }
      guard ftruncate(descriptor, 0) == 0, fsync(descriptor) == 0,
        fsync(parentDescriptor) == 0
      else { throw Error.pathChanged }
    }
  }

  private enum ExpectedTemporaryContent {
    case data(Data)
    /// A descriptor the temporary file owns and closes.
    case descriptor(Int32, identity: stat)
    /// A finished copy: the whole file is its last authored state.
    case complete
  }

  static func openPublished(
    at url: URL, expected: stat, contentDigest: String? = nil,
    verifiedFiles: CanonicalLedgerHealth.VerifiedImportGraphs = CanonicalLedgerHealth.verifiedFiles
  ) throws -> LedgerStore {
    do {
      let store = try LedgerStore.openForMutation(
        at: url, expectedIdentity: expected, contentDigest: contentDigest,
        verifiedFiles: verifiedFiles, testing: nil)
      guard store.matchesPinnedInode(expected) else { throw Error.pathChanged }
      return store
    } catch let error as Error { throw error } catch LedgerStore.Error.receiptKeyMissing {
      throw Error.receiptKeyMissing
    } catch let error as LedgerStore.Error {
      if error == .incompatibleCanonicalStore, LedgerStore.receiptKeyDoesNotMatch(at: url) {
        throw Error.receiptKeyMismatch
      }
      throw storageFailure(error) ?? Error.invalidStore
    } catch { throw Error.invalidStore }
  }

  static func storageFailure(_ code: Int32) -> Error? {
    LedgerStore.storageFailure(code).flatMap(storageFailure)
  }

  /// The store failures that say the Mac stopped the open, not that the ledger is damaged.
  static func storageFailure(_ error: LedgerStore.Error) -> Error? {
    switch error {
    case .busy: .busy
    case .storageFull: .storageFull
    case .ioFailure(let code): .ioFailure(code: code)
    default: nil
    }
  }

  static func invoke(_ hook: TestHook?, _ phase: TestPhase) throws {
    do { try hook?(phase) } catch let error as Error { throw error } catch {
      throw Error.interrupted
    }
  }

  static func requireNoCompanions(at url: URL) throws {
    for suffix in ["-journal", "-journal.ledger-atlas-binding", "-wal", "-shm"] {
      var value = stat()
      errno = 0
      guard lstat(url.path + suffix, &value) != 0, errno == ENOENT else {
        throw Error.companionPresent
      }
    }
  }

  static func requireNoCompanions(leaf: String, in parentDescriptor: Int32) throws {
    for suffix in ["-journal", "-journal.ledger-atlas-binding", "-wal", "-shm"] {
      var value = stat()
      errno = 0
      guard
        fstatat(parentDescriptor, leaf + suffix, &value, AT_SYMLINK_NOFOLLOW) != 0,
        errno == ENOENT
      else { throw Error.companionPresent }
    }
  }

  static func captureInactiveCompanions(
    at url: URL, databaseDescriptor: Int32
  ) throws -> InactiveCompanions? {
    try requireInspectableCompanions(at: url, databaseDescriptor: databaseDescriptor)
    return try captureInactiveCompanionFiles(at: url)
  }

  private static func captureInactiveCompanionFiles(at url: URL) throws -> InactiveCompanions? {
    let destination = try Destination(url)
    defer { Darwin.close(destination.parentDescriptor) }
    let journalLeaf = destination.leaf + "-journal"
    let bindingLeaf = journalLeaf + ".ledger-atlas-binding"
    for suffix in ["-wal", "-shm"] {
      guard !entryExists(destination.leaf + suffix, in: destination.parentDescriptor) else {
        throw Error.companionPresent
      }
    }
    let journalExists = entryExists(journalLeaf, in: destination.parentDescriptor)
    let bindingExists = entryExists(bindingLeaf, in: destination.parentDescriptor)
    guard journalExists == bindingExists else { throw Error.companionPresent }
    guard journalExists else { return nil }
    let journal = try openPinnedLeaf(journalLeaf, parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(journal.descriptor) }
    let binding = try openPinnedLeaf(bindingLeaf, parentDescriptor: destination.parentDescriptor)
    defer { Darwin.close(binding.descriptor) }
    guard journal.identity.st_size == 0 else { throw Error.companionPresent }
    try requirePinnedFileStillSafe(
      journal, leaf: journalLeaf, parentDescriptor: destination.parentDescriptor)
    try requirePinnedFileStillSafe(
      binding, leaf: bindingLeaf, parentDescriptor: destination.parentDescriptor)
    return InactiveCompanions(
      journalIdentity: journal.identity, bindingIdentity: binding.identity,
      bindingDigest: binding.contentDigest)
  }

  /// A successfully mutated current store retains an authenticated, empty rollback journal.
  /// The pinned mutation VFS verifies the binding before reusing the journal for a write; this
  /// preflight only admits that inactive shape and still refuses WAL, SHM, hot journals, and
  /// orphan bindings.
  static func requireInspectableCompanions(
    at url: URL, databaseDescriptor: Int32
  ) throws {
    do {
      try LedgerStore.validateInactiveSQLiteCompanions(
        at: url, databaseDescriptor: databaseDescriptor)
    } catch {
      throw Error.companionPresent
    }
  }

  static func requirePath(_ url: URL, matches expected: stat) throws {
    var value = stat()
    guard lstat(url.path, &value) == 0, sameFile(value, expected), safeFile(value) else {
      throw Error.pathChanged
    }
  }

  static func identity(of descriptor: Int32) throws -> stat {
    var value = stat()
    guard fstat(descriptor, &value) == 0 else { throw Error.unsafePath }
    return value
  }

  private static func authoredState(of descriptor: Int32) throws -> AuthoredState {
    try digestedState(descriptor)
  }

  static func safeFile(_ value: stat) -> Bool {
    (value.st_mode & S_IFMT) == S_IFREG && value.st_uid == getuid() && value.st_nlink == 1
      && (value.st_mode & mode_t(0o777)) == mode_t(S_IRUSR | S_IWUSR)
  }

  static func sameInode(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
  }

  static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
    sameContentIdentity(lhs, rhs)
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }

  static func sameContentIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
    sameInode(lhs, rhs) && lhs.st_size == rhs.st_size
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
  }

  static func entryExists(_ leaf: String, in parent: Int32) -> Bool {
    var value = stat()
    errno = 0
    return fstatat(parent, leaf, &value, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
  }

  static func requireNotCancelled() throws {
    guard !Task.isCancelled else { throw Error.interrupted }
  }

  static func reportingPublication<T>(
    _ phase: PublicationPhase, recoveryImageExists: @autoclosure () -> Bool,
    _ operation: () throws -> T
  ) throws -> T {
    do {
      return try operation()
    } catch let error as Error {
      if case .publicationCompleted = error { throw error }
      // The ledger is still as it was, and only this reason says what to do about it.
      if phase == .recoveryPublished, error == .insufficientSpace || error == .publicationFailed {
        throw error
      }
      throw Error.publicationCompleted(
        phase: phase, recoveryImageExists: recoveryImageExists())
    } catch {
      throw Error.publicationCompleted(
        phase: phase, recoveryImageExists: recoveryImageExists())
    }
  }

  static func read(_ descriptor: Int32, maximumBytes: Int = 4_096) throws -> Data {
    let value = try identity(of: descriptor)
    guard value.st_size >= 0, value.st_size <= off_t(maximumBytes) else { throw Error.pathChanged }
    var data = Data(count: Int(value.st_size))
    let count = data.withUnsafeMutableBytes { bytes in
      Darwin.pread(descriptor, bytes.baseAddress, bytes.count, 0)
    }
    guard count == data.count, sameFile(value, try identity(of: descriptor)) else {
      throw Error.pathChanged
    }
    return data
  }

  static func digest(_ descriptor: Int32) throws -> String {
    try digestedState(descriptor).digest
  }

  static func digestedState(_ descriptor: Int32) throws -> AuthoredState {
    let value = try identity(of: descriptor)
    guard safeFile(value) else { throw Error.pathChanged }
    var hasher = SHA256()
    var offset: off_t = 0
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while offset < value.st_size {
      let count = pread(descriptor, &buffer, min(buffer.count, Int(value.st_size - offset)), offset)
      guard count > 0 else { throw Error.pathChanged }
      buffer.withUnsafeBytes { hasher.update(bufferPointer: .init(rebasing: $0[..<count])) }
      offset += off_t(count)
    }
    let retained = try identity(of: descriptor)
    guard safeFile(retained), sameFile(value, retained) else { throw Error.pathChanged }
    return AuthoredState(
      identity: retained,
      digest: CanonicalReceiptDigest.hex(hasher.finalize()))
  }

  static func digest(_ data: Data) -> String {
    CanonicalReceiptDigest.hex(SHA256.hash(data: data))
  }

  static func write(
    _ data: Data, to temporary: TemporaryFile, afterFsync: (() throws -> Void)? = nil
  ) throws {
    try requireTemporaryFileStillSafe(temporary)
    temporary.beginWrite(of: data)
    // beginWrite only records the intended bytes; it does not re-authenticate the descriptor.
    // Recheck the original lifecycle binding immediately before destructive truncation.
    try requireTemporaryFileStillSafe(temporary)
    guard ftruncate(temporary.descriptor, 0) == 0,
      lseek(temporary.descriptor, 0, SEEK_SET) == 0
    else { throw writeFailure(errno, "empty a file") }
    try data.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress else { throw Error.publicationFailed }
      var offset = 0
      while offset < bytes.count {
        let count = Darwin.write(
          temporary.descriptor, base.advanced(by: offset), bytes.count - offset)
        guard count > 0 else { throw writeFailure(errno, "write a file") }
        offset += count
        temporary.recordAuthoredBytes(count)
      }
    }
    guard fsync(temporary.descriptor) == 0 else { throw writeFailure(errno, "sync a file") }
    guard safeFile(try identity(of: temporary.descriptor)) else { throw Error.publicationFailed }
    try afterFsync?()
    try temporary.recordAuthoredState()
  }

  /// Why the scratch copy couldn't be written. A disk that is full or refuses a write says
  /// nothing about the ledger, so only what is left counts as a damaged ledger.
  package static func scratchFailure(_ code: Int32) -> Error {
    switch code & 0xff {
    case SQLITE_FULL: return .insufficientSpace
    case SQLITE_IOERR:
      #if canImport(os)
        log.error("could not write the upgraded copy: SQLite error \(code)")
      #endif
      return .publicationFailed
    default: return .invalidStore
    }
  }

  /// Sets aside `size` bytes for a file before they are written. Without this, macOS takes the
  /// writes, finds no room for them when the file is synced, and calls that an input/output
  /// error (EIO, seen with 3.8 GB said to be free), which doesn't tell a full disk from a broken
  /// one. A disk that can't set space aside is written to as before.
  private static func reserveSpace(_ size: off_t, for descriptor: Int32) throws {
    #if os(macOS)
      guard size > 0 else { return }
      var store = fstore_t(
        fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
        fst_length: size, fst_bytesalloc: 0)
      guard fcntl(descriptor, F_PREALLOCATE, &store) == -1 else { return }
      let code = errno
      if code == ENOSPC || code == EDQUOT { throw writeFailure(code, "set space aside") }
    #endif
  }

  /// A disk that filled up while a copy was written is said as such.
  /// The step and the system's error number go to the Mac's log, which is the only place that
  /// keeps them. Neither names a file.
  package static func writeFailure(_ code: Int32, _ step: StaticString = "write") -> Error {
    #if canImport(os)
      log.error("could not \(String(describing: step), privacy: .public): error \(code)")
    #endif
    return code == ENOSPC || code == EDQUOT ? .insufficientSpace : .publicationFailed
  }

  static func copy(_ source: Int32, to temporary: TemporaryFile) throws {
    try requireTemporaryFileStillSafe(temporary)
    try temporary.beginCopy(from: source)
    // The copy source is authenticated as data is consumed, while this check protects the
    // destination from a last-moment rename or inode repurpose before truncation.
    try requireTemporaryFileStillSafe(temporary)
    guard ftruncate(temporary.descriptor, 0) == 0,
      lseek(temporary.descriptor, 0, SEEK_SET) == 0
    else { throw writeFailure(errno, "empty a file") }
    try reserveSpace(try identity(of: source).st_size, for: temporary.descriptor)
    var offset: off_t = 0
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while true {
      let count = pread(source, &buffer, buffer.count, offset)
      guard count >= 0 else { throw writeFailure(errno, "read the copied file") }
      if count == 0 { break }
      var written = 0
      while written < count {
        let result = buffer.withUnsafeBytes {
          Darwin.write(
            temporary.descriptor, $0.baseAddress!.advanced(by: written), count - written)
        }
        guard result > 0 else { throw writeFailure(errno, "write a copy") }
        written += result
        temporary.recordAuthoredBytes(result)
      }
      offset += off_t(count)
    }
    guard fsync(temporary.descriptor) == 0 else { throw writeFailure(errno, "sync a copy") }
    guard safeFile(try identity(of: temporary.descriptor)) else {
      throw Error.publicationFailed
    }
    try temporary.recordAuthoredState()
    temporary.finishCopy()
  }

  static func filesEqual(_ lhs: Int32, _ rhs: Int32) -> Bool {
    guard let left = try? identity(of: lhs), let right = try? identity(of: rhs),
      left.st_size == right.st_size
    else { return false }
    var offset: off_t = 0
    var leftBuffer = [UInt8](repeating: 0, count: 64 * 1_024)
    var rightBuffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while offset < left.st_size {
      let amount = min(leftBuffer.count, Int(left.st_size - offset))
      let leftCount = pread(lhs, &leftBuffer, amount, offset)
      let rightCount = pread(rhs, &rightBuffer, amount, offset)
      guard leftCount == amount, rightCount == amount,
        memcmp(leftBuffer, rightBuffer, amount) == 0
      else { return false }
      offset += off_t(amount)
    }
    return true
  }

  private static func prefixMatches(_ descriptor: Int32, expected: Data, length: Int) throws -> Bool
  {
    guard length >= 0, length <= expected.count else { return false }
    var offset = 0
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while offset < length {
      let amount = min(buffer.count, length - offset)
      let count = pread(descriptor, &buffer, amount, off_t(offset))
      guard count == amount else { return false }
      let matches = expected.withUnsafeBytes { bytes in
        memcmp(buffer, bytes.baseAddress!.advanced(by: offset), amount) == 0
      }
      guard matches else { return false }
      offset += amount
    }
    return true
  }

  private static func prefixMatches(_ descriptor: Int32, source: Int32, length: Int) throws -> Bool
  {
    guard length >= 0 else { return false }
    var offset = 0
    var leftBuffer = [UInt8](repeating: 0, count: 64 * 1_024)
    var rightBuffer = [UInt8](repeating: 0, count: 64 * 1_024)
    while offset < length {
      let amount = min(leftBuffer.count, length - offset)
      let leftCount = pread(descriptor, &leftBuffer, amount, off_t(offset))
      let rightCount = pread(source, &rightBuffer, amount, off_t(offset))
      guard leftCount == amount, rightCount == amount,
        memcmp(leftBuffer, rightBuffer, amount) == 0
      else { return false }
      offset += amount
    }
    return true
  }
}
