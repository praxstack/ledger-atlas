import CoreGraphics
import Foundation
import ImageIO
import LedgerCore
import LedgerStore
import Testing
import UniformTypeIdentifiers

@testable import LedgerAtlasMacUI

// Synthetic data only: the "images" are tiny made-up byte strings with real file signatures,
// and every amount and name is made up.

private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array("synthetic-png".utf8))
private let pdf = Data("%PDF-1.7 synthetic".utf8)

@MainActor
private func editableLedger(at url: URL) async throws -> LedgerJourney {
  let suite = "LedgerAtlasMacUITests.receipts.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let bookmarks = SecurityScopedBookmarkStore(
    defaults: defaults, makeBookmark: { Data($0.path.utf8) },
    resolveBookmark: { URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)) })
  let journey = LedgerJourney()
  let created = await LedgerAtlasRootView.performLedgerLifecycle(
    .create, at: url, bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }),
    journey: journey, session: LedgerSession(testingScopeStarter: { _ in true }),
    scopeStarter: { _ in true }, scopeStopper: { _ in })
  #expect(created.kind == .created)
  try journey.performBeginEditing()
  return journey
}

// Runs `body` on the caller's actor, so main-actor tests don't send it across isolation.
private func withDirectory(
  isolation: isolated (any Actor)? = #isolation, _ body: (URL) async throws -> Void
) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try await body(directory)
}

@Test func receiptFilesReadOnlyRegularFilesWithinTheLimit() async throws {
  try await withDirectory { directory in
    let image = directory.appendingPathComponent("receipt.png")
    try png.write(to: image)
    #expect(try ReceiptFiles.read(image) == png)

    let link = directory.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
    #expect(throws: ReceiptAttachmentError.sourceIsNotRegularFile) { try ReceiptFiles.read(link) }
    #expect(throws: ReceiptAttachmentError.sourceIsNotRegularFile) {
      try ReceiptFiles.read(directory)
    }

    let empty = directory.appendingPathComponent("empty.png")
    try Data().write(to: empty)
    #expect(throws: ReceiptAttachmentError.unsupportedImage) { try ReceiptFiles.read(empty) }

    let oversized = directory.appendingPathComponent("oversized.png")
    #expect(FileManager.default.createFile(atPath: oversized.path, contents: nil))
    let handle = try FileHandle(forWritingTo: oversized)
    try handle.truncate(atOffset: UInt64(LedgerReceiptAttachment.maximumBytes + 1))
    try handle.close()
    #expect(throws: ReceiptAttachmentError.sourceIsTooLarge) { try ReceiptFiles.read(oversized) }
  }
}

@Test func textRecognitionRefusesPDFsAndUndecodableBytes() {
  let id = String(repeating: "a", count: 64)
  #expect(throws: ReceiptAttachmentError.unsupportedImage) {
    try ReceiptFiles.suggestions(for: pdf, attachmentID: id)
  }
  // A real PNG signature with no image inside.
  #expect(throws: ReceiptAttachmentError.unsupportedImage) {
    try ReceiptFiles.suggestions(for: png, attachmentID: id)
  }
}

@Test func amountSuggestionsAreLargestFirstAndNeverWriteAnything() {
  let draft = ReceiptOCRDraft(
    attachmentID: String(repeating: "a", count: 64),
    lines: [
      .init(text: "Tea 40.00", confidence: 0.9),
      .init(text: "Snacks 1,20,000.50", confidence: 0.8),
      .init(text: "Total 120.5 incl tax", confidence: 0.95),
      .init(text: "Tea again 40.00, table 12", confidence: 0.7),
      .init(text: "Phone 98765 43210", confidence: 0.6),
    ])
  #expect(draft.amountCandidates == ["120000.50", "120.5", "40.00"])
  #expect(ReceiptOCRDraft(attachmentID: "x", lines: []).amountCandidates.isEmpty)
}

