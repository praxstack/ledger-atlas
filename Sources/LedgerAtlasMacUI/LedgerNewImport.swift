import Foundation
import LedgerCore
import LedgerStore
package import MMImport

/// The new ledger a Money Manager backup makes, as it will be once approved (#204).
///
/// Like `LedgerUpdate`, the whole ledger is written under a hidden name before the person sees the
/// review. The review can then compare every balance with Money Manager's, and approving only
/// gives the file its name instead of reading the backup again.
package struct LedgerNewImport: Sendable {
  package let destination: URL
  let hidden: URL
  package let receipt: ImportBalanceReceipt?
  package let contents: Contents

  /// What the ledger holds, for the person to recognise before they approve it.
  package struct Contents: Equatable, Sendable {
    package let entryCount: Int
    package let accountCount: Int
    package let categoryCount: Int
    package let firstDay: SourceLocalDate?
    package let lastDay: SourceLocalDate?
    package let repeatCount: Int
    /// Repeats Ledger Atlas can't express exactly. They stay in the import record only.
    package let leftOutRepeatCount: Int
    /// Entries the phone made while it was in another time zone than the chosen one (#296).
    package var awayCount = 0
  }

  /// Writes the prepared backup to `hidden`. Leaves nothing there when it fails. Calls `written`
  /// once the ledger is on disk, before it is opened and checked.
  static func prepare(
    _ prepared: ImportWorkspace.PreparedHandle, workspace: ImportWorkspace, at hidden: URL,
    for destination: URL, written: () -> Void = {}
  ) throws -> LedgerNewImport {
    do {
      _ = try workspace.commit(prepared, approval: workspace.approve(prepared))
      written()
      let store = try LedgerStore.openReadOnly(at: hidden)
      let snapshot = try store.readSnapshot()
      let zone = LedgerReimport.sourceTimeZone(of: snapshot)
      let repeats = snapshot.recurrenceRules.count { $0.lifecycle == .active }
      let days = snapshot.transactions.map(\.currentRevision.draft.occurredAt.localDay)
      return LedgerNewImport(
        destination: destination, hidden: hidden,
        receipt: receipt(
          for: snapshot, sourceBalances: workspace.sourceBalances(prepared),
          importID: store.latestImportID()),
        contents: Contents(
          entryCount: snapshot.transactions.count, accountCount: snapshot.accounts.count,
          categoryCount: snapshot.categories.count, firstDay: days.min(), lastDay: days.max(),
          repeatCount: repeats,
          leftOutRepeatCount: max(0, workspace.sourceRepeatCount(prepared) - repeats),
          awayCount: snapshot.transactions.count {
            $0.currentRevision.draft.occurredAt.timeZone != zone
          }))
    } catch {
      LedgerLocations.removeLedgerFiles(at: hidden)
      throw error
    }
  }

  /// Gives the ledger its name and returns where it is: another import may have taken the name
  /// since the review began.
  func publish() throws -> URL {
    let url = try LedgerLocations.publishImport(hidden, as: destination)
    Self.save(receipt, besideLedgerAt: url)
    return url
  }

  func discard() {
    LedgerLocations.removeLedgerFiles(at: hidden)
  }

  /// A receipt that can't be built never fails the import: it is a courtesy on top.
  static func receipt(
    for snapshot: LedgerStore.LedgerReadSnapshot, sourceBalances: MoneyManagerV19SourceBalances,
    importID: String?
  ) -> ImportBalanceReceipt? {
    try? ImportBalanceReceipt.build(
      source: sourceBalances, accounts: snapshot.accounts, transactions: snapshot.transactions,
      importedAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
      importID: importID, recurrenceRules: snapshot.recurrenceRules)
  }

  /// Saves the receipt beside the ledger, so Import Review can show it again. Whatever was there
  /// describes another import and must not reopen as this one's.
  static func save(_ receipt: ImportBalanceReceipt?, besideLedgerAt url: URL) {
    ImportBalanceReceipt.removeSidecar(besideLedgerAt: url)
    try? receipt?.write(besideLedgerAt: url)
  }
}
