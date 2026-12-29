import CSQLite
import Foundation
import LedgerCore

// MARK: - Receipt attachments (schema v13, LA-041; bytes that can go since v14, #120)

extension LedgerStore {
  /// Stores a receipt in the ledger. The media type comes from the bytes, never the caller.
  /// Adding the same image again from the same origin returns the stored receipt and, when
  /// `transactionID` is given, links it there. One that was removed comes back.
  @discardableResult
  public func addReceipt(
    _ bytes: Data, origin: LedgerOrigin, linkedTo transactionID: String? = nil,
    createdAt: UTCInstant
  ) throws -> LedgerReceiptAttachment {
    guard !bytes.isEmpty, bytes.count <= LedgerReceiptAttachment.maximumBytes,
      let mediaType = LedgerReceiptAttachment.MediaType(sniffing: bytes)
    else { throw Error.unsupportedReceipt }
    let sha256 = LedgerReceiptAttachment.digest(bytes)
    let attachment = try LedgerReceiptAttachment(
      id: LedgerReceiptAttachment.id(origin: origin, sha256: sha256),
      transactionID: transactionID, sha256: sha256, byteCount: bytes.count,
      mediaType: mediaType, origin: origin, createdAt: createdAt)
    var stored = attachment
    _ = try mutate { _ in
      if let existing = try Self.loadReceiptAttachments(on: database).first(where: {
        $0.id == attachment.id
      }) {
        guard existing.lifecycle == .active else {
          stored = try Self.bringBackReceipt(
            existing, bytes: bytes, linkedTo: transactionID, on: database)
          return try Self.placeholderResult(origin: origin)
        }
        stored = existing
        guard let transactionID, existing.transactionID != transactionID else {
          return try Self.placeholderResult(origin: origin, status: .unchanged)
        }
        stored = try Self.relinkReceipt(existing, to: transactionID, on: database)
        return try Self.placeholderResult(origin: origin)
      }
      if let transactionID { try Self.ensureReceiptTarget(transactionID, on: database) }
      try Self.insertReceipt(attachment, bytes: bytes, on: database)
      try Self.requireReceiptBudget(on: database)
      return try Self.placeholderResult(origin: origin)
    }
    return stored
  }

  /// Links a receipt to a transaction, or unlinks it with nil. The target may be a ledger
  /// transaction (deleted ones included), an imported event or an imported transfer.
  public func linkReceipt(_ attachmentID: String, to transactionID: String?) throws {
    _ = try mutate { _ in
      guard
        let existing = try Self.loadReceiptAttachments(on: database).first(where: {
          $0.id == attachmentID
        })
      else { throw Error.incompatibleCanonicalStore }
      guard existing.lifecycle == .active else { throw Error.receiptRemoved }
      if existing.transactionID == transactionID {
        return try Self.placeholderResult(origin: existing.origin, status: .unchanged)
      }
      _ = try Self.relinkReceipt(existing, to: transactionID, on: database)
      return try Self.placeholderResult(origin: existing.origin)
    }
  }

  /// Removes a receipt and erases its bytes from the file. What it was (its size, its sha256 and
  /// the entry it belonged to) stays.
  public func tombstoneReceipt(_ attachmentID: String) throws {
    _ = try mutate { _ in
      guard
        let existing = try Self.loadReceiptAttachments(on: database).first(where: {
          $0.id == attachmentID
        })
      else { throw Error.incompatibleCanonicalStore }
      if existing.lifecycle == .tombstoned {
        return try Self.placeholderResult(origin: existing.origin, status: .unchanged)
      }
      try Self.run(
        "UPDATE main.ledger_receipt_attachment SET lifecycle=?, bytes=x'' WHERE attachment_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(attachmentID)],
        on: database)
      return try Self.placeholderResult(origin: existing.origin)
    }
  }

  /// Receipts removed by an earlier version, which kept their bytes.
  public func removedReceiptsStillStored() throws -> (count: Int, byteCount: Int) {
    guard
      let count = Self.scalarInt(
        "SELECT count(*) FROM main.ledger_receipt_attachment WHERE \(Self.removedButStored)",
        on: database),
      let bytes = Self.scalarInt(
        "SELECT coalesce(sum(byte_count), 0) FROM main.ledger_receipt_attachment WHERE \(Self.removedButStored)",
        on: database)
    else { throw Error.incompatibleCanonicalStore }
    return (count, bytes)
  }

