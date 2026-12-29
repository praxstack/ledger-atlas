import Foundation
import LedgerCore

/// One change applied to many ledger entries at once (#168).
public enum LedgerBulkChange: Equatable, Hashable, Sendable {
  /// Sets the category; nil leaves the entries with no category.
  case category(String?)
  case addTag(String)
  case removeTag(String)
  /// Closes the entries (#236): they leave every total and list, and their history stays.
  case delete
}

/// Why a bulk change was not made. Nothing is written when one of these is thrown.
public enum LedgerBulkEditRefusal: Error, Equatable, Sendable {
  case nothingSelected
  /// Transfers have no category, so a category can't be set on them.
  case transfersHaveNoCategory(count: Int)
  /// A split's lines keep their own categories; the split is edited instead.
  case splitLinesKeepTheirCategories(count: Int)
  /// The category is for another kind of entry (an expense category on income, for example).
  case categoryDoesNotFit(count: Int)
  /// The category or tag is not in this ledger, or has been closed.
  case unavailableCategoryOrTag
  /// Entries on a closed account can't be changed until the account is reopened.
  case closedAccount(count: Int)
  /// Closed (deleted) entries can't be changed.
  case closedEntries(count: Int)
  /// Every selected entry is already as asked.
  case nothingToChange
  /// Reverting: these entries were changed again after the bulk change, so it is left as is.
  case changedSince(count: Int)
  /// These entries already carry the most tags an entry can have.
  case tooManyTags(count: Int)
  /// Deleting: refunds made from these expenses would be left paying back nothing.
  case expensesHaveRefunds(count: Int)
}

/// What a bulk change will do, worked out before anything is written: the confirm sheet shows
/// its counts, and `LedgerApplication.applyBulkEdit` writes exactly these revisions.
public struct LedgerBulkEditPlan: Sendable {
  package struct Target: Sendable {
    package let current: LedgerTransactionRevision
    package let currentTags: LedgerTagLinks
    package let draft: LedgerTransactionDraft
    package let tags: LedgerTagLinks
  }

  public let change: LedgerBulkChange
  /// Entries the person selected.
  public let selectedCount: Int
  /// Entries added because they are linked to a selected one (the other payments of an
  /// installment plan, the lines of a split, a transfer's fee, and refunds of an expense whose
  /// category changes).
  public let linkedCount: Int
  /// Entries already as asked; they get no new revision.
  public let unchangedCount: Int
  package let targets: [Target]

  /// Entries that get a new revision.
  public var changeCount: Int { targets.count }

