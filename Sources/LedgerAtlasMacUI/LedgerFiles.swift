import Foundation
import LedgerCore
import LedgerStore

/// One ledger in the app's own storage, for the Backup screen's list (#196).
package struct LedgerFile: Identifiable, Equatable, Sendable {
  package let url: URL
  /// The ledger with everything kept beside it.
  package let bytes: Int64
  /// The last change to the ledger, or to what the person answered about it: its To Review list
  /// and which look-alike entries are two payments, each a file of its own.
  package let changed: Date?
  /// The copy an upgrade kept of the ledger from before it, when there is one.
  package let recoveryBytes: Int64?
  /// False for another app's database that was copied in, such as a phone app's own file. Nil when
  /// the file couldn't be read, which says nothing about what it is.
  package let isLedger: Bool?

  package var id: String { url.path }
  package var name: String { url.deletingPathExtension().lastPathComponent }
}

extension LedgerLocations {
  package enum TrashError: Error, Equatable {
    /// Only a ledger directly inside the app's storage can go, and never the open one.
    case notRemovable
  }

  /// The ledgers in `directory`, the last changed first. Copies and imports still being
  /// written have hidden names and are left out.
  package static func ledgers(in directory: URL) -> [LedgerFile] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { !$0.hasPrefix(".") && $0.hasSuffix(".sqlite") }.compactMap { name in
      let url = directory.appendingPathComponent(name, isDirectory: false)
      guard let attributes = regularFile(url.path) else { return nil }
      let recoveryBytes = regularFile(url.path + recoverySuffix)?.size
      let answered = [LedgerReviewQueue.sidecarSuffix, LedgerDistinctEntries.sidecarSuffix]
        .compactMap { regularFile(url.path + $0)?.changed }
      return LedgerFile(
        url: url,
        bytes: companionSuffixes.reduce(attributes.size) {
          $0 + (regularFile(url.path + $1)?.size ?? 0)
        },
        changed: ([attributes.changed].compactMap { $0 } + answered).max(),
        recoveryBytes: recoveryBytes, isLedger: isLedger(url))
    }
    .sorted { ($1.changed ?? .distantPast, $0.name) < ($0.changed ?? .distantPast, $1.name) }
  }

  /// Whether the file says it is a Ledger Atlas ledger. Reads its first 100 bytes and checks
  /// nothing else: only opening it tells whether it is complete. Nil when it can't be read.
  package static func isLedger(_ url: URL) -> Bool? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    guard let header = try? handle.read(upToCount: 100) ?? Data() else { return nil }
    guard header.count == 100, header.starts(with: Data("SQLite format 3\0".utf8))
    else { return false }
    let applicationID = header[68..<72].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    return applicationID == UInt32(bitPattern: CanonicalLedgerSchema.applicationID)
  }

  /// Moves a ledger and everything kept beside it to the Trash, where the person can get it
  /// back. The ledger goes first: if it can't be moved, nothing is. Returns the files kept beside
  /// it that stayed behind.
  @discardableResult
  package static func moveToTrash(
    _ ledger: URL, in directory: URL, openLedger: URL?, trash: (URL) throws -> Void = trashItem
  ) throws -> [URL] {
    guard isInside(ledger, directory), !isSameFile(ledger, openLedger) else {
      throw TrashError.notRemovable
    }
    try trash(ledger)
    return companionSuffixes.map { URL(fileURLWithPath: ledger.path + $0) }.filter { companion in
      guard FileManager.default.fileExists(atPath: companion.path) else { return false }
      do {
        try trash(companion)
        return false
      } catch {
        return true
      }
    }
  }

  /// Moves the copy an upgrade kept of `ledger` to the Trash. The ledger itself isn't touched.
  package static func moveRecoveryImageToTrash(
    of ledger: URL, in directory: URL, trash: (URL) throws -> Void = trashItem
  ) throws {
    let image = URL(fileURLWithPath: ledger.path + recoverySuffix)
    guard isInside(ledger, directory), regularFile(image.path) != nil else {
      throw TrashError.notRemovable
    }
    try trash(image)
  }

  package static func trashItem(_ url: URL) throws {
    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
  }

  package static func isSameFile(_ url: URL, _ other: URL?) -> Bool {
    guard let other else { return false }
    return url.lastPathComponent == other.lastPathComponent
      && isInside(url, other.deletingLastPathComponent())
  }

  private static let recoverySuffix = ".v10-recovery"

  private static func regularFile(_ path: String) -> (size: Int64, changed: Date?)? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
      attributes[.type] as? FileAttributeType == .typeRegular,
      let size = attributes[.size] as? NSNumber
    else { return nil }
    return (size.int64Value, attributes[.modificationDate] as? Date)
  }
}
