import CoreFoundation
import CryptoKit
import Foundation
import LedgerCore

// ponytail: a portable package is capped at 64 MiB, 64 levels, and one million JSON
// structural tokens; replace JSONSerialization with a streaming decoder before raising them.
private let maximumPortablePackageBytes = 64 * 1_024 * 1_024
private let maximumPortableJSONNesting = 64
/// For names of fields. Values are as large as the package allows: a receipt is one string.
private let maximumPortableJSONKeyBytes = 1_024 * 1_024
private let maximumPortableJSONStructuralTokens = 1_000_000

public struct LedgerApplication: LedgerClient {
  public enum Error: Swift.Error, Equatable, Sendable {
    case invalidCommand
    case ledgerUnchanged
    /// The package holds imported history signed with a receipt key this Mac does not have.
    case packageReceiptKeyMissing
    /// The package's imported history comes from a different canonical schema.
    case packageSchemaMismatch
    /// The package's imported history does not rebuild the ledger it was exported from.
    case packageTampered
    /// The ledger's imported history is too large for a portable package. Nothing was written;
    /// the exact SQLite backup carries it.
    case packageTooLarge
  }

  let store: LedgerStore

  public init(store: LedgerStore) {
    self.store = store
  }

  public func snapshot() throws -> LedgerStore.LedgerReadSnapshot {
    try store.readSnapshot()
  }

  public func checksum() throws -> String {
    try store.semanticChecksum()
  }

  public func createAccount(_ account: LedgerAccount) throws {
    try store.createAccount(account)
  }

  /// Creates an account and the entry that gives it its opening balance, in one step.
  public func createAccount(
    _ account: LedgerAccount, openingKey: String, opening: LedgerTransactionDraft,
    createdAt: UTCInstant
  ) throws {
    _ = try store.createAccount(
      account, opening: .init(idempotencyKey: openingKey, draft: opening, createdAt: createdAt))
  }

  public func createAccountGroup(_ group: LedgerAccountGroup) throws {
    try store.createAccountGroup(group)
  }

  public func updateAccount(_ account: LedgerAccount) throws {
    try store.updateAccount(account)
  }

  public func updateAccountGroup(_ group: LedgerAccountGroup) throws {
    try store.updateAccountGroup(group)
  }

  public func tombstoneAccount(_ accountID: String) throws {
    try store.tombstoneAccount(accountID)
  }

  public func createCategory(_ category: LedgerCategory) throws {
    try store.createCategory(category)
  }

  public func updateCategory(_ category: LedgerCategory) throws {
    try store.updateCategory(category)
  }

  public func tombstoneCategory(_ categoryID: String) throws {
    try store.tombstoneCategory(categoryID)
  }

  public func createTransaction(
    idempotencyKey: String, draft: LedgerTransactionDraft, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try createTransaction(
      idempotencyKey: idempotencyKey, draft: draft, createdAt: createdAt, tags: .empty)
  }

  public func createTransaction(
    idempotencyKey: String, draft: LedgerTransactionDraft, createdAt: UTCInstant,
    tags: LedgerTagLinks
  ) throws -> LedgerTransactionRevision {
    try store.createTransaction(
      .init(idempotencyKey: idempotencyKey, draft: draft, createdAt: createdAt, tags: tags)
    ).revision
  }

  /// Plans importing an XLSX workbook into this ledger. Nothing is written.
  public func planXLSXImport(_ content: LedgerXLSXExchange.Content) throws
    -> LedgerXLSXImportPlan
  {
    LedgerXLSXImportPlan(content: content, existing: .init(snapshot: try snapshot()))
  }

  /// Applies a plan from `planXLSXImport` in one step: all of it is added, or nothing.
  public func applyXLSXImport(_ plan: LedgerXLSXImportPlan, createdAt: UTCInstant) throws {
    try store.applyXLSXImport(plan, createdAt: createdAt)
  }

  public func createTag(_ tag: LedgerTag) throws {
    try store.createTag(tag)
  }

  /// Renames or retires a tag. Stored links keep pointing at the same ID.
  public func updateTag(_ tag: LedgerTag) throws {
    try store.updateTag(tag)
  }

  public func saveTransactionTemplate(_ template: LedgerTransactionTemplate) throws {
    try store.saveTransactionTemplate(template)
  }

  public func saveMemo(_ memo: LedgerMemo) throws {
    try store.saveMemo(memo)
  }

  public func correctTransaction(
    transactionID: String, expectedCurrentRevisionID: String, draft: LedgerTransactionDraft,
    createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try store.correctTransaction(
      .init(
        transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
        draft: draft, createdAt: createdAt)
    ).revision
  }

  /// Corrects a transaction and sets the new revision's tags. Nil tags keep the current ones.
  public func correctTransaction(
    transactionID: String, expectedCurrentRevisionID: String, draft: LedgerTransactionDraft,
    createdAt: UTCInstant, tags: LedgerTagLinks?
  ) throws -> LedgerTransactionRevision {
    try store.correctTransaction(
      .init(
        transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
        draft: draft, createdAt: createdAt, tags: tags)
    ).revision
  }

  /// Writes a bulk change (#168) planned with `LedgerBulkEditPlan.make`: one new revision per
  /// entry, all in one database transaction, so a failure anywhere leaves the ledger unchanged.
  /// An entry changed after the plan was made fails the whole change too.
  public func applyBulkEdit(_ plan: LedgerBulkEditPlan, createdAt: UTCInstant) throws
    -> LedgerBulkEditReceipt
  {
    let results: [LedgerStore.MutationResult]
    if plan.change == .delete {
      results = try store.tombstoneLinkedTransactions(
        plan.targets.map {
          .init(
            transactionID: $0.current.transactionID, expectedCurrentRevisionID: $0.current.id,
            createdAt: createdAt)
        })
    } else {
      results = try store.correctLinkedTransactions(
        plan.targets.map { target in
          .init(
            transactionID: target.current.transactionID,
            expectedCurrentRevisionID: target.current.id, draft: target.draft,
            createdAt: createdAt, tags: target.tags)
        })
    }
    return LedgerBulkEditReceipt(
      change: plan.change,
      entries: zip(plan.targets, results).map { target, result in
        .init(
          transactionID: target.current.transactionID, before: target.current,
          beforeTags: target.currentTags, afterRevisionID: result.revision.id)
      })
  }

  /// Reverts a bulk change as one step: every entry it touched gets a new revision with the
  /// category and tags it had before, or is reopened after a bulk delete, all or none. Refused when any of them was changed again
  /// since, so a later edit is never undone by accident.
  public func revertBulkEdit(_ receipt: LedgerBulkEditReceipt, createdAt: UTCInstant) throws {
    let written: LedgerLifecycleState = receipt.change == .delete ? .tombstoned : .active
    let current = Dictionary(
      try snapshot().transactions.map { ($0.id, $0.currentRevision) },
      uniquingKeysWith: { first, _ in first })
    let moved = receipt.entries.filter { entry in
      guard let revision = current[entry.transactionID] else { return true }
      return revision.id != entry.afterRevisionID || revision.lifecycle != written
    }.count
    guard moved == 0 else { throw LedgerBulkEditRefusal.changedSince(count: moved) }
    guard !receipt.entries.isEmpty else { return }
    if receipt.change == .delete {
      _ = try store.reopenLinkedTransactions(
        receipt.entries.map {
          .init(
            transactionID: $0.transactionID, expectedCurrentRevisionID: $0.afterRevisionID,
            createdAt: createdAt)
        })
      return
    }
    let requests = try receipt.entries.map { entry in
      LedgerStore.CorrectTransactionRequest(
        transactionID: entry.transactionID, expectedCurrentRevisionID: entry.afterRevisionID,
        draft: try LedgerBulkEditPlan.correctedDraft(
          entry.before.draft, categoryID: entry.before.draft.reportCategoryID),
        createdAt: createdAt, tags: entry.beforeTags)
    }
    try store.changeEntries(requests.map(LedgerStore.EntryStep.correct))
  }

  public func tombstoneTransaction(
    transactionID: String, expectedCurrentRevisionID: String, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try store.tombstoneTransaction(
      .init(
        transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
        createdAt: createdAt)
    ).revision
  }

  /// Reopens closed entries in one step (#236), each with the details and tags it was closed
  /// with. A split's lines and a transfer's fee come back with it when they were closed in the same
  /// step; a line or fee deleted before that was meant to go.
  /// Returns the new revisions, those asked for first.
  @discardableResult
  public func reopenTransactions(_ transactionIDs: [String], createdAt: UTCInstant) throws
    -> [LedgerTransactionRevision]
  {
    let snapshot = try snapshot()
    let transactions = Dictionary(
      snapshot.transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let history = Dictionary(
      snapshot.revisionHistory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var ordered: [String] = []
    var seen = Set<String>()
    for id in transactionIDs where seen.insert(id).inserted {
      guard transactions[id]?.currentRevision.lifecycle == .tombstoned else {
        throw Error.invalidCommand
      }
      ordered.append(id)
    }
    guard !ordered.isEmpty else { throw Error.invalidCommand }
    for id in ordered {
      guard let entry = transactions[id] else { continue }
      let companions = LedgerBulkEditPlan.companions(of: entry, in: transactions).sorted()
      for companion in companions where !seen.contains(companion) {
        guard let revision = transactions[companion]?.currentRevision,
          revision.lifecycle == .tombstoned,
          Self.closedTogether(revision, entry.currentRevision, in: history)
        else { continue }
        seen.insert(companion)
        ordered.append(companion)
      }
    }
    let lineOfUndoneSplit = ordered.contains { id in
      transactions[id]?.links.contains {
        $0.toTransactionID == id && LedgerBulkEditPlan.isLeftOver($0, in: transactions)
      } == true
    }
    guard !lineOfUndoneSplit else { throw LedgerEntryChangeRefusal.splitWasUndone }
    for id in ordered {
      guard let expenseID = transactions[id]?.currentRevision.draft.refundedTransactionID,
        let expense = transactions[expenseID]?.currentRevision
      else { continue }
      guard expense.lifecycle == .active || seen.contains(expenseID) else {
        throw LedgerEntryChangeRefusal.refundNeedsExpense
      }
    }
    var linePlaces = Self.linePlaces(in: snapshot)
    return try store.reopenLinkedTransactions(
      ordered.compactMap { transactions[$0]?.currentRevision }.map {
        .init(
          transactionID: $0.transactionID, expectedCurrentRevisionID: $0.id, createdAt: createdAt,
          draft: try Self.withFreePlace($0.draft, among: &linePlaces))
      }
    ).map(\.revision)
  }

  /// The places the open lines of each split purchase have in it.
  private static func linePlaces(in snapshot: LedgerStore.LedgerReadSnapshot) -> [String: Set<Int>] {
    var places: [String: Set<Int>] = [:]
    for revision in snapshot.transactions.lazy.map(\.currentRevision)
    where revision.lifecycle == .active {
      if let (purchaseID, place) = linePlace(revision.draft) {
        places[purchaseID, default: []].insert(place)
      }
    }
    return places
  }

  private static func linePlace(_ draft: LedgerTransactionDraft) -> (purchaseID: String, place: Int)? {
    guard let purchaseID = draft.splitPurchaseID,
      let place = draft.sourceLiterals.first(where: { $0.field == "split.lineOrder" })
        .flatMap({ Int($0.literal) })
    else { return nil }
    return (purchaseID, place)
  }

  /// A line that comes back to its split goes last when its place was given to another line
  /// meanwhile: two lines in one place can't be read as a purchase.
  private static func withFreePlace(
    _ draft: LedgerTransactionDraft, among places: inout [String: Set<Int>]
  ) throws -> LedgerTransactionDraft {
    guard let (purchaseID, place) = linePlace(draft) else { return draft }
    guard !places[purchaseID, default: []].insert(place).inserted else { return draft }
    let free = (places[purchaseID]?.max() ?? place) + 1
    places[purchaseID]?.insert(free)
    return try LedgerTransactionDraft(
      effects: draft.effects, categoryID: draft.categoryID, kind: draft.kind,
      occurredAt: draft.occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
      sourceLiterals: draft.sourceLiterals.map {
        $0.field == "split.lineOrder"
          ? try LedgerSourceLiteral(field: $0.field, literal: String(free)) : $0
      }, origin: draft.origin)
  }

  /// Whether two closing revisions can come from one step. Everything a step writes has the step's
  /// time, except on an entry whose version before it is later, after the Mac's clock was set
  /// back: that one keeps the later time, which only says the step was no later.
  private static func closedTogether(
    _ first: LedgerTransactionRevision, _ second: LedgerTransactionRevision,
    in history: [String: LedgerTransactionRevision]
  ) -> Bool {
    func isLate(_ revision: LedgerTransactionRevision) -> Bool {
      revision.predecessorID.flatMap { history[$0] }?.createdAt == revision.createdAt
    }
    if first.createdAt == second.createdAt { return true }
    return first.createdAt < second.createdAt ? isLate(second) : isLate(first)
  }

  /// Closes a transfer and its fee in one step. A fee closed earlier is left as it is.
  public func tombstoneTransfer(
    transactionID: String, expectedCurrentRevisionID: String, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    let transactions = try snapshot().transactions
    guard let transfer = transactions.first(where: { $0.id == transactionID }),
      transfer.currentRevision.draft.kind == .transfer
    else { throw Error.invalidCommand }
    let requests =
      [
        LedgerStore.TombstoneTransactionRequest(
          transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
          createdAt: createdAt)
      ]
      + Self.fees(of: transfer, in: transactions).map {
        .init(
          transactionID: $0.id, expectedCurrentRevisionID: $0.currentRevision.id,
          createdAt: max(createdAt, $0.currentRevision.createdAt))
      }
    return try store.tombstoneLinkedTransactions(requests)[0].revision
  }

  /// The open fee entries a transfer points at.
  private static func fees(
    of transfer: LedgerTransactionSnapshot, in transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerTransactionSnapshot] {
    let ids = Set(
      transfer.links.filter { $0.kind == .related && $0.fromTransactionID == transfer.id }
        .map(\.toTransactionID))
    return transactions.filter { ids.contains($0.id) && $0.currentRevision.lifecycle == .active }
  }

  /// What moves when `entry` changes date: a split's other lines, or a transfer's open fee that is
  /// still on the transfer's day. A fee moved to its own day, as when a bank charges it later,
  /// stays there.
  package static func movingAlong(
    with entry: LedgerTransactionSnapshot, in transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerTransactionSnapshot] {
    if entry.currentRevision.draft.kind == .transfer {
      let day = entry.currentRevision.draft.occurredAt.localDay
      return fees(of: entry, in: transactions).filter {
        $0.currentRevision.draft.occurredAt.localDay == day
      }
    }
    // Every line links to the first one.
    let parents = Set(entry.links.filter { $0.kind == .split }.map(\.fromTransactionID))
    guard !parents.isEmpty else { return [] }
    return transactions.filter { other in
      other.id != entry.id && other.currentRevision.lifecycle == .active
        && other.links.contains { $0.kind == .split && parents.contains($0.fromTransactionID) }
    }
  }

  /// Moves an entry to another day, keeping its time of day, zone and everything else. What was
  /// recorded as one purchase moves together (`movingAlong`). Installment payments and recurring
  /// occurrences each keep their own date.
  /// Returns the entry's new revision, or its current one when nothing changes.
  public func correctDate(
    transactionID: String, expectedCurrentRevisionID: String, day: SourceLocalDate,
    createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    let transactions = try snapshot().transactions
    guard let entry = transactions.first(where: { $0.id == transactionID }) else {
      throw Error.invalidCommand
    }
    // An old version can only repeat an answer already given or be refused. Nothing moves along
    // with it, so a late repeat never leaves a split or a fee on another day than its entry.
    let isCurrent = expectedCurrentRevisionID == entry.currentRevision.id
    let group = [entry] + (isCurrent ? Self.movingAlong(with: entry, in: transactions) : [])
    let requests = try group.compactMap { member -> LedgerStore.CorrectTransactionRequest? in
      let current = member.currentRevision
      let occurredAt = try current.draft.occurredAt.moved(to: day)
      // The named entry is always sent, so an edit made from an old version is still refused.
      guard member.id == entry.id || occurredAt != current.draft.occurredAt else { return nil }
      return .init(
        transactionID: member.id,
        expectedCurrentRevisionID: member.id == entry.id
          ? expectedCurrentRevisionID : current.id,
        draft: try Self.draft(current.draft, occurredAt: occurredAt),
        createdAt: max(createdAt, current.createdAt))
    }
    guard
      requests.count > 1 || !isCurrent
        || entry.currentRevision.draft.occurredAt.localDay != day
    else { return entry.currentRevision }
    return try store.correctLinkedTransactions(requests)[0].revision
  }

  /// Corrects everything about an entry at once (#271): one new revision, and none when nothing
  /// changes. A new date moves what moves with the entry (`movingAlong`), all in one database
  /// transaction. Nil `tags` keep the entry's tags.
  public func editEntry(
    transactionID: String, expectedCurrentRevisionID: String, to edit: LedgerEntryEdit,
    tags: LedgerTagLinks? = nil, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    let snapshot = try snapshot()
    guard let entry = snapshot.transactions.first(where: { $0.id == transactionID }),
      !LedgerEntryEdit.isSplitLine(entry), entry.currentRevision.lifecycle == .active
    else { throw Error.invalidCommand }
    let current = entry.currentRevision
    guard current.id == expectedCurrentRevisionID else { throw LedgerStore.Error.revisionConflict }
    var draft = try edit.draft(correcting: current.draft, accounts: snapshot.accounts)
    var requests: [LedgerStore.CorrectTransactionRequest] = []
    if edit.day != current.draft.occurredAt.localDay {
      draft = try Self.draft(draft, occurredAt: draft.occurredAt.moved(to: edit.day))
      requests = try Self.movingAlong(with: entry, in: snapshot.transactions).map { other in
        let revision = other.currentRevision
        return .init(
          transactionID: other.id, expectedCurrentRevisionID: revision.id,
          draft: try Self.draft(
            revision.draft, occurredAt: revision.draft.occurredAt.moved(to: edit.day)),
          createdAt: max(createdAt, revision.createdAt))
      }
    }
    // Only a real change is written: the dropped import markers alone are not one.
    let currentTags = snapshot.tags(forRevision: current.id)
    guard edit != LedgerEntryEdit(current.draft) || (tags ?? currentTags) != currentTags else {
      return current
    }
    requests.insert(
      .init(
        transactionID: entry.id, expectedCurrentRevisionID: current.id, draft: draft,
        createdAt: max(createdAt, current.createdAt), tags: tags), at: 0)
    return try store.correctLinkedTransactions(requests)[0].revision
  }

  /// The draft on another date. Import receipt markers stay on the imported revision, as for
  /// any correction. A recurring occurrence keeps the date its rule gave it, so the rule's date
  /// still reads as entered.
  private static func draft(
    _ draft: LedgerTransactionDraft, occurredAt: SourceTemporal
  ) throws -> LedgerTransactionDraft {
    try LedgerTransactionDraft(
      effects: draft.effects, categoryID: draft.categoryID, kind: draft.kind,
      occurredAt: occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
      sourceLiterals: literalsForAnotherDate(draft), origin: draft.origin)
  }

  private static func literalsForAnotherDate(_ draft: LedgerTransactionDraft) throws
    -> [LedgerSourceLiteral]
  {
    var literals = draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") }
    if literals.contains(where: { $0.field == "recurrence.ruleID" }),
      !literals.contains(where: { $0.field == LedgerUpcoming.recurrenceDateField })
    {
      literals.append(
        try LedgerSourceLiteral(
          field: LedgerUpcoming.recurrenceDateField,
          literal: LedgerUpcoming.literal(for: draft.occurredAt.localDay)))
    }
    return literals
  }

  /// Records a transfer. A fee is spending: it is saved as an expense in `feeCategoryID`, linked
  /// to the transfer.
  public func createTransfer(
    idempotencyKey: String, sourceAccountID: String, destinationAccountID: String,
    sourceAmount: CurrencyAmount, destinationAmount: CurrencyAmount, conversion: LedgerConversion?,
    fee: CurrencyAmount?, feeAccountID: String?, feeCategoryID: String?,
    occurredAt: SourceTemporal, origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> (transfer: LedgerTransactionRevision, fee: LedgerTransactionRevision?) {
    guard (fee == nil) == (feeAccountID == nil), (fee == nil) == (feeCategoryID == nil)
    else { throw Error.invalidCommand }
    if let conversion {
      guard conversion.sourceAmount == sourceAmount, conversion.convertedAmount == destinationAmount
      else { throw Error.invalidCommand }
    } else if sourceAmount != destinationAmount {
      throw Error.invalidCommand
    }
    let source = try LedgerTransactionEffect(
      accountID: sourceAccountID, direction: .decrease, amount: sourceAmount)
    let destination = try LedgerTransactionEffect(
      accountID: destinationAccountID, direction: .increase, amount: destinationAmount)
    let literals = try conversion?.literals ?? []
    let draft = try LedgerTransactionDraft(
      effects: [source, destination], categoryID: nil, kind: .transfer, occurredAt: occurredAt,
      roundingPolicy: conversion?.rounding, sourceLiterals: literals, origin: origin)
    var feeRequest: LedgerStore.CreateTransactionRequest?
    if let fee, let feeAccountID, let feeCategoryID {
      let feeDraft = try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: feeAccountID, direction: .decrease, amount: fee)
        ], categoryID: feeCategoryID, kind: .expense, occurredAt: occurredAt, origin: origin)
      let feeKey = SHA256.hash(data: Data((idempotencyKey + ":fee").utf8)).map {
        String(format: "%02x", $0)
      }.joined()
      feeRequest = .init(idempotencyKey: feeKey, draft: feeDraft, createdAt: createdAt)
    }
    let result = try store.createTransfer(
      transfer: .init(idempotencyKey: idempotencyKey, draft: draft, createdAt: createdAt),
      fee: feeRequest)
    return (result.transfer.revision, result.fee?.revision)
  }

