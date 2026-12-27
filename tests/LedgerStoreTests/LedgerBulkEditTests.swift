import CSQLite
import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: every name, amount and date here is made up.

/// #168: a bulk change is one all-or-nothing write, and reverting it is one step.

private func makeBulkStore() throws -> LedgerStore {
  var database: OpaquePointer?
  guard sqlite3_open(":memory:", &database) == SQLITE_OK, let database else {
    throw LedgerStore.Error.incompatibleCanonicalStore
  }
  for statement in CanonicalLedgerSchema.creationStatements {
    guard sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK else {
      throw LedgerStore.Error.incompatibleCanonicalStore
    }
  }
  guard
    sqlite3_exec(
      database, "PRAGMA application_id=\(CanonicalLedgerSchema.applicationID)", nil, nil, nil)
      == SQLITE_OK,
    sqlite3_exec(
      database,
      "INSERT INTO ledger_meta(key, value) VALUES('schema_version', '\(CanonicalLedgerSchema.version)'), ('ledger_identity', 'ledger-atlas-canonical'), ('schema_fingerprint', '\(CanonicalLedgerSchema.fingerprint)')",
      nil, nil, nil) == SQLITE_OK
  else { throw LedgerStore.Error.incompatibleCanonicalStore }
  return try LedgerStore(takingOwnershipOfValidatedCanonicalDatabase: database)
}

private func hex(_ n: Int) -> String { String(format: "%064x", n) }

private func inr(_ literal: String) throws -> CurrencyAmount {
  try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal))
}

private struct BulkFixture {
  let store: LedgerStore
  let app: LedgerApplication
  let origin: LedgerOrigin
  let cash: LedgerAccount
  let bank: LedgerAccount
  let food: LedgerCategory
  let home: LedgerCategory
  let salary: LedgerCategory
  let shared: LedgerTag
  let when: SourceTemporal
  /// Plain expenses, in Food.
  var expenses: [String] = []

  init(expenses count: Int = 0) throws {
    store = try makeBulkStore()
    app = LedgerApplication(store: store)
    origin = try LedgerOrigin(id: String(repeating: "9", count: 64), label: "local")
    cash = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: hex(1)), name: "Cash",
      currencyUnit: "INR", origin: origin)
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: hex(2)), name: "Bank",
      currencyUnit: "INR", origin: origin)
    try app.createAccount(cash)
    try app.createAccount(bank)
    food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: hex(3)), name: "Food",
      kind: .expense, origin: origin)
    home = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: hex(4)), name: "Home",
      kind: .expense, origin: origin)
    salary = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: hex(5)), name: "Salary",
      kind: .income, origin: origin)
    for category in [food, home, salary] { try app.createCategory(category) }
    shared = try LedgerTag(
      id: StableLedgerID.tag(origin: origin, localKey: hex(6)), name: "shared", origin: origin)
    try app.createTag(shared)
    when = try SourceTemporal(
      resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 10, day: 1)),
      in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .day)
    for index in 0..<count {
      let draft = try LedgerTransactionDraft(
        effects: [.init(accountID: cash.id, direction: .decrease, amount: inr("\(index + 1)"))],
        categoryID: food.id, kind: .expense, occurredAt: when, note: "Synthetic \(index)",
        origin: origin)
      let revision = try app.createTransaction(
        idempotencyKey: hex(1_000 + index), draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 1))
      expenses.append(revision.transactionID)
    }
  }

  func current(_ id: String) throws -> LedgerTransactionRevision {
    try #require(try app.snapshot().transactions.first { $0.id == id }).currentRevision
  }

  func plan(_ change: LedgerBulkChange, _ ids: [String]) throws -> LedgerBulkEditPlan {
    try LedgerBulkEditPlan.make(change, transactionIDs: ids, in: app.snapshot())
  }
}

