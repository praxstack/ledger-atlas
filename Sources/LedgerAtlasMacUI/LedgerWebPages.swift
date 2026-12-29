import Foundation
import LedgerCore
import LedgerStore
import LedgerWeb

/// Builds the phone and iPad view's pages from one ledger snapshot, with the same models and
/// formatter as the Mac screens (OverviewModel, InsightsReport, the Accounts balance sheet), so
/// every figure on the phone matches the Mac. Hide amounts on the Mac masks the phone too.
enum LedgerWebPages {
  /// What a page is built from: read on the main actor, then used off it.
  struct Input: Sendable {
    let snapshot: LedgerStore.LedgerReadSnapshot?
    let ledgerName: String
    let settings: LedgerProductSettings
    let now: Date
  }

  /// The page source the portal calls: it reads the open ledger and the Mac's settings on the
  /// main actor at request time, then builds the page off it.
  @MainActor
  static func source(journey: LedgerJourney, portal: LedgerPortalController) -> LedgerWebPageSource {
    { [weak journey, weak portal] route in
      let input = await MainActor.run { () -> Input in
        Input(
          snapshot: journey?.snapshot,
          ledgerName: journey?.ledgerURL?.deletingPathExtension().lastPathComponent ?? "Ledger",
          settings: portal?.pageSettings ?? LedgerProductSettings(), now: Date())
      }
      return page(for: route, input: input)
    }
  }

  /// Most entries on one Entries page. The rest are counted, and search narrows the list.
  static let maximumEntries = 400

  static func page(for route: LedgerWebRoute, input: Input) -> LedgerWebPage {
    guard let snapshot = input.snapshot, !snapshot.accounts.isEmpty else {
      return .unavailable(message: "No ledger is open on your Mac. Open one in Ledger Atlas, then refresh this page.")
    }
    let context = Context(input: input)
    do {
      switch route {
      case .overview:
        return .overview(try overview(snapshot, context))
      case let .entries(day, accountID, query):
        return .entries(try entries(snapshot, context, day: day, accountID: accountID, query: query))
      case let .insights(day):
        return .insights(try insights(snapshot, context, day: day))
      }
    } catch {
      return .unavailable(message: "Ledger Atlas couldn't add up this page just now. Refresh to try again.")
    }
  }

  // MARK: Pages

  private static func overview(_ snapshot: LedgerStore.LedgerReadSnapshot, _ context: Context) throws
    -> LedgerWebOverview
  {
    let model = try OverviewModel(snapshot: snapshot, today: context.today, rule: context.rule)
    let format = context.formatter
    let worth = format.parts(model.netWorth)
    return LedgerWebOverview(
      header: context.header,
      netWorth: LedgerWebAmount(worth.text, tone: worth.sign == .minus ? .negative : .plain),
      netWorthChange: model.monthChange.map {
        let change = format.parts($0, sign: .always)
        return LedgerWebAmount(change.text, tone: change.sign == .plus ? .positive : .plain)
      },
      monthTitle: model.month.title(format),
      month: cashFlow(model.month.statistics, context),
      spending: model.spending.map { line in
        LedgerWebBar(
          name: line.name, amount: amountText(line.amount, unit: model.unitCode, context), share: line.share)
      },
      budgets: model.budgets.map { budget(from: $0, context) },
      recent: model.recent.map { entry(from: $0, context) },
      groups: try accountGroups(snapshot, context))
  }

