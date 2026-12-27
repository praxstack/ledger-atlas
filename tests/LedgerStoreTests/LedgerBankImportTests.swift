import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

/// #174: a bank file's rows against an open ledger.
private struct Bank {
  let directory: URL
  let store: LedgerStore
  let application: LedgerApplication
  let current: LedgerAccount
  let savings: LedgerAccount
  let food: LedgerCategory
  let groceries: LedgerCategory
  let zone = try! SourceTimeZone(ianaIdentifier: "Asia/Kolkata")

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("ledger.sqlite")
    _ = try LedgerStoreLifecycle.create(at: url)
    store = try LedgerStoreLifecycle.open(at: url).store
    application = LedgerApplication(store: store)
    let origin = try LedgerOrigin.macNative()
    func key(_ digit: String) -> String { String(repeating: digit, count: 64) }
    current = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("1")), name: "Current",
      currencyUnit: "INR", origin: origin)
    savings = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("2")), name: "Savings",
      currencyUnit: "INR", origin: origin)
    food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("3")), name: "Food",
      kind: .expense, origin: origin)
    groceries = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("4")), name: "Groceries",
      kind: .expense, origin: origin, parentID: food.id)
    for account in [current, savings] { try application.createAccount(account) }
    for category in [food, groceries] { try application.createCategory(category) }
  }

  func row(
    _ day: Int, _ amount: String, _ payee: String, reference: String? = nil,
    category: String? = nil, transfer: String? = nil
  ) throws -> LedgerBankFile.Row {
    LedgerBankFile.Row(
      position: day, day: try SourceLocalDate(year: 2026, month: 3, day: day),
      amount: try ExactDecimal(amount), payee: payee, reference: reference, category: category,
      transferAccount: transfer)
  }

  func plan(_ rows: [LedgerBankFile.Row]) throws -> LedgerBankImportPlan {
    let snapshot = try application.snapshot()
    return try LedgerBankImportPlan(
      rows: rows, account: current, accounts: snapshot.accounts, categories: snapshot.categories,
      transactions: snapshot.transactions)
  }

  @discardableResult
  func apply(_ plan: LedgerBankImportPlan, _ chosen: Set<Int>? = nil) throws -> Int {
    let entries = try plan.entries(
      chosen ?? Set(plan.items.filter(\.isImportedByDefault).map(\.id)), unit: "INR",
      timeZone: zone)
    try application.applyXLSXImport(
      LedgerXLSXImportPlan(entries: entries), createdAt: UTCInstant(epochMilliseconds: 1_800_000_000_000))
    return entries.count
  }

  func add(_ day: Int, _ amount: String, note: String, category: LedgerCategory? = nil) throws
    -> LedgerTransactionRevision
  {
    try application.createTransaction(
      idempotencyKey: String(format: "%064x", day * 1_000 + note.count),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: current.id, direction: .decrease,
            amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount)))
        ], categoryID: category?.id, kind: .expense,
        occurredAt: SourceTemporal(
          startOf: SourceLocalDate(year: 2026, month: 3, day: day), in: zone), note: note,
        origin: LedgerOrigin.macNative()),
      createdAt: UTCInstant(epochMilliseconds: 1_790_000_000_000))
  }

  func close() {
    try? FileManager.default.removeItem(at: directory)
  }
}

@Test func overlappingBankFilesNeverDoubleAnEntry() throws {
  let bank = try Bank()
  defer { bank.close() }
  let march = try [
    bank.row(1, "-40", "Metro"), bank.row(1, "-40", "Metro"), bank.row(2, "-12.50", "Cafe"),
    bank.row(3, "5000", "Salary", reference: "F1"),
  ]
  let first = try bank.plan(march)
  #expect(first.items.map(\.state) == [.new, .new, .new, .new])
  #expect(try bank.apply(first) == 4)
  let snapshot = try bank.application.snapshot()
  #expect(snapshot.transactions.count == 4)
  #expect(snapshot.transactions.allSatisfy { $0.currentRevision.draft.origin.label == "bank-file" })
  #expect(snapshot.transactions.count { $0.currentRevision.draft.kind == .income } == 1)

  // The next download overlaps, writes 12.50 as 12.5, and one entry was deleted here.
  let cafe = try #require(
    snapshot.transactions.first { $0.currentRevision.draft.note == "Cafe" })
  _ = try bank.application.tombstoneTransaction(
    transactionID: cafe.id, expectedCurrentRevisionID: cafe.currentRevision.id,
    createdAt: UTCInstant(epochMilliseconds: 1_800_000_000_001))
  let again = try bank.plan([
    bank.row(1, "-40", "METRO"), bank.row(1, "-40", "Metro"), bank.row(2, "-12.5", "Cafe"),
    bank.row(3, "5000", "Salary", reference: "F1"), bank.row(4, "-7", "Tea"),
  ])
  #expect(again.count { $0 == .alreadyImported } == 4)
  #expect(again.items.last?.state == .new)
  // Asking for every row still adds only the new one.
  #expect(try bank.apply(again, Set(again.items.map(\.id))) == 1)
  #expect(try bank.application.snapshot().transactions.count == 5)
}

@Test func anEntryTypedByHandIsNotAddedAgainUnlessAsked() throws {
  let bank = try Bank()
  defer { bank.close() }
  let typed = try bank.add(10, "250.00", note: "Lunch")
  let plan = try bank.plan([
    bank.row(12, "-250", "UPI SYNTHETIC LUNCH"), bank.row(13, "-250", "Another lunch"),
    bank.row(10, "250", "Money in, not out"), bank.row(20, "-250", "Too late"),
  ])
  #expect(plan.items.map(\.state) == [.looksLike(transactionID: typed.transactionID), .new, .new, .new])
  #expect(try bank.apply(plan) == 3)
  #expect(try bank.apply(try bank.plan([bank.row(12, "-250", "UPI SYNTHETIC LUNCH")]), [0]) == 1)
}

@Test func rowsTakeTheCategoryTheFileNamesOrTheOneUsedLast() throws {
  let bank = try Bank()
  defer { bank.close() }
  _ = try bank.add(1, "80", note: "Corner  Shop", category: bank.food)
  _ = try bank.add(2, "90", note: "corner shop", category: bank.groceries)
  let plan = try bank.plan([
    bank.row(5, "-1", "x", category: "food"), bank.row(5, "-2", "x", category: "Food:Groceries"),
    bank.row(5, "-3", "x", category: "Food > Groceries"), bank.row(5, "-4", "CORNER SHOP"),
    bank.row(5, "5", "corner shop"), bank.row(5, "-6", "x", category: "Unknown"),
    bank.row(5, "-7", "To savings", transfer: "savings"),
    bank.row(5, "-8", "Elsewhere", transfer: "Old account"),
  ])
  #expect(
    plan.items.map(\.categoryID) == [
      bank.food.id, bank.groceries.id, bank.groceries.id, bank.groceries.id, nil, nil, nil, nil,
    ])
  #expect(plan.items.map(\.transferAccountID).compactMap { $0 } == [bank.savings.id])
  #expect(try bank.apply(plan) == 8)
  let transfer = try #require(
    try bank.application.snapshot().transactions.first {
      $0.currentRevision.draft.kind == .transfer
    })
  #expect(transfer.currentRevision.draft.movement.map(\.accountID) == [bank.current.id, bank.savings.id])
}
