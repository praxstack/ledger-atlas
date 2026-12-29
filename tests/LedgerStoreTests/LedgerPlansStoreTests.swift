import CryptoKit
import Foundation
import LedgerCore
import LedgerStore
import Testing

// Synthetic data only.

private let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
private func key(_ character: Character) -> String { String(repeating: character, count: 64) }
private func day(_ month: Int, _ day: Int) throws -> SourceLocalDate {
  try SourceLocalDate(year: 2026, month: month, day: day)
}
private func money(_ literal: String, _ unit: String = "INR") throws -> CurrencyAmount {
  try CurrencyAmount(unitCode: unit, amount: ExactDecimal(literal))
}

/// A ledger file with a bank account, a card and a category, removed afterwards.
private struct Plans {
  let directory: URL
  let url: URL
  let app: LedgerApplication
  let bank: LedgerAccount
  let card: LedgerAccount
  let food: LedgerCategory

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    url = directory.appendingPathComponent("ledger.sqlite")
    app = LedgerApplication(store: try LedgerStoreLifecycle.create(at: url).store)
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("a")), name: "Bank",
      currencyUnit: "INR", origin: origin)
    card = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("b")), name: "Card",
      currencyUnit: "INR", origin: origin, variant: .overdraft)
    food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("c")), name: "Food",
      kind: .expense, origin: origin)
    try app.createAccount(bank)
    try app.createAccount(card)
    try app.createCategory(food)
  }

  func goal(
    _ character: Character, _ name: String, _ account: LedgerAccount? = nil, unit: String = "INR",
    order: Int = 0
  ) throws -> LedgerGoal {
    try LedgerGoal(
      id: StableLedgerID.goal(origin: origin, localKey: key(character)), origin: origin,
      name: name, accountID: (account ?? bank).id, amount: money("50000", unit),
      target: day(12, 1), displayOrder: order)
  }

  func budget(cycleDays: Int?) throws -> LedgerBudget {
    try LedgerBudget(
      id: StableLedgerID.budget(origin: origin, localKey: key("d")), origin: origin, name: "Food",
      categoryID: food.id, amount: money("700"), period: .monthly, cycleDays: cycleDays,
      rollover: false, start: day(3, 2))
  }

  /// Everything version 5 of the package added.
  func fill() throws {
    try app.saveAccountStatement(
      LedgerAccountStatement(
        accountID: card.id, closingDay: 5, dueDay: 25, paymentAccountID: bank.id))
    try app.createGoal(goal("e", "Trip", order: 1))
    try app.createGoal(goal("f", "Emergency"))
    try app.createBudget(budget(cycleDays: 7))
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }
}

private func fresh(in directory: URL) throws -> LedgerApplication {
  LedgerApplication(
    store: try LedgerStoreLifecycle.create(
      at: directory.appendingPathComponent(UUID().uuidString + ".sqlite")).store)
}