  private static func entries(
    _ snapshot: LedgerStore.LedgerReadSnapshot, _ context: Context,
    day: String?, accountID: String?, query: String?
  ) throws -> LedgerWebEntries {
    let shownDay = day.flatMap(Self.date) ?? InsightsReport.openingDay(in: snapshot, today: context.today, .month, rule: context.rule)
    let period = try InsightsReport.period(.month, containing: shownDay, rule: context.rule)
    let visibleAccounts = AccountsView.sortedAccounts(
      snapshot.accounts.filter { $0.lifecycle == .active && !$0.hidden })
    // Only an account the picker offers (open and not hidden); anything else shows every entry.
    let account = accountID.flatMap { id in visibleAccounts.first { $0.id == id }?.id }
    let categoryNames = Dictionary(
      snapshot.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    let accountNames = Dictionary(
      snapshot.accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines)
      .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: context.settings.locale)

    var matches: [LedgerTransactionSnapshot] = []
    for transaction in snapshot.transactions where transaction.currentRevision.lifecycle == .active {
      let draft = transaction.currentRevision.draft
      let date = draft.occurredAt.localDateTime.date
      guard date >= period.start, date < period.end else { continue }
      if let account, !draft.effects.contains(where: { $0.accountID == account }) { continue }
      if let needle, !needle.isEmpty {
        let purchaseNote = draft.sourceLiterals.first { $0.field == "split.note" }?.literal
        let haystack = ([draft.note, purchaseNote, draft.reportCategoryID.flatMap { categoryNames[$0] }]
          + draft.effects.map { accountNames[$0.accountID] })
          .compactMap { $0 }.joined(separator: " ")
          .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: context.settings.locale)
        guard haystack.contains(needle) else { continue }
      }
      matches.append(transaction)
    }
    matches.sort {
      let left = $0.currentRevision.draft.occurredAt.localDateTime
      let right = $1.currentRevision.draft.occurredAt.localDateTime
      return left == right ? $0.id < $1.id : left > right
    }
    let shown = matches.prefix(maximumEntries)

    var days: [LedgerWebDay] = []
    var currentDay: SourceLocalDate?
    var currentEntries: [LedgerWebEntry] = []
    func flush() {
      guard let currentDay, !currentEntries.isEmpty else { return }
      days.append(LedgerWebDay(title: context.formatter.date(currentDay, style: .full), entries: currentEntries))
    }
    for transaction in shown {
      guard let line = OverviewModel.recentLine(transaction, categories: categoryNames, accounts: accountNames)
      else { continue }
      if line.day != currentDay {
        flush()
        currentDay = line.day
        currentEntries = []
      }
      currentEntries.append(entry(from: line, context))
    }
    flush()