  /// Erases the bytes of every receipt removed by an earlier version.
  public func eraseRemovedReceipts() throws {
    guard try removedReceiptsStillStored().count > 0 else { return }
    _ = try mutate { _ in
      try Self.run(
        "UPDATE main.ledger_receipt_attachment SET bytes=x'' WHERE \(Self.removedButStored)",
        values: [], on: database)
      return try Self.placeholderResult(origin: .macNative())
    }
  }

  /// SQLite leaves deleted content in the free pages of the file unless told to overwrite it. Set
  /// for every connection that writes: moving a receipt to another entry already frees its pages.
  static func overwriteDeletedContent(on database: OpaquePointer) throws {
    guard scalarInt("PRAGMA secure_delete=ON", on: database) == 1 else {
      throw Error.incompatibleCanonicalStore
    }
  }

  private static let removedButStored = "lifecycle='tombstoned' AND length(bytes)>0"

  /// Every receipt's metadata, without the bytes.
  public func receiptAttachments() throws -> [LedgerReceiptAttachment] {
    try Self.loadReceiptAttachments(on: database)
  }

  /// One receipt's bytes, checked against its stored sha256. Throws `receiptRemoved` once they
  /// have been erased.
  public func receiptBytes(_ attachmentID: String) throws -> Data {
    guard let data = try storedReceiptBytes(attachmentID) else { throw Error.receiptRemoved }
    return data
  }

  /// One receipt's bytes, or nil once they have been erased.
  package func storedReceiptBytes(_ attachmentID: String) throws -> Data? {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT bytes, sha256 FROM main.ledger_receipt_attachment WHERE attachment_id=?", -1,
        &statement, nil) == SQLITE_OK, let statement
    else { throw Error.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard Self.bind(.text(attachmentID), to: statement, at: 1),
      sqlite3_step(statement) == SQLITE_ROW,
      sqlite3_column_type(statement, 0) == SQLITE_BLOB
    else { throw Error.incompatibleCanonicalStore }
    let count = Int(sqlite3_column_bytes(statement, 0))
    guard count > 0 else { return nil }
    guard let pointer = sqlite3_column_blob(statement, 0) else {
      throw Error.incompatibleCanonicalStore
    }
    let data = Data(bytes: pointer, count: count)
    guard LedgerReceiptAttachment.digest(data) == Self.text(statement, column: 1) else {
      throw Error.incompatibleCanonicalStore
    }
    return data
  }