@Test func statementsGoalsAndBudgetCyclesAreSavedAndReadBack() throws {
  let plans = try Plans()
  defer { plans.remove() }
  try plans.fill()
  func check(_ snapshot: LedgerStore.LedgerReadSnapshot) throws {
    #expect(snapshot.accountStatements.map(\.dueDay) == [25])
    #expect(snapshot.accountStatements.first?.paymentAccountID == plans.bank.id)
    #expect(snapshot.goals.sorted(by: LedgerGoal.areInOrder).map(\.name) == ["Emergency", "Trip"])
    #expect(try snapshot.goals.allSatisfy { try $0.target == day(12, 1) })
    #expect(snapshot.budgets.map(\.cycleDays) == [7])
  }
  try check(plans.app.snapshot())
  let reopened = LedgerApplication(store: try LedgerStoreLifecycle.open(at: plans.url).store)
  try check(reopened.snapshot())
  #expect(try reopened.checksum() == plans.app.checksum())

  // Each one can be changed, and a statement can be taken off its card.
  let before = try reopened.checksum()
  try reopened.updateBudget(plans.budget(cycleDays: 14))
  #expect(try reopened.snapshot().budgets.map(\.cycleDays) == [14])
  #expect(try reopened.checksum() != before)
  try reopened.updateBudget(plans.budget(cycleDays: nil))
  #expect(try reopened.snapshot().budgets.map(\.cycleDays) == [nil])
  try reopened.saveAccountStatement(
    LedgerAccountStatement(accountID: plans.card.id, closingDay: 31, dueDay: 15))
  #expect(try reopened.snapshot().accountStatements.map(\.closingDay) == [31])
  try reopened.removeAccountStatement(accountID: plans.card.id)
  #expect(try reopened.snapshot().accountStatements.isEmpty)
  try reopened.updateGoals([
    plans.goal("e", "Trip", order: 0), plans.goal("f", "Emergency", order: 1),
  ])
  #expect(
    try reopened.snapshot().goals.sorted(by: LedgerGoal.areInOrder).map(\.name)
      == ["Trip", "Emergency"])
  #expect(try LedgerStoreLifecycle.inspect(at: plans.url) == .current)
}

@Test func statementsAndGoalsRefuseAccountsTheyCannotUse() throws {
  let plans = try Plans()
  defer { plans.remove() }
  let before = try plans.app.checksum()
  #expect(throws: LedgerCommandError.invalidGoal) {
    try plans.app.createGoal(plans.goal("e", "Trip", unit: "USD"))
  }
  #expect(throws: LedgerCommandError.invalidStatement) {
    try plans.app.saveAccountStatement(
      LedgerAccountStatement(accountID: key("9"), closingDay: 5, dueDay: 25))
  }
  #expect(throws: LedgerCommandError.invalidStatement) {
    try plans.app.saveAccountStatement(
      LedgerAccountStatement(
        accountID: plans.card.id, closingDay: 5, dueDay: 25, paymentAccountID: key("9")))
  }
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try plans.app.updateGoal(plans.goal("e", "Never made"))
  }
  #expect(try plans.app.checksum() == before)
}

@Test func goalsOnAClosedAccountCanStillBeOrderedButNotBroughtBack() throws {
  let plans = try Plans()
  defer { plans.remove() }
  let goal = try plans.goal("e", "Trip")
  try plans.app.createGoal(goal)
  let account = try #require(plans.app.snapshot().accounts.first { $0.id == goal.accountID })
  try plans.app.updateAccount(
    LedgerAccount(
      id: account.id, name: account.name, currencyUnit: account.currencyUnit,
      origin: account.origin, lifecycle: .tombstoned))
  func changed(order: Int, _ lifecycle: LedgerLifecycleState = .active) throws -> LedgerGoal {
    try LedgerGoal(
      id: goal.id, origin: goal.origin, name: goal.name, accountID: goal.accountID,
      amount: goal.amount, target: goal.target, displayOrder: order, lifecycle: lifecycle)
  }
  try plans.app.updateGoals([changed(order: 3)])
  #expect(try plans.app.snapshot().goals.map(\.displayOrder) == [3])
  try plans.app.updateGoal(changed(order: 3, .tombstoned))
  #expect(throws: LedgerCommandError.invalidGoal) { try plans.app.updateGoal(changed(order: 3)) }
}