  public func createSplit(
    idempotencyKey: String, accountID: String, parentAmount: CurrencyAmount,
    components: [(amount: CurrencyAmount, categoryID: String)], occurredAt: SourceTemporal,
    origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    var total = try ExactDecimal("0")
    for component in components {
      guard component.amount.unitCode == parentAmount.unitCode else { throw Error.invalidCommand }
      total = try total.adding(component.amount.amount)
    }
    guard total == parentAmount.amount, !components.isEmpty else { throw Error.invalidCommand }
    var requests: [LedgerStore.CreateTransactionRequest] = []
    for (index, component) in components.enumerated() {
      let draft = try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: accountID, direction: .decrease, amount: component.amount)
        ], categoryID: component.categoryID, kind: .expense, occurredAt: occurredAt, origin: origin)
      let childKey = SHA256.hash(data: Data("\(idempotencyKey).\(index)".utf8)).map {
        String(format: "%02x", $0)
      }.joined()
      requests.append(.init(idempotencyKey: childKey, draft: draft, createdAt: createdAt))
    }
    return try store.createLinkedTransactions(requests, linkKind: .split).map(\.revision)
  }

  public func createSplit(_ draft: LedgerSplitDraft, createdAt: UTCInstant) throws
    -> LedgerSplitPurchase
  {
    let expected = try LedgerSplitPurchase(
      id: draft.id, accountID: draft.accountID, parentAmount: draft.parentAmount,
      lines: draft.lines, occurredAt: draft.occurredAt, note: draft.note, origin: draft.origin)
    // Tolerant reads: an unrelated malformed group must not block creating a new split.
    let snapshot = try store.readSnapshot()
    let listing = Self.splitPurchaseListing(from: snapshot)
    if let existing = listing.purchases.first(where: { $0.id == draft.id }) {
      guard existing == expected else { throw Error.invalidCommand }
      return existing
    }
    // An unreadable group may still own this purchase ID; a second group would duplicate it.
    let idAlreadyClaimed =
      listing.unreadableTransactionIDs.contains(draft.id)
      || snapshot.transactions.contains { transaction in
        transaction.currentRevision.draft.sourceLiterals.contains {
          $0.field == "split.purchaseID" && $0.literal == draft.id
        }
      }
    guard !idAlreadyClaimed else { throw Error.invalidCommand }
    _ = try store.createLinkedTransactions(
      try Self.splitRequests(for: draft, createdAt: createdAt), linkKind: .split)
    guard
      let purchase = Self.splitPurchaseListing(from: try store.readSnapshot()).purchases.first(
        where: { $0.id == draft.id })
    else {
      throw Error.invalidCommand
    }
    return purchase
  }

  public func splitPurchases() throws -> [LedgerSplitPurchase] {
    try Self.splitPurchases(from: store.readSnapshot())
  }

  private static func splitRequests(
    for draft: LedgerSplitDraft, createdAt: UTCInstant
  ) throws -> [LedgerStore.CreateTransactionRequest] {
    try draft.lines.map { line in
      LedgerStore.CreateTransactionRequest(
        idempotencyKey: line.id, draft: try splitLineDraft(line, of: draft), createdAt: createdAt)
    }
  }

  /// The transaction draft that stores one split line. `keeping` carries over literals that
  /// are not split metadata (import receipt markers are never carried onto a correction).
  static func splitLineDraft(
    _ line: LedgerSplitLine, of draft: LedgerSplitDraft, keeping: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionDraft {
    var literals = keeping.filter {
      !$0.field.hasPrefix("split.") && !$0.field.hasPrefix("import.")
        && ($0.field != LedgerTransactionDraft.mergeDestinationField || $0.literal == line.categoryID)
    }
    literals += [
      try LedgerSourceLiteral(field: "split.purchaseID", literal: draft.id),
      try LedgerSourceLiteral(field: "split.lineID", literal: line.id),
      try LedgerSourceLiteral(field: "split.lineOrder", literal: String(line.displayOrder)),
    ]
    if let note = draft.note {
      literals.append(try LedgerSourceLiteral(field: "split.note", literal: note))
    }
    if let description = line.description {
      literals.append(try LedgerSourceLiteral(field: "split.description", literal: description))
    }
    return try LedgerTransactionDraft(
      effects: [
        try LedgerTransactionEffect(
          accountID: draft.accountID, direction: .decrease, amount: line.amount)
      ], categoryID: line.categoryID, kind: .expense, occurredAt: draft.occurredAt,
      note: line.description ?? draft.note, sourceLiterals: literals, origin: draft.origin)
  }

  /// Edits a split purchase in one step: line amounts, categories, descriptions and order,
  /// plus the purchase's account, date and note. The total is the new sum of the lines. Every
  /// line that changed is corrected, one that is gone is closed and a new one is added in a
  /// single database transaction, so a failure changes nothing. Repeating the same edit changes
  /// nothing.
  public func editSplit(_ draft: LedgerSplitDraft, createdAt: UTCInstant) throws
    -> LedgerSplitPurchase
  {
    let snapshot = try store.readSnapshot()
    guard let group = Self.splitPurchaseGroups(from: snapshot).first(where: { group in
      (try? group.read())?.id == draft.id
    }), let existing = try? group.read()
    else { throw Error.invalidCommand }
    // Fewer than two lines is no split; closing the purchase is its own action.
    guard draft.origin == existing.origin, draft.lines.count >= 2 else { throw Error.invalidCommand }
    let expected = try LedgerSplitPurchase(
      id: draft.id, accountID: draft.accountID, parentAmount: draft.parentAmount,
      lines: draft.lines, occurredAt: draft.occurredAt, note: draft.note, origin: draft.origin)
    if existing == expected { return existing }

    let transactions = Dictionary(uniqueKeysWithValues: snapshot.transactions.map { ($0.id, $0) })
    var membersByLine: [String: LedgerTransactionSnapshot] = [:]
    for memberID in group.memberIDs {
      guard let member = transactions[memberID] else { throw Error.invalidCommand }
      let lineID =
        member.currentRevision.draft.sourceLiterals.first { $0.field == "split.lineID" }?.literal
        ?? member.id
      membersByLine[lineID] = member
    }
    // The first entry is the one the phone knows, so it stays while the purchase does: when its
    // own line goes, it takes over the first line that stays, and that line's entry is closed
    // saying what was taken off.
    var givenUp: LedgerTransactionSnapshot?
    let staying = Set(draft.lines.map(\.id))
    if let first = membersByLine.first(where: { $0.value.id == group.parentID }),
      !staying.contains(first.key),
      let next = draft.lines.first(where: { membersByLine[$0.id] != nil }) ?? draft.lines.first
    {
      givenUp = membersByLine.removeValue(forKey: next.id)
      membersByLine[first.key] = nil
      membersByLine[next.id] = first.value
    }
    let tags = transactions[group.parentID].map { snapshot.tags(forRevision: $0.currentRevision.id) }
    var requests: [LedgerStore.CorrectTransactionRequest] = []
    var additions: [LedgerStore.CreateTransactionRequest] = []
    for line in draft.lines {
      guard let member = membersByLine.removeValue(forKey: line.id) else {
        additions.append(
          .init(
            idempotencyKey: line.id, draft: try Self.splitLineDraft(line, of: draft),
            createdAt: createdAt, tags: tags ?? .empty))
        continue
      }
      let current = member.currentRevision
      let lineDraft = try Self.splitLineDraft(
        line, of: draft,
        keeping: draft.occurredAt.localDay == current.draft.occurredAt.localDay
          ? current.draft.sourceLiterals : Self.literalsForAnotherDate(current.draft))
      guard lineDraft != current.draft else { continue }
      requests.append(
        .init(
          transactionID: member.id, expectedCurrentRevisionID: current.id, draft: lineDraft,
          createdAt: max(createdAt, current.createdAt)))
    }
    // An edit gives older lines IDs. Give a removed line its original ID and place too,
    // so it still belongs to this purchase if restored.
    func removedLine(_ revision: LedgerTransactionRevision) throws -> LedgerTransactionDraft {
      guard revision.draft.splitPurchaseID == nil,
        let line = existing.lines.first(where: { $0.id == revision.transactionID })
      else { return revision.draft }
      let original = try LedgerSplitDraft(
        id: existing.id, accountID: existing.accountID, parentAmount: existing.parentAmount,
        lines: existing.lines, occurredAt: existing.occurredAt, note: existing.note,
        origin: existing.origin)
      return try Self.splitLineDraft(line, of: original, keeping: revision.draft.sourceLiterals)
    }
    var removals = try membersByLine.values.map { member in
      LedgerStore.TombstoneTransactionRequest(
        transactionID: member.id, expectedCurrentRevisionID: member.currentRevision.id,
        createdAt: max(createdAt, member.currentRevision.createdAt),
        draft: try removedLine(member.currentRevision))
    }
    if let givenUp, let parent = transactions[group.parentID]?.currentRevision {
      let first = try removedLine(parent)
      let keeps: Set<String> = [
        "split.purchaseID", "split.lineID", "split.lineOrder", "split.note", "split.description",
        LedgerTransactionDraft.mergeDestinationField,
      ]
      let own = givenUp.currentRevision
      removals.append(
        .init(
          transactionID: givenUp.id, expectedCurrentRevisionID: own.id,
          createdAt: max(createdAt, own.createdAt),
          draft: try LedgerTransactionDraft(
            effects: first.effects, categoryID: first.categoryID, kind: first.kind,
            occurredAt: first.occurredAt, note: first.note,
            sourceLiterals: own.draft.sourceLiterals.filter { !keeps.contains($0.field) }
              + first.sourceLiterals.filter { keeps.contains($0.field) },
            origin: own.draft.origin)))
    }
    removals.sort { $0.transactionID < $1.transactionID }
    if !requests.isEmpty || !additions.isEmpty || !removals.isEmpty {
      try store.changeLinkedTransactions(
        correcting: requests, closing: removals, adding: additions, linkedFrom: group.parentID,
        linkKind: .split)
    }
    guard
      let purchase = Self.splitPurchaseListing(from: try store.readSnapshot()).purchases.first(
        where: { $0.id == draft.id })
    else { throw Error.invalidCommand }
    return purchase
  }

  /// Closes every line of a split purchase together. Its history stays; it leaves the ledger.
  public func closeSplit(purchaseID: String, createdAt: UTCInstant) throws {
    let snapshot = try store.readSnapshot()
    guard let group = Self.splitPurchaseGroups(from: snapshot).first(where: { group in
      (try? group.read())?.id == purchaseID
    }) else { throw Error.invalidCommand }
    let transactions = Dictionary(uniqueKeysWithValues: snapshot.transactions.map { ($0.id, $0) })
    let requests = try group.memberIDs.map { id -> LedgerStore.TombstoneTransactionRequest in
      guard let current = transactions[id]?.currentRevision else { throw Error.invalidCommand }
      return .init(
        transactionID: id, expectedCurrentRevisionID: current.id,
        createdAt: max(createdAt, current.createdAt))
    }
    _ = try store.tombstoneLinkedTransactions(requests)
  }

  /// Reads every split group without failing: groups that parse become purchases, and the
  /// transactions of any group that does not are reported so callers can show them.
  public static func splitPurchaseListing(
    from snapshot: LedgerStore.LedgerReadSnapshot
  ) -> LedgerSplitPurchaseListing {
    var purchases: [LedgerSplitPurchase] = []
    var unreadableIDs: Set<String> = []
    var unreadableGroups = 0
    var closedIDs: Set<String> = []
    for group in splitPurchaseGroups(from: snapshot) {
      if group.isClosed {
        closedIDs.formUnion(group.memberIDs)
      } else if let purchase = try? group.read() {
        purchases.append(purchase)
        closedIDs.formUnion(group.closedMemberIDs)
      } else {
        unreadableIDs.formUnion(group.memberIDs)
        unreadableGroups += 1
      }
    }
    return LedgerSplitPurchaseListing(
      purchases: purchases, unreadableTransactionIDs: unreadableIDs,
      unreadableGroupCount: unreadableGroups, closedTransactionIDs: closedIDs)
  }

  public static func splitPurchases(
    from snapshot: LedgerStore.LedgerReadSnapshot
  ) throws -> [LedgerSplitPurchase] {
    try splitPurchaseGroups(from: snapshot).filter { !$0.isClosed }.map { try $0.read() }
  }

  private static func splitPurchaseGroups(
    from snapshot: LedgerStore.LedgerReadSnapshot
  ) -> [(
    parentID: String, memberIDs: [String], closedMemberIDs: [String], isClosed: Bool,
    read: () throws -> LedgerSplitPurchase
  )] {
    let transactions = Dictionary(uniqueKeysWithValues: snapshot.transactions.map { ($0.id, $0) })
    let links = snapshot.transactions.flatMap(\.links).filter { $0.kind == .split }
    let parentIDs = Set(links.map(\.fromTransactionID)).sorted()
    let linksByParent = Dictionary(grouping: links, by: \.fromTransactionID)
    return parentIDs.map { parentID in
      let linkedIDs = [parentID] + linksByParent[parentID, default: []].map(\.toTransactionID)
      let allIDs = Array(Set(linkedIDs)).sorted()
      let closedIDs = allIDs.filter {
        transactions[$0]?.currentRevision.lifecycle == .tombstoned
      }
      let openIDs = allIDs.filter { !closedIDs.contains($0) }
      // A closed line has left the purchase, which is what its open lines add up to (#275). A
      // purchase closed as a whole leaves the ledger; one with a single line left is unreadable
      // as a purchase, so its lines are listed one by one.
      // An entry whose split was undone is whole again; only the closed lines are left of the group (ADR 0018).
      if openIDs.count == 1, let whole = transactions[openIDs[0]],
        whole.currentRevision.draft.isWholeAgain
      {
        return (parentID, closedIDs, [], true, { throw Error.invalidCommand })
      }
      let isClosed = openIDs.isEmpty
      let uniqueIDs = openIDs.count >= 2 ? openIDs : allIDs
      return (parentID, uniqueIDs, openIDs.count >= 2 ? closedIDs : [], isClosed, {
      guard uniqueIDs.count >= 2,
        let members = uniqueIDs.compactMap({ transactions[$0] }) as [LedgerTransactionSnapshot]?,
        members.count == uniqueIDs.count
      else { throw Error.invalidCommand }
      guard let first = members.first,
        first.currentRevision.draft.kind == .expense,
        first.currentRevision.draft.effects.count == 1
      else { throw Error.invalidCommand }
      let firstDraft = first.currentRevision.draft
      let firstEffect = firstDraft.effects[0]
      var total = try ExactDecimal("0")
      var records: [
        (id: String, order: Int, amount: CurrencyAmount, categoryID: String, description: String?)
      ] = []
      var purchaseID: String?
      var purchaseNote: String?
      var purchaseMetadataCount = 0
      var noteMetadataCount = 0
      var lineMetadataCount = 0
      var orderMetadataCount = 0
      for (index, member) in members.enumerated() {
        let draft = member.currentRevision.draft
        guard member.currentRevision.lifecycle == .active else { throw Error.invalidCommand }
        guard draft.kind == .expense, draft.effects.count == 1,
          draft.occurredAt == firstDraft.occurredAt, draft.origin == firstDraft.origin
        else { throw Error.invalidCommand }
        let effect = draft.effects[0]
        guard effect.accountID == firstEffect.accountID,
          effect.amount.unitCode == firstEffect.amount.unitCode
        else { throw Error.invalidCommand }
        let fields = Dictionary(uniqueKeysWithValues: draft.sourceLiterals.map {
          ($0.field, $0.literal)
        })
        if let value = fields["split.purchaseID"] {
          purchaseMetadataCount += 1
          guard CanonicalIdentifier.isValid(value), purchaseID == nil || purchaseID == value else {
            throw Error.invalidCommand
          }
          purchaseID = value
        }
        if let value = fields["split.note"] {
          noteMetadataCount += 1
          guard purchaseNote == nil || purchaseNote == value else { throw Error.invalidCommand }
          purchaseNote = value
        }
        if fields["split.lineID"] != nil { lineMetadataCount += 1 }
        if fields["split.lineOrder"] != nil { orderMetadataCount += 1 }
        let lineID = fields["split.lineID"] ?? member.id
        let order: Int
        if let raw = fields["split.lineOrder"] {
          guard let parsed = Int(raw), parsed >= 0 else { throw Error.invalidCommand }
          order = parsed
        } else {
          order = index
        }
        let description = fields["split.description"]
          ?? (fields["split.lineID"] == nil ? draft.note : nil)
        records.append((lineID, order, effect.amount, draft.categoryID ?? "", description))
        total = try total.adding(effect.amount.amount)
      }
      guard
        [purchaseMetadataCount, noteMetadataCount, lineMetadataCount, orderMetadataCount]
          .allSatisfy({ $0 == 0 || $0 == members.count }),
        (lineMetadataCount == 0) == (orderMetadataCount == 0)
      else { throw Error.invalidCommand }
      guard records.allSatisfy({ CanonicalIdentifier.isValid($0.id) && CanonicalIdentifier.isValid($0.categoryID) }) else {
        throw Error.invalidCommand
      }
      let lines = try records.sorted { ($0.order, $0.id) < ($1.order, $1.id) }.map { record in
        try LedgerSplitLine(
          id: record.id, amount: record.amount, categoryID: record.categoryID,
          description: record.description, displayOrder: record.order)
      }
      let parentAmount = try CurrencyAmount(unitCode: firstEffect.amount.unitCode, amount: total)
      return try LedgerSplitPurchase(
        id: purchaseID ?? parentID, accountID: firstEffect.accountID, parentAmount: parentAmount,
        lines: lines, occurredAt: firstDraft.occurredAt, note: purchaseNote, origin: firstDraft.origin)
      })
    }
  }

  public func createInstallmentPlan(
    _ plan: LedgerInstallmentPlan, occurredAt: SourceTemporal, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    guard plan.lifecycle == .active, plan.occurrenceCount > 0 else { throw Error.invalidCommand }
    let share = try Self.installmentShare(of: plan)
    var allocated = try ExactDecimal("0")
    var requests: [LedgerStore.CreateTransactionRequest] = []
    for index in 0..<plan.occurrenceCount {
      let remaining = try plan.principal.amount.subtracting(allocated)
      let portion = index == plan.occurrenceCount - 1 ? remaining : share
      guard portion > (try ExactDecimal("0")) else { throw Error.invalidCommand }
      allocated = try allocated.adding(
        index == plan.occurrenceCount - 1 ? ExactDecimal("0") : share)
      if index == plan.occurrenceCount - 1 { allocated = plan.principal.amount }
      let amount = try CurrencyAmount(unitCode: plan.principal.unitCode, amount: portion)
      var date = occurredAt.localDateTime.date
      if index > 0 {
        date = try LedgerSchedule.occurrence(
          index, from: date, frequency: .monthly, interval: 1, dayOfMonth: date.day)
      }
      let when = try SourceTemporal(
        resolving: SourceLocalDateTime(
          date: date, hour: occurredAt.localDateTime.hour,
          minute: occurredAt.localDateTime.minute),
        in: occurredAt.timeZone, precision: occurredAt.precision)
      let draft = try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: plan.accountID, direction: .decrease, amount: amount)
        ], categoryID: plan.categoryID, kind: .expense, occurredAt: when,
        sourceLiterals: [
          try LedgerSourceLiteral(field: "installment.planID", literal: plan.id),
          try LedgerSourceLiteral(field: "installment.ordinal", literal: String(index)),
        ], origin: plan.origin)
      let key = SHA256.hash(data: Data("installment:\(plan.id):\(index)".utf8)).map {
        String(format: "%02x", $0)
      }.joined()
      requests.append(.init(idempotencyKey: key, draft: draft, createdAt: createdAt))
    }
    return try store.createInstallment(requests, plan: plan).map(\.revision)
  }

  /// What every payment but the last costs, to the currency's smallest unit; the last takes the
  /// rest. How the total was typed (`100` or `100.00`) makes no difference.
  private static func installmentShare(of plan: LedgerInstallmentPlan) throws -> ExactDecimal {
    let count = try ExactDecimal(String(plan.occurrenceCount))
    func share(_ rounding: RoundingPolicy) throws -> ExactDecimal {
      try plan.principal.amount.divided(
        by: count, scale: plan.principal.shareScale, rounding: rounding)
    }
    let even = try share(.halfEven)
    // Rounded up over many small payments, the earlier ones could use up the whole total.
    let before = try even.multiplied(by: ExactDecimal(String(plan.occurrenceCount - 1)))
    return before < plan.principal.amount ? even : try share(.towardZero)
  }

  /// A rule that would post nothing, or end before it starts. Checked when a live rule is saved
  /// and not in the type itself, so a ledger that already holds one still opens and can end it.
  private static func requirePostable(_ rule: LedgerRecurrenceRule) throws {
    guard rule.lifecycle == .active, !rule.paused else { return }
    guard rule.amount.amount.isPositive, rule.until.map({ $0 >= rule.start }) != false else {
      throw LedgerCommandError.invalidRecurrence
    }
  }

  /// The same for a budget: zero is a budget to spend nothing, less than zero means nothing.
  private static func requireSpendable(_ budget: LedgerBudget) throws {
    guard try budget.lifecycle != .active || budget.amount.amount >= ExactDecimal("0") else {
      throw LedgerCommandError.invalidBudget
    }
  }

  public func createRecurrence(_ rule: LedgerRecurrenceRule) throws {
    try Self.requirePostable(rule)
    try store.persistRecurrence(rule)
  }

  public func updateRecurrence(_ rule: LedgerRecurrenceRule, scope: LedgerEditScope) throws {
    guard scope == .thisAndFuture || scope == .thisOccurrence else { throw Error.invalidCommand }
    if scope == .thisOccurrence {
      guard let existing = try snapshot().recurrenceRules.first(where: { $0.id == rule.id }) else {
        throw Error.invalidCommand
      }
      var skipped = existing.skippedDates
      for date in rule.skippedDates where !skipped.contains(date) { skipped.append(date) }
      try store.persistRecurrence(
        LedgerRecurrenceRule(
          id: existing.id, origin: existing.origin, accountID: existing.accountID,
          categoryID: existing.categoryID, kind: existing.kind, amount: existing.amount,
          frequency: existing.frequency, interval: existing.interval,
          dayOfMonth: existing.dayOfMonth, timeZone: existing.timeZone, start: existing.start,
          until: existing.until, paused: existing.paused, skippedDates: skipped,
          lifecycle: existing.lifecycle))
      return
    }
    try Self.requirePostable(rule)
    try store.persistRecurrence(rule)
  }

  public func generateOccurrences(
    _ rule: LedgerRecurrenceRule, through end: SourceLocalDate, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    guard !rule.paused, rule.lifecycle == .active else { return [] }
    // Occurrences already generated are history: they are returned as stored and never
    // rewritten, so a later rule edit applies only to dates not generated yet, and catching up
    // twice adds nothing.
    let history = Dictionary(
      try snapshot().revisionHistory.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var ordered: [LedgerTransactionRevision?] = []
    var requests: [LedgerStore.CreateTransactionRequest] = []
    for date in try LedgerSchedule.dates(for: rule, through: end) {
      let key = SHA256.hash(
        data: Data("recurrence:\(rule.id):\(date.year)-\(date.month)-\(date.day)".utf8)
      ).map { String(format: "%02x", $0) }.joined()
      let transactionID = try StableLedgerID.transaction(origin: rule.origin, localKey: key)
      if let stored = history[try StableLedgerID.revision(transactionID: transactionID, revision: 1)] {
        ordered.append(stored)
        continue
      }
      // Day-precision start of the local day, tolerant of DST gaps at midnight (LA-029).
      let occurred = try SourceTemporal(startOf: date, in: rule.timeZone)
      let draft = try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: rule.accountID,
            direction: rule.kind == .income ? .increase : .decrease, amount: rule.amount)
        ], categoryID: rule.categoryID, kind: rule.kind, occurredAt: occurred,
        sourceLiterals: [try LedgerSourceLiteral(field: "recurrence.ruleID", literal: rule.id)],
        origin: rule.origin)
      requests.append(.init(idempotencyKey: key, draft: draft, createdAt: createdAt))
      ordered.append(nil)
    }
    // One call writes at most one bounded, all-or-nothing batch; longer catch-ups run in
    // several calls (see LedgerJourney.generateOccurrences).
    guard requests.count <= Self.maximumOccurrencesPerBatch else { throw Error.invalidCommand }
    var created = requests.isEmpty
      ? [] : try store.createLinkedTransactions(requests, linkKind: .recurring).map(\.revision)
    created.reverse()
    return ordered.map { $0 ?? created.removeLast() }
  }

  /// New occurrences one `generateOccurrences` call may write.
  public static let maximumOccurrencesPerBatch = 366

  public func createBudget(_ budget: LedgerBudget) throws {
    try Self.requireSpendable(budget)
    try store.persistBudget(budget)
  }

  public func updateBudget(_ budget: LedgerBudget) throws {
    guard try snapshot().budgets.contains(where: { $0.id == budget.id }) else {
      throw Error.invalidCommand
    }
    try Self.requireSpendable(budget)
    try store.persistBudget(budget)
  }

  /// Sets a card's closing and due days, or changes them.
  public func saveAccountStatement(_ statement: LedgerAccountStatement) throws {
    let accounts = try snapshot().accounts
    guard
      let card = accounts.first(where: { $0.id == statement.accountID }),
      card.lifecycle == .active
    else { throw LedgerCommandError.invalidStatement }
    if let payer = statement.paymentAccountID {
      guard accounts.contains(where: { $0.id == payer && $0.lifecycle == .active })
      else { throw LedgerCommandError.invalidStatement }
    }
    try store.persistAccountStatement(statement)
  }

  public func removeAccountStatement(accountID: String) throws {
    try store.removeAccountStatement(accountID: accountID)
  }

  public func createGoal(_ goal: LedgerGoal) throws {
    let snapshot = try snapshot()
    guard !snapshot.goals.contains(where: { $0.id == goal.id }) else { throw Error.invalidCommand }
    try Self.requireAccount(of: goal, in: snapshot)
    try store.persistGoals([goal])
  }

  public func updateGoal(_ goal: LedgerGoal) throws { try updateGoals([goal]) }

  /// Several goals at once, all of them or none: what a new order changes.
  public func updateGoals(_ goals: [LedgerGoal]) throws {
    let snapshot = try snapshot()
    let known = Dictionary(snapshot.goals.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    for goal in goals {
      guard let current = known[goal.id] else { throw Error.invalidCommand }
      // A goal whose account was closed later can still move in the list or change its name.
      try Self.requireAccount(
        of: goal, in: snapshot,
        open: goal.accountID != current.accountID
          || (current.lifecycle == .tombstoned && goal.lifecycle == .active))
    }
    try store.persistGoals(goals)
  }

  /// A goal reads its account's balance, so it is in the account's currency.
  private static func requireAccount(
    of goal: LedgerGoal, in snapshot: LedgerStore.LedgerReadSnapshot, open: Bool = true
  ) throws {
    guard
      let account = snapshot.accounts.first(where: { $0.id == goal.accountID }),
      account.currencyUnit == goal.amount.unitCode,
      !open || goal.lifecycle == .tombstoned || account.lifecycle == .active
    else { throw LedgerCommandError.invalidGoal }
  }

  public func updateInstallmentPlan(_ plan: LedgerInstallmentPlan) throws {
    guard try snapshot().installmentPlans.contains(where: { $0.id == plan.id }) else {
      throw Error.invalidCommand
    }
    try store.persistInstallment(plan)
  }

  /// The payments cancelling a plan on `today` closes: its open ones dated after that day.
  /// What was due by then was paid, so it stays.
  public static func paymentsToClose(
    planID: String, after today: SourceLocalDate, in transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerTransactionSnapshot] {
    transactions.filter { transaction in
      let revision = transaction.currentRevision
      return revision.lifecycle == .active && revision.draft.occurredAt.localDay > today
        && revision.draft.sourceLiterals.contains {
          $0.field == "installment.planID" && $0.literal == planID
        }
    }
  }

  /// Cancels a plan and closes the payments it still had ahead (#266). Those payments are real
  /// entries, so leaving them would keep taking money the person no longer owes. A plan already
  /// cancelled may still have some, left by versions before 1.1.
  /// Returns how many it closed.
  @discardableResult
  public func cancelInstallmentPlan(
    id: String, after today: SourceLocalDate, createdAt: UTCInstant
  ) throws -> Int {
    let current = try snapshot()
    guard let plan = current.installmentPlans.first(where: { $0.id == id }),
      plan.lifecycle != .completed
    else { throw Error.invalidCommand }
    return try store.persistInstallment(
      Self.plan(plan, with: .cancelled), setting: .tombstoned,
      of: { Self.paymentsToClose(planID: id, after: today, in: $0.transactions) },
      createdAt: createdAt)
  }

  /// The payments restoring a cancelled plan brings back: the group closed together last while
  /// one of them was still ahead, which is what cancelling does. The ledger doesn't record why an
  /// entry was closed, so payments ahead that were deleted by hand are taken for that group when
  /// cancelling closed none, or when they were deleted after it.
  ///
  /// The time zone only finds the group. Cancelled in another zone, a payment due that day may not
  /// look ahead here, yet it comes back with the others.
  public static func paymentsToReopen(
    planID: String, in transactions: [LedgerTransactionSnapshot], timeZone: TimeZone = .current
  ) -> [LedgerTransactionSnapshot] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let closed = transactions.filter { transaction in
      transaction.currentRevision.lifecycle == .tombstoned
        && transaction.currentRevision.draft.sourceLiterals.contains {
          $0.field == "installment.planID" && $0.literal == planID
        }
    }
    let ahead = closed.filter { transaction in
      let revision = transaction.currentRevision
      let closing = calendar.dateComponents(
        [.year, .month, .day],
        from: Date(timeIntervalSince1970: Double(revision.createdAt.epochMilliseconds) / 1_000))
      guard let year = closing.year, let month = closing.month, let day = closing.day,
        let closedOn = try? SourceLocalDate(year: year, month: month, day: day)
      else { return false }
      return revision.draft.occurredAt.localDay > closedOn
    }
    let last = ahead.map(\.currentRevision.createdAt).max()
    return closed.filter { $0.currentRevision.createdAt == last }
  }

  /// Makes a cancelled plan active again and brings back the payments cancelling it closed.
  /// Returns how many came back.
  @discardableResult
  public func restoreInstallmentPlan(
    id: String, createdAt: UTCInstant, timeZone: TimeZone = .current
  ) throws -> Int {
    guard let plan = try snapshot().installmentPlans.first(where: { $0.id == id }),
      plan.lifecycle == .cancelled
    else { throw Error.invalidCommand }
    return try store.persistInstallment(
      Self.plan(plan, with: .active), setting: .active,
      of: { Self.paymentsToReopen(planID: id, in: $0.transactions, timeZone: timeZone) },
      createdAt: createdAt)
  }

  private static func plan(
    _ plan: LedgerInstallmentPlan, with lifecycle: LedgerInstallmentPlan.Lifecycle
  ) throws -> LedgerInstallmentPlan {
    try LedgerInstallmentPlan(
      id: plan.id, origin: plan.origin, accountID: plan.accountID, categoryID: plan.categoryID,
      principal: plan.principal, occurrenceCount: plan.occurrenceCount,
      completedCount: plan.completedCount, lifecycle: lifecycle)
  }

  public func search(_ query: LedgerSearchQuery) throws -> [LedgerTransactionSnapshot] {
    Self.search(query, in: try store.readSnapshot())
  }

  public static func search(
    _ query: LedgerSearchQuery, in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> [LedgerTransactionSnapshot] {
    let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0) })
    let words = LedgerTextSearch(query.textContains ?? "")
    let accountNames = accounts.mapValues(\.name)
    let categoryNames = Dictionary(
      snapshot.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    let tagNames = Dictionary(
      snapshot.tags.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    // A line of a split is found by what the whole purchase cost, too. Older splits use the entry
    // at the start of the link as the purchase ID.
    func purchaseID(of transaction: LedgerTransactionSnapshot) -> String? {
      transaction.currentRevision.draft.splitPurchaseID
        ?? transaction.links.first { $0.kind == .split }?.fromTransactionID
    }
    let splitTotals =
      words.isEmpty
      ? [:]
      : LedgerTextSearch.splitTotals(
        of: snapshot.transactions.lazy.compactMap { transaction in
          let revision = transaction.currentRevision
          guard revision.lifecycle == .active, let id = purchaseID(of: transaction),
            let paid = revision.draft.effects.first?.amount.amount
          else { return nil }
          return (purchaseID: id, amount: paid)
        })
    return snapshot.transactions.filter { transaction in
      let revision = transaction.currentRevision
      // Tags are records linked to the revision; ledgers from before v12 kept them as literals.
      let tags =
        snapshot.tags(forRevision: revision.id).tagIDs.compactMap { tagNames[$0] }
        + tagLiterals(revision.draft)
      guard matches(transaction, accounts: accounts, query: query, tagNames: tags) else {
        return false
      }
      // The words Transactions searches (`LedgerBrowser`), so both screens find the same entry.
      return words.isEmpty
        || words.matches(
          LedgerTextSearch.text(
            of: revision.draft, lifecycle: revision.lifecycle, accountNames: accountNames,
            categoryNames: categoryNames, tagNames: tags),
          amounts: revision.draft.effects.map(\.amount.amount)
            + (revision.lifecycle == .active
              ? [purchaseID(of: transaction).flatMap { splitTotals[$0] }].compactMap { $0 } : []))
    }
  }

  /// `search`, with each matching line of a readable split purchase folded into that purchase,
  /// as Transactions lists it. A purchase appears once however many of its lines match. Lines of
  /// closed or unreadable purchases stay as plain transactions.
  public static func searchGroupingSplitPurchases(
    _ query: LedgerSearchQuery, in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> (transactions: [LedgerTransactionSnapshot], splitPurchases: [LedgerSplitPurchase]) {
    let matched = search(query, in: snapshot)
    guard matched.contains(where: { $0.links.contains { $0.kind == .split } }) else {
      return (matched, [])
    }
    var purchaseByMember: [String: LedgerSplitPurchase] = [:]
    for group in splitPurchaseGroups(from: snapshot) where !group.isClosed {
      guard let purchase = try? group.read() else { continue }
      for id in group.memberIDs { purchaseByMember[id] = purchase }
    }
    var transactions: [LedgerTransactionSnapshot] = []
    var purchases: [LedgerSplitPurchase] = []
    var seen: Set<String> = []
    for transaction in matched {
      if let purchase = purchaseByMember[transaction.id] {
        if seen.insert(purchase.id).inserted { purchases.append(purchase) }
      } else {
        transactions.append(transaction)
      }
    }
    return (transactions, purchases)
  }

  /// Tags an import kept as text.
  private static func tagLiterals(_ draft: LedgerTransactionDraft) -> [String] {
    draft.sourceLiterals.filter { $0.field == "tag" || $0.field.hasPrefix("tag.") }.map(\.literal)
  }

  /// Whether every part of the query but its words fits.
  static func matches(
    _ snapshot: LedgerTransactionSnapshot, accounts: [String: LedgerAccount],
    query: LedgerSearchQuery, tagNames: [String] = []
  ) -> Bool {
    let revision = snapshot.currentRevision
    let draft = revision.draft
    if !query.includeTombstones, revision.lifecycle == .tombstoned { return false }
    if let lifecycle = query.lifecycle, revision.lifecycle != lifecycle { return false }
    if query.accountID != nil || query.accountHidden != nil
      || query.accountIncludedInTotals != nil
    {
      guard draft.effects.contains(where: { effect in
        guard let account = accounts[effect.accountID] else { return false }
        if let accountID = query.accountID, effect.accountID != accountID { return false }
        if let hidden = query.accountHidden, account.hidden != hidden { return false }
        if let included = query.accountIncludedInTotals,
          account.includeInTotals != included
        { return false }
        return true
      }) else { return false }
    }
    if let categoryID = query.categoryID, draft.reportCategoryID != categoryID { return false }
    if let kind = query.kind, draft.reportKind != kind { return false }
    if let noteContains = query.noteContains {
      guard let note = draft.note, note.localizedCaseInsensitiveContains(noteContains) else {
        return false
      }
    }
    if let tagContains = query.tagContains {
      guard tagNames.contains(where: { $0.localizedCaseInsensitiveContains(tagContains) }) else {
        return false
      }
    }
    let day = draft.occurredAt.localDateTime.date
    if let start = query.occurredOnOrAfter, day < start { return false }
    if let end = query.occurredOnOrBefore, end < day { return false }
    if query.minimumAmount != nil || query.maximumAmount != nil || query.unitCode != nil {
      let amounts = draft.effects.filter { effect in
        query.unitCode.map { $0 == effect.amount.unitCode } ?? true
      }.map(\.amount.amount)
      guard !amounts.isEmpty else { return false }
      if let minimum = query.minimumAmount, amounts.allSatisfy({ $0 < minimum }) { return false }
      if let maximum = query.maximumAmount, amounts.allSatisfy({ $0 > maximum }) { return false }
    }
    if let hasCorrections = query.hasCorrections {
      let corrected = revision.revision > 1 || revision.predecessorID != nil
      if corrected != hasCorrections { return false }
    }
    return true
  }

  public func report(unitCode: String) throws -> LedgerReport {
    try Self.report(from: store.readSnapshot(), unitCode: unitCode)
  }

  public func makeProjection(unitCode: String) throws -> LedgerProjection {
    LedgerProjection(report: try report(unitCode: unitCode))
  }

  public static func report(
    from snapshot: LedgerStore.LedgerReadSnapshot, unitCode: String
  ) throws -> LedgerReport {
    let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0) })
    let zero = try ExactDecimal("0")
    // Per kind: signed net (increase positive, decrease negative), the larger visible side of
    // each transaction summed across transactions (a transfer's value), and count.
    var totals: [LedgerTransactionKind: (net: ExactDecimal, oneLeg: ExactDecimal, count: Int)] =
      [:]
    var total = zero
    for transaction in snapshot.transactions where transaction.currentRevision.lifecycle == .active
    {
      let draft = transaction.currentRevision.draft
      let matching = draft.effects.filter {
        $0.amount.unitCode == unitCode
          && accounts[$0.accountID] != nil
      }
      guard !matching.isEmpty else { continue }
      var entry = totals[draft.reportKind] ?? (zero, zero, 0)
      var transactionIn = zero
      var transactionOut = zero
      for effect in matching {
        switch effect.direction {
        case .increase:
          entry.net = try entry.net.adding(effect.amount.amount)
          transactionIn = try transactionIn.adding(effect.amount.amount)
          total = try total.adding(effect.amount.amount)
        case .decrease:
          entry.net = try entry.net.subtracting(effect.amount.amount)
          transactionOut = try transactionOut.adding(effect.amount.amount)
          total = try total.subtracting(effect.amount.amount)
        }
      }
      // Per transaction, so a transfer whose other leg is in another currency or an excluded
      // account still contributes its visible leg alongside fully visible transfers.
      entry.oneLeg = try entry.oneLeg.adding(max(transactionIn, transactionOut))
      entry.count += 1
      totals[draft.reportKind] = entry
    }
    let rows = try LedgerTransactionKind.allCases.compactMap { kind -> LedgerReportRow? in
      guard let entry = totals[kind] else { return nil }
      let shown: ExactDecimal
      switch kind {
      case .income, .adjustment: shown = entry.net
      case .expense: shown = try zero.subtracting(entry.net)
      case .transfer:
        // A transfer moves value once: per transaction, the larger visible leg.
        shown = entry.oneLeg
      }
      return LedgerReportRow(
        id: kind.rawValue, label: kind.rawValue,
        // Text for a person to read, so without the tail of a phone's rounding.
        amountLiteral: shown.withoutBinaryNoise.rawLiteral,
        unitCode: unitCode, count: entry.count)
    }
    return LedgerReport(
      title: "Activity by kind", rows: rows,
      totalLiteral: total.withoutBinaryNoise.rawLiteral, unitCode: unitCode,
      inventory: inventory(from: snapshot), categoryRows: try categoryRows(
        from: snapshot, accounts: accounts, unitCode: unitCode))
  }

  /// Income and spending by category, rolled up, as Insights counts them: money the other way
  /// (a refund) takes away, and adjustments are neither (#193).
  private static func categoryRows(
    from snapshot: LedgerStore.LedgerReadSnapshot, accounts: [String: LedgerAccount],
    unitCode: String
  ) throws -> [LedgerReportRow] {
    let categories = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0) })
    var totals: [String: (ExactDecimal, Int)] = [:]
    let zero = try ExactDecimal("0")
    for transaction in snapshot.transactions where transaction.currentRevision.lifecycle == .active {
      let draft = transaction.currentRevision.draft
      guard let categoryID = draft.reportCategoryID,
        draft.reportKind == .income || draft.reportKind == .expense
      else { continue }
      let counted: LedgerEffectDirection = draft.reportKind == .income ? .increase : .decrease
      let matching = draft.effects.filter {
        $0.amount.unitCode == unitCode
          && accounts[$0.accountID] != nil
      }
      guard !matching.isEmpty else { continue }
      var ancestors: Set<String> = []
      var cursor: String? = categoryID
      while let id = cursor, ancestors.insert(id).inserted {
        guard let category = categories[id], category.lifecycle == .active, !category.hidden else {
          break
        }
        var entry = totals[id] ?? (zero, 0)
        for effect in matching {
          entry.0 =
            effect.direction == counted
            ? try entry.0.adding(effect.amount.amount)
            : try entry.0.subtracting(effect.amount.amount)
        }
        entry.1 += 1
        totals[id] = entry
        cursor = category.parentID
      }
    }
    return totals.compactMap { id, entry in
      guard let category = categories[id] else { return nil }
      return LedgerReportRow(
        id: id, label: category.name, amountLiteral: entry.0.withoutBinaryNoise.rawLiteral,
        unitCode: unitCode, count: entry.1)
    }.sorted { ($0.label, $0.id) < ($1.label, $1.id) }
  }

  public static func inventory(from snapshot: LedgerStore.LedgerReadSnapshot) -> [LedgerReportRow] {
    let transferCount = snapshot.transactions.filter {
      $0.currentRevision.draft.kind == .transfer
    }.count
    let splitIDs = Set(
      snapshot.transactions.flatMap(\.links).filter { $0.kind == .split }.flatMap {
        [$0.fromTransactionID, $0.toTransactionID]
      })
    let correctionCount = snapshot.transactions.filter { $0.currentRevision.revision > 1 }.count
    let tombstoneCount = snapshot.transactions.filter {
      $0.currentRevision.lifecycle == .tombstoned
    }.count
    let currencies = Set(
      snapshot.accounts.filter {
        $0.lifecycle == .active && !$0.hidden && $0.includeInTotals
      }.map(\.currencyUnit)
    ).count
    return [
      LedgerReportRow(
        id: "transfers", label: "Transfers", amountLiteral: "0", unitCode: "", count: transferCount),
      LedgerReportRow(
        id: "splits", label: "Splits", amountLiteral: "0", unitCode: "", count: splitIDs.count),
      LedgerReportRow(
        id: "installments", label: "Installments", amountLiteral: "0", unitCode: "",
        count: snapshot.installmentPlans.count),
      LedgerReportRow(
        id: "recurrence", label: "Recurrence", amountLiteral: "0", unitCode: "",
        count: snapshot.recurrenceRules.count),
      LedgerReportRow(
        id: "budgets", label: "Budgets", amountLiteral: "0", unitCode: "",
        count: snapshot.budgets.count),
      LedgerReportRow(
        id: "currencies", label: "Currencies", amountLiteral: "0", unitCode: "", count: currencies),
      LedgerReportRow(
        id: "corrections", label: "Corrections", amountLiteral: "0", unitCode: "",
        count: correctionCount),
      LedgerReportRow(
        id: "tombstones", label: "Deleted", amountLiteral: "0", unitCode: "",
        count: tombstoneCount),
    ]
  }

  public func exportPackage() throws -> (manifest: LedgerExportManifest, payload: Data) {
    let export = try store.portablePackageExportSnapshot(
      maximumPayloadBytes: maximumPortablePackageBytes)
    let snapshot = export.ledger
    guard export.isRepresentable else { throw Error.invalidCommand }
    guard !export.importGraphTooLarge, !export.receiptsTooLarge else {
      throw Error.packageTooLarge
    }
    if export.hasImportHistory {
      // The import graph travels verbatim, preserved source included, so every imported event
      // must already be shown.
      guard export.importGraph != nil, export.unmaterializedEventCount == 0 else {
        throw Error.invalidCommand
      }
    } else {
      guard snapshot.undisplayedImportedEventCount == 0, snapshot.preservedSource.isEmpty,
        !hasUnsupportedPortableProvenance(snapshot)
      else { throw Error.invalidCommand }
    }
    var links: [String: LedgerTransactionLink] = [:]
    for link in snapshot.transactions.flatMap(\.links) {
      if let existing = links[link.id], existing != link { throw Error.invalidCommand }
      links[link.id] = link
    }
    let package = LedgerCanonicalPackage(
      formatVersion: LedgerPortablePackageFormat.version,
      formatFingerprint: LedgerPortablePackageFormat.fingerprint, accounts: snapshot.accounts,
      accountGroups: snapshot.accountGroups,
      categories: snapshot.categories, revisions: snapshot.revisionHistory,
      links: links.values.sorted { $0.id < $1.id }, recurrenceRules: snapshot.recurrenceRules,
      budgets: snapshot.budgets, installmentPlans: snapshot.installmentPlans,
      tags: snapshot.tags, transactionTemplates: snapshot.transactionTemplates,
      memos: snapshot.memos, revisionTags: snapshot.revisionTags,
      importGraph: export.hasImportHistory ? export.importGraph : nil,
      accountStatements: snapshot.accountStatements, goals: snapshot.goals,
      receipts: export.receipts)
    let payload = try encode(package)
    guard payload.count <= maximumPortablePackageBytes else {
      throw Error.packageTooLarge
    }
    // The reader's own limits, so nothing is exported that can't be imported again.
    guard hasOnlyUniqueJSONKeys(payload) else { throw Error.packageTooLarge }
    let digest = CanonicalReceiptDigest.hex(SHA256.hash(data: payload))
    let manifest = LedgerExportManifest(
      formatVersion: LedgerPortablePackageFormat.version,
      formatFingerprint: LedgerPortablePackageFormat.fingerprint, payloadSHA256: digest,
      createdAtMilliseconds: UTCInstant.currentEpochMilliseconds())
    return (manifest, payload)
  }

  public func materializeImportedEvents() throws {
    try store.materializeImportedEvents()
  }

  public func importPackage(manifest: LedgerExportManifest, payload: Data) throws {
    guard payload.count <= maximumPortablePackageBytes else { throw Error.invalidCommand }
    let digest = CanonicalReceiptDigest.hex(SHA256.hash(data: payload))
    guard digest == manifest.payloadSHA256, supportedPackageManifest(manifest)
    else { throw Error.invalidCommand }
    guard try store.isEmptyForPortablePackageImport() else { throw Error.invalidCommand }
    let existing = try store.readSnapshot()
    guard !snapshotHasProductRows(existing) else { throw Error.invalidCommand }
    let package: LedgerCanonicalPackage
    do { package = try decodePackage(payload, manifest: manifest) } catch {
      throw Error.invalidCommand
    }
    do {
      try store.applyExport(package)
    } catch LedgerStore.Error.importGraphKeyMissing {
      throw Error.packageReceiptKeyMissing
    } catch LedgerStore.Error.importGraphSchemaMismatch {
      throw Error.packageSchemaMismatch
    } catch LedgerStore.Error.importGraphMismatch {
      throw Error.packageTampered
    } catch let error as LedgerStore.Error where error.isStorageFailure {
      throw error
    } catch {
      throw Error.invalidCommand
    }
  }
}

