import CSQLite
import CryptoKit
import Foundation
import LedgerCore

/// Checksums and 1:1 backups.
extension LedgerStore {
  public func semanticChecksum() throws -> String {
    try Self.execute("BEGIN", on: database)
    do {
      let result = try Self.canonicalChecksum(database)
      try Self.execute("COMMIT", on: database)
      return result
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  /// Publish an exact plaintext copy of the ledger with mode 0600.
  ///
  /// The copy is assembled and validated in the app's temporary folder, then written to
  /// `destination` with an exclusive create. Nothing else is created next to `destination`,
  /// because the App Sandbox only lets the app write the one file the person picked.
  /// - Returns: the lowercase SHA-256 hex digest of the published bytes.
  @discardableResult
  public func backupCanonicalDatabase(to destination: URL) throws -> String {
    try backupCanonicalDatabase(to: destination, testing: nil)
  }

  @discardableResult
  package func backupCanonicalDatabase(
    to destination: URL, staging stagingDirectory: URL? = nil,
    testing backupTestHook: BackupTestHook?
  ) throws -> String {
    guard destination.isFileURL, destination.path.hasPrefix("/") else {
      throw Error.incompatibleCanonicalStore
    }
    let stagingURL = (stagingDirectory ?? FileManager.default.temporaryDirectory)
      .resolvingSymlinksInPath()
    guard stagingURL.isFileURL, stagingURL.path.hasPrefix("/") else {
      throw Error.incompatibleCanonicalStore
    }
    try validateBoundPath()
    let parentURL = destination.deletingLastPathComponent()
    let leaf = destination.lastPathComponent
    // A save panel grants just the file. Search lets us bind the folder for openat,
    // identity checks, cleanup and fsync without asking to read its contents.
    let parentDescriptor = Darwin.open(
      parentURL.path, O_SEARCH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard parentDescriptor >= 0, !leaf.isEmpty, leaf != ".", leaf != ".." else {
      if parentDescriptor >= 0 { Darwin.close(parentDescriptor) }
      throw Error.incompatibleCanonicalStore
    }
    defer { Darwin.close(parentDescriptor) }
    let stagingDescriptor = Darwin.open(
      stagingURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard stagingDescriptor >= 0 else { throw Error.incompatibleCanonicalStore }
    defer { Darwin.close(stagingDescriptor) }
    let temporaryLeaf = ".ledger-atlas-backup-\(UUID().uuidString).tmp"
    let descriptor = Darwin.openat(
      stagingDescriptor, temporaryLeaf,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard descriptor >= 0 else { throw Self.fileFailure(errno) }
    guard fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var createdIdentity = stat()
    guard fstat(descriptor, &createdIdentity) == 0, Self.isSafeCanonicalFile(createdIdentity) else {
      Darwin.close(descriptor)
      throw Error.incompatibleCanonicalStore
    }
    var published = false
    // What this backup has written to the temporary file so far. Anything else found there is
    // someone else's and is never deleted.
    var copied = BackupContent()
    defer {
      if !published,
        Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf),
        Self.matches(descriptor, copied),
        Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
      {
        _ = ftruncate(descriptor, 0)
        _ = fsync(descriptor)
        if Self.backupTemporaryIsBound(
          descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
        {
          _ = unlinkat(stagingDescriptor, temporaryLeaf, 0)
        }
        _ = fsync(stagingDescriptor)
      }
      Darwin.close(descriptor)
    }
    try backupTestHook?(.afterTemporaryFileCreated)
    var retainedEmptyIdentity = stat()
    var emptyAtPath = stat()
    guard fstat(descriptor, &retainedEmptyIdentity) == 0,
      Self.sameFile(createdIdentity, retainedEmptyIdentity),
      fstatat(stagingDescriptor, temporaryLeaf, &emptyAtPath, AT_SYMLINK_NOFOLLOW) == 0,
      Self.sameFile(retainedEmptyIdentity, emptyAtPath),
      Self.isSafeCanonicalFile(retainedEmptyIdentity)
    else { throw Error.incompatibleCanonicalStore }

    // One read transaction covers the checksum and the copy, so both see the same ledger.
    let expectedChecksum: String
    try Self.execute("BEGIN", on: database)
    do {
      expectedChecksum = try Self.canonicalChecksum(database)
      try Self.copyDatabase(database, to: descriptor, copied: &copied)
      try Self.execute("COMMIT", on: database)
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
    guard fsync(descriptor) == 0 else { throw Self.fileFailure(errno) }
    guard fstat(descriptor, &createdIdentity) == 0,
      createdIdentity.st_size == copied.byteCount, Self.isSafeCanonicalFile(createdIdentity)
    else {
      throw Error.incompatibleCanonicalStore
    }
    let validationDatabase = try Self.openReadOnlyDatabase(descriptor)
    do {
      try Self.validateCanonicalSchema(on: validationDatabase)
      try CanonicalLedgerHealth.validate(
        validationDatabase,
        trustKey: try self.url.flatMap {
          try LedgerReceiptTrust.key(for: $0, create: false)
        })
      guard try Self.canonicalChecksum(validationDatabase) == expectedChecksum else {
        throw Error.incompatibleCanonicalStore
      }
      sqlite3_close(validationDatabase)
    } catch {
      let failure = Self.reported(error, on: validationDatabase)
      sqlite3_close(validationDatabase)
      throw failure
    }
    try backupTestHook?(.afterTemporaryFileValidated)
    var retainedValidatedIdentity = stat()
    var validatedAtPath = stat()
    guard fstat(descriptor, &retainedValidatedIdentity) == 0,
      Self.sameFile(createdIdentity, retainedValidatedIdentity),
      retainedValidatedIdentity.st_size == copied.byteCount,
      fstatat(stagingDescriptor, temporaryLeaf, &validatedAtPath, AT_SYMLINK_NOFOLLOW) == 0,
      Self.sameFile(retainedValidatedIdentity, validatedAtPath),
      Self.matches(descriptor, copied)
    else { throw Error.incompatibleCanonicalStore }
    try backupTestHook?(.beforeDestinationPublication)
    let publishedIdentity = try Self.publishBackupCopy(
      descriptor, createdIdentity: createdIdentity, stagingDescriptor: stagingDescriptor,
      parentDescriptor: parentDescriptor, temporaryLeaf: temporaryLeaf, destinationLeaf: leaf,
      content: copied, testing: backupTestHook)
    guard
      Self.backupTemporaryIsBound(
        descriptor, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
        temporaryLeaf: temporaryLeaf)
    else { throw Error.backupPublicationCompleted }
    guard unlinkat(stagingDescriptor, temporaryLeaf, 0) == 0, fsync(stagingDescriptor) == 0 else {
      throw Error.backupPublicationCompleted
    }
    published = true
    do {
      try backupTestHook?(.afterDestinationPublished)
      guard
        Self.backupDestinationIsBound(
          parentDescriptor, leaf: leaf, expectedIdentity: publishedIdentity),
        fsync(parentDescriptor) == 0
      else { throw Error.backupPublicationCompleted }
      try Self.validatePath(destination, matches: publishedIdentity)
      try validateBoundPath()
    } catch {
      throw Error.backupPublicationCompleted
    }
    return copied.digest
  }

  /// The bytes a backup has written: how many, and their SHA-256.
  struct BackupContent {
    private(set) var byteCount: Int64 = 0
    private var hasher = SHA256()

    var digest: String {
      hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    mutating func append(_ bytes: UnsafeRawBufferPointer) {
      hasher.update(bufferPointer: bytes)
      byteCount += Int64(bytes.count)
    }
  }

  /// Copies the open database to `descriptor` a megabyte at a time, so backing up a ledger of
  /// a gigabyte doesn't need a gigabyte of memory (#189). It reads through SQLite's own open
  /// file: opening the ledger a second time, and closing it, would drop SQLite's locks on it.
  /// The caller holds a read transaction, under which the file is exactly the committed ledger.
  private static func copyDatabase(
    _ database: OpaquePointer, to descriptor: Int32, copied: inout BackupContent
  ) throws {
    func write(_ bytes: UnsafeRawBufferPointer) throws {
      var offset = 0
      while offset < bytes.count {
        let written = Darwin.write(
          descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        guard written > 0 else { throw fileFailure(errno) }
        copied.append(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + written)]))
        offset += written
      }
    }
    var file: UnsafeMutablePointer<sqlite3_file>?
    guard
      sqlite3_file_control(database, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK,
      let file, let methods = file.pointee.pMethods, let read = methods.pointee.xRead,
      let fileSize = methods.pointee.xFileSize
    else {
      // A ledger in memory has no file; tests use one.
      var count: sqlite3_int64 = 0
      guard let bytes = sqlite3_serialize(database, "main", &count, 0), count > 0 else {
        throw Error.incompatibleCanonicalStore
      }
      defer { sqlite3_free(bytes) }
      return try write(UnsafeRawBufferPointer(start: bytes, count: Int(count)))
    }
    var size: sqlite3_int64 = 0
    guard fileSize(file, &size) == SQLITE_OK, size > 0 else {
      throw Error.incompatibleCanonicalStore
    }
    let chunk = 1 << 20
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
    defer { buffer.deallocate() }
    var offset: sqlite3_int64 = 0
    while offset < size {
      let amount = Int(min(sqlite3_int64(chunk), size - offset))
      let status = read(file, buffer.baseAddress, Int32(amount), offset)
      guard status == SQLITE_OK else {
        throw storageFailure(status) ?? .incompatibleCanonicalStore
      }
      try write(UnsafeRawBufferPointer(rebasing: buffer[..<amount]))
      offset += sqlite3_int64(amount)
    }
  }

  private static func backupTemporaryIsBound(
    _ descriptor: Int32, createdIdentity: stat, parentDescriptor: Int32, temporaryLeaf: String
  ) -> Bool {
    var retained = stat()
    var atPath = stat()
    return fstat(descriptor, &retained) == 0
      && sameInode(retained, createdIdentity)
      && isSafeCanonicalFile(retained)
      && fstatat(parentDescriptor, temporaryLeaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0
      && sameFile(retained, atPath)
      && isSafeCanonicalFile(atPath)
  }

  private static func backupDestinationIsBound(
    _ parentDescriptor: Int32, leaf: String, expectedIdentity: stat
  ) -> Bool {
    var atPath = stat()
    return fstatat(parentDescriptor, leaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0
      && isSafeCanonicalFile(atPath) && sameFile(atPath, expectedIdentity)
  }

  /// Publish a backup by copying bytes from the authenticated temporary descriptor. The final
  /// destination never consumes a replacement that appeared at the temporary pathname.
  private static func publishBackupCopy(
    _ source: Int32, createdIdentity: stat, stagingDescriptor: Int32, parentDescriptor: Int32,
    temporaryLeaf: String, destinationLeaf: String, content: BackupContent,
    testing backupTestHook: BackupTestHook?
  ) throws -> stat {
    guard
      backupTemporaryIsBound(
        source, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
        temporaryLeaf: temporaryLeaf)
    else { throw Error.incompatibleCanonicalStore }
    let destination = Darwin.openat(
      parentDescriptor, destinationLeaf,
      O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
      mode_t(S_IRUSR | S_IWUSR))
    guard destination >= 0 else {
      let code = errno
      throw code == EEXIST ? Error.backupDestinationExists : fileFailure(code)
    }
    var destinationIdentity = stat()
    guard fstat(destination, &destinationIdentity) == 0,
      isSafeCanonicalFile(destinationIdentity)
    else {
      Darwin.close(destination)
      _ = unlinkat(parentDescriptor, destinationLeaf, 0)
      _ = fsync(parentDescriptor)
      throw Error.incompatibleCanonicalStore
    }
    do {
      var sourceIdentity = stat()
      guard fstat(source, &sourceIdentity) == 0, isSafeCanonicalFile(sourceIdentity),
        sourceIdentity.st_size == off_t(content.byteCount)
      else { throw Error.incompatibleCanonicalStore }
      var offset: off_t = 0
      var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
      while offset < sourceIdentity.st_size {
        let amount = min(buffer.count, Int(sourceIdentity.st_size - offset))
        let readCount = pread(source, &buffer, amount, offset)
        guard readCount == amount else { throw Error.incompatibleCanonicalStore }
        var written = 0
        while written < amount {
          let count = buffer.withUnsafeBytes {
            Darwin.write(destination, $0.baseAddress!.advanced(by: written), amount - written)
          }
          guard count > 0 else { throw fileFailure(errno) }
          written += count
        }
        offset += off_t(amount)
      }
      guard fsync(destination) == 0 else { throw fileFailure(errno) }
      guard
        backupTemporaryIsBound(
          source, createdIdentity: createdIdentity, parentDescriptor: stagingDescriptor,
          temporaryLeaf: temporaryLeaf)
      else { throw Error.incompatibleCanonicalStore }
      try backupTestHook?(.afterDestinationCopyBeforeValidation)
      guard matches(destination, content) else { throw Error.incompatibleCanonicalStore }
      destinationIdentity = try destinationIdentityOf(destination)
      guard isSafeCanonicalFile(destinationIdentity),
        backupDestinationIsBound(
          parentDescriptor, leaf: destinationLeaf, expectedIdentity: destinationIdentity),
        fsync(parentDescriptor) == 0
      else { throw Error.incompatibleCanonicalStore }
      Darwin.close(destination)
      return destinationIdentity
    } catch {
      var atPath = stat()
      if fstatat(parentDescriptor, destinationLeaf, &atPath, AT_SYMLINK_NOFOLLOW) == 0,
        sameInode(atPath, destinationIdentity)
      {
        _ = unlinkat(parentDescriptor, destinationLeaf, 0)
        _ = fsync(parentDescriptor)
      }
      Darwin.close(destination)
      throw error
    }
  }

  private static func destinationIdentityOf(_ descriptor: Int32) throws -> stat {
    var value = stat()
    guard fstat(descriptor, &value) == 0 else { throw Error.incompatibleCanonicalStore }
    return value
  }

  /// Whether the file holds exactly `content`, and did not change while it was read.
  static func matches(_ descriptor: Int32, _ content: BackupContent) -> Bool {
    var before = stat()
    guard fstat(descriptor, &before) == 0, isSafeCanonicalFile(before),
      before.st_size == off_t(content.byteCount)
    else { return false }
    var found = BackupContent()
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
    defer { buffer.deallocate() }
    while found.byteCount < content.byteCount {
      let amount = min(buffer.count, Int(content.byteCount - found.byteCount))
      guard pread(descriptor, buffer.baseAddress, amount, off_t(found.byteCount)) == amount else {
        return false
      }
      found.append(UnsafeRawBufferPointer(rebasing: buffer[..<amount]))
    }
    var after = stat()
    return found.digest == content.digest && fstat(descriptor, &after) == 0
      && sameFile(before, after)
  }

  package static func canonicalChecksum(
    _ database: OpaquePointer, queries: [String] = CanonicalLedgerSchema.checksumQueries
  ) throws -> String {
    var hasher = SHA256()
    updateChecksum(&hasher, Data("ledger-atlas/canonical-checksum/v1".utf8))
    for sql in queries {
      updateChecksum(&hasher, Data(sql.utf8))
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
        let statement
      else { throw Error.incompatibleCanonicalStore }
      defer { sqlite3_finalize(statement) }
      while true {
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { break }
        guard result == SQLITE_ROW else { throw Error.incompatibleCanonicalStore }
        for column in 0..<sqlite3_column_count(statement) {
          switch sqlite3_column_type(statement, column) {
          case SQLITE_NULL:
            updateChecksum(&hasher, Data([0]))
          case SQLITE_INTEGER:
            updateChecksum(&hasher, Data([1]))
            updateChecksum(
              &hasher, Data(String(sqlite3_column_int64(statement, column)).utf8))
          case SQLITE_TEXT:
            updateChecksum(&hasher, Data([2]))
            let count = Int(sqlite3_column_bytes(statement, column))
            if count == 0 {
              updateChecksum(&hasher, Data())
            } else if let bytes = sqlite3_column_text(statement, column) {
              updateChecksum(&hasher, Data(bytes: bytes, count: count))
            } else {
              throw Error.incompatibleCanonicalStore
            }
          case SQLITE_BLOB:
            updateChecksum(&hasher, Data([3]))
            let count = Int(sqlite3_column_bytes(statement, column))
            if count == 0 {
              updateChecksum(&hasher, Data())
            } else if let bytes = sqlite3_column_blob(statement, column) {
              updateChecksum(&hasher, Data(bytes: bytes, count: count))
            } else {
              throw Error.incompatibleCanonicalStore
            }
          default:
            throw Error.incompatibleCanonicalStore
          }
        }
      }
    }
    return CanonicalReceiptDigest.hex(hasher.finalize())
  }

  private static func updateChecksum(_ hasher: inout SHA256, _ data: Data) {
    var length = UInt64(data.count).bigEndian
    withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
    hasher.update(data: data)
  }
}
