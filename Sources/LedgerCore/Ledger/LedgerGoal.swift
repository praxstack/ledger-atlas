/// Money being set aside in an account for something (#174). A goal holds no money of its own:
/// it reads the balance of its account, so nothing has to be moved to keep it right.
public struct LedgerGoal: Equatable, Sendable, Identifiable {
  public let id: String
  public let origin: LedgerOrigin
  public let name: String
  public let accountID: String
  public let amount: CurrencyAmount
  public let target: SourceLocalDate?
  /// Goals on one account take its balance in this order.
  public let displayOrder: Int
  public let lifecycle: LedgerLifecycleState

  public init(
    id: String, origin: LedgerOrigin, name: String, accountID: String, amount: CurrencyAmount,
    target: SourceLocalDate? = nil, displayOrder: Int = 0,
    lifecycle: LedgerLifecycleState = .active
  ) throws {
    guard CanonicalIdentifier.isValid(id), CanonicalIdentifier.isValid(accountID),
      !name.isEmpty, name.utf8.count <= 256, amount.amount.isPositive, displayOrder >= 0
    else { throw LedgerCommandError.invalidGoal }
    self.id = id
    self.origin = origin
    self.name = name
    self.accountID = accountID
    self.amount = amount
    self.target = target
    self.displayOrder = displayOrder
    self.lifecycle = lifecycle
  }

  public static func areInOrder(_ lhs: LedgerGoal, _ rhs: LedgerGoal) -> Bool {
    lhs.displayOrder != rhs.displayOrder
      ? lhs.displayOrder < rhs.displayOrder : lhs.id < rhs.id
  }
}

/// How far a goal is on one day.
public struct LedgerGoalProgress: Equatable, Sendable, Identifiable {
  public let goal: LedgerGoal
  /// The part of the account's balance this goal can count on, up to its amount.
  public let saved: ExactDecimal
  public let remaining: ExactDecimal
  /// Months left to save in, the current one included. Nil without a date or once it has passed.
  public let monthsLeft: Int?
  public let isPastTarget: Bool

  public var id: String { goal.id }
  public var isReached: Bool { !remaining.isPositive }

  /// Every open goal in order. Goals on one account share its balance, the first ones first, so
  /// the same money is never counted twice.
  public static func progress(
    of goals: [LedgerGoal], balances: [String: CurrencyAmount], on day: SourceLocalDate
  ) throws -> [LedgerGoalProgress] {
    let zero = try ExactDecimal("0")
    var left = balances
    return try goals.filter { $0.lifecycle == .active }.sorted(by: LedgerGoal.areInOrder).map {
      goal in
      let unit = goal.amount.unitCode
      var available = zero
      if let balance = left[goal.accountID], balance.unitCode == unit, balance.amount.isPositive {
        available = balance.amount
      }
      let short = try goal.amount.amount.subtracting(available)
      let saved = short.isPositive ? available : goal.amount.amount
      // A goal in another currency takes nothing, and leaves the balance to the others.
      if left[goal.accountID]?.unitCode == unit {
        left[goal.accountID] = try CurrencyAmount(
          unitCode: unit, amount: available.subtracting(saved))
      }
      let months = goal.target.map { target in
        (target.year - day.year) * 12 + target.month - day.month + 1
      }
      let isPast = goal.target.map { $0 < day } ?? false
      return LedgerGoalProgress(
        goal: goal, saved: saved, remaining: short.isPositive ? short : zero,
        monthsLeft: isPast ? nil : months, isPastTarget: isPast)
    }
  }
}
