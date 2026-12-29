import Foundation
import LedgerCore

/// Pairs of entries that look like one payment written twice and that the person said are two.
/// They aren't asked about again.
///
/// Like To Review this is app state, not ledger data: it lives in a sidecar beside the ledger
/// (`<ledger>.distinct-entries.json`), so an answer never writes to the ledger.
public struct LedgerDistinctEntries: Equatable, Sendable {
  /// `LedgerEntryHints.pairKey`s.
  public private(set) var pairs: Set<String>

  public init(pairs: Set<String> = []) {
    self.pairs = pairs
  }

  public mutating func add(_ one: String, _ other: String) {
    pairs.insert(LedgerEntryHints.pairKey(one, other))
  }

  /// The same answers after a phone update, where an entry can have a new ID. An answer about an
  /// entry that is gone goes with it.
  public func moved(to newIDs: [String: String]) -> LedgerDistinctEntries {
    var moved = LedgerDistinctEntries()
    for pair in pairs {
      let ids = pair.split(separator: " ").map(String.init)
      guard ids.count == 2, let one = newIDs[ids[0]], let other = newIDs[ids[1]] else { continue }
      moved.add(one, other)
    }
    return moved
  }

  // MARK: Sidecar file

  public static let sidecarSuffix = ".distinct-entries.json"
  static let maximumSidecarBytes = 16 * 1_024 * 1_024
  static let currentFormatVersion = 1

  private struct File: Codable {
    var formatVersion: Int
    /// Sorted, so the same answers always write the same bytes.
    var pairs: [String]
  }

  public static func sidecarURL(forLedgerAt ledgerURL: URL) -> URL {
    URL(fileURLWithPath: ledgerURL.path + sidecarSuffix)
  }

  /// The answers saved beside `ledgerURL`; none when there is no file, it can't be read, or it was
  /// written by a newer app.
  public static func read(besideLedgerAt ledgerURL: URL) -> LedgerDistinctEntries {
    guard
      let data = try? LedgerPrivateFile.read(
        at: sidecarURL(forLedgerAt: ledgerURL), maximumSize: maximumSidecarBytes),
      let file = try? JSONDecoder().decode(File.self, from: data),
      file.formatVersion == currentFormatVersion
    else { return LedgerDistinctEntries() }
    return LedgerDistinctEntries(pairs: Set(file.pairs))
  }

  /// Saves owner-only and replaces the old file in one step. No answers removes the file.
  public func write(besideLedgerAt ledgerURL: URL) throws {
    var data: Data?
    if !pairs.isEmpty {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      data = try encoder.encode(
        File(formatVersion: Self.currentFormatVersion, pairs: pairs.sorted()))
    }
    try LedgerPrivateFile.write(
      data, at: Self.sidecarURL(forLedgerAt: ledgerURL), maximumSize: Self.maximumSidecarBytes)
  }
}
