/// When a credit card's statement closes and when it has to be paid (#174). The days repeat every
/// month; one the month doesn't have means its last day.
public struct LedgerAccountStatement: Equatable, Sendable, Identifiable {
  public let accountID: String
  public let closingDay: Int
  public let dueDay: Int
  /// The account the card is usually paid from, offered first when a payment is recorded.
  public let paymentAccountID: String?

  public var id: String { accountID }

  public init(
    accountID: String, closingDay: Int, dueDay: Int, paymentAccountID: String? = nil
  ) throws {
    guard CanonicalIdentifier.isValid(accountID),
      paymentAccountID.map({ CanonicalIdentifier.isValid($0) && $0 != accountID }) ?? true,
      (1...31).contains(closingDay), (1...31).contains(dueDay)
    else { throw LedgerCommandError.invalidStatement }
    self.accountID = accountID
    self.closingDay = closingDay
    self.dueDay = dueDay
    self.paymentAccountID = paymentAccountID
  }
}

/// A card on one day: what its last statement still asks for, and what has been spent since.
public struct LedgerStatementStatus: Equatable, Sendable {
  public let accountID: String
  public let unitCode: String
  /// The last day of the statement that closed most recently. A statement closes when its closing
  /// day is over, so on that day itself this is still the one before.
  public let closedOn: SourceLocalDate
  /// When the statement that closed on `closedOn` has to be paid.
  public let dueOn: SourceLocalDate
  /// When the statement now collecting entries closes.
  public let closesNext: SourceLocalDate
  /// Owed when the statement closed; zero for a card in credit.
  public let statementAmount: ExactDecimal
  /// Paid or refunded since it closed, whatever it was for.
  public let creditsSince: ExactDecimal
  /// What is left to pay by `dueOn`.
  public let payable: ExactDecimal
  /// Everything owed today; negative for a card in credit.
  public let outstanding: ExactDecimal
  /// The part of `outstanding` the next statement will ask for.
  public let unbilled: ExactDecimal
  public let isOverdue: Bool

  public var isPaid: Bool { !payable.isPositive }
}

extension LedgerAccountStatement {
  /// The card on `day`, or nil when `account` isn't the one this belongs to or is closed.
  public func status(
    on day: SourceLocalDate, account: LedgerAccount, transactions: [LedgerTransactionSnapshot]
  ) throws -> LedgerStatementStatus? {
    guard account.id == accountID, account.lifecycle == .active else { return nil }
    let closedOn = try Self.last(closingDay, before: day)
    let dueOn = try Self.next(dueDay, after: closedOn)
    let zero = try ExactDecimal("0")
    var atClose = zero
    var credits = zero
    var charges = zero
    for transaction in transactions where transaction.currentRevision.lifecycle == .active {
      let draft = transaction.currentRevision.draft
      let date = draft.occurredAt.localDay
      guard date <= day else { continue }
      for effect in draft.effects
      where effect.accountID == accountID && effect.amount.unitCode == account.currencyUnit {
        let amount = effect.amount.amount
        switch (date <= closedOn, effect.direction) {
        case (true, .increase): atClose = try atClose.subtracting(amount)
        case (true, .decrease): atClose = try atClose.adding(amount)
        case (false, .increase): credits = try credits.adding(amount)
        case (false, .decrease): charges = try charges.adding(amount)
        }
      }
    }
    let outstanding = try atClose.adding(charges).subtracting(credits)
    let statement = atClose.isPositive ? atClose : zero
    let left = try statement.subtracting(credits)
    let payable = left.isPositive ? left : zero
    return LedgerStatementStatus(
      accountID: accountID, unitCode: account.currencyUnit, closedOn: closedOn, dueOn: dueOn,
      closesNext: try Self.next(closingDay, after: closedOn), statementAmount: statement,
      creditsSince: credits, payable: payable, outstanding: outstanding,
      unbilled: try outstanding.subtracting(payable),
      isOverdue: payable.isPositive && dueOn < day)
  }

  /// The latest date before `date` that falls on `monthDay`.
  static func last(_ monthDay: Int, before date: SourceLocalDate) throws -> SourceLocalDate {
    let same = try on(monthDay, year: date.year, month: date.month)
    if same < date { return same }
    return date.month == 1
      ? try on(monthDay, year: date.year - 1, month: 12)
      : try on(monthDay, year: date.year, month: date.month - 1)
  }

  /// The first date after `date` that falls on `monthDay`.
  static func next(_ monthDay: Int, after date: SourceLocalDate) throws -> SourceLocalDate {
    let same = try on(monthDay, year: date.year, month: date.month)
    if same > date { return same }
    return date.month == 12
      ? try on(monthDay, year: date.year + 1, month: 1)
      : try on(monthDay, year: date.year, month: date.month + 1)
  }

  private static func on(_ day: Int, year: Int, month: Int) throws -> SourceLocalDate {
    try SourceLocalDate(
      year: year, month: month,
      day: min(day, LedgerSchedule.daysInMonth(year: year, month: month)))
  }
}
