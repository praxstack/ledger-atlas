import Foundation

/// What a ledger in the app's storage is, read from the name the app gave it. A ledger the person
/// named, or renamed, has none.
package enum LedgerFileOrigin: Equatable, Sendable {
  /// The ledger as it was before an update from the phone. `day` sorts by date.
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
      let month = LedgerUpdate.months.firstIndex(of: String(match.3)),
      let day = Int(match.2), let year = Int(match.4)
    else { return nil }
    return .keptByUpdate(ledger: String(match.1), day: (year * 100 + month) * 100 + day)
  }
}

extension LedgerFile {
  package var origin: LedgerFileOrigin? {
    isLedger == false ? nil : LedgerFileOrigin(name: name)
  }
}

extension LedgerLocations {
  /// The copies that updates of `ledger` kept, all but the newest. Nothing else is in it: a ledger
  /// from before a restore, a reset or a merge has its own name, and may be the only way back.
  package static func olderUpdateCopies(of ledger: URL, among files: [LedgerFile]) -> [LedgerFile] {
    let name = ledger.deletingPathExtension().lastPathComponent
    // A copy keeps only the start of a long name, which another ledger can share. Its copies could
    // then pass for this one's, so a long name gets no offer.
    guard name.count < LedgerUpdate.keptNameLength else { return [] }
    let copies = files.compactMap { file -> (file: LedgerFile, day: Int)? in
      guard file.isLedger == true, !isSameFile(file.url, ledger),
        case .keptByUpdate(name, let day) = file.origin
      else { return nil }
      return (file, day)
    }
    return copies.sorted {
      ($1.day, $1.file.changed ?? .distantPast) < ($0.day, $0.file.changed ?? .distantPast)
    }
    .dropFirst().map(\.file)
  }
}
