import Foundation

// What the phone and iPad view shows, as display-ready text. The Mac app builds these values
// from its ledger with the same formatter and the same rules as its own screens, so every
// figure matches the Mac. This module only turns them into HTML; it never sees the ledger.

/// How an amount is coloured. Matches the Mac: money in is green, a negative balance or an
/// overspent budget is red, spending is plain ink.
public enum LedgerWebTone: String, Equatable, Sendable {
  case plain
  case positive
  case negative
}

public struct LedgerWebAmount: Equatable, Sendable {
  public let text: String
  public let tone: LedgerWebTone

  public init(_ text: String, tone: LedgerWebTone = .plain) {
    self.text = text
    self.tone = tone
  }
}

/// The line under the title on every page.
public struct LedgerWebHeader: Equatable, Sendable {
  public let ledgerName: String
  /// When the Mac built this page, already formatted ("17:40").
  public let updated: String
  /// The Mac's Hide amounts setting is on, so every figure is masked.
  public let hidesAmounts: Bool

  public init(ledgerName: String, updated: String, hidesAmounts: Bool) {
    self.ledgerName = ledgerName
    self.updated = updated
    self.hidesAmounts = hidesAmounts
  }
}

/// A month with links to the months either side. A link is the `d` query value (a day inside
/// that month, `YYYY-MM-DD`); nil means there is no month to go to.
public struct LedgerWebPeriod: Equatable, Sendable {
  public let title: String
  public let day: String
  public let previousDay: String?
  public let nextDay: String?

  public init(title: String, day: String, previousDay: String?, nextDay: String?) {
    self.title = title
    self.day = day
    self.previousDay = previousDay
    self.nextDay = nextDay
  }
}

public struct LedgerWebEntry: Equatable, Sendable {
  public let title: String
  public let detail: String
  public let amount: LedgerWebAmount

  public init(title: String, detail: String, amount: LedgerWebAmount) {
    self.title = title
    self.detail = detail
    self.amount = amount
  }
}

/// Entries of one day, newest first.
public struct LedgerWebDay: Equatable, Sendable {
  public let title: String
  public let entries: [LedgerWebEntry]

  public init(title: String, entries: [LedgerWebEntry]) {
    self.title = title
    self.entries = entries
  }
}

public struct LedgerWebAccount: Equatable, Sendable {
  public let id: String
  public let name: String
  public let balance: LedgerWebAmount

  public init(id: String, name: String, balance: LedgerWebAmount) {
    self.id = id
    self.name = name
    self.balance = balance
  }
}

public struct LedgerWebAccountGroup: Equatable, Sendable {
  public let name: String
  /// Subtotal of the accounts that count in totals, one figure per currency.
  public let subtotal: String
  public let accounts: [LedgerWebAccount]

  public init(name: String, subtotal: String, accounts: [LedgerWebAccount]) {
    self.name = name
    self.subtotal = subtotal
    self.accounts = accounts
  }
}

/// One row of a share chart (a category's part of a month's spending).
public struct LedgerWebBar: Equatable, Sendable {
  public let name: String
  public let amount: String
  /// 0...1 of the largest bar's track.
  public let share: Double
  /// 0 for a top-level category, 1 for a subcategory.
  public let depth: Int

  public init(name: String, amount: String, share: Double, depth: Int = 0) {
    self.name = name
    self.amount = amount
    self.share = share.isFinite ? min(max(share, 0), 1) : 0
    self.depth = max(0, depth)
  }
}

public struct LedgerWebBudget: Equatable, Sendable {
  public let name: String
  public let spent: String
  public let limit: String
  public let remaining: LedgerWebAmount
  /// Spent over the limit; above 1 when overspent.
  public let fraction: Double

  public init(name: String, spent: String, limit: String, remaining: LedgerWebAmount, fraction: Double) {
    self.name = name
    self.spent = spent
    self.limit = limit
    self.remaining = remaining
    self.fraction = fraction.isFinite ? max(fraction, 0) : 0
  }

  public var isOver: Bool { remaining.tone == .negative }
}

