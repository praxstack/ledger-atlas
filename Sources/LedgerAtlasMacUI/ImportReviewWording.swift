import Foundation
import LedgerCore
package import MMImport

/// The plain words of Import Review (#202, #204). The codes and counts the reader works with stay
/// under "Technical details".
package enum ImportReviewWording {
  package static let blocked =
    "Ledger Atlas can't import this file. It isn't a Money Manager backup, or it comes from a version of Money Manager this app doesn't know. Nothing was changed. To try again, choose More > Backup in Money Manager on the phone, send the new file to this Mac and choose it here."

  /// What the top card of Import Review is about.
  package enum Status: Equatable, Sendable {
    /// The open ledger has its balance receipt.
    case imported
    /// A backup was read, and this came of it.
    case verdict(ImportReviewSummary.Decision)
    /// A backup is being read, so there is no verdict yet, or an approved one is being written.
    case working(LedgerJourney.BackgroundWork)
    /// No backup was read yet, or reading it stopped with a reason of its own.
    case nothing
  }

  /// "This file can't be imported" is only ever said of a file that was read: v1.1.0 said it of
  /// every backup while it was still reading it.
  package static func status(
    of summary: ImportReviewSummary, imported: Bool, work: LedgerJourney.BackgroundWork?
  ) -> Status {
    // Once approved, the backup is no longer waiting: "Ready to import" stayed on screen while the
    // ledger was being updated (#318).
    if let work, work.writesApprovedImport { return .working(work) }
    if imported { return .imported }
    if summary != .awaitingSyntheticMetadata { return .verdict(summary.decision) }
    return work.map(Status.working) ?? .nothing
  }

  package static func title(_ step: LedgerJourney.ImportStep) -> String {
    let doing =
      switch step {
      case .reading: "Reading the backup"
      case .writing: "Writing the new ledger"
      case .checking: "Checking the new ledger"
      }
    return "Step \(step.rawValue) of \(LedgerJourney.ImportStep.allCases.count): \(doing)…"
  }

  package static let waitingNote =
    "A large backup can take several minutes. Keep Ledger Atlas open until it's done."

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

  package static func daysInNoTimeZone(_ impossible: Int, of entries: Int) -> String {
    "\(impossible.formatted()) of \(entries.formatted()) entries have a date on the phone that doesn't belong to their time in any time zone, so nothing was imported. In Money Manager, set the date of those entries again, then make a new backup."
  }

  /// Another time zone fits more entries than the chosen one. After a trip that can happen with the
  /// right zone too, so it is a question.
  package static func keepTimeZoneQuestion(
    _ zone: String, better: MoneyManagerV19AdapterError.BetterTimeZones
  ) -> String {
    "\(fit(better, in: zone)) Choose the one the phone was in most of the time. Entries made elsewhere keep the day the phone shows. This can't be changed after the import."
  }

  package static func otherTimeZonesFitMore(
    _ better: MoneyManagerV19AdapterError.BetterTimeZones
  ) -> String {
    "Nothing was imported. \(fit(better, in: "the chosen time zone")) Choose the time zone the phone was in most of the time, then choose the backup again."
  }

  private static func fit(
    _ better: MoneyManagerV19AdapterError.BetterTimeZones, in zone: String
  ) -> String {
    "\(better.fitting.formatted()) of \(better.entries.formatted()) entries have the phone's day in \(zone), and \(better.fittingThose.formatted()) in \(better.zones.formatted(.list(type: .or)))."
  }

  /// Asked before an import that needs more memory than this Mac can well spare.
  package static func largeImport(entries: Int, bytes: UInt64, physicalMemory: UInt64) -> String {
    func size(_ bytes: UInt64) -> String {
      ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }
    return
      "This backup has \(entries.formatted()) entries. Importing them can need about \(size(bytes)) of memory, and this Mac has \(size(physicalMemory)). The Mac may be very slow until it is done, or macOS may stop the import. Close other apps first. Nothing is saved until you approve the import."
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
        detail: contents.awayCount == 0
          ? "Every entry keeps the day it has on the phone."
          : "Every entry keeps the day it has on the phone. \(contents.awayCount.formatted()) of them \(contents.awayCount == 1 ? "was" : "were") made in another time zone."))
    return rows
  }
}