    return LedgerWebEntries(
      header: context.header,
      period: try periodNav(period, snapshot: snapshot, context),
      accounts: visibleAccounts.map { .init(id: $0.id, name: $0.name) },
      accountID: account,
      query: query ?? "",
      days: days,
      matchCount: matches.count,
      omittedCount: matches.count - shown.count)
  }

  private static func insights(
    _ snapshot: LedgerStore.LedgerReadSnapshot, _ context: Context, day: String?
  ) throws -> LedgerWebInsights {
    let shownDay = day.flatMap(Self.date) ?? InsightsReport.openingDay(in: snapshot, today: context.today, .month, rule: context.rule)
    let report = try InsightsReport(
      snapshot: snapshot, kind: .month, containing: shownDay, unitCode: nil, rule: context.rule,
      today: context.today)
    let statistics = report.statistics
    let unit = report.unitCode
    func bars(_ categories: [LedgerCategoryStatistic], total: ExactDecimal) -> [LedgerWebBar] {
      let sum = OverviewModel.double(total)
      // Top-level categories largest first, each followed by its subcategories.
      let children = Dictionary(grouping: categories.filter { $0.depth == 1 }, by: { $0.parentID ?? "" })
      return categories.filter { $0.depth == 0 && ($0.totalAmount.isPositive || $0.totalAmount.isNegative) }
        .sorted { $0.totalAmount > $1.totalAmount }
        .flatMap { top -> [LedgerWebBar] in
          let row = LedgerWebBar(
            name: top.name, amount: amountText(top.totalAmount, unit: unit, context),
            share: OverviewModel.share(top.totalAmount, of: sum))
          let subs = (children[top.id] ?? []).filter { ($0.totalAmount.isPositive || $0.totalAmount.isNegative) }
            .sorted { $0.totalAmount > $1.totalAmount }
            .map {
              LedgerWebBar(
                name: $0.name, amount: amountText($0.totalAmount, unit: unit, context),
                share: OverviewModel.share($0.totalAmount, of: sum), depth: 1)
            }
          return [row] + subs
        }
    }
    let largest = report.trend.map { max(OverviewModel.double($0.income), OverviewModel.double($0.expense)) }.max() ?? 0
    let trend = report.trend.map { point in
      LedgerWebTrendPoint(
        label: context.formatter.shortMonth(point.period.start),
        income: amountText(point.income, unit: unit, context),
        expense: amountText(point.expense, unit: unit, context),
        incomeShare: largest > 0 ? OverviewModel.double(point.income) / largest : 0,
        expenseShare: largest > 0 ? OverviewModel.double(point.expense) / largest : 0)
    }
    // Budgets as they stood on the last day of the shown month (or today, inside it).
    let lastDay = min(context.today, try LedgerSchedule.addingDays(-1, to: statistics.period.end))
    let budgetDay = lastDay < statistics.period.start ? statistics.period.start : lastDay
    return LedgerWebInsights(
      header: context.header,
      period: try periodNav(statistics.period, snapshot: snapshot, context),
      cashFlow: cashFlow(statistics, context),
      spending: bars(statistics.expenseCategories, total: statistics.expense),
      income: bars(statistics.incomeCategories, total: statistics.income),
      trend: trend,
      budgets: OverviewModel.budgetLines(snapshot: snapshot, unitCode: unit, on: budgetDay)
        .map { budget(from: $0, context) })
  }

  // MARK: Parts

  /// The formatter, header and dates every page shares.
  private struct Context {
    let settings: LedgerProductSettings
    let formatter: LedgerDisplayFormatter
    let header: LedgerWebHeader
    let today: SourceLocalDate
    let rule: LedgerPeriodRule

    init(input: Input) {
      settings = input.settings
      formatter = LedgerDisplayFormatter(settings: input.settings)
      today = LedgerPeriodRule.today(in: input.settings.timeZone, now: input.now)
      rule = input.settings.periodRule
      let clock = DateFormatter()
      clock.locale = input.settings.locale
      clock.timeZone = input.settings.timeZone
      clock.dateStyle = .none
      clock.timeStyle = .short
      header = LedgerWebHeader(
        ledgerName: input.ledgerName, updated: clock.string(from: input.now),
        hidesAmounts: input.settings.hidesAmounts)
    }
  }

  private static func cashFlow(_ statistics: LedgerPeriodStatistics, _ context: Context) -> LedgerWebCashFlow {
    let unit = statistics.unitCode
    let format = context.formatter
    let net = (try? CurrencyAmount(unitCode: unit, amount: statistics.net)).map {
      format.parts($0, sign: .always)
    }
    return LedgerWebCashFlow(
      income: LedgerWebAmount(amountText(statistics.income, unit: unit, context), tone: .positive),
      expense: LedgerWebAmount(amountText(statistics.expense, unit: unit, context)),
      net: LedgerWebAmount(
        net?.text ?? "",
        tone: net?.sign == .minus ? .negative : (net?.sign == .plus ? .positive : .plain)))
  }

  private static func accountGroups(_ snapshot: LedgerStore.LedgerReadSnapshot, _ context: Context) throws
    -> [LedgerWebAccountGroup]
  {
    let sheet = try LedgerAccountBalanceSheet(
      accounts: snapshot.accounts, transactions: snapshot.transactions, through: context.today)
    let visible = snapshot.accounts.filter { $0.lifecycle == .active && !$0.hidden }
    func rows(_ accounts: [LedgerAccount]) -> [LedgerWebAccount] {
      AccountsView.sortedAccounts(accounts).map { account in
        let balance = sheet.balances[account.id].map { context.formatter.parts($0) }
        return LedgerWebAccount(
          id: account.id, name: account.name,
          balance: LedgerWebAmount(balance?.text ?? "", tone: balance?.sign == .minus ? .negative : .plain))
      }
    }
    let activeGroups = AccountsView.sortedGroups(snapshot.accountGroups.filter { $0.lifecycle == .active })
    var groups: [LedgerWebAccountGroup] = activeGroups.compactMap { group in
      let members = visible.filter { $0.groupID == group.id }
      guard !members.isEmpty else { return nil }
      return LedgerWebAccountGroup(
        name: group.name, subtotal: AccountAmountText.subtotal(sheet.groupTotals[group.id] ?? [:], context.formatter),
        accounts: rows(members))
    }
    // Accounts with no group, or whose group was deleted.
    let activeGroupIDs = Set(activeGroups.map(\.id))
    let ungrouped = visible.filter { account in account.groupID.map { !activeGroupIDs.contains($0) } ?? true }
    if !ungrouped.isEmpty {
      groups.append(
        LedgerWebAccountGroup(
          name: groups.isEmpty ? "Accounts" : "Other accounts",
          subtotal: AccountAmountText.subtotal(sheet.groupTotals[nil] ?? [:], context.formatter),
          accounts: rows(ungrouped)))
    }
    return groups
  }

  private static func periodNav(
    _ period: LedgerStatisticsPeriod, snapshot: LedgerStore.LedgerReadSnapshot, _ context: Context
  ) throws -> LedgerWebPeriod {
    let previous = try InsightsReport.period(before: period, .month, rule: context.rule)
    let next = try InsightsReport.period(.month, containing: period.end, rule: context.rule)
    // Months after today's (or after the newest entry, for a ledger dated ahead) are empty.
    let newest = snapshot.transactions.lazy
      .filter { $0.currentRevision.lifecycle == .active }
      .map { $0.currentRevision.draft.occurredAt.localDateTime.date }
      .max() ?? context.today
    let latest = max(context.today, newest)
    let oldest = snapshot.transactions.lazy
      .filter { $0.currentRevision.lifecycle == .active }
      .map { $0.currentRevision.draft.occurredAt.localDateTime.date }
      .min() ?? context.today
    return LedgerWebPeriod(
      // The dates themselves when months start on another day, as on the Mac's Insights.
      title: InsightsReport.title(of: period, kind: .month, context.formatter),
      day: iso(period.start),
      // Only months the address can carry (LedgerWebRoute.years), so every link opens its month.
      previousDay: previous.end > oldest && LedgerWebRoute.years.contains(previous.start.year)
        ? iso(previous.start) : nil,
      nextDay: next.start <= latest && LedgerWebRoute.years.contains(next.start.year) ? iso(next.start) : nil)
  }

  private static func budget(from line: OverviewModel.BudgetLine, _ context: Context) -> LedgerWebBudget {
    let format = context.formatter
    let remaining = line.isOver
      ? (try? CurrencyAmount(
        unitCode: line.remaining.unitCode, amount: ExactDecimal("0").subtracting(line.remaining.amount)))
        ?? line.remaining
      : line.remaining
    return LedgerWebBudget(
      name: line.name,
      spent: format.parts(line.spent, sign: .never).text,
      limit: format.parts(line.available, sign: .never).text,
      remaining: LedgerWebAmount(format.parts(remaining, sign: .never).text, tone: line.isOver ? .negative : .plain),
      fraction: line.fraction)
  }

  private static func entry(from line: OverviewModel.RecentLine, _ context: Context) -> LedgerWebEntry {
    LedgerWebEntry(
      title: line.title, detail: line.detail,
      amount: LedgerWebAmount(context.formatter.parts(line.amount, sign: line.sign).text, tone: line.isIncome ? .positive : .plain))
  }

  private static func amountText(_ value: ExactDecimal, unit: String, _ context: Context) -> String {
    (try? CurrencyAmount(unitCode: unit, amount: value)).map { context.formatter.parts($0, sign: .never).text } ?? ""
  }

  static func iso(_ date: SourceLocalDate) -> String {
    String(format: "%04d-%02d-%02d", date.year, date.month, date.day)
  }

  static func date(_ text: String) -> SourceLocalDate? {
    let parts = text.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return try? SourceLocalDate(year: parts[0], month: parts[1], day: parts[2])
  }
}
