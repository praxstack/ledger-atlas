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