  /// Writes a receipt as it stands, erased ones included, into a ledger that lacks it.
  static func insertReceipt(
    _ receipt: LedgerReceiptAttachment, bytes: Data?, on database: OpaquePointer
  ) throws {
    guard bytes != nil || receipt.lifecycle == .tombstoned else {
      throw Error.incompatibleCanonicalStore
    }
    try ensureOrigin(receipt.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_receipt_attachment(
        attachment_id, transaction_id, sha256, byte_count, media_type, bytes, origin_id,
        created_at_milliseconds, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      values: [
        .text(receipt.id), .optionalText(receipt.transactionID), .text(receipt.sha256),
        .int(receipt.byteCount), .text(receipt.mediaType.rawValue), .blob(bytes ?? Data()),
        .text(receipt.origin.id), .int64(receipt.createdAt.epochMilliseconds),
        .text(receipt.lifecycle.rawValue),
      ], on: database)
  }

  /// The total is checked inside the transaction that adds to it, so two adds can't race past it.
  private static func requireReceiptBudget(on database: OpaquePointer) throws {
    guard receiptBytesTotal(on: database) <= LedgerReceiptAttachment.maximumTotalBytes
    else { throw Error.unsupportedReceipt }
  }

  /// A removed receipt whose file is added again. It keeps the entry it belonged to unless the
  /// caller names another.
  private static func bringBackReceipt(
    _ removed: LedgerReceiptAttachment, bytes: Data, linkedTo transactionID: String?,
    on database: OpaquePointer
  ) throws -> LedgerReceiptAttachment {
    // What was kept about a removed image can't be checked until the image is back. A row from an
    // edited package may say it is something else, and a ledger holding that would never open.
    guard removed.matches(bytes) else { throw Error.unsupportedReceipt }
    if let transactionID { try ensureReceiptTarget(transactionID, on: database) }
    let link = transactionID ?? removed.transactionID
    try run(
      "UPDATE main.ledger_receipt_attachment SET lifecycle=?, bytes=?, transaction_id=? WHERE attachment_id=?",
      values: [
        .text(LedgerLifecycleState.active.rawValue), .blob(bytes), .optionalText(link),
        .text(removed.id),
      ], on: database)
    try requireReceiptBudget(on: database)
    return try LedgerReceiptAttachment(
      id: removed.id, transactionID: link, sha256: removed.sha256, byteCount: removed.byteCount,
      mediaType: removed.mediaType, origin: removed.origin, createdAt: removed.createdAt)
  }

  private static func relinkReceipt(
    _ existing: LedgerReceiptAttachment, to transactionID: String?, on database: OpaquePointer
  ) throws -> LedgerReceiptAttachment {
    if let transactionID { try ensureReceiptTarget(transactionID, on: database) }
    try run(
      "UPDATE main.ledger_receipt_attachment SET transaction_id=? WHERE attachment_id=?",
      values: [.optionalText(transactionID), .text(existing.id)], on: database)
    return try LedgerReceiptAttachment(
      id: existing.id, transactionID: transactionID, sha256: existing.sha256,
      byteCount: existing.byteCount, mediaType: existing.mediaType, origin: existing.origin,
      createdAt: existing.createdAt, lifecycle: existing.lifecycle)
  }

  private static func ensureReceiptTarget(_ transactionID: String, on database: OpaquePointer)
    throws
  {
    guard CanonicalIdentifier.isValid(transactionID) else {
      throw Error.incompatibleCanonicalStore
    }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        """
        SELECT 1 FROM main.ledger_transaction WHERE transaction_id=?1
        UNION ALL SELECT 1 FROM main.economic_event WHERE event_id=?1
        UNION ALL SELECT 1 FROM main.economic_event_transfer WHERE transfer_id=?1
        """, -1, &statement, nil) == SQLITE_OK, let statement
    else { throw Error.incompatibleCanonicalStore }
    defer { sqlite3_finalize(statement) }
    guard bind(.text(transactionID), to: statement, at: 1),
      sqlite3_step(statement) == SQLITE_ROW
    else { throw Error.incompatibleCanonicalStore }
  }

  static func receiptBytesTotal(on database: OpaquePointer) -> Int {
    scalarInt(
      "SELECT coalesce(sum(length(bytes)), 0) FROM main.ledger_receipt_attachment",
      on: database) ?? Int.max
  }

  static func loadReceiptAttachments(on database: OpaquePointer) throws
    -> [LedgerReceiptAttachment]
  {
    try load(
      sql:
        "SELECT r.attachment_id, r.transaction_id, r.sha256, r.byte_count, r.media_type, o.origin_id, o.label, o.provenance_id, r.created_at_milliseconds, r.lifecycle FROM main.ledger_receipt_attachment r JOIN main.ledger_origin o ON o.origin_id=r.origin_id ORDER BY r.created_at_milliseconds, r.attachment_id",
      on: database
    ) { row in
      guard let byteCount = Int(row[3]), let created = Int64(row[8]),
        let mediaType = LedgerReceiptAttachment.MediaType(rawValue: row[4])
      else { throw Error.incompatibleCanonicalStore }
      return try LedgerReceiptAttachment(
        id: row[0], transactionID: row[1].isEmpty ? nil : row[1], sha256: row[2],
        byteCount: byteCount, mediaType: mediaType,
        origin: LedgerOrigin(id: row[5], label: row[6], provenanceID: row[7].isEmpty ? nil : row[7]),
        createdAt: UTCInstant(epochMilliseconds: created),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[9]))
    }
  }
}