private func snapshotHasProductRows(_ snapshot: LedgerStore.LedgerReadSnapshot) -> Bool {
  !snapshot.accounts.isEmpty || !snapshot.accountGroups.isEmpty || !snapshot.transactions.isEmpty
    || !snapshot.categories.isEmpty
    || !snapshot.recurrenceRules.isEmpty || !snapshot.budgets.isEmpty
    || !snapshot.installmentPlans.isEmpty || !snapshot.tags.isEmpty
    || !snapshot.transactionTemplates.isEmpty || !snapshot.memos.isEmpty
    || !snapshot.accountStatements.isEmpty || !snapshot.goals.isEmpty
}

private func supportedPackageManifest(_ manifest: LedgerExportManifest) -> Bool {
  (manifest.formatVersion == LedgerPortablePackageFormat.version
    && manifest.formatFingerprint == LedgerPortablePackageFormat.fingerprint)
    || (manifest.formatVersion == LedgerPortablePackageFormat.legacyV4Version
      && manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV4Fingerprint)
    || (manifest.formatVersion == LedgerPortablePackageFormat.legacyV3Version
      && manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV3Fingerprint)
    || (manifest.formatVersion == LedgerPortablePackageFormat.legacyV2Version
      && manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV2Fingerprint)
    || (manifest.formatVersion == LedgerPortablePackageFormat.legacyV1Version
      && manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV1Fingerprint)
    || (manifest.formatVersion == LedgerPortablePackageFormat.legacyV10SchemaVersion
      && manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV10SchemaFingerprint)
}

