import Foundation
import LedgerCore
import LedgerStore

extension LedgerReimport {
  /// What came out of an update, for the review and for the files beside the ledger.
  public struct Outcome: Equatable, Sendable {
    public let summary: Summary
    /// What waits in To Review in the updated ledger.
    public let reviewQueue: LedgerReviewQueue
    /// The look-alike entries the person said are two payments, by their IDs in it.
    public let distinctEntries: LedgerDistinctEntries
  }

  /// Lays the Mac's work from `old` on `new`, a ledger freshly imported from a newer backup of
  /// the same phone that nobody has edited yet. `old` is only read. On an error `new` is left
  /// as it was imported. `oldHasPhoneMarks` is what the receipt beside `old` says
  /// (`ImportBalanceReceipt.accountMarksApplied`).
  public static func carryForward(
    from old: LedgerStore, to new: LedgerStore, waitingForReview: LedgerReviewQueue = .init(),
    distinctEntries: LedgerDistinctEntries = .init(), oldHasPhoneMarks: Bool? = nil
  ) throws -> Outcome {
    let before = try old.reimportSide()
    let plan = try plan(
      old: before, new: try new.reimportSide(),
      waitingForReview: waitingForReview.waitingIDs(in: before.snapshot.transactions),
      oldHasPhoneMarks: oldHasPhoneMarks)
    try new.carryForward(plan.carried, receiptsFrom: old)
    return Outcome(
      summary: plan.summary, reviewQueue: plan.reviewQueue,
      distinctEntries: distinctEntries.moved(to: plan.transactionIDs))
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
