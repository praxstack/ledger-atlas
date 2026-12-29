import Foundation

/// What a ledger in the app's storage is, read from the name the app gave it. A ledger the person
/// named, or renamed, has none.
package enum LedgerFileOrigin: Equatable, Sendable {
  /// The ledger as it was before an update from the phone. `day` is 20261226 for 26 Dec 2026.
  case keptByUpdate(ledger: String, day: Int)
  case imported, restored, merged, reset, sample

  package init?(name: String) {
    // A name already taken gets a number: "Home restored 2".
    let base = name.replacing(#/ [0-9]{1,3}$/#, with: "")
    if let kept = Self.update(name) ?? Self.update(base) {
      self = kept
    } else if base == "Money Manager import" {
      self = .imported
    } else if base == "Sample Household" {
      self = .sample
    } else if base.hasSuffix(" restored") {
      self = .restored
    } else if base.hasSuffix(" merged") {
      self = .merged
    } else if base.hasSuffix(" reset") {
      self = .reset
    } else {
      return nil
    }
  }

  package var label: String {
    switch self {
    case .keptByUpdate: "Kept from before an update"
    case .imported: "Imported from Money Manager"
    case .restored: "Made by a restore"
    case .merged: "Made by a merge"
    case .reset: "Made by a reset"
    case .sample: "Sample data"
    }
  }

  /// "Home before 26 Dec 2026", as `LedgerUpdate.keptName` writes it.
  private static func update(_ name: String) -> Self? {
    guard
      let match = name.wholeMatch(of: #/(.+) before ([0-9]{1,2}) ([A-Z][a-z]{2}) ([0-9]{4})/#),
      let month = LedgerUpdate.months.firstIndex(of: String(match.3)).map({ $0 + 1 }),
      let day = Int(match.2), let year = Int(match.4)
    else { return nil }
    return .keptByUpdate(ledger: String(match.1), day: sortableDay(year: year, month: month, day: day))
  }

  static func sortableDay(year: Int, month: Int, day: Int) -> Int {
    (year * 100 + month) * 100 + day
  }
}

extension LedgerFile {
  package var origin: LedgerFileOrigin? {
    isLedger == false ? nil : LedgerFileOrigin(name: name)
  }
}

extension LedgerLocations {
  /// The copies earlier updates of `ledger` kept, the last changed first, for the offer after an
  /// update. `kept` is the copy this update made and is never among them.
  ///
  /// Only the names tie a copy to its ledger, so what is doubtful is left out: a copy changed after
  /// the day in its name, because someone has worked in it since, and every copy of a ledger with a
  /// long name. A ledger that took over the name of one now gone still gets that one's copies, so
  /// the question shows when each was last changed.
  package static func olderUpdateCopies(
    of ledger: URL, keeping kept: URL, among files: [LedgerFile], timeZone: TimeZone = .current
  ) -> [LedgerFile] {
    let name = ledger.deletingPathExtension().lastPathComponent
    // A copy keeps only the start of a long name, which another ledger can share.
    guard name.count < LedgerUpdate.keptNameLength else { return [] }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return files.filter { file in
      guard file.isLedger == true, !isSameFile(file.url, ledger), !isSameFile(file.url, kept),
        case .keptByUpdate(name, let day) = file.origin, let changed = file.changed
      else { return false }
      let date = calendar.dateComponents([.year, .month, .day], from: changed)
      guard let year = date.year, let month = date.month, let dayOfMonth = date.day
      else { return false }
      return LedgerFileOrigin.sortableDay(year: year, month: month, day: dayOfMonth) <= day
    }
    .sorted { ($1.changed ?? .distantPast) < ($0.changed ?? .distantPast) }
  }
}