public struct IOSFacingLedgerClient: LedgerClient {
  private let application: LedgerApplication

  public init(store: LedgerStore) {
    application = LedgerApplication(store: store)
  }

  public func createAccount(_ account: LedgerAccount) throws {
    try application.createAccount(account)
  }
  public func createAccountGroup(_ group: LedgerAccountGroup) throws {
    try application.createAccountGroup(group)
  }
  public func updateAccount(_ account: LedgerAccount) throws {
    try application.updateAccount(account)
  }
  public func updateAccountGroup(_ group: LedgerAccountGroup) throws {
    try application.updateAccountGroup(group)
  }
  public func tombstoneAccount(_ accountID: String) throws {
    try application.tombstoneAccount(accountID)
  }
  public func createCategory(_ category: LedgerCategory) throws {
    try application.createCategory(category)
  }
  public func updateCategory(_ category: LedgerCategory) throws {
    try application.updateCategory(category)
  }
  public func tombstoneCategory(_ categoryID: String) throws {
    try application.tombstoneCategory(categoryID)
  }
  public func createTransaction(
    idempotencyKey: String, draft: LedgerTransactionDraft, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try application.createTransaction(
      idempotencyKey: idempotencyKey, draft: draft, createdAt: createdAt)
  }
  public func correctTransaction(
    transactionID: String, expectedCurrentRevisionID: String, draft: LedgerTransactionDraft,
    createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try application.correctTransaction(
      transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
      draft: draft, createdAt: createdAt)
  }
  public func tombstoneTransaction(
    transactionID: String, expectedCurrentRevisionID: String, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision {
    try application.tombstoneTransaction(
      transactionID: transactionID, expectedCurrentRevisionID: expectedCurrentRevisionID,
      createdAt: createdAt)
  }
  public func createTransfer(
    idempotencyKey: String, sourceAccountID: String, destinationAccountID: String,
    sourceAmount: CurrencyAmount, destinationAmount: CurrencyAmount, conversion: LedgerConversion?,
    fee: CurrencyAmount?, feeAccountID: String?, feeCategoryID: String?,
    occurredAt: SourceTemporal, origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> (transfer: LedgerTransactionRevision, fee: LedgerTransactionRevision?) {
    try application.createTransfer(
      idempotencyKey: idempotencyKey, sourceAccountID: sourceAccountID,
      destinationAccountID: destinationAccountID, sourceAmount: sourceAmount,
      destinationAmount: destinationAmount, conversion: conversion, fee: fee,
      feeAccountID: feeAccountID, feeCategoryID: feeCategoryID, occurredAt: occurredAt,
      origin: origin, createdAt: createdAt)
  }
  public func createSplit(
    idempotencyKey: String, accountID: String, parentAmount: CurrencyAmount,
    components: [(amount: CurrencyAmount, categoryID: String)], occurredAt: SourceTemporal,
    origin: LedgerOrigin, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    try application.createSplit(
      idempotencyKey: idempotencyKey, accountID: accountID, parentAmount: parentAmount,
      components: components, occurredAt: occurredAt, origin: origin, createdAt: createdAt)
  }
  public func createSplit(_ draft: LedgerSplitDraft, createdAt: UTCInstant) throws
    -> LedgerSplitPurchase {
    try application.createSplit(draft, createdAt: createdAt)
  }
  public func splitPurchases() throws -> [LedgerSplitPurchase] {
    try application.splitPurchases()
  }
  public func createInstallmentPlan(
    _ plan: LedgerInstallmentPlan, occurredAt: SourceTemporal, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    try application.createInstallmentPlan(plan, occurredAt: occurredAt, createdAt: createdAt)
  }
  public func createRecurrence(_ rule: LedgerRecurrenceRule) throws {
    try application.createRecurrence(rule)
  }
  public func updateRecurrence(_ rule: LedgerRecurrenceRule, scope: LedgerEditScope) throws {
    try application.updateRecurrence(rule, scope: scope)
  }
  public func generateOccurrences(
    _ rule: LedgerRecurrenceRule, through end: SourceLocalDate, createdAt: UTCInstant
  ) throws -> [LedgerTransactionRevision] {
    try application.generateOccurrences(rule, through: end, createdAt: createdAt)
  }
  public func createBudget(_ budget: LedgerBudget) throws { try application.createBudget(budget) }
  public func updateBudget(_ budget: LedgerBudget) throws { try application.updateBudget(budget) }
  public func saveAccountStatement(_ statement: LedgerAccountStatement) throws {
    try application.saveAccountStatement(statement)
  }
  public func removeAccountStatement(accountID: String) throws {
    try application.removeAccountStatement(accountID: accountID)
  }
  public func createGoal(_ goal: LedgerGoal) throws { try application.createGoal(goal) }
  public func updateGoal(_ goal: LedgerGoal) throws { try application.updateGoal(goal) }
  public func updateInstallmentPlan(_ plan: LedgerInstallmentPlan) throws {
    try application.updateInstallmentPlan(plan)
  }
  public func search(_ query: LedgerSearchQuery) throws -> [LedgerTransactionSnapshot] {
    try application.search(query)
  }
  public func report(unitCode: String) throws -> LedgerReport {
    try application.report(unitCode: unitCode)
  }
  public func makeProjection(unitCode: String) throws -> LedgerProjection {
    try application.makeProjection(unitCode: unitCode)
  }
  public func checksum() throws -> String { try application.checksum() }
  public func exportPackage() throws -> (manifest: LedgerExportManifest, payload: Data) {
    try application.exportPackage()
  }
  public func importPackage(manifest: LedgerExportManifest, payload: Data) throws {
    try application.importPackage(manifest: manifest, payload: payload)
  }
}


private func encode(_ package: LedgerCanonicalPackage) throws -> Data {
  let accountGroups = package.accountGroups.map {
    [
      "id": $0.id, "name": $0.name, "displayOrder": $0.displayOrder,
      "lifecycle": $0.lifecycle.rawValue,
    ] as [String: Any]
  }
  let accounts = package.accounts.map {
    [
      "id": $0.id, "name": $0.name, "currencyUnit": $0.currencyUnit, "originID": $0.origin.id,
      "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any, "lifecycle": $0.lifecycle.rawValue,
      "groupID": $0.groupID as Any, "displayOrder": $0.displayOrder, "hidden": $0.hidden,
      "includeInTotals": $0.includeInTotals, "variant": $0.variant.rawValue,
    ] as [String: Any]
  }
  let categories = package.categories.map {
    [
      "id": $0.id, "name": $0.name, "kind": $0.kind.rawValue, "originID": $0.origin.id,
      "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any, "lifecycle": $0.lifecycle.rawValue,
      "parentID": $0.parentID as Any, "displayOrder": $0.displayOrder, "hidden": $0.hidden,
    ] as [String: Any]
  }
  var revisions: [[String: Any]] = []
  for revision in package.revisions {
    let draft = revision.draft
    revisions.append([
      "id": revision.id,
      "transactionID": revision.transactionID,
      "revision": revision.revision,
      "predecessorID": revision.predecessorID as Any,
      "lifecycle": revision.lifecycle.rawValue,
      "createdAt": revision.createdAt.epochMilliseconds,
      "kind": draft.kind.rawValue,
      "categoryID": draft.categoryID as Any,
      "note": draft.note as Any,
      "roundingPolicy": draft.roundingPolicy?.rawValue as Any,
      "originID": draft.origin.id,
      "originLabel": draft.origin.label, "originProvenanceID": draft.origin.provenanceID as Any,
      "occurredAt": try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(draft.occurredAt)),
      "effects": draft.effects.map {
        [
          "accountID": $0.accountID, "direction": $0.direction.rawValue,
          "amount": $0.amount.amount.rawLiteral, "unit": $0.amount.unitCode,
        ]
      },
      "literals": draft.sourceLiterals.map {
        ["field": $0.field, "literal": $0.literal, "provenanceID": $0.provenanceID as Any]
          as [String: Any]
      },
    ])
  }
  let links = package.links.map {
    [
      "id": $0.id, "from": $0.fromTransactionID, "to": $0.toTransactionID,
      "kind": $0.kind.rawValue,
    ]
  }
  let object: [String: Any] = [
    "formatVersion": package.formatVersion,
    "formatFingerprint": package.formatFingerprint,
    "accountGroups": accountGroups,
    "accounts": accounts,
    "categories": categories,
    "revisions": revisions,
    "links": links,
    "recurrenceRules": package.recurrenceRules.map { rule -> [String: Any] in
      var row: [String: Any] = [
        "id": rule.id, "originID": rule.origin.id, "originLabel": rule.origin.label, "originProvenanceID": rule.origin.provenanceID as Any,
        "accountID": rule.accountID, "kind": rule.kind.rawValue,
        "categoryID": rule.categoryID as Any, "dayOfMonth": rule.dayOfMonth as Any,
        "amount": rule.amount.amount.rawLiteral, "unit": rule.amount.unitCode,
        "frequency": rule.frequency.rawValue, "interval": rule.interval, "paused": rule.paused,
        "lifecycle": rule.lifecycle.rawValue, "startYear": rule.start.year,
        "startMonth": rule.start.month, "startDay": rule.start.day,
        "untilYear": rule.until?.year as Any, "untilMonth": rule.until?.month as Any,
        "untilDay": rule.until?.day as Any,
        "skipped": rule.skippedDates.map {
          ["year": $0.year, "month": $0.month, "day": $0.day] as [String: Int]
        },
      ]
      if let identifier = rule.timeZone.ianaIdentifier {
        row["timezoneKind"] = "iana"
        row["timezoneValue"] = identifier
      } else if let offset = rule.timeZone.fixedOffsetSeconds {
        row["timezoneKind"] = "fixed"
        row["timezoneValue"] = String(offset)
      }
      return row
    },
    "budgets": package.budgets.map {
      [
        "id": $0.id, "originID": $0.origin.id, "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any, "name": $0.name,
        "categoryID": $0.categoryID, "amount": $0.amount.amount.rawLiteral,
        "unit": $0.amount.unitCode, "period": $0.period.rawValue,
        "cycleDays": $0.cycleDays as Any, "rollover": $0.rollover,
        "startYear": $0.start.year, "startMonth": $0.start.month, "startDay": $0.start.day,
        "lifecycle": $0.lifecycle.rawValue,
      ] as [String: Any]
    },
    "accountStatements": package.accountStatements.map {
      [
        "accountID": $0.accountID, "closingDay": $0.closingDay, "dueDay": $0.dueDay,
        "paymentAccountID": $0.paymentAccountID as Any,
      ] as [String: Any]
    },
    "goals": package.goals.map {
      [
        "id": $0.id, "originID": $0.origin.id, "originLabel": $0.origin.label,
        "originProvenanceID": $0.origin.provenanceID as Any, "name": $0.name,
        "accountID": $0.accountID, "amount": $0.amount.amount.rawLiteral,
        "unit": $0.amount.unitCode, "targetYear": $0.target?.year as Any,
        "targetMonth": $0.target?.month as Any, "targetDay": $0.target?.day as Any,
        "displayOrder": $0.displayOrder, "lifecycle": $0.lifecycle.rawValue,
      ] as [String: Any]
    },
    "receipts": package.receipts.map {
      [
        "id": $0.attachment.id, "transactionID": $0.attachment.transactionID as Any,
        "sha256": $0.attachment.sha256, "byteCount": $0.attachment.byteCount,
        "mediaType": $0.attachment.mediaType.rawValue, "originID": $0.attachment.origin.id,
        "originLabel": $0.attachment.origin.label,
        "originProvenanceID": $0.attachment.origin.provenanceID as Any,
        "createdAt": $0.attachment.createdAt.epochMilliseconds,
        "lifecycle": $0.attachment.lifecycle.rawValue,
        // Null once a removed receipt's bytes are gone.
        "bytes": $0.bytes?.base64EncodedString() as Any,
      ] as [String: Any]
    },
    "installmentPlans": package.installmentPlans.map {
      [
        "id": $0.id, "originID": $0.origin.id, "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any,
        "accountID": $0.accountID, "categoryID": $0.categoryID as Any,
        "principal": $0.principal.amount.rawLiteral, "unit": $0.principal.unitCode,
        "occurrenceCount": $0.occurrenceCount, "completedCount": $0.completedCount,
        "lifecycle": $0.lifecycle.rawValue,
      ]
    },
    "preservedSource": package.preservedSource.map {
      [
        "table": $0.table, "recordKey": $0.recordKey, "columnName": $0.columnName,
        "storageClass": $0.storageClass, "payload": $0.payload.base64EncodedString(),
        "reasonCode": $0.reasonCode,
      ]
    },
    "tags": package.tags.map {
      [
        "id": $0.id, "name": $0.name, "originID": $0.origin.id, "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any,
        "lifecycle": $0.lifecycle.rawValue,
      ]
    },
    "transactionTemplates": package.transactionTemplates.map {
      [
        "id": $0.id, "name": $0.name, "kind": $0.kind.rawValue,
        "categoryID": $0.categoryID as Any, "amount": $0.amount.amount.rawLiteral,
        "unit": $0.amount.unitCode, "note": $0.note as Any, "accountID": $0.accountID,
        "counterAccountID": $0.counterAccountID as Any, "tagIDs": $0.tags.tagIDs,
        "originID": $0.origin.id, "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any,
        "lifecycle": $0.lifecycle.rawValue,
      ] as [String: Any]
    },
    "memos": package.memos.map {
      [
        "id": $0.id, "body": $0.body, "year": $0.date.year, "month": $0.date.month,
        "day": $0.date.day, "originID": $0.origin.id, "originLabel": $0.origin.label, "originProvenanceID": $0.origin.provenanceID as Any,
        "lifecycle": $0.lifecycle.rawValue,
      ] as [String: Any]
    },
    "revisionTags": package.revisionTags.keys.sorted().map {
      ["revisionID": $0, "tagIDs": package.revisionTags[$0]?.tagIDs ?? []] as [String: Any]
    },
    "importGraph": package.importGraph.map(encodeImportGraph) ?? NSNull(),
  ]
  return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func decodePackage(_ data: Data, manifest: LedgerExportManifest) throws
  -> LedgerCanonicalPackage
{
  if manifest.formatVersion == LedgerPortablePackageFormat.version,
    manifest.formatFingerprint == LedgerPortablePackageFormat.fingerprint
  {
    return try decodeCurrentPackage(data, manifest: manifest)
  }
  if manifest.formatVersion == LedgerPortablePackageFormat.legacyV4Version,
    manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV4Fingerprint
  {
    return try decodePackageShape(
      data, manifest: manifest, versionKey: "formatVersion", fingerprintKey: "formatFingerprint",
      includeOrganization: true, includeAnnotations: true, includeProvenance: true)
  }
  if manifest.formatVersion == LedgerPortablePackageFormat.legacyV3Version,
    manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV3Fingerprint
  {
    return try decodePackageShape(
      data, manifest: manifest, versionKey: "formatVersion", fingerprintKey: "formatFingerprint",
      includeOrganization: true, includeAnnotations: true)
  }
  if manifest.formatVersion == LedgerPortablePackageFormat.legacyV2Version,
    manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV2Fingerprint
  {
    return try decodePackageShape(
      data, manifest: manifest, versionKey: "formatVersion", fingerprintKey: "formatFingerprint",
      includeOrganization: true, includeAnnotations: false)
  }
  if manifest.formatVersion == LedgerPortablePackageFormat.legacyV1Version,
    manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV1Fingerprint
  {
    return try decodeLegacyV1Package(data, manifest: manifest)
  }
  if manifest.formatVersion == LedgerPortablePackageFormat.legacyV10SchemaVersion,
    manifest.formatFingerprint == LedgerPortablePackageFormat.legacyV10SchemaFingerprint
  {
    return try decodeLegacyV10Package(data, manifest: manifest)
  }
  throw LedgerApplication.Error.invalidCommand
}

private func decodeCurrentPackage(_ data: Data, manifest: LedgerExportManifest) throws
  -> LedgerCanonicalPackage
{
  try decodePackageShape(
    data, manifest: manifest, versionKey: "formatVersion", fingerprintKey: "formatFingerprint",
    includeOrganization: true, includeAnnotations: true, includeProvenance: true,
    includePlans: true)
}

private func decodeLegacyV1Package(_ data: Data, manifest: LedgerExportManifest) throws
  -> LedgerCanonicalPackage
{
  try decodePackageShape(
    data, manifest: manifest, versionKey: "formatVersion", fingerprintKey: "formatFingerprint",
    includeOrganization: false)
}

private func decodeLegacyV10Package(_ data: Data, manifest: LedgerExportManifest) throws
  -> LedgerCanonicalPackage
{
  try decodePackageShape(
    data, manifest: manifest, versionKey: "schemaVersion", fingerprintKey: "schemaFingerprint",
    includeOrganization: false)
}

private func decodePackageShape(
  _ data: Data, manifest: LedgerExportManifest, versionKey: String, fingerprintKey: String,
  includeOrganization: Bool, includeAnnotations: Bool = false, includeProvenance: Bool = false,
  includePlans: Bool = false
) throws -> LedgerCanonicalPackage {
  guard hasOnlyUniqueJSONKeys(data),
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
  else {
    throw LedgerApplication.Error.invalidCommand
  }
  func exactKeys(_ row: [String: Any], _ keys: Set<String>) throws {
    var keys = keys
    // v4 adds provenance to every origin and every source literal.
    if includeProvenance, keys.contains("originID") { keys.insert("originProvenanceID") }
    if includeProvenance, keys == ["field", "literal"] { keys.insert("provenanceID") }
    guard Set(row.keys) == keys else { throw LedgerApplication.Error.invalidCommand }
  }
  func optionalProvenance(_ row: [String: Any], _ key: String) throws -> String? {
    guard includeProvenance else { return nil }
    guard let value = row[key] else { throw LedgerApplication.Error.invalidCommand }
    if value is NSNull { return nil }
    guard let value = value as? String else { throw LedgerApplication.Error.invalidCommand }
    return value
  }
  func origin(_ row: [String: Any]) throws -> LedgerOrigin {
    guard let id = row["originID"] as? String, let label = row["originLabel"] as? String else {
      throw LedgerApplication.Error.invalidCommand
    }
    return try LedgerOrigin(
      id: id, label: label, provenanceID: optionalProvenance(row, "originProvenanceID"))
  }
  func maps(_ key: String) throws -> [[String: Any]] {
    guard let rows = object[key] as? [[String: Any]] else {
      throw LedgerApplication.Error.invalidCommand
    }
    return rows
  }
  func string(_ row: [String: Any], _ key: String) throws -> String {
    guard let value = row[key] as? String else { throw LedgerApplication.Error.invalidCommand }
    return value
  }
  func optionalString(_ row: [String: Any], _ key: String) throws -> String? {
    guard let value = row[key] else { throw LedgerApplication.Error.invalidCommand }
    if value is NSNull { return nil }
    guard let value = value as? String else { throw LedgerApplication.Error.invalidCommand }
    return value
  }
  func dictionaries(_ row: [String: Any], _ key: String) throws -> [[String: Any]] {
    guard let values = row[key] as? [[String: Any]] else {
      throw LedgerApplication.Error.invalidCommand
    }
    return values
  }
  func boolean(_ row: [String: Any], _ key: String) throws -> Bool {
    guard let number = row[key] as? NSNumber,
      CFGetTypeID(number) == CFBooleanGetTypeID()
    else { throw LedgerApplication.Error.invalidCommand }
    return number.boolValue
  }
  func value(_ row: [String: Any], _ key: String) throws -> Any {
    guard let value = row[key], !(value is NSNull) else {
      throw LedgerApplication.Error.invalidCommand
    }
    return value
  }
  func requiredEnum<T: RawRepresentable>(_ raw: String, as _: T.Type) throws -> T
  where T.RawValue == String {
    guard let value = T(rawValue: raw) else { throw LedgerApplication.Error.invalidCommand }
    return value
  }
  var topLevelKeys: Set<String> = [
    versionKey, fingerprintKey, "accounts", "categories", "revisions", "links",
    "recurrenceRules", "budgets", "installmentPlans", "preservedSource",
  ]
  if includeOrganization { topLevelKeys.insert("accountGroups") }
  if includeAnnotations {
    topLevelKeys.formUnion(["tags", "transactionTemplates", "memos", "revisionTags"])
  }
  if includeProvenance { topLevelKeys.insert("importGraph") }
  // v5 adds card statements, goals, budget cycles and receipts.
  if includePlans { topLevelKeys.formUnion(["accountStatements", "goals", "receipts"]) }
  try exactKeys(object, topLevelKeys)
  guard try jsonInt(object, versionKey) == manifest.formatVersion,
    try string(object, fingerprintKey) == manifest.formatFingerprint
  else { throw LedgerApplication.Error.invalidCommand }
  let accountGroups: [LedgerAccountGroup]
  if includeOrganization {
    accountGroups = try maps("accountGroups").map { row in
      try exactKeys(row, ["id", "name", "displayOrder", "lifecycle"])
      return try LedgerAccountGroup(
        id: string(row, "id"), name: string(row, "name"), displayOrder: jsonInt(row, "displayOrder"),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
    }
  } else {
    accountGroups = []
  }
  let accounts = try maps("accounts").map { row in
    if includeOrganization {
      try exactKeys(
        row,
        [
          "id", "name", "currencyUnit", "originID", "originLabel", "lifecycle", "groupID",
          "displayOrder", "hidden", "includeInTotals", "variant",
        ])
      return try LedgerAccount(
        id: string(row, "id"), name: string(row, "name"),
        currencyUnit: string(row, "currencyUnit"),
        origin: origin(row),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self),
        groupID: optionalString(row, "groupID"), displayOrder: jsonInt(row, "displayOrder"),
        hidden: boolean(row, "hidden"), includeInTotals: boolean(row, "includeInTotals"),
        variant: try requiredEnum(string(row, "variant"), as: LedgerAccountVariant.self))
    }
    try exactKeys(
      row, ["id", "name", "currencyUnit", "originID", "originLabel", "lifecycle"])
    return try LedgerAccount(
      id: string(row, "id"), name: string(row, "name"),
      currencyUnit: string(row, "currencyUnit"),
      origin: origin(row),
      lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
  }
  let categories = try maps("categories").map { row in
    if includeOrganization {
      try exactKeys(
        row,
        [
          "id", "name", "kind", "originID", "originLabel", "lifecycle", "parentID",
          "displayOrder", "hidden",
        ])
      return try LedgerCategory(
        id: string(row, "id"), name: string(row, "name"),
        kind: try requiredEnum(string(row, "kind"), as: LedgerCategoryKind.self),
        origin: origin(row),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self),
        parentID: optionalString(row, "parentID"), displayOrder: jsonInt(row, "displayOrder"),
        hidden: boolean(row, "hidden"))
    }
    try exactKeys(
      row, ["id", "name", "kind", "originID", "originLabel", "lifecycle"])
    return try LedgerCategory(
      id: string(row, "id"), name: string(row, "name"),
      kind: try requiredEnum(string(row, "kind"), as: LedgerCategoryKind.self),
      origin: origin(row),
      lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
  }
  var revisions: [LedgerTransactionRevision] = []
  for row in try maps("revisions") {
    try exactKeys(
      row,
      [
        "id", "transactionID", "revision", "predecessorID", "lifecycle", "createdAt", "kind",
        "categoryID", "note", "roundingPolicy", "originID", "originLabel", "occurredAt",
        "effects", "literals",
      ])
    let rowOrigin = try origin(row)
    let occurredObject = try value(row, "occurredAt")
    let occurredData = try JSONSerialization.data(
      withJSONObject: occurredObject, options: [.sortedKeys])
    let occurred = try JSONDecoder().decode(SourceTemporal.self, from: occurredData)
    let canonicalOccurredData = try JSONSerialization.data(
      withJSONObject: JSONSerialization.jsonObject(with: JSONEncoder().encode(occurred)),
      options: [.sortedKeys])
    guard occurredData == canonicalOccurredData else {
      throw LedgerApplication.Error.invalidCommand
    }
    let effects = try dictionaries(row, "effects").map {
      try exactKeys($0, ["accountID", "direction", "amount", "unit"])
      return try LedgerTransactionEffect(
        accountID: string($0, "accountID"),
        direction: try requiredEnum(string($0, "direction"), as: LedgerEffectDirection.self),
        amount: CurrencyAmount(
          unitCode: string($0, "unit"), amount: ExactDecimal(string($0, "amount"))))
    }
    let literals = try dictionaries(row, "literals").map {
      try exactKeys($0, ["field", "literal"])
      return try LedgerSourceLiteral(
        field: string($0, "field"), literal: string($0, "literal"),
        provenanceID: optionalProvenance($0, "provenanceID"))
    }
    let draft = try LedgerTransactionDraft(
      effects: effects, categoryID: optionalString(row, "categoryID"),
      kind: try requiredEnum(string(row, "kind"), as: LedgerTransactionKind.self),
      occurredAt: occurred, note: optionalString(row, "note"),
      roundingPolicy: try optionalString(row, "roundingPolicy").map {
        try requiredEnum($0, as: RoundingPolicy.self)
      }, sourceLiterals: literals,
      origin: rowOrigin)
    revisions.append(
      try LedgerTransactionRevision(
        id: string(row, "id"), transactionID: string(row, "transactionID"),
        revision: jsonInt(row, "revision"),
        predecessorID: optionalString(row, "predecessorID"),
        draft: draft,
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self),
        createdAt: UTCInstant(epochMilliseconds: try jsonInt64(row, "createdAt"))))
  }
  let links = try maps("links").map {
    try exactKeys($0, ["id", "from", "to", "kind"])
    return try LedgerTransactionLink(
      id: string($0, "id"), fromTransactionID: string($0, "from"),
      toTransactionID: string($0, "to"),
      kind: try requiredEnum(string($0, "kind"), as: LedgerTransactionLinkKind.self))
  }
  let recurrenceRules = try maps("recurrenceRules").map { row -> LedgerRecurrenceRule in
    try exactKeys(
      row,
      [
        "id", "originID", "originLabel", "accountID", "categoryID", "kind", "amount", "unit",
        "frequency", "interval", "dayOfMonth", "timezoneKind", "timezoneValue", "startYear",
        "startMonth", "startDay", "untilYear", "untilMonth", "untilDay", "paused", "skipped",
        "lifecycle",
      ])
    let rowOrigin = try origin(row)
    let start = try SourceLocalDate(
      year: jsonInt(row, "startYear"), month: jsonInt(row, "startMonth"),
      day: jsonInt(row, "startDay"))
    let untilKeys = ["untilYear", "untilMonth", "untilDay"]
    let untilFields = untilKeys.filter { row[$0] != nil && !(row[$0] is NSNull) }
    guard untilFields.isEmpty || untilFields.count == untilKeys.count else {
      throw LedgerApplication.Error.invalidCommand
    }
    let until: SourceLocalDate?
    if !untilFields.isEmpty {
      until = try SourceLocalDate(
        year: jsonInt(row, "untilYear"), month: jsonInt(row, "untilMonth"),
        day: jsonInt(row, "untilDay"))
    } else {
      until = nil
    }
    let skipped = try dictionaries(row, "skipped").map {
      try exactKeys($0, ["year", "month", "day"])
      return try SourceLocalDate(
        year: jsonInt($0, "year"), month: jsonInt($0, "month"), day: jsonInt($0, "day"))
    }
    let zone: SourceTimeZone
    switch try string(row, "timezoneKind") {
    case "iana":
      zone = try SourceTimeZone(ianaIdentifier: string(row, "timezoneValue"))
    case "fixed":
      guard let offset = Int(try string(row, "timezoneValue")) else {
        throw LedgerApplication.Error.invalidCommand
      }
      zone = try SourceTimeZone(fixedOffsetSeconds: offset)
    default:
      throw LedgerApplication.Error.invalidCommand
    }
    return try LedgerRecurrenceRule(
      id: string(row, "id"), origin: rowOrigin, accountID: string(row, "accountID"),
      categoryID: optionalString(row, "categoryID"),
      kind: try requiredEnum(string(row, "kind"), as: LedgerTransactionKind.self),
      amount: CurrencyAmount(
        unitCode: string(row, "unit"), amount: ExactDecimal(string(row, "amount"))),
      frequency: try requiredEnum(
        string(row, "frequency"), as: LedgerRecurrenceFrequency.self),
      interval: jsonInt(row, "interval"),
      dayOfMonth: try optionalJSONInt(row, "dayOfMonth"),
      timeZone: zone, start: start, until: until,
      paused: boolean(row, "paused"), skippedDates: skipped,
      lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
  }
  let budgets = try maps("budgets").map { row in
    try exactKeys(
      row,
      Set([
        "id", "originID", "originLabel", "name", "categoryID", "amount", "unit", "period",
        "rollover", "startYear", "startMonth", "startDay", "lifecycle",
      ]).union(includePlans ? ["cycleDays"] : []))
    return try LedgerBudget(
      id: string(row, "id"),
      origin: origin(row),
      name: string(row, "name"), categoryID: string(row, "categoryID"),
      amount: CurrencyAmount(
        unitCode: string(row, "unit"), amount: ExactDecimal(string(row, "amount"))),
      period: try requiredEnum(string(row, "period"), as: LedgerBudget.Period.self),
      cycleDays: includePlans ? try optionalJSONInt(row, "cycleDays") : nil,
      rollover: boolean(row, "rollover"),
      start: SourceLocalDate(
        year: jsonInt(row, "startYear"), month: jsonInt(row, "startMonth"),
        day: jsonInt(row, "startDay")),
      lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
  }
  var accountStatements: [LedgerAccountStatement] = []
  var goals: [LedgerGoal] = []
  var receipts: [LedgerPackagedReceipt] = []
  if includePlans {
    accountStatements = try maps("accountStatements").map { row in
      try exactKeys(row, ["accountID", "closingDay", "dueDay", "paymentAccountID"])
      return try LedgerAccountStatement(
        accountID: string(row, "accountID"), closingDay: jsonInt(row, "closingDay"),
        dueDay: jsonInt(row, "dueDay"),
        paymentAccountID: optionalString(row, "paymentAccountID"))
    }
    goals = try maps("goals").map { row in
      try exactKeys(
        row,
        [
          "id", "originID", "originLabel", "name", "accountID", "amount", "unit", "targetYear",
          "targetMonth", "targetDay", "displayOrder", "lifecycle",
        ])
      let target = try [
        optionalJSONInt(row, "targetYear"), optionalJSONInt(row, "targetMonth"),
        optionalJSONInt(row, "targetDay"),
      ].compactMap { $0 }
      guard target.isEmpty || target.count == 3 else {
        throw LedgerApplication.Error.invalidCommand
      }
      return try LedgerGoal(
        id: string(row, "id"), origin: origin(row), name: string(row, "name"),
        accountID: string(row, "accountID"),
        amount: CurrencyAmount(
          unitCode: string(row, "unit"), amount: ExactDecimal(string(row, "amount"))),
        target: target.isEmpty
          ? nil : SourceLocalDate(year: target[0], month: target[1], day: target[2]),
        displayOrder: jsonInt(row, "displayOrder"),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
    }
    // The rules the app keeps when these are made one at a time.
    let units = Dictionary(accounts.map { ($0.id, $0.currencyUnit) }, uniquingKeysWith: { $1 })
    guard Set(accountStatements.map(\.accountID)).count == accountStatements.count,
      Set(goals.map(\.id)).count == goals.count,
      goals.allSatisfy({ units[$0.accountID] == $0.amount.unitCode })
    else { throw LedgerApplication.Error.invalidCommand }
    receipts = try maps("receipts").map { row in
      try exactKeys(
        row,
        [
          "id", "transactionID", "sha256", "byteCount", "mediaType", "originID", "originLabel",
          "createdAt", "lifecycle", "bytes",
        ])
      let bytes = try optionalString(row, "bytes").map {
        guard let data = Data(base64Encoded: $0) else {
          throw LedgerApplication.Error.invalidCommand
        }
        return data
      }
      let attachment = try LedgerReceiptAttachment(
        id: string(row, "id"), transactionID: optionalString(row, "transactionID"),
        sha256: string(row, "sha256"), byteCount: jsonInt(row, "byteCount"),
        mediaType: try requiredEnum(
          string(row, "mediaType"), as: LedgerReceiptAttachment.MediaType.self),
        origin: origin(row),
        createdAt: UTCInstant(epochMilliseconds: try jsonInt64(row, "createdAt")),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
      guard bytes.map(attachment.matches) ?? (attachment.lifecycle == .tombstoned) else {
        throw LedgerApplication.Error.invalidCommand
      }
      return LedgerPackagedReceipt(attachment: attachment, bytes: bytes)
    }
  }
  let installmentPlans = try maps("installmentPlans").map { row in
    try exactKeys(
      row,
      [
        "id", "originID", "originLabel", "accountID", "categoryID", "principal", "unit",
        "occurrenceCount", "completedCount", "lifecycle",
      ])
    return try LedgerInstallmentPlan(
      id: string(row, "id"),
      origin: origin(row),
      accountID: string(row, "accountID"), categoryID: optionalString(row, "categoryID"),
      principal: CurrencyAmount(
        unitCode: string(row, "unit"), amount: ExactDecimal(string(row, "principal"))),
      occurrenceCount: jsonInt(row, "occurrenceCount"),
      completedCount: jsonInt(row, "completedCount"),
      lifecycle: try requiredEnum(
        string(row, "lifecycle"), as: LedgerInstallmentPlan.Lifecycle.self))
  }
  let preservedSource = try maps("preservedSource").map { row -> LedgerPreservedSourceRecord in
    try exactKeys(
      row, ["table", "recordKey", "columnName", "storageClass", "payload", "reasonCode"])
    guard let payload = Data(base64Encoded: try string(row, "payload")) else {
      throw LedgerApplication.Error.invalidCommand
    }
    return LedgerPreservedSourceRecord(
      table: try string(row, "table"), recordKey: try string(row, "recordKey"),
      columnName: try string(row, "columnName"), storageClass: try string(row, "storageClass"),
      payload: payload, reasonCode: try string(row, "reasonCode"))
  }
  func tagLinks(_ row: [String: Any]) throws -> LedgerTagLinks {
    guard let ids = row["tagIDs"] as? [String] else { throw LedgerApplication.Error.invalidCommand }
    return try LedgerTagLinks(ids)
  }
  var tags: [LedgerTag] = []
  var transactionTemplates: [LedgerTransactionTemplate] = []
  var memos: [LedgerMemo] = []
  var revisionTags: [String: LedgerTagLinks] = [:]
  if includeAnnotations {
    tags = try maps("tags").map { row in
      try exactKeys(row, ["id", "name", "originID", "originLabel", "lifecycle"])
      return try LedgerTag(
        id: string(row, "id"), name: string(row, "name"), origin: origin(row),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
    }
    transactionTemplates = try maps("transactionTemplates").map { row in
      try exactKeys(
        row,
        [
          "id", "name", "kind", "categoryID", "amount", "unit", "note", "accountID",
          "counterAccountID", "tagIDs", "originID", "originLabel", "lifecycle",
        ])
      return try LedgerTransactionTemplate(
        id: string(row, "id"), name: string(row, "name"),
        kind: try requiredEnum(string(row, "kind"), as: LedgerTransactionKind.self),
        categoryID: optionalString(row, "categoryID"),
        amount: CurrencyAmount(
          unitCode: string(row, "unit"), amount: ExactDecimal(string(row, "amount"))),
        note: optionalString(row, "note"), accountID: string(row, "accountID"),
        counterAccountID: optionalString(row, "counterAccountID"), tags: tagLinks(row),
        origin: origin(row),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
    }
    memos = try maps("memos").map { row in
      try exactKeys(
        row, ["id", "body", "year", "month", "day", "originID", "originLabel", "lifecycle"])
      return try LedgerMemo(
        id: string(row, "id"), body: string(row, "body"),
        date: SourceLocalDate(
          year: jsonInt(row, "year"), month: jsonInt(row, "month"), day: jsonInt(row, "day")),
        origin: origin(row),
        lifecycle: try requiredEnum(string(row, "lifecycle"), as: LedgerLifecycleState.self))
    }
    for row in try maps("revisionTags") {
      try exactKeys(row, ["revisionID", "tagIDs"])
      let links = try tagLinks(row)
      guard !links.isEmpty, revisionTags.updateValue(links, forKey: try string(row, "revisionID")) == nil
      else { throw LedgerApplication.Error.invalidCommand }
    }
  }
  return LedgerCanonicalPackage(
    formatVersion: LedgerPortablePackageFormat.version,
    formatFingerprint: LedgerPortablePackageFormat.fingerprint,
    accounts: accounts, accountGroups: accountGroups, categories: categories, revisions: revisions, links: links,
    recurrenceRules: recurrenceRules, budgets: budgets, installmentPlans: installmentPlans,
    preservedSource: preservedSource, tags: tags, transactionTemplates: transactionTemplates,
    memos: memos, revisionTags: revisionTags,
    importGraph: includeProvenance ? try decodeImportGraph(value: object["importGraph"]) : nil,
    accountStatements: accountStatements, goals: goals, receipts: receipts)
}

private func encodeImportGraph(_ graph: LedgerImportGraph) -> [String: Any] {
  [
    "schemaVersion": graph.schemaVersion,
    "schemaFingerprint": graph.schemaFingerprint,
    "canonicalChecksum": graph.canonicalChecksum,
    "tables": graph.tables.map { table -> [String: Any] in
      [
        "name": table.name,
        "columns": table.columns,
        // Typed cells, with integers and reals as strings so no JSON number can round them.
        "rows": table.rows.map { row in
          row.map { cell -> [String] in
            switch cell {
            case .null: return ["n"]
            case .integer(let value): return ["i", String(value)]
            case .real(let value): return ["r", String(value.bitPattern, radix: 16)]
            case .text(let value): return ["t", value]
            case .blob(let value): return ["b", value.base64EncodedString()]
            }
          }
        },
      ]
    },
  ]
}

private func decodeImportGraph(value: Any?) throws -> LedgerImportGraph? {
  guard let value else { throw LedgerApplication.Error.invalidCommand }
  if value is NSNull { return nil }
  guard let object = value as? [String: Any],
    Set(object.keys) == ["schemaVersion", "schemaFingerprint", "canonicalChecksum", "tables"],
    let fingerprint = object["schemaFingerprint"] as? String,
    let checksum = object["canonicalChecksum"] as? String, checksum.count == 64,
    let tableObjects = object["tables"] as? [[String: Any]]
  else { throw LedgerApplication.Error.invalidCommand }
  let schemaVersion = try jsonInt(object, "schemaVersion")
  // An older release has fewer graph tables. An unknown schema is checked against today's list
  // and then refused by the store with its own reason.
  let expectedNames =
    LedgerImportGraph.release(schemaVersion: schemaVersion, schemaFingerprint: fingerprint)
    .map(LedgerImportGraph.tableNames(in:)) ?? LedgerImportGraph.tableNames
  guard tableObjects.count == expectedNames.count else {
    throw LedgerApplication.Error.invalidCommand
  }
  var rowCount = 0
  let tables = try zip(tableObjects, expectedNames).map {
    tableObject, expectedName -> LedgerImportGraph.Table in
    guard Set(tableObject.keys) == ["name", "columns", "rows"],
      tableObject["name"] as? String == expectedName,
      let columns = tableObject["columns"] as? [String], !columns.isEmpty,
      Set(columns).count == columns.count,
      let rawRows = tableObject["rows"] as? [[[String]]]
    else { throw LedgerApplication.Error.invalidCommand }
    rowCount += rawRows.count
    guard rowCount <= LedgerStore.maximumImportGraphRows else {
      throw LedgerApplication.Error.invalidCommand
    }
    let rows = try rawRows.map { rawRow -> [LedgerImportGraph.Value] in
      guard rawRow.count == columns.count else { throw LedgerApplication.Error.invalidCommand }
      return try rawRow.map { cell -> LedgerImportGraph.Value in
        switch (cell.first ?? "", cell.count) {
        case ("n", 1): return .null
        case ("i", 2):
          guard let value = Int64(cell[1]), String(value) == cell[1] else { break }
          return .integer(value)
        case ("r", 2):
          guard let bits = UInt64(cell[1], radix: 16), String(bits, radix: 16) == cell[1]
          else { break }
          return .real(Double(bitPattern: bits))
        case ("t", 2): return .text(cell[1])
        case ("b", 2):
          guard let data = Data(base64Encoded: cell[1]),
            data.base64EncodedString() == cell[1]
          else { break }
          return .blob(data)
        default: break
        }
        throw LedgerApplication.Error.invalidCommand
      }
    }
    return .init(name: expectedName, columns: columns, rows: rows)
  }
  return .init(
    schemaVersion: schemaVersion, schemaFingerprint: fingerprint,
    canonicalChecksum: checksum, tables: tables)
}

private struct JSONKeyScope {
  var keys: Set<String>?
}

/// Whether no object names a field twice, within the limits above.
private func hasOnlyUniqueJSONKeys(_ data: Data) -> Bool {
  guard data.count <= maximumPortablePackageBytes else { return false }
  return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
    var scopes: [JSONKeyScope] = []
    var structuralTokens = 0
    var index = 0
    while index < bytes.count {
      switch bytes[index] {
      case 0x22:
        let start = index
        index += 1
        while index < bytes.count, bytes[index] != 0x22 { index += bytes[index] == 0x5C ? 2 : 1 }
        guard index < bytes.count else { return false }
        var next = index + 1
        while next < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[next]) { next += 1 }
        if next < bytes.count, bytes[next] == 0x3A {
          guard index - start - 1 <= maximumPortableJSONKeyBytes, !scopes.isEmpty,
            var keys = scopes[scopes.count - 1].keys,
            let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start...index])),
            keys.insert(key).inserted
          else { return false }
          scopes[scopes.count - 1].keys = keys
        }
      case 0x7B:
        scopes.append(JSONKeyScope(keys: []))
        structuralTokens += 1
      case 0x5B:
        scopes.append(JSONKeyScope(keys: nil))
        structuralTokens += 1
      case 0x2C:
        structuralTokens += 1
      case 0x7D:
        guard scopes.last?.keys != nil else { return false }
        scopes.removeLast()
      case 0x5D:
        guard !scopes.isEmpty, scopes.last?.keys == nil else { return false }
        scopes.removeLast()
      default:
        break
      }
      if scopes.count > maximumPortableJSONNesting
        || structuralTokens > maximumPortableJSONStructuralTokens
      {
        return false
      }
      index += 1
    }
    return scopes.isEmpty
  }
}

private func jsonInt(_ row: [String: Any], _ key: String) throws -> Int {
  guard let value = Int(try jsonIntegerLiteral(row, key)) else {
    throw LedgerApplication.Error.invalidCommand
  }
  return value
}

private func jsonInt64(_ row: [String: Any], _ key: String) throws -> Int64 {
  guard let value = Int64(try jsonIntegerLiteral(row, key)) else {
    throw LedgerApplication.Error.invalidCommand
  }
  return value
}

private func optionalJSONInt(_ row: [String: Any], _ key: String) throws -> Int? {
  guard let value = row[key] else { throw LedgerApplication.Error.invalidCommand }
  if value is NSNull { return nil }
  return try jsonInt(row, key)
}

private func hasUnsupportedPortableProvenance(_ snapshot: LedgerStore.LedgerReadSnapshot) -> Bool {
  let origins =
    snapshot.accounts.map(\.origin) + snapshot.categories.map(\.origin)
    + snapshot.revisionHistory.map(\.draft.origin) + snapshot.recurrenceRules.map(\.origin)
    + snapshot.budgets.map(\.origin) + snapshot.installmentPlans.map(\.origin)
    + snapshot.tags.map(\.origin) + snapshot.transactionTemplates.map(\.origin)
    + snapshot.memos.map(\.origin) + snapshot.goals.map(\.origin)
  return origins.contains(where: \.carriesImportProvenance)
    || snapshot.revisionHistory.contains { revision in
      revision.draft.sourceLiterals.contains {
        $0.provenanceID != nil || $0.field.hasPrefix("import.")
      }
    }
}

private func jsonIntegerLiteral(_ row: [String: Any], _ key: String) throws -> String {
  guard let number = row[key] as? NSNumber,
    CFGetTypeID(number) != CFBooleanGetTypeID()
  else { throw LedgerApplication.Error.invalidCommand }
  return number.stringValue
}


// MARK: - Restore merge and reset (MACV2-15)

/// What a reset keeps. Both scopes build a new ledger; the current one is never changed.
public enum LedgerResetScope: Equatable, Sendable {
  /// Keeps accounts, account groups, card statement days, categories, tags and templates. Drops
  /// transactions, budgets, goals, recurring rules, installment plans, memos and receipts.
  case contentsOnly
  /// Keeps nothing.
  case complete
}

/// What merging a backup into the open ledger adds. Counts only, never names or amounts.
public struct LedgerMergeSummary: Equatable, Sendable {
  public let addedAccounts: Int
  public let addedCategories: Int
  public let addedTransactions: Int
  public let addedRevisions: Int
  public let addedOther: Int

  public var isEmpty: Bool {
    addedAccounts + addedCategories + addedTransactions + addedRevisions + addedOther == 0
  }
}

public enum LedgerMergeError: Swift.Error, Equatable, Sendable {
  /// The same transaction revision differs between the two ledgers, so they edited the same
  /// history in different ways. Nothing is merged.
  case conflictingHistory(revisions: Int)
  /// One of the ledgers holds imported Money Manager history. That history is proved against
  /// the exact ledger it came from, so it can be restored but never merged. Nothing is merged.
  case importedHistory
}

extension LedgerApplication {
  /// The package a reset ledger starts from. Built from the snapshot, so it also works for
  /// ledgers whose full history can't be exported as a package.
  public static func resetPackage(
    from snapshot: LedgerStore.LedgerReadSnapshot, scope: LedgerResetScope
  ) throws -> (manifest: LedgerExportManifest, payload: Data) {
    let keepsSetup = scope == .contentsOnly
    // The new ledger has no import history, so setup rows that came from an import are kept
    // as rows made on this Mac. Ids don't depend on the origin, so nothing else changes.
    let native = try LedgerOrigin.macNative()
    func kept(_ origin: LedgerOrigin) -> LedgerOrigin {
      origin.carriesImportProvenance ? native : origin
    }
    return try sealedPackage(
      LedgerCanonicalPackage(
        formatVersion: LedgerPortablePackageFormat.version,
        formatFingerprint: LedgerPortablePackageFormat.fingerprint,
        accounts: keepsSetup ? try snapshot.accounts.map { try $0.reorigined(kept($0.origin)) } : [],
        accountGroups: keepsSetup ? snapshot.accountGroups : [],
        categories: keepsSetup
          ? try snapshot.categories.map { try $0.reorigined(kept($0.origin)) } : [],
        revisions: [], links: [],
        recurrenceRules: [], budgets: [], installmentPlans: [],
        tags: keepsSetup ? try snapshot.tags.map { try $0.reorigined(kept($0.origin)) } : [],
        transactionTemplates: keepsSetup
          ? try snapshot.transactionTemplates.map { try $0.reorigined(kept($0.origin)) } : [],
        accountStatements: keepsSetup ? snapshot.accountStatements : []))
  }

  /// Tags of one ledger that stand for another tag in the other, by what shared revisions say.
  private static func tagsJoinedEarlier(
    mine: [String: LedgerTagLinks], theirs: [String: LedgerTagLinks], myTags: Set<String>,
    theirTags: Set<String>
  ) -> [String: String] {
    var joined: [String: String] = [:]
    var found = true
    while found {
      found = false
      for (revisionID, links) in theirs {
        guard let kept = mine[revisionID] else { continue }
        let renamed = Set(links.tagIDs.map { joined[$0] ?? $0 })
        let extra = renamed.subtracting(kept.tagIDs)
        let missing = Set(kept.tagIDs).subtracting(renamed)
        guard extra.count == 1, missing.count == 1, let from = extra.first, let to = missing.first,
          !myTags.contains(from), !theirTags.contains(to)
        else { continue }
        joined[from] = to
        found = true
      }
    }
    return joined
  }

  /// Adds what `incoming` has and `current` lacks. Transaction history is joined revision by
  /// revision. For accounts, categories, tags and the other editable records, the open ledger's
  /// version wins and only records it lacks are added. If both ledgers hold a different version
  /// of the same revision, the merge is refused.
  public static func mergedPackage(
    current: (manifest: LedgerExportManifest, payload: Data),
    incoming: (manifest: LedgerExportManifest, payload: Data)
  ) throws -> (manifest: LedgerExportManifest, payload: Data, summary: LedgerMergeSummary) {
    let base: LedgerCanonicalPackage
    let other: LedgerCanonicalPackage
    do {
      base = try decodePackage(current.payload, manifest: current.manifest)
      other = try decodePackage(incoming.payload, manifest: incoming.manifest)
    } catch {
      throw Error.invalidCommand
    }
    guard base.importGraph == nil, other.importGraph == nil else {
      throw LedgerMergeError.importedHistory
    }
    var revisionsByID = Dictionary(base.revisions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var conflicts = 0
    var addedRevisions: [LedgerTransactionRevision] = []
    for revision in other.revisions {
      if let existing = revisionsByID[revision.id] {
        if existing != revision { conflicts += 1 }
      } else {
        revisionsByID[revision.id] = revision
        addedRevisions.append(revision)
      }
    }
    // Tag ids are random, so the same tag made on two Macs has two ids. The open ledger's tag
    // stands for both, or the merged ledger would hold two active tags with one name (#200).
    let baseTagIDs = Set(base.tags.map(\.id))
    let baseTagsByName = Dictionary(
      base.tags.filter { $0.lifecycle == .active }.map { ($0.nameKey, $0.id) },
      uniquingKeysWith: { first, _ in first })
    var sameTag: [String: String] = [:]
    for tag in other.tags where tag.lifecycle == .active && !baseTagIDs.contains(tag.id) {
      sameTag[tag.id] = baseTagsByName[tag.nameKey]
    }
    // An entry both ledgers hold keeps the tags it was written with. Where only a tag's id
    // differs, an earlier merge joined the two, and that holds after either is renamed.
    sameTag.merge(
      tagsJoinedEarlier(
        mine: base.revisionTags, theirs: other.revisionTags, myTags: baseTagIDs,
        theirTags: Set(other.tags.map(\.id)))
    ) { _, earlier in earlier }
    var revisionTags = base.revisionTags
    for (revisionID, theirs) in other.revisionTags {
      let links = try theirs.renaming(sameTag)
      if let existing = revisionTags[revisionID] {
        if existing != links { conflicts += 1 }
      } else {
        revisionTags[revisionID] = links
      }
    }
    guard conflicts == 0 else { throw LedgerMergeError.conflictingHistory(revisions: conflicts) }

    func adding<T>(_ mine: [T], _ theirs: [T], id: (T) -> String) -> (all: [T], added: Int) {
      let known = Set(mine.map(id))
      let extra = theirs.filter { !known.contains(id($0)) }
      return (mine + extra, extra.count)
    }
    let accounts = adding(base.accounts, other.accounts, id: \.id)
    let groups = adding(base.accountGroups, other.accountGroups, id: \.id)
    let categories = adding(base.categories, other.categories, id: \.id)
    let links = adding(base.links, other.links, id: \.id)
    let rules = adding(base.recurrenceRules, other.recurrenceRules, id: \.id)
    let budgets = adding(base.budgets, other.budgets, id: \.id)
    let plans = adding(base.installmentPlans, other.installmentPlans, id: \.id)
    let statements = adding(base.accountStatements, other.accountStatements, id: \.id)
    let goals = adding(base.goals, other.goals, id: \.id)
    let receipts = adding(base.receipts, other.receipts, id: \.attachment.id)
    let tags = adding(base.tags, other.tags.filter { sameTag[$0.id] == nil }, id: \.id)
    let templates = adding(
      base.transactionTemplates,
      try other.transactionTemplates.map { try $0.retagged($0.tags.renaming(sameTag)) }, id: \.id)
    let memos = adding(base.memos, other.memos, id: \.id)
    let preserved = adding(base.preservedSource, other.preservedSource, id: { "\($0.table)|\($0.recordKey)|\($0.columnName)" })

    let knownTransactions = Set(base.revisions.map(\.transactionID))
    let addedTransactions = Set(addedRevisions.map(\.transactionID)).subtracting(knownTransactions)
    let summary = LedgerMergeSummary(
      addedAccounts: accounts.added, addedCategories: categories.added,
      addedTransactions: addedTransactions.count,
      addedRevisions: addedRevisions.count,
      addedOther: groups.added + links.added + rules.added + budgets.added + plans.added
        + tags.added + templates.added + memos.added + preserved.added + statements.added
        + goals.added + receipts.added)
    let merged = LedgerCanonicalPackage(
      formatVersion: LedgerPortablePackageFormat.version,
      formatFingerprint: LedgerPortablePackageFormat.fingerprint, accounts: accounts.all,
      accountGroups: groups.all, categories: categories.all,
      revisions: (base.revisions + addedRevisions).sorted {
        ($0.transactionID, $0.revision) < ($1.transactionID, $1.revision)
      }, links: links.all,
      recurrenceRules: rules.all, budgets: budgets.all, installmentPlans: plans.all,
      preservedSource: preserved.all, tags: tags.all, transactionTemplates: templates.all,
      memos: memos.all, revisionTags: revisionTags, accountStatements: statements.all,
      goals: goals.all, receipts: receipts.all)
    let sealed = try sealedPackage(merged)
    return (sealed.manifest, sealed.payload, summary)
  }

  private static func sealedPackage(_ package: LedgerCanonicalPackage) throws
    -> (manifest: LedgerExportManifest, payload: Data)
  {
    let payload = try encode(package)
    guard payload.count <= maximumPortablePackageBytes else { throw Error.invalidCommand }
    let digest = CanonicalReceiptDigest.hex(SHA256.hash(data: payload))
    return (
      LedgerExportManifest(
        formatVersion: LedgerPortablePackageFormat.version,
        formatFingerprint: LedgerPortablePackageFormat.fingerprint, payloadSHA256: digest,
        createdAtMilliseconds: UTCInstant.currentEpochMilliseconds()),
      payload
    )
  }
}

extension LedgerAccount {
  fileprivate func reorigined(_ origin: LedgerOrigin) throws -> LedgerAccount {
    origin == self.origin
      ? self
      : try LedgerAccount(
        id: id, name: name, currencyUnit: currencyUnit, origin: origin, lifecycle: lifecycle,
        groupID: groupID, displayOrder: displayOrder, hidden: hidden,
        includeInTotals: includeInTotals, variant: variant)
  }
}

extension LedgerCategory {
  fileprivate func reorigined(_ origin: LedgerOrigin) throws -> LedgerCategory {
    origin == self.origin
      ? self
      : try LedgerCategory(
        id: id, name: name, kind: kind, origin: origin, lifecycle: lifecycle,
        parentID: parentID, displayOrder: displayOrder, hidden: hidden)
  }
}

extension LedgerTag {
  fileprivate func reorigined(_ origin: LedgerOrigin) throws -> LedgerTag {
    origin == self.origin
      ? self : try LedgerTag(id: id, name: name, origin: origin, lifecycle: lifecycle)
  }
}

extension LedgerTransactionTemplate {
  fileprivate func reorigined(_ origin: LedgerOrigin) throws -> LedgerTransactionTemplate {
    origin == self.origin
      ? self
      : try LedgerTransactionTemplate(
        id: id, name: name, kind: kind, categoryID: categoryID, amount: amount, note: note,
        accountID: accountID, counterAccountID: counterAccountID, tags: tags, origin: origin,
        lifecycle: lifecycle)
  }
}

extension LedgerTagLinks {
  /// These links with each id in `ids` replaced by the id it maps to.
  fileprivate func renaming(_ ids: [String: String]) throws -> LedgerTagLinks {
    try LedgerTagLinks(Array(Set(tagIDs.map { ids[$0] ?? $0 })))
  }
}

extension LedgerTransactionTemplate {
  fileprivate func retagged(_ tags: LedgerTagLinks) throws -> LedgerTransactionTemplate {
    tags == self.tags
      ? self
      : try LedgerTransactionTemplate(
        id: id, name: name, kind: kind, categoryID: categoryID, amount: amount, note: note,
        accountID: accountID, counterAccountID: counterAccountID, tags: tags, origin: origin,
        lifecycle: lifecycle)
  }
}
