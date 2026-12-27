import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

private let today = try! SourceLocalDate(year: 2026, month: 3, day: 10)
private let written = UTCInstant(epochMilliseconds: 1_773_100_800_000)

/// An empty ledger open for editing, in a folder that is removed afterwards.
@MainActor
private func withJourney(_ body: (LedgerJourney) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("canonical.sqlite")
  _ = try LedgerStoreLifecycle.create(at: url)
  let journey = LedgerJourney()
  try journey.beginEditing(url)
  try body(journey)
}

private func newAccount(
  _ name: String, _ seed: Character = "1", unit: String = "INR",
  variant: LedgerAccountVariant = .standard
) throws -> LedgerAccount {
  let origin = try LedgerOrigin.macNative()
  return try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: seed, count: 64)),
    name: name, currencyUnit: unit, origin: origin, variant: variant)
}

@MainActor
private func balance(_ account: LedgerAccount, in journey: LedgerJourney) throws -> ExactDecimal? {
  let snapshot = try #require(journey.snapshot)
  return try LedgerAccountBalanceSheet(
    accounts: snapshot.accounts, transactions: snapshot.transactions, through: today
  ).balances[account.id]?.amount
}

/// #265: an account can start with the money already in it, or owed on it.
@MainActor
@Test func aNewAccountStartsWithItsOpeningBalance() throws {
  try withJourney { journey in
    let bank = try newAccount("Bank")
    let card = try newAccount("Card", "2", variant: .overdraft)
    let empty = try newAccount("Cash", "3")
    try journey.createAccount(
      bank, openingBalance: ExactDecimal("25000.50"), on: today, createdAt: written)
    try journey.createAccount(
      card, openingBalance: ExactDecimal("-1200"), on: today, createdAt: written)
    try journey.createAccount(
      empty, openingBalance: ExactDecimal("0"), on: today, createdAt: written)
    #expect(try balance(bank, in: journey) == ExactDecimal("25000.50"))
    #expect(try balance(card, in: journey) == ExactDecimal("-1200"))
    // Nothing to record for zero.
    let entries = try #require(journey.snapshot).transactions.map(\.currentRevision.draft)
    #expect(entries.count == 2)
    #expect(entries.allSatisfy { $0.kind == .adjustment && $0.categoryID == nil })
    #expect(entries.allSatisfy { $0.note == LedgerJourney.openingBalanceNote })
    #expect(entries.allSatisfy { $0.occurredAt.localDay == today })
    // It is what was there, not money earned or spent.
    let snapshot = try #require(journey.snapshot)
    let month = try LedgerPeriodStatistics(
      accounts: snapshot.accounts, categories: [], transactions: snapshot.transactions,
      unitCode: "INR",
      period: LedgerStatisticsPeriod(
        start: SourceLocalDate(year: 2026, month: 3, day: 1),
        end: SourceLocalDate(year: 2026, month: 4, day: 1)))
    let zero = try ExactDecimal("0")
    #expect(month.income == zero)
    #expect(month.expense == zero)
  }
}

/// #265: a wrong balance can be set right without touching the entries already there.
@MainActor
@Test func settingABalanceRecordsOnlyTheDifference() throws {
  try withJourney { journey in
    let bank = try newAccount("Bank")
    try journey.createAccount(
      bank, openingBalance: ExactDecimal("1000"), on: today, createdAt: written)
    // Dated tomorrow, so it is no part of today's balance.
    _ = try journey.createNativeTransaction(
      amountLiteral: "300", kind: .expense, accountID: bank.id, categoryID: nil, note: nil,
      day: SourceLocalDate(year: 2026, month: 3, day: 11), createdAt: written)
    let first = try journey.setBalance(
      accountID: bank.id, to: ExactDecimal("940.25"), on: today, createdAt: written)
    let correction = try #require(first).draft
    #expect(correction.kind == .adjustment)
    #expect(correction.note == LedgerJourney.balanceCorrectionNote)
    #expect(correction.effects.first?.direction == .decrease)
    #expect(try correction.effects.first?.amount.amount == ExactDecimal("59.75"))
    #expect(try balance(bank, in: journey) == ExactDecimal("940.25"))
    // Already right: nothing is written, so a second Save can't move it.
    let again = try journey.setBalance(
      accountID: bank.id, to: ExactDecimal("940.250"), on: today, createdAt: written)
    #expect(again == nil)
    // From money held to money owed.
    try journey.setBalance(
      accountID: bank.id, to: ExactDecimal("-10"), on: today, createdAt: written)
    #expect(try balance(bank, in: journey) == ExactDecimal("-10"))
    #expect(journey.snapshot?.transactions.count == 4)
  }
}

