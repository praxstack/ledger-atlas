import Foundation
import LedgerCore
import LedgerStore
package import MMImport

/// The open ledger as it will be with a newer phone backup laid under the Mac's work (#174).
///
/// The whole result is written under a hidden name before the person sees the review, so what
/// they approve is exactly what they get. The ledger itself is only read until then: approving
/// puts the new file under its name and keeps the ledger as it was under another one.
package struct LedgerUpdate: Sendable {
  package enum Failure: Error, Equatable, Sendable {
    /// The ledger was changed after the review was made, so the review no longer covers it.
    case ledgerChanged
    /// The update is in place and only opening it again failed.
    case updatedButNotOpened
  }

  /// An account whose balance the update changes. `before` is nil for a new account, `after` for
  /// one that goes.
  package struct Balance: Identifiable, Equatable, Sendable {
    package let id: String
    package let name: String
    package let before: CurrencyAmount?
    package let after: CurrencyAmount?
  }

  package let ledger: URL
  package let summary: LedgerReimport.Summary
  package let changedBalances: [Balance]
  package let unchangedAccountCount: Int
  let hidden: URL
  let reviewQueue: LedgerReviewQueue
  let distinctEntries: LedgerDistinctEntries
  let receipt: ImportBalanceReceipt?
  let version: FileVersion

  package var ledgerName: String { ledger.deletingPathExtension().lastPathComponent }

  /// Imports the prepared backup to `hidden` and lays the work from `ledger` on it. Leaves
  /// nothing under the hidden name when it fails.
  static func prepare(
    _ prepared: ImportWorkspace.PreparedHandle, workspace: ImportWorkspace, at hidden: URL,
    for ledger: URL, waitingForReview: LedgerReviewQueue, distinctEntries: LedgerDistinctEntries
  ) throws -> LedgerUpdate {
    do {
      let version = try FileVersion(of: ledger)
      _ = try workspace.commit(prepared, approval: workspace.approve(prepared))
      let new = try LedgerStore.openForMutation(at: hidden)
      let imported = try new.readSnapshot()
      // Money Manager's figures belong beside the import alone, before the Mac's entries.
      let receipt = try? ImportBalanceReceipt.build(
        source: workspace.sourceBalances(prepared), accounts: imported.accounts,
        transactions: imported.transactions,
        importedAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
        importID: new.latestImportID(), recurrenceRules: imported.recurrenceRules)
      let old = try LedgerStore.openReadOnly(at: ledger)
      let outcome = try LedgerReimport.carryForward(
        from: old, to: new, waitingForReview: waitingForReview, distinctEntries: distinctEntries,
        oldHasPhoneMarks: ImportBalanceReceipt.accountMarksApplied(
          besideLedgerAt: ledger, latestImportID: old.latestImportID()))
      let balances = try balances(before: old.readSnapshot(), after: new.readSnapshot())
      guard try FileVersion(of: ledger) == version else { throw Failure.ledgerChanged }
      return LedgerUpdate(
        ledger: ledger, summary: outcome.summary,
        changedBalances: balances.filter { $0.before != $0.after },
        unchangedAccountCount: balances.count { $0.before == $0.after }, hidden: hidden,
        reviewQueue: outcome.reviewQueue, distinctEntries: outcome.distinctEntries,
        receipt: receipt, version: version)
    } catch {
      LedgerLocations.removeLedgerFiles(at: hidden)
      throw error
    }
  }

  /// Puts the updated ledger under the ledger's name and returns where the ledger as it was
  /// is kept.
  func publish(on day: SourceLocalDate) throws -> URL {
    guard try FileVersion(of: ledger) == version else { throw Failure.ledgerChanged }
    // Where the Mac and the phone disagree is only written in this list, so it is saved before
    // the ledger is replaced, and the update stops when it can't be.
    try reviewQueue.write(besideLedgerAt: hidden)
    // The receipt can be done without, and so can these answers: the app asks again.
    try? distinctEntries.write(besideLedgerAt: hidden)
    try? receipt?.write(besideLedgerAt: hidden)
    return try LedgerLocations.publishUpdate(
      hidden, replacing: ledger, keepingItAs: Self.keptName(ledgerName, on: day))
  }

  func discard() {
    LedgerLocations.removeLedgerFiles(at: hidden)
  }

  /// "Home before 26 Dec 2026". The date is always in English, so that every language gives a
  /// name the file system and Open Ledger sort the same.
  static func keptName(_ name: String, on day: SourceLocalDate) -> String {
    "\(name.prefix(keptNameLength)) before \(day.day) \(months[day.month - 1]) \(day.year)"
  }

  /// How much of the ledger's name a copy keeps.
  static let keptNameLength = 40

  static let months = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
  ]

  private static func balances(
    before old: LedgerStore.LedgerReadSnapshot, after new: LedgerStore.LedgerReadSnapshot
  ) throws -> [Balance] {
    let before = try LedgerAccountBalanceSheet(
      accounts: old.accounts, transactions: old.transactions
    ).balances
    let after = try LedgerAccountBalanceSheet(
      accounts: new.accounts, transactions: new.transactions
    ).balances
    let kept = Set(new.accounts.map(\.id))
    let gone = old.accounts.filter { !kept.contains($0.id) }
    return (new.accounts + gone).map {
      Balance(id: $0.id, name: $0.name, before: before[$0.id], after: after[$0.id])
    }
  }

  /// Tells whether a ledger was written to: SQLite counts every change in the file's header.
  /// Dates aren't used, because opening a ledger may touch its attributes.
  struct FileVersion: Equatable, Sendable {
    let file: UInt64
    let size: UInt64
    let changeCounter: Data

    init(of url: URL) throws {
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      file = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
      size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      try handle.seek(toOffset: 24)
      changeCounter = try handle.read(upToCount: 4) ?? Data()
    }
  }
}

