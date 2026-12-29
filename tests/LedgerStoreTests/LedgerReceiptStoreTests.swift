import CSQLite
import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: the "images" are tiny made-up byte strings with real file signatures.

private func memoryStore() throws -> (LedgerStore, OpaquePointer) {
  var database: OpaquePointer?
  guard sqlite3_open(":memory:", &database) == SQLITE_OK, let database else {
    throw LedgerStore.Error.incompatibleCanonicalStore
  }
  for statement in CanonicalLedgerSchema.creationStatements {
    guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
      throw LedgerStore.Error.incompatibleCanonicalStore
    }
  }
  guard
    sqlite3_exec(
      database, "PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)", nil, nil, nil)
      == SQLITE_OK,
    sqlite3_exec(
      database,
      "INSERT INTO ledger_meta(key, value) VALUES('schema_version', '\(CanonicalLedgerSchema.version)'), ('ledger_identity', 'ledger-atlas-canonical'), ('schema_fingerprint', '\(CanonicalLedgerSchema.fingerprint)')",
      nil, nil, nil) == SQLITE_OK
  else { throw LedgerStore.Error.incompatibleCanonicalStore }
  return (try LedgerStore(takingOwnershipOfValidatedCanonicalDatabase: database), database)
}

private let origin = try! LedgerOrigin(id: String(repeating: "7", count: 64), label: "synthetic")
private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array("synthetic-png".utf8))
private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array("synthetic-jpeg".utf8))
private let pdf = Data("%PDF-1.7 synthetic".utf8)
private let heic = Data([0, 0, 0, 0x18] + Array("ftypheic".utf8) + Array("synthetic".utf8))
private let at = UTCInstant(epochMilliseconds: 1_780_000_000_000)

private func expense(_ app: LedgerApplication) throws -> LedgerTransactionRevision {
  let wallet = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "a", count: 64)),
    name: "Wallet", currencyUnit: "INR", origin: origin)
  try app.createAccount(wallet)
  return try app.createTransaction(
    idempotencyKey: String(repeating: "b", count: 64),
    draft: LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: wallet.id, direction: .decrease,
          amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal("120")))
      ], categoryID: nil, kind: .expense,
      occurredAt: SourceTemporal(
        resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 9, day: 3)),
        in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .day),
      origin: origin),
    createdAt: at)
}

@Test func receiptMediaTypeComesFromTheBytes() {
  #expect(LedgerReceiptAttachment.MediaType(sniffing: png) == .png)
  #expect(LedgerReceiptAttachment.MediaType(sniffing: jpeg) == .jpeg)
  #expect(LedgerReceiptAttachment.MediaType(sniffing: pdf) == .pdf)
  #expect(LedgerReceiptAttachment.MediaType(sniffing: heic) == .heic)
  #expect(LedgerReceiptAttachment.MediaType(sniffing: Data("GIF89a".utf8)) == nil)
  #expect(LedgerReceiptAttachment.MediaType(sniffing: Data()) == nil)
}

@Test func receiptsAreStoredExactlyLinkedAndErasedWhenRemoved() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  let transaction = try expense(app)

  let receipt = try store.addReceipt(png, origin: origin, createdAt: at)
  #expect(receipt.mediaType == .png)
  #expect(receipt.transactionID == nil)  // unresolved until linked
  #expect(receipt.sha256 == LedgerReceiptAttachment.digest(png))
  #expect(try store.receiptBytes(receipt.id) == png)

  // Adding the same image again is the same receipt; giving a target links it.
  let again = try store.addReceipt(png, origin: origin, linkedTo: transaction.transactionID, createdAt: at)
  #expect(again.id == receipt.id)
  #expect(try store.receiptAttachments().map(\.transactionID) == [transaction.transactionID])

  // A link may stay on a deleted transaction.
  _ = try app.tombstoneTransaction(
    transactionID: transaction.transactionID, expectedCurrentRevisionID: transaction.id,
    createdAt: UTCInstant(epochMilliseconds: at.epochMilliseconds + 1))
  #expect(try store.receiptAttachments().first?.transactionID == transaction.transactionID)
  try store.linkReceipt(receipt.id, to: nil)
  #expect(try store.receiptAttachments().first?.transactionID == nil)

  try store.tombstoneReceipt(receipt.id)
  #expect(try store.receiptAttachments().first?.lifecycle == .tombstoned)
  // #120: removing a photo erases it; the row stays, so the ledger still knows it was there.
  #expect(throws: LedgerStore.Error.receiptRemoved) { try store.receiptBytes(receipt.id) }
  #expect(throws: LedgerStore.Error.receiptRemoved) {
    try store.linkReceipt(receipt.id, to: transaction.transactionID)
  }

  // Adding the same file again brings it back, linked where it is added now.
  let back = try store.addReceipt(
    png, origin: origin, linkedTo: transaction.transactionID, createdAt: at)
  #expect(back.id == receipt.id)
  #expect(back.lifecycle == .active)
  #expect(back.transactionID == transaction.transactionID)
  #expect(try store.receiptBytes(receipt.id) == png)
  #expect(try store.receiptAttachments().count == 1)
}

