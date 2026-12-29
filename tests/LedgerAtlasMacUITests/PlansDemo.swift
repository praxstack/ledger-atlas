import CryptoKit
import Foundation
import LedgerCore
import LedgerStore

/// What ledger format 14 can hold, added to the demo ledger for photographs: savings goals partly
/// filled, a card with a statement to pay, and a weekly budget with spending in the week of
/// `MountedRoot.fixedToday`. That is 20 November 2026.
enum PlansDemo {
  static let goal = "Rainy day fund"
  static let weeklyBudget = "Eating out"
  static let split = "City Mall"

  /// Goals alone, so nothing pushes them below the fold.
  static func addGoals(to ledger: URL) throws {
    let (app, snapshot, origin) = try open(ledger)
    func goal(_ name: String, _ account: String, _ amount: String, _ target: SourceLocalDate?, _ order: Int)
      throws
    {
      try app.createGoal(
        LedgerGoal(
          id: StableLedgerID.goal(origin: origin, localKey: key("goal-\(name)")), origin: origin,
          name: name, accountID: accountID(account, in: snapshot), amount: inr(amount),
          target: target, displayOrder: order))
    }
    try goal(
      Self.goal, "Emergency Savings", "240000.00", SourceLocalDate(year: 2027, month: 5, day: 31), 0)
    try goal("New bicycle", "Cash", "18000.00", nil, 1)
  }

  /// The card's statement closes on the 10th and is due on the 28th, so on 20 November the one
  /// that closed ten days ago waits to be paid.
  static func addCardAndBudget(to ledger: URL) throws {
    let (app, snapshot, origin) = try open(ledger)
    let card = try accountID("Rewards Card", in: snapshot)
    let food = try categoryID("Food", in: snapshot)
    try app.saveAccountStatement(
      LedgerAccountStatement(
        accountID: card, closingDay: 10, dueDay: 28,
        paymentAccountID: accountID("Everyday Bank", in: snapshot)))
    try app.createBudget(
      LedgerBudget(
        id: StableLedgerID.budget(origin: origin, localKey: key("budget-weekly")), origin: origin,
        name: weeklyBudget, categoryID: food, amount: inr("2500.00"), period: .monthly, cycleDays: 7,
        rollover: false, start: SourceLocalDate(year: 2026, month: 11, day: 2)))

    let spent: [(day: Int, amount: String, note: String)] = [
      (3, "355.00", "Tea House"), (7, "780.00", "Noodle Bar"), (12, "240.00", "Corner Cafe"),
      (16, "410.00", "Corner Cafe"), (18, "365.50", "Lunch Box"),
    ]
    for (index, entry) in spent.enumerated() {
      let draft = try LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(accountID: card, direction: .decrease, amount: inr(entry.amount))
        ], categoryID: food, kind: .expense, occurredAt: when(entry.day), note: entry.note,
        origin: origin)
      _ = try app.createTransaction(
        idempotencyKey: key("plans-\(index)"), draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 1_795_000_000_000 + Int64(index)))
    }
    // The newest entry is a payment split over two categories of different colours (#332).
    let lines = try [("Dinner", "Food", "620.00"), ("Film tickets", "Entertainment", "700.00")]
      .enumerated().map { index, part in
        try LedgerSplitLine(
          id: key("plans-line-\(index)"), amount: inr(part.2),
          categoryID: categoryID(part.1, in: snapshot), description: part.0, displayOrder: index)
      }
    _ = try app.createSplit(
      LedgerSplitDraft(
        id: key("plans-split"), accountID: card, parentAmount: inr("1320.00"), lines: lines,
        occurredAt: when(20), note: split, origin: origin),
      createdAt: UTCInstant(epochMilliseconds: 1_795_000_001_000))
  }

  private static func open(_ ledger: URL) throws -> (
    LedgerApplication, LedgerStore.LedgerReadSnapshot, LedgerOrigin
  ) {
    let store = try LedgerStoreLifecycle.open(at: ledger).store
    return (
      LedgerApplication(store: store), try store.readSnapshot(),
      try LedgerOrigin(id: key("plans-origin"), label: "local")
    )
  }

  private struct Missing: Error { let name: String }

  private static func accountID(_ name: String, in ledger: LedgerStore.LedgerReadSnapshot) throws
    -> String
  {
    guard let found = ledger.accounts.first(where: { $0.name == name }) else {
      throw Missing(name: name)
    }
    return found.id
  }

  private static func categoryID(_ name: String, in ledger: LedgerStore.LedgerReadSnapshot) throws
    -> String
  {
    guard let found = ledger.categories.first(where: { $0.name == name }) else {
      throw Missing(name: name)
    }
    return found.id
  }

  private static func inr(_ value: String) throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(value))
  }

  private static func when(_ day: Int) throws -> SourceTemporal {
    try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: 11, day: day), hour: 12, minute: 0, second: 0,
        millisecond: 0),
      in: SourceTimeZone(ianaIdentifier: "Asia/Kolkata"), precision: .minute,
      ambiguityPolicy: .reject)
  }

  private static func key(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
