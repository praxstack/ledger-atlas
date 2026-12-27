import LedgerCore

/// Why an entry can't be split over several categories. Nothing is written when one is thrown.
public enum LedgerSplitEntryRefusal: Error, Equatable, Sendable {
  /// Only a plain expense can be split: not income, a refund, a transfer or an adjustment.
  case notAnExpense
  /// It is already one line of a split purchase, a transfer's fee or an installment payment.
  case partOfSomethingElse
  /// A split needs two lines or more.
  case tooFewLines
  /// The lines don't add up to what was paid.
  case linesDoNotAddUp
}

extension LedgerApplication {
  /// Splits an entry already in the ledger over several categories. The entry itself becomes the
  /// first line and the other lines are added beside it, in one database transaction. The lines
  /// add up to what the entry shows; what it is to the last decimal is kept. What was
  /// paid, the account, the date, the note and the tags stay as they are.
  ///
  /// The entry is kept, not replaced, so its history and receipts stay with it and a later edit
  /// on the phone still finds it (ADR 0014). Repeating the same split changes nothing.
  public func splitEntry(
    transactionID: String, expectedCurrentRevisionID: String, purchaseID: String,
    lines: [LedgerSplitLine], createdAt: UTCInstant
  ) throws -> LedgerSplitPurchase {
    let snapshot = try snapshot()
    if let done = Self.splitPurchaseListing(from: snapshot).purchases.first(where: {
      $0.id == purchaseID
    }) {
      guard
        snapshot.transactions.contains(where: {
          $0.id == transactionID && $0.currentRevision.draft.splitPurchaseID == purchaseID
        })
      else { throw Error.invalidCommand }
      let asked = try LedgerSplitLine.settling(
        lines.sorted(by: Self.lineOrder), to: done.parentAmount)
      guard done.lines == asked else { throw Error.invalidCommand }
      return done
    }
    guard let entry = snapshot.transactions.first(where: { $0.id == transactionID }),
      entry.currentRevision.lifecycle == .active
    else { throw Error.invalidCommand }
    let current = entry.currentRevision
    guard current.id == expectedCurrentRevisionID else { throw LedgerStore.Error.revisionConflict }
    if let refusal = Self.splitRefusal(for: entry) { throw refusal }
    guard lines.count >= 2 else { throw LedgerSplitEntryRefusal.tooFewLines }
    let paid = current.draft.effects[0]
    guard
      let settled = try? LedgerSplitLine.settling(
        lines.sorted(by: Self.lineOrder), to: paid.amount),
      let draft = try? LedgerSplitDraft(
        id: purchaseID, accountID: paid.accountID, parentAmount: paid.amount, lines: settled,
        occurredAt: current.draft.occurredAt, note: current.draft.note,
        origin: current.draft.origin)
    else { throw LedgerSplitEntryRefusal.linesDoNotAddUp }
    // An undone split keeps its closed lines, so its IDs can't be used for another one.
    let known = Set(snapshot.transactions.map(\.id))
    guard
      !snapshot.transactions.contains(where: {
        $0.currentRevision.draft.splitPurchaseID == purchaseID
      }),
      try draft.lines.allSatisfy({
        try !known.contains(StableLedgerID.transaction(origin: draft.origin, localKey: $0.id))
      })
    else { throw Error.invalidCommand }
    let tags = snapshot.tags(forRevision: current.id)
    try store.changeLinkedTransactions(
      correcting: [
        .init(
          transactionID: transactionID, expectedCurrentRevisionID: current.id,
          draft: try Self.splitLineDraft(
            draft.lines[0], of: draft, keeping: current.draft.sourceLiterals),
          createdAt: max(createdAt, current.createdAt))
      ],
      closing: [],
      adding: try draft.lines.dropFirst().map { line in
        .init(
          idempotencyKey: line.id, draft: try Self.splitLineDraft(line, of: draft),
          createdAt: max(createdAt, current.createdAt), tags: tags)
      }, linkedFrom: transactionID, linkKind: .split)
    guard
      let purchase = Self.splitPurchaseListing(from: try store.readSnapshot()).purchases.first(
        where: { $0.id == purchaseID })
    else { throw Error.invalidCommand }
    return purchase
  }

  /// Why this entry can't be split, or nil when it can.
  public static func splitRefusal(for entry: LedgerTransactionSnapshot)
    -> LedgerSplitEntryRefusal?
  {
    let draft = entry.currentRevision.draft
    guard draft.kind == .expense, draft.effects.count == 1,
      draft.effects[0].direction == .decrease
    else { return .notAnExpense }
    guard !LedgerEntryEdit.isSplitLine(entry),
      !entry.links.contains(where: { $0.kind != .recurring && $0.kind != .split }),
      !draft.sourceLiterals.contains(where: { $0.field.hasPrefix("installment.") })
    else { return .partOfSomethingElse }
    return nil
  }

  private static func lineOrder(_ lhs: LedgerSplitLine, _ rhs: LedgerSplitLine) -> Bool {
    (lhs.displayOrder, lhs.id) < (rhs.displayOrder, rhs.id)
  }
}