@Test func twoHundredRecategorisationsCommitTogether() throws {
  let fixture = try BulkFixture(expenses: 200)
  let plan = try fixture.plan(.category(fixture.home.id), fixture.expenses)
  #expect(plan.changeCount == 200)
  #expect(plan.selectedCount == 200 && plan.linkedCount == 0 && plan.unchangedCount == 0)
  let receipt = try fixture.app.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 2))
  #expect(receipt.entries.count == 200)
  let snapshot = try fixture.app.snapshot()
  let moved = snapshot.transactions.filter {
    $0.currentRevision.draft.categoryID == fixture.home.id && $0.currentRevision.revision == 2
  }
  #expect(moved.count == 200)
  // Only the category changed: amounts, notes and dates are as before.
  for entry in receipt.entries {
    let now = try #require(snapshot.transactions.first { $0.id == entry.transactionID })
    #expect(now.currentRevision.draft.effects == entry.before.draft.effects)
    #expect(now.currentRevision.draft.note == entry.before.draft.note)
    #expect(now.currentRevision.draft.occurredAt == entry.before.draft.occurredAt)
  }
}

@Test func aFailureAtRowOneHundredLeavesTheLedgerUnchanged() throws {
  let fixture = try BulkFixture(expenses: 200)
  let before = try fixture.app.checksum()
  let plan = try fixture.plan(.category(fixture.home.id), fixture.expenses)
  // Row 100 points at a category the ledger doesn't have, so its write fails after 99 rows
  // were written in the same database transaction.
  var targets = plan.targets
  let row = targets[99]
  targets[99] = LedgerBulkEditPlan.Target(
    current: row.current, currentTags: row.currentTags,
    draft: try LedgerBulkEditPlan.correctedDraft(row.current.draft, categoryID: hex(999)),
    tags: row.tags)
  let broken = LedgerBulkEditPlan(
    change: plan.change, selectedCount: plan.selectedCount, linkedCount: 0, unchangedCount: 0,
    targets: targets)
  #expect(throws: (any Error).self) {
    try fixture.app.applyBulkEdit(broken, createdAt: UTCInstant(epochMilliseconds: 2))
  }
  #expect(try fixture.app.checksum() == before)
  let snapshot = try fixture.app.snapshot()
  #expect(snapshot.transactions.allSatisfy { $0.currentRevision.revision == 1 })
  #expect(snapshot.revisionHistory.count == 200)
}

@Test func revertRestoresTheExactPriorCategoryAndTagsInOneStep() throws {
  let fixture = try BulkFixture(expenses: 5)
  let app = fixture.app
  let tagged = try app.applyBulkEdit(
    fixture.plan(.addTag(fixture.shared.id), Array(fixture.expenses.prefix(2))),
    createdAt: UTCInstant(epochMilliseconds: 2))
  #expect(tagged.entries.count == 2)
  let before = try app.snapshot()
  let receipt = try app.applyBulkEdit(
    fixture.plan(.category(fixture.home.id), fixture.expenses),
    createdAt: UTCInstant(epochMilliseconds: 3))
  #expect(receipt.entries.count == 5)

  try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 4))
  let after = try app.snapshot()
  for id in fixture.expenses {
    let old = try #require(before.transactions.first { $0.id == id }).currentRevision
    let now = try #require(after.transactions.first { $0.id == id }).currentRevision
    #expect(now.draft == old.draft)
    #expect(after.tags(forRevision: now.id) == before.tags(forRevision: old.id))
    // A new revision on top: history keeps the bulk change.
    #expect(now.revision == old.revision + 2)
  }
  // Reverting again finds every entry moved on, and changes nothing.
  let checksum = try app.checksum()
  #expect(throws: LedgerBulkEditRefusal.changedSince(count: 5)) {
    try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 5))
  }
  #expect(try app.checksum() == checksum)
}

@Test func revertIsRefusedWhenAnEntryWasEditedSince() throws {
  let fixture = try BulkFixture(expenses: 3)
  let app = fixture.app
  let receipt = try app.applyBulkEdit(
    fixture.plan(.category(fixture.home.id), fixture.expenses),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let edited = try fixture.current(fixture.expenses[1])
  _ = try app.correctTransaction(
    transactionID: edited.transactionID, expectedCurrentRevisionID: edited.id,
    draft: try LedgerTransactionDraft(
      effects: edited.draft.effects, categoryID: fixture.food.id, kind: .expense,
      occurredAt: edited.draft.occurredAt, note: "Edited later", origin: fixture.origin),
    createdAt: UTCInstant(epochMilliseconds: 3))
  let checksum = try app.checksum()
  #expect(throws: LedgerBulkEditRefusal.changedSince(count: 1)) {
    try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 4))
  }
  #expect(try app.checksum() == checksum)
}

