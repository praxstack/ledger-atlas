import LedgerCore

/// What one command did to the ledger's entries, so Edit › Undo can take it back and Redo can do
/// it again (#174). Undoing never erases: it adds a revision with what the entry said before, or
/// closes an entry the command added.
///
/// Only entries are covered. An account, category or budget made along the way stays.
public struct LedgerEntryChange: Equatable, Sendable {
  public struct State: Equatable, Sendable {
    public let draft: LedgerTransactionDraft
    public let tags: LedgerTagLinks

    /// The same, filed where its category was merged into since.
    func followingMerges(in snapshot: LedgerStore.LedgerReadSnapshot) throws -> State {
      State(draft: try LedgerStore.followingMerges(draft, in: snapshot), tags: tags)
    }
  }

  public struct Entry: Equatable, Sendable {
    public let transactionID: String
    /// What the entry said, or nil where it was closed or did not exist yet.
    public let before: State?
    public let after: State?
    /// What the entry was closed with, when that isn't what it said before: a line that made way
    /// for the first one of its split.
    var closedAs: LedgerTransactionDraft?
  }

  public let entries: [Entry]

  /// The change that leads back.
  public var reversed: LedgerEntryChange {
    LedgerEntryChange(
      entries: entries.map { .init(transactionID: $0.transactionID, before: $0.after, after: $0.before, closedAs: $0.closedAs) })
  }

  /// What differs between two readings of one ledger. Nil when no entry changed, or when the
  /// command also changed something that undoing the entries alone would leave half done, such as
  /// a new installment plan with its payments.
  public static func between(
    _ old: LedgerStore.LedgerReadSnapshot, _ new: LedgerStore.LedgerReadSnapshot
  ) throws -> LedgerEntryChange? {
    let before = Dictionary(
      old.transactions.map { ($0.id, $0.currentRevision) }, uniquingKeysWith: { first, _ in first })
    var entries: [Entry] = []
    for transaction in new.transactions {
      let (was, now) = (before[transaction.id], transaction.currentRevision)
      guard was?.id != now.id else { continue }
      let entry = Entry(
        transactionID: transaction.id, before: try was.flatMap { try state(of: $0, in: old) },
        after: try state(of: now, in: new),
        closedAs: now.lifecycle == .tombstoned && was?.lifecycle == .active
          && (was?.draft.effects != now.draft.effects
            || lineID(was?.draft) != lineID(now.draft)) ? now.draft : nil)
      if entry.before != entry.after { entries.append(entry) }
    }
    guard !entries.isEmpty, old.installmentPlans == new.installmentPlans else { return nil }
    // Merging a category closes it, and entries can't go back to a closed one.
    let open = Set(old.categories.filter { $0.lifecycle == .active }.map(\.id))
    guard !new.categories.contains(where: { $0.lifecycle != .active && open.contains($0.id) })
    else { return nil }
    return LedgerEntryChange(entries: entries)
  }

  private static func lineID(_ draft: LedgerTransactionDraft?) -> String? {
    draft?.sourceLiterals.first { $0.field == "split.lineID" }?.literal
  }

  static func state(
    of revision: LedgerTransactionRevision, in snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> State? {
    guard revision.lifecycle == .active else { return nil }
    return State(
      draft: try LedgerStore.withoutImportMarkers(revision.draft).markedWholeAgain(false),
      tags: snapshot.revisionTags[revision.id] ?? .empty)
  }

  /// "Add Entry", "Edit 3 Entries": what Undo and Redo name in the Edit menu.
  public var name: String {
    let verb =
      if entries.allSatisfy({ $0.before == nil }) { "Add" }
      else if entries.allSatisfy({ $0.after == nil }) { "Delete" }
      else { "Edit" }
    let isTransfer = entries.contains { ($0.after ?? $0.before)?.draft.kind == .transfer }
    // A transfer's fee is an entry of its own, but one thing to the person.
    if isTransfer, entries.count <= 2 { return "\(verb) Transfer" }
    return entries.count == 1 ? "\(verb) Entry" : "\(verb) \(entries.count) Entries"
  }
}

public enum LedgerEntryChangeRefusal: Error, Equatable {
  /// This many entries no longer say what the change left them saying.
  case changedSince(count: Int)
  /// Restoring a refund while the expense it pays back is still deleted.
  case refundNeedsExpense
  /// Restoring one line of a split that was undone: its money is back in the entry it came from.
  case splitWasUndone
}

extension LedgerApplication {
  /// Takes a change back in one step: every entry it touched says what it said before, or none
  /// does. Refused when any of them was changed again since.
  public func undo(_ change: LedgerEntryChange, createdAt: UTCInstant) throws {
    let snapshot = try snapshot()
    let current = Dictionary(
      snapshot.transactions.map { ($0.id, $0.currentRevision) },
      uniquingKeysWith: { first, _ in first })
    let history = Dictionary(
      snapshot.revisionHistory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var steps: [LedgerStore.EntryStep] = []
    var moved = 0
    for entry in change.entries {
      let now = try current[entry.transactionID].flatMap {
        try LedgerEntryChange.state(of: $0, in: snapshot)
      }
      let expected = try [entry.after, entry.after?.followingMerges(in: snapshot)]
      guard let revision = current[entry.transactionID], expected.contains(now) else {
        moved += 1
        continue
      }
      guard let before = entry.before else {
        if entry.after != nil {
          steps.append(
            .close(
              .init(
                transactionID: entry.transactionID, expectedCurrentRevisionID: revision.id,
                createdAt: createdAt, draft: entry.closedAs)))
        }
        continue
      }
      if entry.after == nil {
        // A closed entry comes back as it was before it was closed, which has to be what the
        // change found. A line that made way for the first one says something else since.
        guard let last = revision.predecessorID.flatMap({ history[$0] }),
          try LedgerEntryChange.state(of: last, in: snapshot) == before
        else {
          moved += 1
          continue
        }
        steps.append(
          .reopen(
            .init(
              transactionID: entry.transactionID, expectedCurrentRevisionID: revision.id,
              createdAt: createdAt, draft: last.draft)))
      } else {
        // Undoing a split: the entry says it is whole, because its links can't be taken away.
        let isJoined =
          revision.draft.isWholeAgain
          || (revision.draft.isSplitLineDraft && !before.draft.isSplitLineDraft)
        let draft = try before.draft.markedWholeAgain(
          isJoined && !before.draft.isSplitLineDraft)
        steps.append(
          .correct(
            .init(
              transactionID: entry.transactionID, expectedCurrentRevisionID: revision.id,
              draft: draft, createdAt: createdAt, tags: before.tags)))
      }
    }
    guard moved == 0 else { throw LedgerEntryChangeRefusal.changedSince(count: moved) }
    guard !steps.isEmpty else { return }
    try store.changeEntries(steps)
  }
}
