import CryptoKit
import Foundation
import LedgerCore
import LedgerStore

/// Which way a typed balance goes. People write what they owe on a card as a plain number, so
/// the form asks instead of expecting a minus sign.
enum AccountBalanceSide: CaseIterable, Sendable {
  case holds, owes

  static func usual(for variant: LedgerAccountVariant) -> AccountBalanceSide {
    switch variant {
    case .loan, .overdraft: .owes
    case .standard, .investment: .holds
    }
  }

  /// The signed balance `text` means, or nil when it isn't an amount. A minus sign is refused:
  /// next to "Money owed" it could mean either direction.
  func balance(_ text: String) -> ExactDecimal? {
    guard let literal = AmountInput.literal(text), let amount = try? ExactDecimal(literal),
      !amount.isNegative
    else { return nil }
    return self == .holds ? amount : try? ExactDecimal("0").subtracting(amount)
  }
}

enum NewAccountDefaults {
  /// The currency a new account starts with: the one most of the ledger's open accounts use,
  /// or the Mac's own when there are none.
  static func currency(accounts: [LedgerAccount], locale: Locale = .current) -> String {
    let open = accounts.filter { $0.lifecycle == .active }
    let counts = Dictionary(grouping: open, by: \.currencyUnit).mapValues(\.count)
    let most = counts.max { ($0.value, $1.key) < ($1.value, $0.key) }
    return most?.key ?? locale.currency?.identifier ?? "USD"
  }
}

extension LedgerAccount {
  /// This account with only the named parts changed.
  func changing(
    lifecycle: LedgerLifecycleState? = nil, hidden: Bool? = nil, includeInTotals: Bool? = nil
  ) -> LedgerAccount? {
    try? LedgerAccount(
      id: id, name: name, currencyUnit: currencyUnit, origin: origin,
      lifecycle: lifecycle ?? self.lifecycle, groupID: groupID, displayOrder: displayOrder,
      hidden: hidden ?? self.hidden, includeInTotals: includeInTotals ?? self.includeInTotals,
      variant: variant)
  }
}

/// Opening balances and balance corrections (#265). Both are stored as one adjustment, the
/// kind Money Manager's own balance corrections import as: it moves the account's balance and
/// net worth, and never counts as income or spending.
extension LedgerJourney {
  nonisolated static let openingBalanceNote = "Opening balance"
  nonisolated static let balanceCorrectionNote = "Balance correction"
  nonisolated static let openingBalanceFailureMessage =
    "The account was created, but its opening balance could not be saved. Use Set Balance on the account to add it."

  /// Creates an account that already holds `balance` (negative is money owed) on `day`.
  package func createAccount(
    _ account: LedgerAccount, openingBalance balance: ExactDecimal, on day: SourceLocalDate,
    createdAt: UTCInstant
  ) throws {
    // Built before the account is written, so a balance that can't be stored creates nothing.
    let draft = try Self.balanceDraft(
      account: account, change: balance, on: day, note: Self.openingBalanceNote)
    try createAccount(account)
    guard let draft else { return }
    do {
      _ = try createTransaction(
        idempotencyKey: Self.balanceKey("opening:\(account.id)"), draft: draft,
        createdAt: createdAt)
    } catch {
      throw OpeningBalanceNotSaved()
    }
  }

  /// The account exists; only its opening balance is missing.
  struct OpeningBalanceNotSaved: Error {}

  /// Brings an account to `balance` at the end of `day` by recording the difference. Entries
  /// already there stay as they are. Answers nil when the balance is right already. The difference
  /// is taken from the ledger file, not from what is on screen: after a save whose reload failed,
  /// the screen is behind, and trying again would record the same difference twice.
  @discardableResult
  package func setBalance(
    accountID: String, to balance: ExactDecimal, on day: SourceLocalDate, createdAt: UTCInstant
  ) throws -> LedgerTransactionRevision? {
    try reloadSnapshot()
    guard let snapshot, let account = snapshot.accounts.first(where: { $0.id == accountID }),
      account.lifecycle == .active
    else { throw LedgerApplication.Error.invalidCommand }
    let sheet = try LedgerAccountBalanceSheet(
      accounts: [account], transactions: snapshot.transactions, through: day)
    guard let current = sheet.balances[accountID]?.amount,
      let draft = try Self.balanceDraft(
        account: account, change: balance.subtracting(current), on: day,
        note: Self.balanceCorrectionNote)
    else { return nil }
    return try createTransaction(
      idempotencyKey: Self.balanceKey(
        "correction:\(accountID):\(createdAt.epochMilliseconds):\(balance)"),
      draft: draft, createdAt: createdAt)
  }

  private static func balanceDraft(
    account: LedgerAccount, change: ExactDecimal, on day: SourceLocalDate, note: String
  ) throws -> LedgerTransactionDraft? {
    guard change.isPositive || change.isNegative else { return nil }
    let size = change.isNegative ? try ExactDecimal("0").subtracting(change) : change
    return try LedgerTransactionDraft(
      effects: [
        LedgerTransactionEffect(
          accountID: account.id, direction: change.isNegative ? .decrease : .increase,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: size))
      ], categoryID: nil, kind: .adjustment, occurredAt: nativeTemporal(on: day), note: note,
      origin: LedgerOrigin.macNative())
  }

  private static func balanceKey(_ material: String) -> String {
    SHA256.hash(data: Data("mac-native-balance:\(material)".utf8))
      .map { String(format: "%02x", $0) }.joined()
  }
}