  /// Works out the change against `snapshot`. Throws `LedgerBulkEditRefusal` when the change
  /// can't be made as a whole.
  public static func make(
    _ change: LedgerBulkChange, transactionIDs: [String],
    in snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> LedgerBulkEditPlan {
    let selected = Array(Set(transactionIDs))
    guard !selected.isEmpty else { throw LedgerBulkEditRefusal.nothingSelected }
    let byID = Dictionary(
      snapshot.transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    if change == .delete { return try deletion(of: selected, in: byID, snapshot: snapshot) }
    var group = linkedGroup(of: selected, in: byID)
    if case .category = change { group += refunds(ofAnyIn: group, in: snapshot) }
    var entries = group.compactMap { byID[$0] }
    let closed = entries.filter { $0.currentRevision.lifecycle != .active }.count
    guard closed == 0 else { throw LedgerBulkEditRefusal.closedEntries(count: closed) }

    switch change {
    case .category(let categoryID):
      // A transfer has no category, so one only linked in (the transfer a selected fee belongs
      // to) is left out; a selected transfer is refused below.
      let picked = Set(selected)
      entries.removeAll { $0.currentRevision.draft.kind == .transfer && !picked.contains($0.id) }
      if let categoryID {
        guard
          let category = snapshot.categories.first(where: { $0.id == categoryID }),
          category.lifecycle == .active
        else { throw LedgerBulkEditRefusal.unavailableCategoryOrTag }
        let transfers = entries.filter { $0.currentRevision.draft.kind == .transfer }.count
        guard transfers == 0 else {
          throw LedgerBulkEditRefusal.transfersHaveNoCategory(count: transfers)
        }
        let misfits = entries.filter { !category.kind.accepts($0.currentRevision.draft) }
          .count
        guard misfits == 0 else { throw LedgerBulkEditRefusal.categoryDoesNotFit(count: misfits) }
      } else {
        let transfers = entries.filter { $0.currentRevision.draft.kind == .transfer }.count
        guard transfers == 0 else {
          throw LedgerBulkEditRefusal.transfersHaveNoCategory(count: transfers)
        }
      }
      let splitLines = entries.filter(LedgerEntryEdit.isSplitLine).count
      guard splitLines == 0 else {
        throw LedgerBulkEditRefusal.splitLinesKeepTheirCategories(count: splitLines)
      }
    case .addTag(let tagID):
      guard snapshot.tags.contains(where: { $0.id == tagID && $0.lifecycle == .active }) else {
        throw LedgerBulkEditRefusal.unavailableCategoryOrTag
      }
    case .removeTag, .delete:
      break
    }

    if case .addTag(let tagID) = change {
      let full = entries.filter { entry in
        let tags = snapshot.tags(forRevision: entry.currentRevision.id).tagIDs
        return !tags.contains(tagID) && tags.count >= LedgerTagLinks.maximumCount
      }.count
      guard full == 0 else { throw LedgerBulkEditRefusal.tooManyTags(count: full) }
    }

    var targets: [Target] = []
    var unchanged = 0
    for entry in entries {
      let current = entry.currentRevision
      let currentTags = snapshot.tags(forRevision: current.id)
      var categoryID = current.draft.reportCategoryID
      var tagIDs = currentTags.tagIDs
      switch change {
      case .category(let newCategory): categoryID = newCategory
      case .addTag(let tagID): if !tagIDs.contains(tagID) { tagIDs.append(tagID) }
      case .removeTag(let tagID): tagIDs.removeAll { $0 == tagID }
      case .delete: break
      }
      let tags = try LedgerTagLinks(tagIDs)
      guard categoryID != current.draft.reportCategoryID || tags != currentTags else {
        unchanged += 1
        continue
      }
      targets.append(
        Target(
          current: current, currentTags: currentTags,
          draft: try refiled(current.draft, categoryID: categoryID, automatic: false), tags: tags))
    }
    guard !targets.isEmpty else { throw LedgerBulkEditRefusal.nothingToChange }
    let closedAccounts = Set(snapshot.accounts.filter { $0.lifecycle != .active }.map(\.id))
    let onClosed = targets.filter { target in
      target.draft.effects.contains { closedAccounts.contains($0.accountID) }
    }.count
    guard onClosed == 0 else { throw LedgerBulkEditRefusal.closedAccount(count: onClosed) }
    return LedgerBulkEditPlan(
      change: change, selectedCount: selected.count,
      linkedCount: entries.count - selected.filter { byID[$0] != nil }.count,
      unchangedCount: unchanged, targets: targets)
  }

  /// Deleting takes no more than deleting one by one would: a split goes with all its lines and
  /// a transfer with its fee, since neither reads as anything without them. A fee on its own, or
  /// one payment of an installment plan, goes alone; the person did not pick the rest, and
  /// earlier payments were really made.
  private static func deletion(
    of selected: [String], in byID: [String: LedgerTransactionSnapshot],
    snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> LedgerBulkEditPlan {
    var group = Set(selected.filter { byID[$0] != nil })
    let picked = group
    for id in picked {
      guard let entry = byID[id], entry.currentRevision.lifecycle == .active else { continue }
      group.formUnion(companions(of: entry, in: byID))
    }
    let entries = group.sorted().compactMap { byID[$0] }
    let open = entries.filter { $0.currentRevision.lifecycle == .active }
    guard !open.isEmpty else { throw LedgerBulkEditRefusal.nothingToChange }
    let refunded = Set(
      snapshot.transactions.lazy.filter {
        $0.currentRevision.lifecycle == .active && !group.contains($0.id)
      }.compactMap(\.currentRevision.draft.refundedTransactionID))
    let kept = open.filter { refunded.contains($0.id) }.count
    guard kept == 0 else { throw LedgerBulkEditRefusal.expensesHaveRefunds(count: kept) }
    let targets = open.map { entry in
      let tags = snapshot.tags(forRevision: entry.currentRevision.id)
      return Target(
        current: entry.currentRevision, currentTags: tags, draft: entry.currentRevision.draft,
        tags: tags)
    }
    return LedgerBulkEditPlan(
      change: .delete, selectedCount: selected.count,
      linkedCount: open.filter { !picked.contains($0.id) }.count,
      unchangedCount: picked.count - open.filter { picked.contains($0.id) }.count,
      targets: targets)
  }

  /// Whether a link is left from a split that was undone. Links are never removed, so the line it
  /// goes to names another purchase than the entry it comes from, which names none while it is
  /// whole and a new one once it is split again.
  static func isLeftOver(
    _ link: LedgerTransactionLink, in byID: [String: LedgerTransactionSnapshot]
  ) -> Bool {
    func purchaseID(_ id: String) -> String? {
      byID[id]?.currentRevision.draft.sourceLiterals.first { $0.field == "split.purchaseID" }?
        .literal
    }
    return link.kind == .split
      && purchaseID(link.fromTransactionID) != purchaseID(link.toTransactionID)
  }

  /// What is deleted and restored with an entry: a split line's other lines, a transfer's fees.
  static func companions(
    of entry: LedgerTransactionSnapshot, in byID: [String: LedgerTransactionSnapshot]
  ) -> Set<String> {
    if entry.currentRevision.draft.kind == .transfer {
      return Set(
        entry.links.filter { $0.kind == .related && $0.fromTransactionID == entry.id }
          .map(\.toTransactionID))
    }
    // Every line links to the first one, which holds all the links.
    let parents = entry.links.filter { $0.kind == .split && !isLeftOver($0, in: byID) }
      .compactMap { byID[$0.fromTransactionID] }
    return Set(
      parents.flatMap { parent in
        [parent.id]
          + parent.links.filter {
            $0.kind == .split && $0.fromTransactionID == parent.id && !isLeftOver($0, in: byID)
          }
          .map(\.toTransactionID)
      }
    ).subtracting([entry.id])
  }

  /// The selected entries and everything linked to them as one item: a split's lines, an
  /// installment plan's payments, a transfer and its fee. Recurring occurrences stay separate:
  /// each date is its own entry.
  static func linkedGroup(
    of selected: [String], in byID: [String: LedgerTransactionSnapshot]
  ) -> [String] {
    var seen = Set<String>()
    var queue = selected.filter { byID[$0] != nil }
    var ordered: [String] = []
    while let id = queue.popLast() {
      guard seen.insert(id).inserted, let entry = byID[id] else { continue }
      ordered.append(id)
      for link in entry.links where link.kind != .recurring {
        // The lines of a split that was undone stay deleted, whatever happens to the entry.
        if isLeftOver(link, in: byID) { continue }
        let other = link.fromTransactionID == id ? link.toTransactionID : link.fromTransactionID
        if !seen.contains(other) { queue.append(other) }
      }
    }
    return ordered.sorted()
  }

  /// Open refunds filed under the category of the expense in `group` they pay back: they are
  /// refiled with it. Those on a closed account are refiled too, by the store, but can't be part
  /// of a plan.
  private static func refunds(
    ofAnyIn group: [String], in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> [String] {
    let members = Set(group)
    let categories = Dictionary(
      snapshot.transactions.filter { members.contains($0.id) }
        .map { ($0.id, $0.currentRevision.draft.reportCategoryID) },
      uniquingKeysWith: { first, _ in first })
    let open = Set(snapshot.accounts.filter { $0.lifecycle == .active }.map(\.id))
    return snapshot.transactions.filter { entry in
      let revision = entry.currentRevision
      guard revision.lifecycle == .active, !members.contains(entry.id),
        let expenseID = revision.draft.refundedTransactionID,
        let category = categories[expenseID]
      else { return false }
      return category == revision.draft.reportCategoryID
        && revision.draft.effects.allSatisfy { open.contains($0.accountID) }
    }.map(\.id).sorted()
  }

  /// Automatic refiling by a merge or by following one. A person's bulk edit goes through
  /// the separate path above, even if it picks the same destination.
  package static func correctedDraft(
    _ draft: LedgerTransactionDraft, categoryID: String?
  ) throws -> LedgerTransactionDraft {
    try refiled(draft, categoryID: categoryID, automatic: true)
  }

  private static func refiled(
    _ draft: LedgerTransactionDraft, categoryID: String?, automatic: Bool
  ) throws -> LedgerTransactionDraft {
    var literals = draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") }
    // The origin survives edits, deletion and undo. Import markers only exist on revision one.
    if draft.categoryID != categoryID, !draft.isRefund {
      let field = LedgerTransactionDraft.mergeDestinationField
      literals.removeAll { $0.field == field }
      if automatic, draft.origin.carriesImportProvenance, let categoryID {
        literals.append(try LedgerSourceLiteral(field: field, literal: categoryID))
      }
    }
    return try LedgerTransactionDraft(
      effects: draft.effects, categoryID: draft.isRefund ? nil : categoryID, kind: draft.kind,
      occurredAt: draft.occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
      sourceLiterals: draft.isRefund
        ? try LedgerTransactionDraft.refundLiterals(literals, categoryID: categoryID) : literals,
      origin: draft.origin)
  }
}

/// What a bulk change wrote, kept so it can be reverted as one step.
public struct LedgerBulkEditReceipt: Equatable, Sendable {
  public struct Entry: Equatable, Sendable {
    public let transactionID: String
    /// The revision the bulk change replaced, and its tags.
    public let before: LedgerTransactionRevision
    public let beforeTags: LedgerTagLinks
    /// The revision the bulk change wrote.
    public let afterRevisionID: String
  }

  public let change: LedgerBulkChange
  public let entries: [Entry]
}
