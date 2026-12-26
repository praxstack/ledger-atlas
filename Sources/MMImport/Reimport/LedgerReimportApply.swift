import Foundation
import LedgerCore
import LedgerStore

extension LedgerReimport {
  /// What came out of an update, for the review and for the files beside the ledger.
  public struct Outcome: Equatable, Sendable {
    public let summary: Summary
    /// What waits in To Review in the updated ledger.
    public let reviewQueue: LedgerReviewQueue
  }

  /// Lays the Mac's work from `old` on `new`, a ledger freshly imported from a newer backup of
  /// the same phone that nobody has edited yet. `old` is only read. On an error `new` is left
  /// as it was imported.
  public static func carryForward(
    from old: LedgerStore, to new: LedgerStore, waitingForReview: LedgerReviewQueue = .init()
  ) throws -> Outcome {
    let before = try old.reimportSide()
    let plan = try plan(
      old: before, new: try new.reimportSide(),
      waitingForReview: waitingForReview.waitingIDs(in: before.snapshot.transactions))
    try new.carryForward(plan.carried, receiptsFrom: old)
    var queue = LedgerReviewQueue()
    if !plan.reviewTransactionIDs.isEmpty {
      queue.add(
        try new.readSnapshot().transactions.filter {
          plan.reviewTransactionIDs.contains($0.id) && $0.currentRevision.lifecycle == .active
        })
    }
    return Outcome(summary: plan.summary, reviewQueue: queue)
  }
}

extension LedgerReimport {
  /// The time zone the backup behind a ledger was read in. A newer backup must be read in the
  /// same one, or every entry's time would look changed. Nil for a ledger without phone entries.
  public static func sourceTimeZone(of snapshot: LedgerStore.LedgerReadSnapshot)
    -> SourceTimeZone?
  {
    for revision in snapshot.revisionHistory {
      guard
        let literal = revision.draft.sourceLiterals.first(where: {
          $0.field == Vocabulary.sourceTimeZoneField
        })?.literal
      else { continue }
      if literal.hasPrefix("iana:") {
        return try? SourceTimeZone(ianaIdentifier: String(literal.dropFirst("iana:".count)))
      }
      if literal.hasPrefix("fixed:"), let seconds = Int(literal.dropFirst("fixed:".count)) {
        return try? SourceTimeZone(fixedOffsetSeconds: seconds)
      }
    }
    return nil
  }
}
