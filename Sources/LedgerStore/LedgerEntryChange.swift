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

    /// A closed entry can still name an earlier category in a chain of merges.
    func matches(_ current: State, in snapshot: LedgerStore.LedgerReadSnapshot) throws -> Bool {
      if self == current { return true }
      guard tags == current.tags, let target = current.draft.reportCategoryID,
        var id = draft.reportCategoryID, id != target
      else { return false }
      var seen: Set<String> = []
      while seen.insert(id).inserted,
        let category = snapshot.categories.first(where: { $0.id == id }),
        category.isMergedAway, let parent = category.parentID
      {
        if parent == target {
          return try LedgerBulkEditPlan.correctedDraft(draft, categoryID: target) == current.draft
        }
        id = parent
      }
      return false
    }
  }

  public struct Entry: Equatable, Sendable {
    public let transactionID: String
    /// What the entry said, or nil where it was closed or did not exist yet.
    public let before: State?
    public let after: State?
    /// A removed line can change places or trade entries with the first line.
    let closedAs: State?
    /// Adding IDs to the lines of an older split did not split a whole entry.
    let madeSplit: Bool
  }

  public let entries: [Entry]

  /// The change that leads back.
  public var reversed: LedgerEntryChange {
    LedgerEntryChange(
      entries: entries.map {
        .init(
          transactionID: $0.transactionID, before: $0.after, after: $0.before,
          closedAs: $0.closedAs, madeSplit: $0.madeSplit)
      })
  }

  /// What differs between two readings of one ledger. Nil when no entry changed, or when the
  /// command also changed something that undoing the entries alone would leave half done, such as
  /// a new installment plan with its payments.
  public static func between(
    _ old: LedgerStore.LedgerReadSnapshot, _ new: LedgerStore.LedgerReadSnapshot
  ) throws -> LedgerEntryChange? {
    let before = Dictionary(
      old.transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var entries: [Entry] = []
    for transaction in new.transactions {
      let previous = before[transaction.id]
      let (was, now) = (previous?.currentRevision, transaction.currentRevision)
      guard was?.id != now.id else { continue }
      let earlier = try was.map { try contents(of: $0, in: old) }
      let later = try contents(of: now, in: new)
      let from = was?.lifecycle == .active ? earlier : nil
      let to = now.lifecycle == .active ? later : nil
      guard from != to else { continue }
      let closed = to == nil ? later : (from == nil ? earlier : nil)
      entries.append(
        Entry(
          transactionID: transaction.id, before: from, after: to, closedAs: closed,
          madeSplit: now.draft.isSplitLineDraft && previous.map(LedgerEntryEdit.isSplitLine) == false))
    }
    guard !entries.isEmpty, old.installmentPlans == new.installmentPlans else { return nil }
    // Merging a category closes it, and entries can't go back to a closed one.
    let open = Set(old.categories.filter { $0.lifecycle == .active }.map(\.id))
    guard !new.categories.contains(where: { $0.lifecycle != .active && open.contains($0.id) })
    else { return nil }
    return LedgerEntryChange(entries: entries)
  }

  static func state(
    of revision: LedgerTransactionRevision, in snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> State? {
    guard revision.lifecycle == .active else { return nil }
    return try contents(of: revision, in: snapshot)
  }

  fileprivate static func contents(
    of revision: LedgerTransactionRevision, in snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> State {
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
    var steps: [LedgerStore.EntryStep] = []
    var moved = 0
    for entry in change.entries {
      // Check the actual closing revision. Its predecessor may be a later restore.
      // Undoing an addition closes it with the contents it was added with.
      guard let revision = current[entry.transactionID],
        (revision.lifecycle == .active) == (entry.after != nil),
        let expected = entry.after ?? entry.closedAs ?? entry.before,
        try expected.matches(LedgerEntryChange.contents(of: revision, in: snapshot), in: snapshot)
      else {
        moved += 1
        continue
      }
      guard let before = entry.before else {
        let draft = try entry.closedAs?.draft.markedWholeAgain(revision.draft.isWholeAgain)
        steps.append(
          .close(
            .init(
              transactionID: entry.transactionID, expectedCurrentRevisionID: revision.id,
              createdAt: createdAt, draft: draft)))
        continue
      }
      let draft = try before.draft.markedWholeAgain(
        (revision.draft.isWholeAgain || entry.madeSplit) && !before.draft.isSplitLineDraft)
      if entry.after == nil {
        steps.append(
          .reopen(
            .init(
              transactionID: entry.transactionID, expectedCurrentRevisionID: revision.id,
              createdAt: createdAt, draft: draft)))
      } else {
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
