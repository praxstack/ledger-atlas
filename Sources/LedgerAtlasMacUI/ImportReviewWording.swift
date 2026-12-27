import Foundation
import LedgerCore
package import MMImport

/// The plain words of Import Review (#202, #204). The codes and counts the reader works with stay
/// under "Technical details".
package enum ImportReviewWording {
  package static let blocked =
    "Ledger Atlas can't import this file. It can't read iPhone backups yet; that comes with the next version. If yours is from Android, it may come from a version this app doesn't know, or it may not be a Money Manager backup. Nothing was changed. To try again, choose More > Backup in Money Manager on the Android phone, send the new file to this Mac and choose it here."

  /// Why reading the backup stopped, when it is something the person can act on.
  package static func reason(_ failure: StagingError) -> String? {
    switch failure {
    case .tableLimitExceeded, .recordCountLimitExceeded, .fieldLimitExceeded,
      .metadataLimitExceeded, .canonicalLimitExceeded, .valueLimitExceeded, .recordLimitExceeded,
      .totalLimitExceeded:
      "It holds more than Ledger Atlas can read at once: up to 512 MB of records, and 64 MB in one of them. Photos kept inside the backup are the usual cause; make a backup without them on the phone."
    case .sourceChanged:
      "The file changed while it was being read. Wait until it has finished copying, then choose it again."
    case .sourceReadFailed:
      "The file could not be read to the end. Copy it to this Mac again, then choose it."
    case .sourceSQLiteInvalid:
      "The file is damaged. Send it from the phone again."
    default: nil
    }
  }

  package static let timeZoneHelp =
    "The time zone your phone was in when you used Money Manager. It decides which day and time each entry falls on, and can't be changed after the import."

  package static func timeZoneMismatch(days moved: Int, of entries: Int, fitting: [String])
    -> String
  {
    let start =
      "In this time zone \(moved.formatted()) of \(entries.formatted()) entries would move to another day, so nothing was imported."
    guard !fitting.isEmpty else {
      return start
        + " No single time zone fits every entry, which happens when the phone was used in more than one. Ledger Atlas can't import such a backup yet."
    }
    return start + " This backup fits \(fitting.formatted(.list(type: .or))). Choose it, then choose the backup again."
  }

  package struct Row: Equatable, Sendable {
    package let label: String
    package let value: String
    package var detail: String?
  }

  /// What the new ledger will hold. `day` writes a date the way the person set it.
  package static func rows(
    _ contents: LedgerNewImport.Contents, timeZone: String, day: (SourceLocalDate) -> String
  ) -> [Row] {
    var rows = [Row(label: "Entries", value: contents.entryCount.formatted())]
    if let first = contents.firstDay, let last = contents.lastDay {
      rows.append(
        Row(
          label: first == last ? "Day" : "From and to",
          value: first == last ? day(first) : "\(day(first)) to \(day(last))"))
    }
    rows.append(Row(label: "Accounts", value: contents.accountCount.formatted()))
    rows.append(Row(label: "Categories", value: contents.categoryCount.formatted()))
    if contents.repeatCount + contents.leftOutRepeatCount > 0 {
      let left = contents.leftOutRepeatCount
      rows.append(
        Row(
          label: "Repeating entries", value: contents.repeatCount.formatted(),
          detail: left == 0
            ? nil
            : "\(left.formatted()) more \(left == 1 ? "repeats" : "repeat") in a way Ledger Atlas can't. The entries already made are imported; add the repeat again in Recurrence."
        ))
    }
    rows.append(
      Row(
        label: "Time zone", value: timeZone,
        detail: "Every entry keeps the day it has on the phone."))
    return rows
  }
}