@MainActor
@Test func receiptsLiveInTheLedgerAndOnlyAConfirmedFormRecordsAnExpense() async throws {
  try await withDirectory { directory in
    let journey = try await editableLedger(at: directory.appendingPathComponent("ledger.sqlite"))
    let origin = try LedgerOrigin.macNative()
    let wallet = try LedgerAccount(
      id: try StableLedgerID.account(origin: origin, localKey: String(repeating: "a", count: 64)),
      name: "Wallet", currencyUnit: "INR", origin: origin)
    try journey.createAccount(wallet)
    let image = directory.appendingPathComponent("picked.png")
    try png.write(to: image)
    let now = UTCInstant(epochMilliseconds: 1_790_000_000_000)

    // Adding a receipt changes no transactions; it waits unlinked.
    let before = try #require(journey.snapshot).transactions.count
    let receipt = try journey.addReceipt(from: image, createdAt: now)
    #expect(try journey.addReceipt(from: image, createdAt: now) == receipt)
    #expect(try journey.receiptAttachments() == [receipt])
    #expect(receipt.transactionID == nil)
    #expect(try journey.receiptBytes(receipt.id) == png)
    #expect(journey.snapshot?.transactions.count == before)
    // The ledger holds its own copy: the picked file can go away.
    try FileManager.default.removeItem(at: image)
    #expect(try journey.receiptBytes(receipt.id) == png)

    // Confirming the form records one expense and links the receipt, once.
    let submission = UUID().uuidString
    let expense = try journey.createExpense(
      fromReceipt: receipt.id, amountLiteral: " 120.50 ", accountID: wallet.id,
      categoryID: nil, createdAt: now, submissionID: submission)
    let again = try journey.createExpense(
      fromReceipt: receipt.id, amountLiteral: "120.50", accountID: wallet.id,
      categoryID: nil, createdAt: now, submissionID: submission)
    #expect(again.transactionID == expense.transactionID)
    #expect(journey.snapshot?.transactions.count == before + 1)
    #expect(try journey.receiptAttachments().first?.transactionID == expense.transactionID)

    // #286: last week's receipt lands on its own day, with its note.
    let day = try SourceLocalDate(year: 2026, month: 8, day: 31)
    let dated = try journey.createExpense(
      fromReceipt: receipt.id, amountLiteral: "1,250", accountID: wallet.id, categoryID: nil,
      note: "Shoes", day: day, createdAt: now, submissionID: UUID().uuidString)
    #expect(dated.draft.occurredAt.localDay == day && dated.draft.note == "Shoes")
    #expect(dated.draft.effects.first?.amount.amount == (try ExactDecimal("1250")))

    // Unlink, then remove: a removed receipt can't record anything.
    try journey.linkReceipt(receipt.id, to: nil)
    #expect(try journey.receiptAttachments().first?.transactionID == nil)
    try journey.removeReceipt(receipt.id)
    #expect(try journey.receiptAttachments().first?.lifecycle == .tombstoned)
    #expect(throws: (any Error).self) {
      try journey.createExpense(
        fromReceipt: receipt.id, amountLiteral: "5", accountID: wallet.id, categoryID: nil,
        createdAt: now, submissionID: UUID().uuidString)
    }
    #expect(journey.snapshot?.transactions.count == before + 2)
  }
}

/// Dropping one file on two entries never takes the receipt from the first.
@MainActor
@Test func aReceiptIsNeverTakenFromAnotherTransaction() async throws {
  try await withDirectory { directory in
    let journey = try await editableLedger(at: directory.appendingPathComponent("ledger.sqlite"))
    let origin = try LedgerOrigin.macNative()
    let wallet = try LedgerAccount(
      id: try StableLedgerID.account(origin: origin, localKey: String(repeating: "a", count: 64)),
      name: "Wallet", currencyUnit: "INR", origin: origin)
    try journey.createAccount(wallet)
    let image = directory.appendingPathComponent("picked.png")
    try png.write(to: image)
    let other = directory.appendingPathComponent("other.pdf")
    try pdf.write(to: other)
    let now = UTCInstant(epochMilliseconds: 1_790_000_000_000)

    // The first entry owns the picture; the second comes from another file.
    let picture = try journey.addReceipt(from: image, createdAt: now)
    let first = try journey.createExpense(
      fromReceipt: picture.id, amountLiteral: "120.50", accountID: wallet.id, categoryID: nil,
      createdAt: now, submissionID: UUID().uuidString)
    let document = try journey.addReceipt(from: other, createdAt: now)
    let second = try journey.createExpense(
      fromReceipt: document.id, amountLiteral: "75", accountID: wallet.id, categoryID: nil,
      createdAt: now, submissionID: UUID().uuidString)

    #expect(throws: ReceiptAttachmentError.linkedToAnotherTransaction(first.transactionID)) {
      try journey.addReceipt(from: image, linkedTo: second.transactionID, createdAt: now)
    }
    let refused = ReceiptSurface.add(
      image, linkedTo: second.transactionID, journey: journey, hidesAmounts: false)
    #expect(refused.receiptID == nil)
    #expect(refused.message.hasPrefix("This file is already the receipt for "))
    let kept = try journey.receiptAttachments().first { $0.id == picture.id }
    #expect(kept?.transactionID == first.transactionID)

    // Dropping it on its own entry again changes nothing, and once unlinked it can be linked.
    let same = try journey.addReceipt(
      from: image, linkedTo: first.transactionID, createdAt: now)
    #expect(same.transactionID == first.transactionID)
    try journey.linkReceipt(picture.id, to: nil)
    let moved = try journey.addReceipt(
      from: image, linkedTo: second.transactionID, createdAt: now)
    #expect(moved.transactionID == second.transactionID)
  }
}

