import Foundation
import LedgerCore
import LedgerStore
import Observation

/// Quick entry from the menu bar (#174). It holds nothing of its own: the window lends it the open
/// ledger, so there is one lock, one ledger and one undo list, and locking the window empties it.
@MainActor
@Observable
public final class LedgerQuickEntry {
  public static let shared = LedgerQuickEntry()
  /// Off until the person turns it on in Settings.
  public nonisolated static let shownKey = "LedgerAtlas.quickEntry.menuBar"

  enum Availability: Equatable {
    case locked, noLedger, busy, ready
  }

  struct Desk {
    let journey: LedgerJourney
    let isLocked: Bool
    let formatter: LedgerDisplayFormatter
  }

  private var desk: Desk?

  func use(_ desk: Desk?) { self.desk = desk }

  var formatter: LedgerDisplayFormatter? { desk?.formatter }
  var ledgerURL: URL? { desk?.journey.ledgerURL }
  var snapshot: LedgerStore.LedgerReadSnapshot? {
    availability == .ready ? desk?.journey.snapshot : nil
  }

  var availability: Availability {
    guard let desk else { return .noLedger }
    if desk.isLocked { return .locked }
    if desk.journey.snapshot == nil { return .noLedger }
    return desk.journey.backgroundWork == nil ? .ready : .busy
  }

  func save(
    submissionID: String, amount: String, kind: LedgerEntryType, accountID: String,
    categoryID: String?, note: String?, day: SourceLocalDate, tags: LedgerTagLinks
  ) -> NativeEntrySaveResult {
    guard availability == .ready, let journey = desk?.journey else {
      return .notSaved("Not saved: the ledger isn't open.")
    }
    if !journey.isEditing {
      do { try journey.performBeginEditing() } catch {
        return .notSaved("Not saved: this ledger can't be edited now.")
      }
    }
    return journey.saveNativeEntry(
      amountLiteral: amount, kind: kind.kind, accountID: accountID, categoryID: categoryID, note: note,
      day: day, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
      submissionID: submissionID, tags: tags, isRefund: kind == .refund)
  }
}