/// Money in and out for one month of the trend.
public struct LedgerWebTrendPoint: Equatable, Sendable {
  public let label: String
  public let income: String
  public let expense: String
  /// 0...1 of the largest income or expense in the trend.
  public let incomeShare: Double
  public let expenseShare: Double

  public init(label: String, income: String, expense: String, incomeShare: Double, expenseShare: Double) {
    self.label = label
    self.income = income
    self.expense = expense
    self.incomeShare = incomeShare.isFinite ? min(max(incomeShare, 0), 1) : 0
    self.expenseShare = expenseShare.isFinite ? min(max(expenseShare, 0), 1) : 0
  }
}

/// Money in, money out and the difference for a period.
public struct LedgerWebCashFlow: Equatable, Sendable {
  public let income: LedgerWebAmount
  public let expense: LedgerWebAmount
  public let net: LedgerWebAmount

  public init(income: LedgerWebAmount, expense: LedgerWebAmount, net: LedgerWebAmount) {
    self.income = income
    self.expense = expense
    self.net = net
  }
}

public struct LedgerWebOverview: Equatable, Sendable {
  public let header: LedgerWebHeader
  public let netWorth: LedgerWebAmount
  /// Change since the close of last month, with its sign.
  public let netWorthChange: LedgerWebAmount?
  public let monthTitle: String
  public let month: LedgerWebCashFlow
  public let spending: [LedgerWebBar]
  public let budgets: [LedgerWebBudget]
  public let recent: [LedgerWebEntry]
  public let groups: [LedgerWebAccountGroup]

  public init(
    header: LedgerWebHeader, netWorth: LedgerWebAmount, netWorthChange: LedgerWebAmount?,
    monthTitle: String, month: LedgerWebCashFlow, spending: [LedgerWebBar], budgets: [LedgerWebBudget],
    recent: [LedgerWebEntry], groups: [LedgerWebAccountGroup]
  ) {
    self.header = header
    self.netWorth = netWorth
    self.netWorthChange = netWorthChange
    self.monthTitle = monthTitle
    self.month = month
    self.spending = spending
    self.budgets = budgets
    self.recent = recent
    self.groups = groups
  }
}

public struct LedgerWebEntries: Equatable, Sendable {
  public struct AccountChoice: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
      self.id = id
      self.name = name
    }
  }

  public let header: LedgerWebHeader
  public let period: LedgerWebPeriod
  public let accounts: [AccountChoice]
  public let accountID: String?
  public let query: String
  public let days: [LedgerWebDay]
  /// Entries that match, including any not shown.
  public let matchCount: Int
  /// Entries left out because the page shows at most a fixed number.
  public let omittedCount: Int

  public init(
    header: LedgerWebHeader, period: LedgerWebPeriod, accounts: [AccountChoice], accountID: String?,
    query: String, days: [LedgerWebDay], matchCount: Int, omittedCount: Int
  ) {
    self.header = header
    self.period = period
    self.accounts = accounts
    self.accountID = accountID
    self.query = query
    self.days = days
    self.matchCount = matchCount
    self.omittedCount = omittedCount
  }
}

public struct LedgerWebInsights: Equatable, Sendable {
  public let header: LedgerWebHeader
  public let period: LedgerWebPeriod
  public let cashFlow: LedgerWebCashFlow
  public let spending: [LedgerWebBar]
  public let income: [LedgerWebBar]
  public let trend: [LedgerWebTrendPoint]
  public let budgets: [LedgerWebBudget]

  public init(
    header: LedgerWebHeader, period: LedgerWebPeriod, cashFlow: LedgerWebCashFlow,
    spending: [LedgerWebBar], income: [LedgerWebBar], trend: [LedgerWebTrendPoint],
    budgets: [LedgerWebBudget]
  ) {
    self.header = header
    self.period = period
    self.cashFlow = cashFlow
    self.spending = spending
    self.income = income
    self.trend = trend
    self.budgets = budgets
  }
}

/// A whole page, ready to render.
public enum LedgerWebPage: Equatable, Sendable {
  case overview(LedgerWebOverview)
  case entries(LedgerWebEntries)
  case insights(LedgerWebInsights)
  /// No ledger is open on the Mac, or it could not be read just now.
  case unavailable(message: String)
}