/// #120: a removed photo must not stay readable in the file, or in a copy made afterwards.
@Test func aRemovedReceiptLeavesNoBytesInTheFile() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("ledger.sqlite")
  let store = try LedgerStoreLifecycle.create(at: url).store
  let marker = Data("synthetic-photo-marker-7d1f".utf8)
  // Big enough to spill onto pages of its own.
  var photo = png
  for _ in 0..<2_000 { photo.append(marker) }
  let receipt = try store.addReceipt(photo, origin: origin, createdAt: at)
  #expect(try Data(contentsOf: url).range(of: marker) != nil)
  try store.tombstoneReceipt(receipt.id)
  for file in try FileManager.default.contentsOfDirectory(
    at: directory, includingPropertiesForKeys: nil)
  { #expect(try Data(contentsOf: file).range(of: marker) == nil) }
  let copy = directory.appendingPathComponent("copy.sqlite")
  try store.backupCanonicalDatabase(to: copy)
  #expect(try Data(contentsOf: copy).range(of: marker) == nil)
  #expect(try LedgerStore.openReadOnly(at: copy).receiptAttachments().map(\.id) == [receipt.id])
}

/// Moving a receipt frees the pages of its image, so they have to be overwritten then too.
@Test func aReceiptUnlinkedAndThenRemovedLeavesNoBytesInTheFile() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("ledger.sqlite")
  let marker = Data("synthetic-photo-marker-9c4e".utf8)
  // A photo gives up a page only when the entry it names was all that needed that page, so there
  // are a few lengths around that point.
  var receiptIDs: [String] = []
  do {
    let store = try LedgerStoreLifecycle.create(at: url).store
    let transaction = try expense(LedgerApplication(store: store))
    for length in stride(from: 7_800, to: 8_100, by: 48) {
      var photo = png
      while photo.count < length { photo.append(marker) }
      receiptIDs.append(
        try store.addReceipt(
          photo.prefix(length), origin: origin, linkedTo: transaction.transactionID, createdAt: at
        ).id)
    }
  }
  // Opened again, as a ledger is when somebody comes back to remove a photo.
  let store = try LedgerStoreLifecycle.open(at: url).store
  func freePages() throws -> [UInt8] { Array(try Data(contentsOf: url)[36..<40]) }
  let before = try freePages()
  for id in receiptIDs { try store.linkReceipt(id, to: nil) }
  // Otherwise these lengths no longer free a page and the test shows nothing.
  try #require(try freePages() != before)
  for id in receiptIDs { try store.tombstoneReceipt(id) }
  for file in try FileManager.default.contentsOfDirectory(
    at: directory, includingPropertiesForKeys: nil)
  { #expect(try Data(contentsOf: file).range(of: marker) == nil) }
}

@Test func receiptsRefuseUnknownMediaMissingTargetsAndOversizeImages() throws {
  let (store, _) = try memoryStore()
  let checksum = try store.semanticChecksum()
  #expect(throws: LedgerStore.Error.unsupportedReceipt) {
    try store.addReceipt(Data("GIF89a synthetic".utf8), origin: origin, createdAt: at)
  }
  var huge = jpeg
  huge.append(Data(count: LedgerReceiptAttachment.maximumBytes))
  #expect(throws: LedgerStore.Error.unsupportedReceipt) {
    try store.addReceipt(huge, origin: origin, createdAt: at)
  }
  #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) {
    try store.addReceipt(
      jpeg, origin: origin, linkedTo: String(repeating: "c", count: 64), createdAt: at)
  }
  #expect(try store.semanticChecksum() == checksum)
}