/// The screen can be behind the ledger, as it is after a save whose reload failed. Setting the
/// balance again then must not record the same difference twice.
@MainActor
@Test func settingABalanceStartsFromTheLedgerNotTheScreen() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("canonical.sqlite")
  _ = try LedgerStoreLifecycle.create(at: url)
  let stale = LedgerJourney()
  try stale.beginEditing(url)
  let bank = try newAccount("Bank")
  try stale.createAccount(bank)
  let other = LedgerJourney()
  try other.beginEditing(url)
  try other.setBalance(
    accountID: bank.id, to: ExactDecimal("100"), on: today, createdAt: written)
  #expect(try balance(bank, in: stale) == ExactDecimal("0"))

  let again = try stale.setBalance(
    accountID: bank.id, to: ExactDecimal("100"), on: today,
    createdAt: UTCInstant(epochMilliseconds: written.epochMilliseconds + 60_000))
  #expect(again == nil)
  #expect(try balance(bank, in: stale) == ExactDecimal("100"))
}

@Test func aBalanceIsTypedAsAPlainNumberWithItsSide() throws {
  #expect(AccountBalanceSide.usual(for: .overdraft) == .owes)
  #expect(AccountBalanceSide.usual(for: .loan) == .owes)
  #expect(AccountBalanceSide.usual(for: .standard) == .holds)
  let held = try ExactDecimal("1250.5")
  let owed = try ExactDecimal("-1250.5")
  #expect(AccountBalanceSide.holds.balance("1,250.50") == held)
  #expect(AccountBalanceSide.owes.balance("1250.5") == owed)
  #expect(AccountBalanceSide.owes.balance("-1250.5") == nil)
  #expect(AccountBalanceSide.holds.balance("12,5") == nil)
  #expect(AccountBalanceSide.holds.balance("") == nil)
}

@Test func aNewAccountStartsInTheLedgersOwnCurrency() throws {
  let rupees = try [newAccount("A", "1"), newAccount("B", "2")]
  let euros = try newAccount("C", "3", unit: "EUR")
  let india = Locale(identifier: "en_IN")
  #expect(NewAccountDefaults.currency(accounts: rupees + [euros], locale: india) == "INR")
  #expect(NewAccountDefaults.currency(accounts: [euros], locale: india) == "EUR")
  #expect(NewAccountDefaults.currency(accounts: [], locale: india) == "INR")
}

/// #267: closing an account that isn't empty says what will happen to its money.
@Test func closingAnAccountNamesTheMoneyInIt() throws {
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  let bank = try newAccount("Old bank")
  let held = AccountsView.closingMessage(
    account: bank, balance: try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("500")),
    formatter)
  #expect(held.hasPrefix("Old bank still holds ₹500."))
  let owed = AccountsView.closingMessage(
    account: bank, balance: try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("-500")),
    formatter)
  #expect(owed.hasPrefix("Old bank still owes ₹500."))
  // Hidden amounts keep the direction hidden too.
  let hiding = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"), hidesAmounts: true)
  let hidden = AccountsView.closingMessage(
    account: bank, balance: try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("-500")),
    hiding)
  #expect(hidden.hasPrefix("Old bank isn't at zero."))
}

@Test func theMainCurrencyIsTheOneMostEntriesUse() throws {
  // EUR sorts first; the rupee account is the one in daily use.
  let origin = try LedgerOrigin.macNative()
  let euros = try newAccount("Trip wallet", "1", unit: "EUR")
  let rupees = try newAccount("Bank", "2")
  let when = try SourceTemporal(startOf: today, in: SourceTimeZone(fixedOffsetSeconds: 0))
  let transactions = try [("a", euros), ("b", rupees), ("c", rupees)].map { seed, account in
    let id = try StableLedgerID.transaction(
      origin: origin, localKey: String(repeating: seed, count: 64))
    let draft = try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: account.id, direction: .decrease,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("5")))
      ], categoryID: nil, kind: .expense, occurredAt: when, origin: origin)
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil, draft: draft, createdAt: written))
  }
  let ledger = LedgerStore.LedgerReadSnapshot(
    accounts: [euros, rupees], transactions: transactions,
    revisionHistory: transactions.map(\.currentRevision), undisplayedImportedEventCount: 0)
  let report = try InsightsReport(
    snapshot: ledger, kind: .month, containing: today, unitCode: nil, rule: LedgerPeriodRule(),
    today: today)
  #expect(report.unitCode == "INR")
  #expect(report.units == ["EUR", "INR"])
  let empty = LedgerStore.LedgerReadSnapshot(
    accounts: [euros, rupees], transactions: [], revisionHistory: [],
    undisplayedImportedEventCount: 0)
  #expect(LedgerStatement.mainUnitCode(of: ["EUR", "INR"], in: empty) == "EUR")
}
