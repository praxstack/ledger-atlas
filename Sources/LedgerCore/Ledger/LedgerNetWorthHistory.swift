/// Net worth in one currency at the close of each of a series of days, for the Overview chart.
///
/// It follows the same rule as `LedgerAccountBalanceSheet`: only active transactions, only
/// accounts that count in totals, and only effects in the account's own currency. An account
/// closed at zero counts too: it held money then and changes nothing today (#267). Net worth is
/// assets plus liabilities (a loan you owe on is a negative balance), so the last point
/// matches that sheet's net for the currency when no entry is dated after it.
public enum LedgerNetWorthHistory {
  /// The accounts past net worth is made of: those that count in totals, and closed ones that
  /// ended at zero. A closed account that still holds money is left out here as it is from
  /// today's totals, so the last point always matches them.
  ///
  /// "Ended at zero" is judged through `day`, like today's totals: an entry dated later (an
  /// installment still ahead) must neither bring back an account that holds money today nor
  /// take away the past of one that doesn't. Without a day every entry counts.
  public static func countedAccountIDs(
    accounts: [LedgerAccount], transactions: [LedgerTransactionSnapshot],
    through day: SourceLocalDate? = nil
  ) throws -> Set<String> {
    let counted = Set(accounts.filter(\.countsInTotals).map(\.id))
    let closed = accounts.filter { $0.lifecycle != .active && !$0.hidden && $0.includeInTotals }
    guard !closed.isEmpty else { return counted }
    let sheet = try LedgerAccountBalanceSheet(
      accounts: closed, transactions: transactions, through: day, counting: [])
    let zero = try ExactDecimal("0")
    return counted.union(
      closed.map(\.id).filter { sheet.balances[$0].map { $0.amount == zero } ?? false })
  }

  /// Net worth before each of `ends` (an exclusive day: everything dated earlier counts).
  /// `ends` must be in ascending order; the result has one value per end. The last end is the
  /// day after the one the totals beside the chart are for.
  public static func closing(
    accounts: [LedgerAccount], transactions: [LedgerTransactionSnapshot], unitCode: String,
    before ends: [SourceLocalDate]
  ) throws -> [ExactDecimal] {
    let zero = try ExactDecimal("0")
    guard let end = ends.last else { return [] }
    let inUnit = accounts.filter { $0.currencyUnit == unitCode }
    let counting = try countedAccountIDs(
      accounts: inUnit, transactions: transactions,
      through: LedgerSchedule.addingDays(-1, to: end))
    // Sum each transaction into the first period that closes after its day.
    var buckets = [ExactDecimal](repeating: zero, count: ends.count + 1)
    for transaction in transactions where transaction.currentRevision.lifecycle == .active {
      let draft = transaction.currentRevision.draft
      let day = draft.occurredAt.localDateTime.date
      let index = ends.firstIndex(where: { day < $0 }) ?? ends.count
      for effect in draft.effects
      where counting.contains(effect.accountID) && effect.amount.unitCode == unitCode {
        buckets[index] =
          switch effect.direction {
          case .increase: try buckets[index].adding(effect.amount.amount)
          case .decrease: try buckets[index].subtracting(effect.amount.amount)
          }
      }
    }
    var running = zero
    var result: [ExactDecimal] = []
    result.reserveCapacity(ends.count)
    for index in ends.indices {
      running = try running.adding(buckets[index])
      result.append(running)
    }
    return result
  }
}