@Test func aPackageCarriesPlansAndVersion4StillImports() throws {
  let plans = try Plans()
  defer { plans.remove() }
  try plans.fill()
  let package = try plans.app.exportPackage()
  #expect(package.manifest.formatVersion == 5)
  let copy = try fresh(in: plans.directory)
  try copy.importPackage(manifest: package.manifest, payload: package.payload)
  #expect(try copy.checksum() == plans.app.checksum())

  // What v1.0.x wrote: the same package without the new keys.
  var object = removingV5PackageKeys(
    try #require(JSONSerialization.jsonObject(with: package.payload) as? [String: Any]))
  object["formatVersion"] = LedgerPortablePackageFormat.legacyV4Version
  object["formatFingerprint"] = LedgerPortablePackageFormat.legacyV4Fingerprint
  let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  let older = try fresh(in: plans.directory)
  try older.importPackage(
    manifest: LedgerExportManifest(
      formatVersion: LedgerPortablePackageFormat.legacyV4Version,
      formatFingerprint: LedgerPortablePackageFormat.legacyV4Fingerprint,
      payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
      createdAtMilliseconds: 0), payload: payload)
  let snapshot = try older.snapshot()
  #expect(snapshot.accounts.count == 2)
  #expect(snapshot.budgets.map(\.cycleDays) == [nil])
  #expect(snapshot.goals.isEmpty && snapshot.accountStatements.isEmpty)
}

@Test("a package with plans the app would refuse is refused", arguments: [
  "same goal twice", "same statement twice", "goal in another currency",
])
func aDamagedPackageOfPlansIsRefused(damage: String) throws {
  let plans = try Plans()
  defer { plans.remove() }
  try plans.fill()
  let package = try plans.app.exportPackage()
  var object = try #require(
    JSONSerialization.jsonObject(with: package.payload) as? [String: Any])
  var goals = try #require(object["goals"] as? [[String: Any]])
  var statements = try #require(object["accountStatements"] as? [[String: Any]])
  switch damage {
  case "same goal twice": goals.append(goals[0])
  case "same statement twice": statements.append(statements[0])
  default:
    let other = LedgerApplication(
      store: try LedgerStoreLifecycle.create(
        at: plans.directory.appendingPathComponent("other.sqlite")
      ).store)
    let account = try LedgerAccount(
      id: plans.bank.id, name: "Bank", currencyUnit: "USD", origin: origin)
    try other.createAccount(account)
    try other.createGoal(plans.goal("e", "Trip", unit: "USD"))
    let foreign = try JSONSerialization.jsonObject(with: other.exportPackage().payload)
    goals = try #require((foreign as? [String: Any])?["goals"] as? [[String: Any]])
  }
  object["goals"] = goals
  object["accountStatements"] = statements
  let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  let copy = try fresh(in: plans.directory)
  let before = try copy.checksum()
  #expect(throws: LedgerApplication.Error.invalidCommand) {
    try copy.importPackage(
      manifest: LedgerExportManifest(
        formatVersion: package.manifest.formatVersion,
        formatFingerprint: package.manifest.formatFingerprint,
        payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
        createdAtMilliseconds: 0), payload: payload)
  }
  #expect(try copy.checksum() == before)
}

@Test func mergingAndResettingTreatPlansLikeTheRestOfTheLedger() throws {
  let plans = try Plans()
  defer { plans.remove() }
  let open = try fresh(in: plans.directory)
  let start = try plans.app.exportPackage()
  try open.importPackage(manifest: start.manifest, payload: start.payload)
  try plans.fill()
  // The open ledger set its own statement days; those win.
  try open.saveAccountStatement(
    LedgerAccountStatement(accountID: plans.card.id, closingDay: 9, dueDay: 29))

  let merged = try LedgerApplication.mergedPackage(
    current: open.exportPackage(), incoming: plans.app.exportPackage())
  #expect(merged.summary.addedOther == 3)  // two goals and the budget
  let result = try fresh(in: plans.directory)
  try result.importPackage(manifest: merged.manifest, payload: merged.payload)
  let snapshot = try result.snapshot()
  #expect(snapshot.accountStatements.map(\.closingDay) == [9])
  #expect(snapshot.goals.count == 2)
  #expect(snapshot.budgets.map(\.cycleDays) == [7])

  let contents = try LedgerApplication.resetPackage(from: snapshot, scope: .contentsOnly)
  let kept = try fresh(in: plans.directory)
  try kept.importPackage(manifest: contents.manifest, payload: contents.payload)
  #expect(try kept.snapshot().accountStatements.map(\.closingDay) == [9])
  #expect(try kept.snapshot().goals.isEmpty)
}