@Test func aTransferAndItsFeeMoveTogetherAndRevertTogether() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let (transfer, fee) = try app.createTransfer(
    idempotencyKey: hex(50), sourceAccountID: fixture.bank.id,
    destinationAccountID: fixture.cash.id, sourceAmount: inr("500"),
    destinationAmount: inr("500"), conversion: nil, fee: inr("5"),
    feeAccountID: fixture.bank.id, feeCategoryID: fixture.food.id, occurredAt: fixture.when,
    origin: fixture.origin, createdAt: UTCInstant(epochMilliseconds: 1))
  let feeID = try #require(fee).transactionID

  // A transfer has no category: recategorising its fee (spending, so an expense category)
  // changes the fee alone, and selecting the transfer itself is refused.
  let charges = try LedgerCategory(
    id: StableLedgerID.category(origin: fixture.origin, localKey: hex(51)), name: "Bank charges",
    kind: .expense, origin: fixture.origin)
  try app.createCategory(charges)
  #expect(throws: LedgerBulkEditRefusal.categoryDoesNotFit(count: 1)) {
    try fixture.plan(.category(fixture.salary.id), [feeID])
  }
  let feeOnly = try fixture.plan(.category(charges.id), [feeID])
  #expect(feeOnly.selectedCount == 1 && feeOnly.linkedCount == 0 && feeOnly.changeCount == 1)
  #expect(feeOnly.targets.map(\.current.transactionID) == [feeID])
  #expect(throws: LedgerBulkEditRefusal.transfersHaveNoCategory(count: 1)) {
    try fixture.plan(.category(charges.id), [transfer.transactionID])
  }
  // A tag on the fee tags the transfer too.
  let plan = try fixture.plan(.addTag(fixture.shared.id), [feeID])
  #expect(plan.selectedCount == 1 && plan.linkedCount == 1 && plan.changeCount == 2)
  let receipt = try app.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 2))
  let tagged = try app.snapshot()
  for id in [transfer.transactionID, feeID] {
    let now = try #require(tagged.transactions.first { $0.id == id }).currentRevision
    #expect(tagged.tags(forRevision: now.id).tagIDs == [fixture.shared.id])
  }
  // Revert untags both legs.
  try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 3))
  let reverted = try app.snapshot()
  for id in [transfer.transactionID, feeID] {
    let now = try #require(reverted.transactions.first { $0.id == id }).currentRevision
    #expect(reverted.tags(forRevision: now.id).isEmpty)
    #expect(now.revision == 3)
  }
}

@Test func aSplitLineKeepsItsCategoryAndATagReachesEveryLine() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let lines = try app.createSplit(
    idempotencyKey: hex(60), accountID: fixture.cash.id, parentAmount: inr("100"),
    components: [(inr("60"), fixture.food.id), (inr("40"), fixture.home.id)],
    occurredAt: fixture.when, origin: fixture.origin,
    createdAt: UTCInstant(epochMilliseconds: 1))
  let ids = lines.map(\.transactionID)
  #expect(throws: LedgerBulkEditRefusal.splitLinesKeepTheirCategories(count: 2)) {
    try fixture.plan(.category(fixture.home.id), [ids[0]])
  }
  let plan = try fixture.plan(.addTag(fixture.shared.id), [ids[0]])
  #expect(plan.changeCount == 2 && plan.linkedCount == 1)
}

@Test func anInstallmentPaymentMovesWithItsPlan() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let plan = try LedgerInstallmentPlan(
    id: StableLedgerID.installmentPlan(origin: fixture.origin, localKey: hex(70)),
    origin: fixture.origin, accountID: fixture.bank.id, categoryID: fixture.food.id,
    principal: inr("300"), occurrenceCount: 3)
  let payments = try app.createInstallmentPlan(
    plan, occurredAt: fixture.when, createdAt: UTCInstant(epochMilliseconds: 1))
  let bulk = try fixture.plan(.category(fixture.home.id), [payments[1].transactionID])
  #expect(bulk.selectedCount == 1 && bulk.linkedCount == 2 && bulk.changeCount == 3)
}

