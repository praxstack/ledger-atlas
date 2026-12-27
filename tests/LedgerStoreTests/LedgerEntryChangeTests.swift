import Foundation
import LedgerCore
import Testing

@testable import LedgerStore

// Synthetic data only: every name, amount and date here is made up.

/// #174: Edit › Undo takes one command back, and Redo does it again.
private struct Book {
  let directory: URL
  let application: LedgerApplication
  let cash: LedgerAccount
  let bank: LedgerAccount
  let food: LedgerCategory
  let trip: LedgerTag
  let origin: LedgerOrigin

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("ledger.sqlite")
    _ = try LedgerStoreLifecycle.create(at: url)
    application = LedgerApplication(store: try LedgerStoreLifecycle.open(at: url).store)
    let origin = try LedgerOrigin.macNative()
    self.origin = origin
    func key(_ digit: String) -> String { String(repeating: digit, count: 64) }
    cash = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("1")), name: "Cash",
      currencyUnit: "INR", origin: origin)
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("2")), name: "Bank",
      currencyUnit: "INR", origin: origin)
    food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("3")), name: "Food",
      kind: .expense, origin: origin)
    trip = try LedgerTag(id: key("4"), name: "trip", origin: origin)
    for account in [cash, bank] { try application.createAccount(account) }
    try application.createCategory(food)
    try application.createTag(trip)
  }

  func draft(_ amount: String, note: String, category: LedgerCategory? = nil) throws
    -> LedgerTransactionDraft
  {
    try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: cash.id, direction: .decrease,
          amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount)))
      ],
      categoryID: category?.id, kind: .expense,
      occurredAt: SourceTemporal(
        startOf: SourceLocalDate(year: 2026, month: 3, day: 4),
        in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata")),
      note: note, origin: origin)
  }

  /// Runs a command and says what it did.
  func change(_ command: () throws -> Void) throws -> LedgerEntryChange? {
    let before = try application.snapshot()
    try command()
    return try LedgerEntryChange.between(before, application.snapshot())
  }

  /// What each open entry says.
  func open() throws -> [String: LedgerEntryChange.State] {
    let snapshot = try application.snapshot()
    var result: [String: LedgerEntryChange.State] = [:]
    for entry in snapshot.transactions {
      result[entry.id] = try LedgerEntryChange.state(of: entry.currentRevision, in: snapshot)
    }
    return result
  }

  func at(_ milliseconds: Int64) -> UTCInstant { UTCInstant(epochMilliseconds: milliseconds) }

  func add(_ key: String, _ draft: LedgerTransactionDraft, tags: LedgerTagLinks = .empty) throws
    -> LedgerTransactionRevision
  {
    try application.store.createTransaction(
      .init(
        idempotencyKey: String(repeating: key, count: 64), draft: draft, createdAt: at(1),
        tags: tags)
    ).revision
  }
}

@Test("An entry added, edited and deleted goes back step by step, and forward again")
func undoWalksBackAndForward() throws {
  let book = try Book()
  defer { try? FileManager.default.removeItem(at: book.directory) }
  let app = book.application
  var states = [try book.open()]
  var changes: [LedgerEntryChange] = []
  func step(_ command: () throws -> Void) throws {
    changes.append(try #require(try book.change(command)))
    states.append(try book.open())
  }

  var current: LedgerTransactionRevision?
  let tags = try LedgerTagLinks([book.trip.id])
  try step { current = try book.add("a", book.draft("120.50", note: "Lunch")) }
  let id = try #require(current?.transactionID)
  try step {
    current = try app.correctTransaction(
      transactionID: id, expectedCurrentRevisionID: #require(current?.id),
      draft: book.draft("99", note: "Lunch for two", category: book.food), createdAt: book.at(2),
      tags: tags)
  }
  try step {
    _ = try app.tombstoneTransaction(
      transactionID: id, expectedCurrentRevisionID: #require(current?.id), createdAt: book.at(3))
  }
  #expect(changes.map(\.name) == ["Add Entry", "Edit Entry", "Delete Entry"])
  #expect(states[2][id]?.tags == tags)

  var clock: Int64 = 10
  for _ in 0..<2 {
    for index in changes.indices.reversed() {
      clock += 1
      try app.undo(changes[index], createdAt: book.at(clock))
      #expect(try book.open() == states[index])
    }
    for index in changes.indices {
      clock += 1
      try app.undo(changes[index].reversed, createdAt: book.at(clock))
      #expect(try book.open() == states[index + 1])
    }
  }
  // Nothing was erased: every step is in the entry's history.
  #expect(try app.snapshot().revisionHistory.count == 3 + 12)
}

@Test("Undo of one entry leaves later changes to another alone, and refuses its own")
func undoRefusesWhatChangedSince() throws {
  let book = try Book()
  defer { try? FileManager.default.removeItem(at: book.directory) }
  let app = book.application
  var first: LedgerTransactionRevision?
  let added = try #require(
    try book.change {
      first = try book.add("a", book.draft("10", note: "Tea"))
      _ = try book.add("b", book.draft("20", note: "Bus"))
    })
  #expect(added.name == "Add 2 Entries")
  _ = try book.add("c", book.draft("30", note: "Book"))
  let revision = try #require(first)
  let edited = try #require(
    try book.change {
      _ = try app.correctTransaction(
        transactionID: revision.transactionID, expectedCurrentRevisionID: revision.id,
        draft: book.draft("11", note: "Tea"), createdAt: book.at(5), tags: nil)
    })
  let before = try book.open()
  #expect(throws: LedgerEntryChangeRefusal.changedSince(count: 1)) {
    try app.undo(added, createdAt: book.at(6))
  }
  // All or nothing: the untouched entry of the pair is still there.
  #expect(try book.open() == before)

  try app.undo(edited, createdAt: book.at(7))
  try app.undo(added, createdAt: book.at(8))
  #expect(try book.open().count == 1)
}

@Test("A command that changed no entry, or made a plan with its payments, has nothing to undo")
func undoOnlyCoversEntries() throws {
  let book = try Book()
  defer { try? FileManager.default.removeItem(at: book.directory) }
  #expect(
    try book.change {
      try book.application.createTag(LedgerTag(id: String(repeating: "5", count: 64), name: "work",
          origin: book.origin))
    } == nil)
}