@Test func receiptContentCannotBeRewrittenOrDeleted() throws {
  let (store, database) = try memoryStore()
  let receipt = try store.addReceipt(pdf, origin: origin, createdAt: at)
  for sql in [
    "UPDATE ledger_receipt_attachment SET bytes=x'00' WHERE attachment_id='\(receipt.id)'",
    "UPDATE ledger_receipt_attachment SET sha256='\(String(repeating: "0", count: 64))' WHERE attachment_id='\(receipt.id)'",
    "DELETE FROM ledger_receipt_attachment WHERE attachment_id='\(receipt.id)'",
  ] {
    #expect(sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK)
  }
  try store.tombstoneReceipt(receipt.id)
  #expect(
    sqlite3_exec(
      database,
      "UPDATE ledger_receipt_attachment SET lifecycle='active' WHERE attachment_id='\(receipt.id)'",
      nil, nil, nil) != SQLITE_OK)
}

@Test func healthRejectsAReceiptWhoseBytesDoNotMatchItsDigest() throws {
  let (store, database) = try memoryStore()
  _ = try store.addReceipt(jpeg, origin: origin, createdAt: at)
  #expect(CanonicalLedgerHealth.isHealthy(database))
  // Swap the image for another of the same size underneath the triggers, as a tampered file
  // would: still a JPEG, same byte count, different bytes.
  var swapped = jpeg
  swapped[swapped.count - 1] ^= 0xFF
  let hex = swapped.map { String(format: "%02X", $0) }.joined()
  #expect(
    sqlite3_exec(
      database,
      "DROP TRIGGER ledger_receipt_attachment_bytes_guarded; UPDATE ledger_receipt_attachment SET bytes=x'\(hex)'",
      nil, nil, nil) == SQLITE_OK)
  #expect(!CanonicalLedgerHealth.isHealthy(database))
}

@Test func receiptChecksumCoversMetadataAndChangesWithTheLink() throws {
  let (store, _) = try memoryStore()
  let empty = try store.semanticChecksum()
  let receipt = try store.addReceipt(heic, origin: origin, createdAt: at)
  let added = try store.semanticChecksum()
  #expect(added != empty)
  try store.tombstoneReceipt(receipt.id)
  #expect(try store.semanticChecksum() != added)
}

/// #120: a package carries the photos, and says which were removed without carrying those.
@Test func aPortablePackageCarriesReceipts() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  let transaction = try expense(app)
  let kept = try store.addReceipt(
    png, origin: origin, linkedTo: transaction.transactionID, createdAt: at)
  let removed = try store.addReceipt(jpeg, origin: origin, createdAt: at)
  try store.tombstoneReceipt(removed.id)

  let package = try app.exportPackage()
  let (copy, database) = try memoryStore()
  try LedgerApplication(store: copy).importPackage(
    manifest: package.manifest, payload: package.payload)
  #expect(try copy.receiptAttachments() == store.receiptAttachments())
  #expect(try copy.receiptBytes(kept.id) == png)
  #expect(throws: LedgerStore.Error.receiptRemoved) { try copy.receiptBytes(removed.id) }
  #expect(try copy.semanticChecksum() == store.semanticChecksum())
  #expect(CanonicalLedgerHealth.isHealthy(database))
}

/// The reader stopped at strings of 1 MiB, so a package with an ordinary photo was made but
/// could not be read.
@Test func aPackageWithALargePhotoCanBeImportedAgain() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  _ = try expense(app)
  // 0xFF bytes become slashes in base64, which JSON writes as two characters each.
  let photo = jpeg + Data(repeating: 0xFF, count: 3 * 1_024 * 1_024)
  let receipt = try store.addReceipt(photo, origin: origin, createdAt: at)
  let package = try app.exportPackage()
  let (copy, _) = try memoryStore()
  try LedgerApplication(store: copy).importPackage(
    manifest: package.manifest, payload: package.payload)
  #expect(try copy.receiptBytes(receipt.id) == photo)
}