@Test func aCategoryForAnotherKindOrNoChangeIsRefused() throws {
  let fixture = try BulkFixture(expenses: 3)
  #expect(throws: LedgerBulkEditRefusal.categoryDoesNotFit(count: 3)) {
    try fixture.plan(.category(fixture.salary.id), fixture.expenses)
  }
  #expect(throws: LedgerBulkEditRefusal.nothingToChange) {
    try fixture.plan(.category(fixture.food.id), fixture.expenses)
  }
  #expect(throws: LedgerBulkEditRefusal.nothingToChange) {
    try fixture.plan(.removeTag(fixture.shared.id), fixture.expenses)
  }
  #expect(throws: LedgerBulkEditRefusal.nothingSelected) {
    try fixture.plan(.category(fixture.home.id), [])
  }
  // Some already in Home: they are counted, not rewritten.
  let partial = try fixture.app.applyBulkEdit(
    fixture.plan(.category(fixture.home.id), [fixture.expenses[0]]),
    createdAt: UTCInstant(epochMilliseconds: 2))
  #expect(partial.entries.count == 1)
  let rest = try fixture.plan(.category(fixture.home.id), fixture.expenses)
  #expect(rest.changeCount == 2 && rest.unchangedCount == 1)
}

@Test func aBatchNamingOneEntryTwiceIsRefusedWithNothingWritten() throws {
  let fixture = try BulkFixture(expenses: 1)
  let current = try fixture.current(fixture.expenses[0])
  let request = LedgerStore.CorrectTransactionRequest(
    transactionID: current.transactionID, expectedCurrentRevisionID: current.id,
    draft: try LedgerBulkEditPlan.correctedDraft(current.draft, categoryID: fixture.home.id),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let checksum = try fixture.app.checksum()
  #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) {
    try fixture.store.correctLinkedTransactions([request, request])
  }
  #expect(try fixture.app.checksum() == checksum)
}

@Test func anEntryWithTheMostTagsIsRefusedAnotherWithAPlainReason() throws {
  let fixture = try BulkFixture(expenses: 2)
  let app = fixture.app
  // Fill the first entry up to the limit, the shared tag included.
  for index in 1..<LedgerTagLinks.maximumCount {
    let tag = try LedgerTag(
      id: StableLedgerID.tag(origin: fixture.origin, localKey: hex(5_000 + index)),
      name: "t\(index)", origin: fixture.origin)
    try app.createTag(tag)
    _ = try app.applyBulkEdit(
      fixture.plan(.addTag(tag.id), [fixture.expenses[0]]),
      createdAt: UTCInstant(epochMilliseconds: Int64(index + 1)))
  }
  _ = try app.applyBulkEdit(
    fixture.plan(.addTag(fixture.shared.id), [fixture.expenses[0]]),
    createdAt: UTCInstant(epochMilliseconds: 100))
  let extra = try LedgerTag(
    id: StableLedgerID.tag(origin: fixture.origin, localKey: hex(6_000)), name: "extra",
    origin: fixture.origin)
  try app.createTag(extra)
  #expect(throws: LedgerBulkEditRefusal.tooManyTags(count: 1)) {
    try fixture.plan(.addTag(extra.id), fixture.expenses)
  }
  // A tag the full entry already has is no problem: it stays as it is.
  let shared = try fixture.plan(.addTag(fixture.shared.id), fixture.expenses)
  #expect(shared.changeCount == 1 && shared.unchangedCount == 1)
}

// MARK: Deleting many entries, and reopening them (#236)