/// The words of the update review and of what can go wrong.
package enum LedgerUpdateWording {
  package static let offerMessage =
    "Update it to bring in what is new on the phone. Everything you did on the Mac is kept, and the ledger as it is now stays on this Mac as a copy. You review the changes before anything is replaced."

  package static let mayBeOlder =
    "The newest entries of this ledger are missing from the backup, and the backup has nothing newer. If you deleted those entries on the phone, go ahead. If not, make a new backup on the phone first."

  package static func mayMissEntries(_ count: Int) -> String {
    let entries = count == 1 ? "1 entry of this ledger isn't" : "\(count) entries of this ledger aren't"
    return
      "\(entries) in this backup, which comes from the other kind of phone, so the update removes \(count == 1 ? "it" : "them"). If you deleted \(count == 1 ? "it" : "them") on the phone, go ahead. If you kept using the old phone after moving, \(count == 1 ? "it" : "they") may be only there."
  }

  /// What the person must confirm before the update replaces anything, if something looks wrong.
  package static func warning(_ summary: LedgerReimport.Summary, ledger: String) -> (
    title: String, text: String
  )? {
    if summary.mayBeOlder { return ("This backup may be older than “\(ledger)”", mayBeOlder) }
    if summary.mayMissEntries {
      return (
        "This backup lacks entries of “\(ledger)”", mayMissEntries(summary.removedOnPhone)
      )
    }
    return nil
  }

  package static func failureTitle(_ error: any Error) -> String {
    error as? LedgerUpdate.Failure == .updatedButNotOpened
      ? "The ledger was updated but not opened" : "The ledger was not updated"
  }

  package static func failure(_ error: any Error, ledger: String) -> String {
    switch error {
    case LedgerReimport.Refusal.notTheSamePhone:
      "This backup shares no entry with “\(ledger)”, so it comes from another phone or another Money Manager. You can import it as a new ledger instead."
    case LedgerReimport.Refusal.olderBackup:
      "This backup is older than the one “\(ledger)” already has. Make a new backup on the phone, then import that one."
    case LedgerReimport.Refusal.currencyChanged(let account):
      "“\(account)” has another currency on the phone now, so the entries you made for it on the Mac no longer fit. You can import the backup as a new ledger instead."
    case LedgerUpdate.Failure.ledgerChanged:
      "“\(ledger)” was changed while the update was being reviewed. Import the backup again to review it once more."
    case LedgerUpdate.Failure.updatedButNotOpened:
      "“\(ledger)” has the backup's changes now, and the ledger as it was is kept as a copy. Choose Open Ledger if it doesn't open by itself."
    default:
      LedgerJourney.failureMessage(
        for: error, otherwise: "“\(ledger)” could not be updated from this backup.")
    }
  }

  /// Whether importing the same backup as a separate ledger would work where updating did not.
  package static func suggestsNewLedger(_ error: any Error) -> Bool {
    switch error as? LedgerReimport.Refusal {
    case .notTheSamePhone, .currencyChanged: true
    case .olderBackup, nil: false
    }
  }

  package struct Row: Equatable, Sendable {
    package let label: String
    package let value: String
    package let detail: String?
  }

  /// What the update does, one line per kind of change. Kinds with nothing in them are left out.
  /// `receipt` is the import's own, which knows the entries it left out for their amount.
  package static func rows(
    _ summary: LedgerReimport.Summary, receipt: ImportBalanceReceipt? = nil
  ) -> [Row] {
    var rows: [Row] = []
    func add(_ label: String, _ count: Int, _ detail: String? = nil) {
      if count > 0 { rows.append(Row(label: label, value: count.formatted(), detail: detail)) }
    }
    add("New from the phone", summary.newEntries)
    add("Changed on the phone", summary.changedOnPhone)
    add(
      "Deleted on the phone", summary.removedOnPhone,
      "You never changed them on the Mac, so they go here too.")
    add(
      "Can't be imported any more", summary.leftOutNow,
      "The phone still has them, but not in a form that can be imported. They go here too.")
    add(
      "Accounts set as on the phone", summary.accountMarksChanged,
      "Closed when deleted there, hidden, left out of totals, or counted again. Net worth changes with them; spending and income don't.")
    for account in receipt?.rows ?? [] {
      guard let amounts = account.oddAmounts else { continue }
      let keepingEdits = summary.keptDespiteOmission > 0
      add(
        keepingEdits ? "Phone amounts to check in \(account.name)" : "Left out of \(account.name)",
        amounts.count + (amounts.selfTransfers?.count ?? 0),
        account.oddAmountNotes(keepingEdits: keepingEdits).joined(separator: " "))
    }
    add("Phone entries you changed on the Mac", summary.editsKept, "Your version is kept.")
    add("Entries you added on the Mac", summary.macEntriesKept, "All of them are kept.")
    add(
      "Repeats added in both places", summary.repeatsJoined, "Each one is kept once, not twice.")
    add(
      "Changed in both places", summary.conflicts,
      "Your version is kept. They wait in To Review.")
    add(
      "Possible duplicates", summary.possibleDuplicates,
      "They look like entries you typed in on the Mac. Both are kept and wait in To Review.")
    return rows
  }

  package static func bringsNothing(_ summary: LedgerReimport.Summary) -> Bool {
    summary.newEntries + summary.changedOnPhone + summary.removedOnPhone + summary.leftOutNow
      + summary.conflicts + summary.accountMarksChanged == 0
  }
}