@MainActor
@Test func receiptsNeedAnEditableLedger() async throws {
  try await withDirectory { directory in
    let image = directory.appendingPathComponent("picked.png")
    try png.write(to: image)
    let journey = LedgerJourney()
    #expect(throws: LedgerApplication.Error.invalidCommand) {
      try journey.addReceipt(from: image, createdAt: UTCInstant(epochMilliseconds: 0))
    }
    #expect(throws: LedgerApplication.Error.invalidCommand) { try journey.receiptAttachments() }
  }
}

@MainActor
@Test func receiptsTravelInPackagesAndMerges() async throws {
  try await withDirectory { directory in
    let journey = try await editableLedger(at: directory.appendingPathComponent("ledger.sqlite"))
    let image = directory.appendingPathComponent("picked.png")
    try png.write(to: image)
    let receipt = try journey.addReceipt(from: image, createdAt: UTCInstant(epochMilliseconds: 1))
    #expect(try #require(journey.rows(for: .backupRestore).last).detail == "Ready to export")

    let package = directory.appendingPathComponent("out.ledgerpackage")
    try journey.exportPortablePackage(to: package)
    let restored = directory.appendingPathComponent("restored.sqlite")
    let incoming = try LedgerJourney.incomingPackage(from: package)
    let other = try await editableLedger(at: directory.appendingPathComponent("other.sqlite"))
    _ = try other.mergeIntoNewLedger(incoming, at: restored)
    #expect(try other.receiptAttachments().map(\.id) == [receipt.id])
    #expect(try other.receiptBytes(receipt.id) == png)
    #expect(LedgerAtlasRootView.resetExplanation.contains("receipts"))
    #expect(
      LedgerJourney.packageExportFailureMessage(for: LedgerApplication.Error.packageTooLarge)
        .contains("receipts"))
  }
}

/// Where a photo was taken is taken out before it is kept (#120); the picture stays the same.
@Test func aPhotoLosesItsLocationAndKeepsItsPicture() throws {
  let photo = try photo(.jpeg, at: (28.61, 77.20))
  #expect(ReceiptFiles.hasLocation(photo))
  let kept = ReceiptFiles.withoutLocation(photo)
  #expect(!ReceiptFiles.hasLocation(kept))
  #expect(try pixels(of: kept) == pixels(of: photo))
  // A file with no location is kept byte for byte.
  #expect(ReceiptFiles.withoutLocation(kept) == kept)
  #expect(ReceiptFiles.withoutLocation(png) == png)
}

/// The app says so when a kind of file can't be changed, so an unchanged file must still show
/// its location.
@Test func aPhotoThatCannotBeChangedIsKeptWhole() throws {
  let photo = try photo(.heic, at: (28.61, 77.20))
  let kept = ReceiptFiles.withoutLocation(photo)
  #expect(kept == photo || !ReceiptFiles.hasLocation(kept))
}

private func photo(_ type: UTType, at place: (latitude: Double, longitude: Double)) throws -> Data {
  let context = try #require(
    CGContext(
      data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
  context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
  context.fill(CGRect(x: 0, y: 0, width: 9, height: 16))
  let output = NSMutableData()
  let destination = try #require(
    CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
  let location: [CFString: Any] = [
    kCGImagePropertyGPSLatitude: place.latitude, kCGImagePropertyGPSLatitudeRef: "N",
    kCGImagePropertyGPSLongitude: place.longitude, kCGImagePropertyGPSLongitudeRef: "E",
  ]
  CGImageDestinationAddImage(
    destination, try #require(context.makeImage()),
    [kCGImagePropertyGPSDictionary: location] as CFDictionary)
  try #require(CGImageDestinationFinalize(destination))
  return output as Data
}

private func pixels(of data: Data) throws -> Data {
  let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
  let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
  return try #require(image.dataProvider?.data) as Data
}

@Test func linkSearchReturnsAtMostTwentyMatchesAndNothingForAnEmptySearch() {
  let rows = (0..<500).map {
    LedgerJourney.SurfaceRow(id: "\($0)", title: "Synthetic \($0)", detail: "INR \($0)")
  }
  #expect(ReceiptSurface.matches("  ", in: rows).isEmpty)
  #expect(ReceiptSurface.matches("synthetic", in: rows).count == 20)
  #expect(ReceiptSurface.matches("INR 499", in: rows).map(\.id) == ["499"])
}