@Test func twoHundredDeletesCommitTogetherAndRevertRestoresEveryDraftAndTag() throws {
  let fixture = try BulkFixture(expenses: 200)
  let app = fixture.app
  _ = try app.applyBulkEdit(
    fixture.plan(.addTag(fixture.shared.id), Array(fixture.expenses.prefix(50))),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let before = try app.snapshot()
  let plan = try fixture.plan(.delete, fixture.expenses)
  #expect(plan.selectedCount == 200 && plan.changeCount == 200)
  #expect(plan.linkedCount == 0 && plan.unchangedCount == 0)
  let receipt = try app.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 3))
  let deleted = try app.snapshot()
  #expect(receipt.entries.count == 200)
  #expect(deleted.transactions.allSatisfy { $0.currentRevision.lifecycle == .tombstoned })

  try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 4))
  let after = try app.snapshot()
  for id in fixture.expenses {
    let old = try #require(before.transactions.first { $0.id == id }).currentRevision
    let now = try #require(after.transactions.first { $0.id == id }).currentRevision
    #expect(now.lifecycle == .active)
    #expect(now.draft == old.draft)
    #expect(after.tags(forRevision: now.id) == before.tags(forRevision: old.id))
    // Deleting and restoring both stay in the history.
    #expect(now.revision == old.revision + 2)
  }
}

@Test func aDeleteFailingAtRowOneHundredLeavesTheLedgerUnchanged() throws {
  let fixture = try BulkFixture(expenses: 200)
  let plan = try fixture.plan(.delete, fixture.expenses)
  // The entry on row 100 is edited after the plan was made.
  let edited = plan.targets[99].current
  _ = try fixture.app.correctTransaction(
    transactionID: edited.transactionID, expectedCurrentRevisionID: edited.id,
    draft: LedgerBulkEditPlan.correctedDraft(edited.draft, categoryID: fixture.home.id),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let checksum = try fixture.app.checksum()
  #expect(throws: LedgerStore.Error.revisionConflict) {
    try fixture.app.applyBulkEdit(plan, createdAt: UTCInstant(epochMilliseconds: 3))
  }
  #expect(try fixture.app.checksum() == checksum)
  #expect(
    try fixture.app.snapshot().transactions.allSatisfy { $0.currentRevision.lifecycle == .active })
}

@Test func aTransferIsDeletedAndRestoredWithItsFeeAndAFeeGoesAlone() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let (transfer, fee) = try app.createTransfer(
    idempotencyKey: hex(50), sourceAccountID: fixture.bank.id,
    destinationAccountID: fixture.cash.id, sourceAmount: inr("500"),
    destinationAmount: inr("500"), conversion: nil, fee: inr("5"),
    feeAccountID: fixture.bank.id, feeCategoryID: fixture.food.id, occurredAt: fixture.when,
    origin: fixture.origin, createdAt: UTCInstant(epochMilliseconds: 1))
  let feeID = try #require(fee).transactionID
  let both = try fixture.plan(.delete, [transfer.transactionID])
  #expect(both.selectedCount == 1 && both.linkedCount == 1 && both.changeCount == 2)
  let receipt = try app.applyBulkEdit(both, createdAt: UTCInstant(epochMilliseconds: 2))
  for id in [transfer.transactionID, feeID] {
    #expect(try fixture.current(id).lifecycle == .tombstoned)
  }
  try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 3))
  #expect(try fixture.current(transfer.transactionID).draft == transfer.draft)
  #expect(try fixture.current(feeID).draft == fee?.draft)

  // The fee alone; the transfer it belongs to stays.
  let feeOnly = try fixture.plan(.delete, [feeID])
  #expect(feeOnly.linkedCount == 0 && feeOnly.changeCount == 1)
  _ = try app.applyBulkEdit(feeOnly, createdAt: UTCInstant(epochMilliseconds: 4))
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, [transfer.transactionID]), createdAt: UTCInstant(epochMilliseconds: 5))
  // Restoring the transfer leaves out the fee that was deleted on its own before it.
  let reopened = try app.reopenTransactions(
    [transfer.transactionID], createdAt: UTCInstant(epochMilliseconds: 6))
  #expect(reopened.map(\.transactionID) == [transfer.transactionID])
  #expect(try fixture.current(feeID).lifecycle == .tombstoned)
}

