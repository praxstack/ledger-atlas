import Foundation
import LedgerCore
import LedgerStore

/// When each ledger on this Mac was last backed up, and when Overview may next say it is time to
/// (#289). Kept in the app's settings, never in the ledger: a backup says nothing about itself,
/// and noting it must not change the file.
package struct LedgerBackupLog: Equatable, Sendable {
  /// How long a backup is good for before Overview says so.
  static let quietDays = 30
  /// How long "Later" waits.
  static let laterDays = 7

  struct Record: Codable, Equatable, Sendable {
    /// The day the last backup was saved; nil until one was.
    var savedOn: SourceLocalDate?
    var savedAt: UTCInstant?
    /// Nothing is said before this day, counted as `LedgerPeriodRule.days(from:)`.
    var quietUntil: Int
  }

  /// By the ledger's file name: every ledger lives in the same folder of app storage.
  private(set) var records: [String: Record] = [:]

  /// Starts the first month of a ledger not seen before, so a new one isn't nagged about.
  mutating func watch(_ ledger: URL, on day: SourceLocalDate) {
    guard records[ledger.lastPathComponent] == nil else { return }
    records[ledger.lastPathComponent] = Record(quietUntil: Self.day(day, plus: Self.quietDays))
  }

  mutating func saved(_ ledger: URL, on day: SourceLocalDate, at instant: UTCInstant) {
    records[ledger.lastPathComponent] = Record(
      savedOn: day, savedAt: instant, quietUntil: Self.day(day, plus: Self.quietDays))
  }

  mutating func later(_ ledger: URL, on day: SourceLocalDate) {
    records[ledger.lastPathComponent]?.quietUntil = Self.day(day, plus: Self.laterDays)
  }

  func lastBackup(of ledger: URL) -> SourceLocalDate? { records[ledger.lastPathComponent]?.savedOn }

  /// Whether to say a backup is due: the quiet time is over and something was entered or changed
  /// since the last one.
  func isDue(
    _ ledger: URL, on day: SourceLocalDate, transactions: [LedgerTransactionSnapshot]
  ) -> Bool {
    guard let record = records[ledger.lastPathComponent],
      LedgerPeriodRule.days(from: day) >= record.quietUntil
    else { return false }
    guard let savedAt = record.savedAt else { return !transactions.isEmpty }
    return transactions.contains { $0.currentRevision.createdAt > savedAt }
  }

  /// "Last backed up from this Mac on 1 Dec 2026." or that it never was.
  static func sentence(_ last: SourceLocalDate?, _ formatter: LedgerDisplayFormatter) -> String {
    last.map { "Last backed up from this Mac on \(formatter.date($0))." }
      ?? "Not backed up from this Mac yet."
  }

  private static func day(_ day: SourceLocalDate, plus days: Int) -> Int {
    LedgerPeriodRule.days(from: day) + days
  }

  // MARK: Settings

  private static let key = "LedgerAtlas.backups.v1"

  static func load(from defaults: UserDefaults = .standard) -> Self {
    let data = defaults.data(forKey: key)
    let records = data.flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) }
    return Self(records: records ?? [:])
  }

  func save(to defaults: UserDefaults = .standard) {
    guard let data = try? JSONEncoder().encode(records) else { return }
    defaults.set(data, forKey: Self.key)
  }
}