/// The kind of a removed image can't be checked until the image is added again.
@Test func aRemovedReceiptThatLiesAboutItsKindNeverSpoilsTheLedger() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  _ = try expense(app)
  try store.tombstoneReceipt(store.addReceipt(png, origin: origin, createdAt: at).id)
  let package = try app.exportPackage()
  let text = String(decoding: package.payload, as: UTF8.self)
  let payload = Data(
    text.replacingOccurrences(of: "image\\/png", with: "image\\/jpeg")
      .replacingOccurrences(of: "image/png", with: "image/jpeg").utf8)
  #expect(payload != package.payload)
  let (copy, database) = try memoryStore()
  try LedgerApplication(store: copy).importPackage(
    manifest: LedgerExportManifest(
      formatVersion: package.manifest.formatVersion,
      formatFingerprint: package.manifest.formatFingerprint,
      payloadSHA256: LedgerReceiptAttachment.digest(payload), createdAtMilliseconds: 0),
    payload: payload)
  #expect(throws: LedgerStore.Error.unsupportedReceipt) {
    try copy.addReceipt(png, origin: origin, createdAt: at)
  }
  #expect(CanonicalLedgerHealth.isHealthy(database))
}

/// The import used to accept it, and the ledger then never opened again.
@Test func aPackageWithAReceiptThatIsNotWhatItSaysIsRefused() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  _ = try expense(app)
  _ = try store.addReceipt(png, origin: origin, createdAt: at)
  let package = try app.exportPackage()
  func importing(_ change: (inout [String: Any]) -> Void) throws {
    var object = try #require(
      JSONSerialization.jsonObject(with: package.payload) as? [String: Any])
    var receipts = try #require(object["receipts"] as? [[String: Any]])
    change(&receipts[0])
    object["receipts"] = receipts
    let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let (copy, _) = try memoryStore()
    let before = try copy.semanticChecksum()
    defer { #expect((try? copy.semanticChecksum() == before) == true) }
    try LedgerApplication(store: copy).importPackage(
      manifest: LedgerExportManifest(
        formatVersion: package.manifest.formatVersion,
        formatFingerprint: package.manifest.formatFingerprint,
        payloadSHA256: LedgerReceiptAttachment.digest(payload), createdAtMilliseconds: 0),
      payload: payload)
  }
  var other = png
  other[other.count - 1] ^= 1
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try importing { $0["bytes"] = other.base64EncodedString() }
  }
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try importing { $0["mediaType"] = "image/jpeg" }
  }
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try importing { $0["bytes"] = NSNull() }
  }
}

@Test func addingTheSameImageWithANewLinkRelinksIt() throws {
  let (store, _) = try memoryStore()
  let app = LedgerApplication(store: store)
  let transaction = try expense(app)
  let receipt = try store.addReceipt(png, origin: origin, createdAt: at)
  let relinked = try store.addReceipt(
    png, origin: origin, linkedTo: transaction.transactionID, createdAt: at)
  #expect(relinked.id == receipt.id)
  #expect(relinked.transactionID == transaction.transactionID)
  #expect(try store.receiptAttachments().map(\.transactionID) == [transaction.transactionID])
}

@Test func removingAReceiptTwiceIsUnchanged() throws {
  let (store, _) = try memoryStore()
  let receipt = try store.addReceipt(png, origin: origin, createdAt: at)
  try store.tombstoneReceipt(receipt.id)
  let checksum = try store.semanticChecksum()
  try store.tombstoneReceipt(receipt.id)
  #expect(try store.semanticChecksum() == checksum)
  #expect(try store.receiptAttachments().map(\.lifecycle) == [.tombstoned])
}

/// Opening, backing up and restoring a ledger re-hashes every receipt. This pins the cost for
/// about 200 MB of receipts so a slow change shows up here.
@Test func checkingTwoHundredMegabytesOfReceiptsStaysQuick() throws {
  let (store, database) = try memoryStore()
  let size = LedgerReceiptAttachment.maximumBytes
  for index in 0..<8 {
    var bytes = Data(repeating: UInt8(index), count: size)
    bytes.replaceSubrange(0..<4, with: [0xFF, 0xD8, 0xFF, 0xE0])
    try store.addReceipt(bytes, origin: origin, createdAt: at)
  }
  let clock = ContinuousClock()
  let elapsed = try clock.measure { try CanonicalLedgerHealth.validate(database) }
  print("Receipt health check for 200 MiB took \(elapsed)")
  #expect(elapsed < .seconds(10))
}