@Test func aSplitIsDeletedAndRestoredWholeAndAnInstallmentPaymentGoesAlone() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let lines = try app.createSplit(
    idempotencyKey: hex(60), accountID: fixture.cash.id, parentAmount: inr("100"),
    components: [
      (inr("60"), fixture.food.id), (inr("30"), fixture.home.id), (inr("10"), fixture.food.id),
    ],
    occurredAt: fixture.when, origin: fixture.origin,
    createdAt: UTCInstant(epochMilliseconds: 1)
  ).map(\.transactionID)
  for line in lines {
    let plan = try fixture.plan(.delete, [line])
    #expect(plan.changeCount == 3 && plan.linkedCount == 2)
  }
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, [lines[1]]), createdAt: UTCInstant(epochMilliseconds: 2))
  #expect(try LedgerApplication.splitPurchases(from: app.snapshot()).isEmpty)
  let reopened = try app.reopenTransactions(
    [lines[2]], createdAt: UTCInstant(epochMilliseconds: 3))
  #expect(Set(reopened.map(\.transactionID)) == Set(lines))
  #expect(reopened.first?.transactionID == lines[2])
  #expect(try LedgerApplication.splitPurchases(from: app.snapshot()).count == 1)

  let installments = try LedgerInstallmentPlan(
    id: StableLedgerID.installmentPlan(origin: fixture.origin, localKey: hex(70)),
    origin: fixture.origin, accountID: fixture.bank.id, categoryID: fixture.food.id,
    principal: inr("300"), occurrenceCount: 3)
  let payments = try app.createInstallmentPlan(
    installments, occurredAt: fixture.when, createdAt: UTCInstant(epochMilliseconds: 4))
  let one = try fixture.plan(.delete, [payments[1].transactionID])
  #expect(one.changeCount == 1 && one.linkedCount == 0)
}

@Test func restoringAPurchaseLeavesOutALineRemovedBeforeIt() throws {
  let fixture = try BulkFixture()
  let app = fixture.app
  let lines = try app.createSplit(
    idempotencyKey: hex(61), accountID: fixture.cash.id, parentAmount: inr("12"),
    components: [
      (inr("6"), fixture.food.id), (inr("4"), fixture.home.id), (inr("2"), fixture.food.id),
    ],
    occurredAt: fixture.when, origin: fixture.origin,
    createdAt: UTCInstant(epochMilliseconds: 1)
  ).map(\.transactionID)
  let purchase = try #require(try LedgerApplication.splitPurchases(from: app.snapshot()).first)
  let removed = try inr("2")
  _ = try app.editSplit(
    LedgerSplitDraft(
      id: purchase.id, accountID: purchase.accountID, parentAmount: inr("10"),
      lines: purchase.lines.filter { $0.amount != removed }, occurredAt: purchase.occurredAt,
      note: purchase.note, origin: purchase.origin),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let kept = try lines.filter { try fixture.current($0).lifecycle == .active }
  #expect(kept.count == 2)
  try app.closeSplit(purchaseID: purchase.id, createdAt: UTCInstant(epochMilliseconds: 3))

  let reopened = try app.reopenTransactions(
    [kept[0]], createdAt: UTCInstant(epochMilliseconds: 4))
  #expect(Set(reopened.map(\.transactionID)) == Set(kept))
  let restored = try LedgerApplication.splitPurchases(from: app.snapshot())
  #expect(restored.map(\.parentAmount) == [try inr("10")])
}

@Test func deletedEntriesAreSkippedAndRevertIsRefusedOnceOneWasRestored() throws {
  let fixture = try BulkFixture(expenses: 3)
  let app = fixture.app
  let receipt = try app.applyBulkEdit(
    fixture.plan(.delete, Array(fixture.expenses.prefix(2))),
    createdAt: UTCInstant(epochMilliseconds: 2))
  let rest = try fixture.plan(.delete, fixture.expenses)
  #expect(rest.changeCount == 1 && rest.unchangedCount == 2)
  #expect(throws: LedgerBulkEditRefusal.nothingToChange) {
    try fixture.plan(.delete, Array(fixture.expenses.prefix(2)))
  }
  _ = try app.reopenTransactions(
    [fixture.expenses[0]], createdAt: UTCInstant(epochMilliseconds: 3))
  let checksum = try app.checksum()
  #expect(throws: LedgerBulkEditRefusal.changedSince(count: 1)) {
    try app.revertBulkEdit(receipt, createdAt: UTCInstant(epochMilliseconds: 4))
  }
  // An open entry can't be reopened, and one bad entry stops the whole request.
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try app.reopenTransactions(
      [fixture.expenses[1], fixture.expenses[0]], createdAt: UTCInstant(epochMilliseconds: 4))
  }
  #expect(try app.checksum() == checksum)
}

@Test func anEntryIsRestoredOntoAnAccountAndCategoryClosedSince() throws {
  let fixture = try BulkFixture(expenses: 1)
  let app = fixture.app
  let before = try fixture.current(fixture.expenses[0])
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, fixture.expenses), createdAt: UTCInstant(epochMilliseconds: 2))
  try fixture.store.tombstoneAccount(fixture.cash.id)
  try fixture.store.tombstoneCategory(fixture.food.id)
  try app.reopenTransactions(fixture.expenses, createdAt: UTCInstant(epochMilliseconds: 3))
  #expect(try fixture.current(fixture.expenses[0]).draft == before.draft)
}

@Test func aRestoredEntryCanBeEditedDeletedAgainAndCarriedInAPackage() throws {
  let fixture = try BulkFixture(expenses: 2)
  let app = fixture.app
  let id = fixture.expenses[0]
  // A clock set back between the steps doesn't stop any of them.
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, [id]), createdAt: UTCInstant(epochMilliseconds: 50))
  try app.reopenTransactions([id], createdAt: UTCInstant(epochMilliseconds: 20))
  _ = try app.applyBulkEdit(
    fixture.plan(.category(fixture.home.id), [id]), createdAt: UTCInstant(epochMilliseconds: 60))
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, [id]), createdAt: UTCInstant(epochMilliseconds: 70))
  try app.reopenTransactions([id], createdAt: UTCInstant(epochMilliseconds: 80))
  let history = try app.snapshot().revisionHistory.filter { $0.transactionID == id }
    .sorted { $0.revision < $1.revision }
  #expect(
    history.map(\.lifecycle) == [.active, .tombstoned, .active, .active, .tombstoned, .active])

  let package = try app.exportPackage()
  let restored = LedgerApplication(store: try makeBulkStore())
  try restored.importPackage(manifest: package.manifest, payload: package.payload)
  #expect(try restored.checksum() == app.checksum())
}

@Test func theHealthCheckRefusesAClosedEntryEditedOrClosedTwice() throws {
  let fixture = try BulkFixture(expenses: 1)
  let app = fixture.app
  let id = fixture.expenses[0]
  _ = try app.applyBulkEdit(
    fixture.plan(.delete, [id]), createdAt: UTCInstant(epochMilliseconds: 2))
  try app.reopenTransactions([id], createdAt: UTCInstant(epochMilliseconds: 3))
  _ = try app.snapshot()
  // The store never writes a second closing revision on top of a closed one, or on an old one.
  let closed = try #require(
    app.snapshot().revisionHistory.first { $0.lifecycle == .tombstoned })
  #expect(throws: LedgerStore.Error.incompatibleCanonicalStore) {
    try fixture.store.tombstoneTransaction(
      .init(
        transactionID: id, expectedCurrentRevisionID: closed.id,
        createdAt: UTCInstant(epochMilliseconds: 4)))
  }
  // A file that has one (the reopening revision turned into a second closing one) is refused,
  // and only for that: turned back, the same file reads again.
  let reopened = try fixture.current(id)
  let trigger = "ledger_transaction_revision_immutable_update"
  let create = try #require(
    CanonicalLedgerSchema.creationStatements.first { $0.contains("CREATE TRIGGER \(trigger)") })
  func setLifecycle(_ value: String) throws {
    for statement in [
      "DROP TRIGGER \(trigger)",
      "UPDATE ledger_transaction_revision SET lifecycle='\(value)' WHERE revision_id='\(reopened.id)'",
      create,
    ] { try LedgerStore.execute(statement, on: fixture.store.database) }
  }
  try setLifecycle("tombstoned")
  #expect(throws: (any Error).self) { try app.snapshot() }
  try setLifecycle("active")
  #expect(try fixture.current(id) == reopened)
}
