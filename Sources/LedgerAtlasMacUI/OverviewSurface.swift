import Charts
import LedgerCore
import LedgerStore
import SwiftUI

/// The first screen once a ledger is open: net worth and how it moved across the top, then
/// where this month's money went, the latest entries, budgets and six months of cash flow.
/// Each chart has a spoken summary, and every figure also appears as text.
struct OverviewSurface: View {
  let snapshot: LedgerStore.LedgerReadSnapshot?
  /// `LedgerJourney.snapshotGeneration`: moves on every new snapshot, including another ledger.
  let generation: Int
  let settings: LedgerProductSettings
  /// The person's calendar day; a new one rebuilds the figures, as entries fall due.
  let today: SourceLocalDate
  /// Nil while exchange rates are off.
  var rates: LedgerExchangeRates? = nil
  let show: (AppDestination) -> Void
  /// When the ledger was last backed up, once it is time to again (#289); nil otherwise.
  var backupDue: String? = nil
  var backupLater: () -> Void = {}

  @State private var model: OverviewModel?
  /// The card link that has keyboard focus. A ScrollView does not follow focus by itself
  /// (a List does), so Tab would land on a link below the fold; this scrolls to it.
  @FocusState private var focusedLink: OverviewLink?
  @Environment(\.ledgerFormatter) private var formatter

  /// Nothing to draw: no zeros and flat charts, only what this ledger needs next.
  private var isBlank: Bool {
    snapshot.map { $0.transactions.isEmpty } ?? false
  }

  var body: some View {
    if isBlank, let snapshot, snapshot.undisplayedImportedEventCount > 0 {
      LedgerEmptyState.undisplayedImport
        .ledgerCanvas()
        .navigationTitle("Overview")
    } else if isBlank {
      LedgerEmptyState(
        "Your ledger is ready", systemImage: "sparkles",
        message: snapshot?.accounts.isEmpty == false
          ? "Your accounts are set up. Add the first entry and your net worth, spending and cash flow appear here."
          : "Add the accounts you use, then your first entry. Your net worth, spending and cash flow appear here."
      ) {
        if snapshot?.accounts.isEmpty == false {
          Button("Open Transactions") { show(.ledger) }.buttonStyle(LedgerPrimaryButtonStyle())
        } else {
          Button("Set up accounts") { show(.accounts) }.buttonStyle(LedgerPrimaryButtonStyle())
        }
        Button("Get Started") { show(.onboarding) }.buttonStyle(LedgerSecondaryButtonStyle())
      }
      .ledgerCanvas()
      .navigationTitle("Overview")
    } else {
      dashboard
    }
  }

  private var dashboard: some View {
    ScrollViewReader { proxy in
    ScrollView {
      if let model {
        VStack(spacing: LedgerTheme.Space.xxl) {
          if let backupDue { backupNotice(backupDue) }
          NetWorthHero(model: model, rates: rates, monthPhrase: phrase(model))
          // Three columns from about 890 pt of content width, two from about 630, else one.
          ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: LedgerTheme.Space.l) {
              spendingCard(model).frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity)
              recentCard(model).frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity)
              sideColumn(model).frame(width: 260)
            }
            // Each short card stacks under a tall one, so neither column ends in a gap.
            HStack(alignment: .top, spacing: LedgerTheme.Space.l) {
              VStack(spacing: LedgerTheme.Space.l) {
                spendingCard(model)
                if model.budgets.isEmpty { CashFlowCard(model: model) } else { budgetsCard(model) }
              }
              .frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity)
              VStack(spacing: LedgerTheme.Space.l) {
                recentCard(model)
                if !model.budgets.isEmpty { CashFlowCard(model: model) }
              }
              .frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity)
            }
            VStack(spacing: LedgerTheme.Space.l) {
              spendingCard(model)
              recentCard(model)
              sideColumn(model)
            }
          }
        }
        .padding(LedgerTheme.Space.xxl)
      } else if snapshot != nil {
        ProgressView("Adding up your ledger…")
          .frame(maxWidth: .infinity)
          .padding(LedgerTheme.Space.xxxl)
      }
    }
    .onChange(of: focusedLink) { _, link in
      if let link { proxy.scrollTo(link, anchor: .center) }
    }
    }
    .ledgerCanvas()
    .navigationTitle("Overview")
    .navigationSubtitle(model.map { formatter.monthTitle($0.month.period.start) } ?? "")
    .task(id: snapshotKey) {
      guard let snapshot else {
        model = nil
        return
      }
      let today = today
      let rule = settings.periodRule
      let built = await Task.detached(priority: .userInitiated) {
        try? OverviewModel(snapshot: snapshot, today: today, rule: rule)
      }.value
      guard !Task.isCancelled else { return }
      model = built
    }
  }

  /// Changes with every new snapshot (an edit, or another ledger) and when settings move the
  /// period.
  private var snapshotKey: Int {
    var hasher = Hasher()
    hasher.combine(generation)
    hasher.combine(snapshot == nil)
    hasher.combine(settings.periodRule)
    hasher.combine(today)
    return hasher.finalize()
  }

  /// The ledger is one file on this Mac, so a month without a copy of it is worth a line.
  private func backupNotice(_ last: String) -> some View {
    HStack(spacing: LedgerTheme.Space.m) {
      Image(systemName: "externaldrive")
        .foregroundStyle(LedgerTheme.inkSecondary)
        .accessibilityHidden(true)
      Text("\(last) This ledger is only on this Mac, so a copy on another disk keeps it safe.")
        .font(LedgerTheme.Typeface.secondary)
        .foregroundStyle(LedgerTheme.ink)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: LedgerTheme.Space.s)
      Button("Back up…") { show(.backupRestore) }
        .buttonStyle(LedgerSecondaryButtonStyle())
      Button("Later", action: backupLater)
        .buttonStyle(LedgerSecondaryButtonStyle())
        .help("Asks again in a week")
    }
    .ledgerCard(padding: LedgerTheme.Space.m)
    .accessibilityElement(children: .contain)
  }

  // MARK: Columns

  private func phrase(_ model: OverviewModel) -> String {
    OverviewWording.phrase(for: model.month.period, today: today, formatter: formatter)
  }

  private func spendingCard(_ model: OverviewModel) -> some View {
    SpendingCard(model: model, monthPhrase: phrase(model), focus: $focusedLink) { show(.insights) }
  }

  private func recentCard(_ model: OverviewModel) -> some View {
    RecentCard(lines: model.recent, focus: $focusedLink) { show(.ledger) }
  }

  private func budgetsCard(_ model: OverviewModel) -> some View {
    BudgetsCard(lines: Array(model.budgets.prefix(4)), focus: $focusedLink) { show(.budgets) }
  }

  /// Budgets over cash flow: the third column, or the end of the single one.
  private func sideColumn(_ model: OverviewModel) -> some View {
    VStack(spacing: LedgerTheme.Space.l) {
      if !model.budgets.isEmpty { budgetsCard(model) }
      CashFlowCard(model: model)
    }
  }
}

/// The "see all" links in the card headers.
enum OverviewLink: Hashable {
  case insights, budgets, transactions
  case category(String)
  case budget(String)
  case entry(String)
}

/// A card header's "see all" link: named for VoiceOver and Full Keyboard Access, and
/// scrolled into view when Tab reaches it.
private struct OverviewCardLink: View {
  let title: String
  let spokenName: String
  let hint: String
  let link: OverviewLink
  var focus: FocusState<OverviewLink?>.Binding
  let action: () -> Void

  var body: some View {
    Button(title, action: action)
      .buttonStyle(LedgerLinkButtonStyle())
      .focused(focus, equals: link)
      .id(link)
      .accessibilityLabel(spokenName)
      .accessibilityHint(hint)
  }
}

// MARK: - Net worth

/// The months the net worth chart shows.
private enum NetWorthRange: Int, CaseIterable, Identifiable {
  case threeMonths = 3
  case sixMonths = 6
  case year = 12

  var id: Int { rawValue }
  var title: String {
    switch self {
    case .threeMonths: "3M"
    case .sixMonths: "6M"
    case .year: "1Y"
    }
  }
  var spokenName: String {
    switch self {
    case .threeMonths: "3 months"
    case .sixMonths: "6 months"
    case .year: "1 year"
    }
  }
}

/// The top of the Overview: net worth as the screen's one hero figure, how it moved, and the
/// month's money in, spending and what was kept. It sits straight on the window backdrop, with
/// no card around it (DESIGN.md, "One hero per screen").
private struct NetWorthHero: View {
  let model: OverviewModel
  let rates: LedgerExchangeRates?
  /// "this month", or "in October" when the latest entries are from another month.
  let monthPhrase: String
  @State private var chosenRange: NetWorthRange = .year
  @Environment(\.ledgerReduceMotion) private var reduceMotion
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let history = OverviewWording.drawn(model.history)
    let ranges = OverviewWording.ranges(NetWorthRange.allCases.map(\.rawValue), months: history.count)
      .compactMap(NetWorthRange.init)
    let range = ranges.contains(chosenRange) ? chosenRange : ranges.last ?? .year
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      HStack(alignment: .bottom, spacing: LedgerTheme.Space.l) {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
          Text("Net worth")
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .accessibilityAddTraits(.isHeader)
          // A figure too long for the column (crores in a narrow window) steps down a size
          // instead of running off the edge.
          ViewThatFits(in: .horizontal) {
            MoneyText(model.netWorth, size: .hero, negativeIsAlert: true)
            MoneyText(model.netWorth, size: .large, negativeIsAlert: true)
          }
          if let change = model.monthChange, change.amount.isPositive || change.amount.isNegative {
            HStack(spacing: LedgerTheme.Space.xs) {
              Image(systemName: change.amount.isNegative ? "arrow.down.right" : "arrow.up.right")
                .accessibilityHidden(true)
              MoneyText(change, size: .small, sign: .always, tone: .automatic, negativeIsAlert: true)
              Text(monthPhrase).foregroundStyle(LedgerTheme.inkSecondary)
            }
            // Plain text, no chip behind it: a fill here would sit on the backdrop's colour
            // field, where only the text colours themselves are checked for contrast.
            .font(LedgerTheme.Typeface.secondary)
          }
          if model.hasLaterEntries {
            Text("Entries dated after today aren't counted yet.")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
          if let notCounted = OverviewWording.notCounted(model.otherUnits) {
            Text(notCounted)
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
          if let all = OverviewWording.withOtherCurrencies(
            model, rates: rates, formatter: formatter)
          {
            Text(all)
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: LedgerTheme.Space.s)
        // One range would be a switch with nothing to switch to.
        if ranges.count > 1 {
          Picker("Chart range", selection: Binding(get: { range }, set: { chosenRange = $0 })) {
            ForEach(ranges) { option in
              Text(option.title).accessibilityLabel(option.spokenName).tag(option)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .fixedSize()
          .accessibilityLabel("Net worth chart range")
        }
      }
      NetWorthChart(points: Array(history.suffix(range.rawValue)), unitCode: model.unitCode)
        .frame(height: 220)
        .animation(MotionPolicy.valueAnimation(reduceMotion: reduceMotion), value: range)
      Divider().overlay(LedgerTheme.hairlineSoft)
      HStack(alignment: .top, spacing: 0) {
        figure(
          "Money in", model.month.statistics.income, sign: .always, positive: true,
          detail: Self.entries(model.month.statistics.incomeCount))
        Divider().frame(height: 52)
        figure(
          "Spending", model.month.statistics.expense, sign: .never, positive: false,
          detail: Self.entries(model.month.statistics.expenseCount))
        Divider().frame(height: 52)
        figure(
          "Saved", model.month.statistics.net, sign: .always, positive: false,
          detail: Self.savedDetail(model.month.statistics))
      }
    }
    .padding(.horizontal, LedgerTheme.Space.xs)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func figure(
    _ label: String, _ value: ExactDecimal, sign: LedgerDisplayFormatter.SignStyle, positive: Bool,
    detail: String
  ) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text(label).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      if let amount = try? CurrencyAmount(unitCode: model.unitCode, amount: value) {
        MoneyText(amount, size: .figure, sign: sign, tone: positive ? .automatic : .neutral)
      }
      Text(detail).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, LedgerTheme.Space.m)
    .accessibilityElement(children: .combine)
  }

  static func entries(_ count: Int) -> String {
    count == 1 ? "1 entry" : "\(count) entries"
  }

  /// What "Saved" means next to money in: the share kept, or that the month ran over.
  static func savedDetail(_ statistics: LedgerPeriodStatistics) -> String {
    let income = OverviewModel.double(statistics.income)
    let net = OverviewModel.double(statistics.net)
    guard income > 0 else { return net < 0 ? "No money in yet" : "Nothing in or out yet" }
    guard net >= 0 else { return "Spent more than came in" }
    return "\((net / income).formatted(.percent.precision(.fractionLength(0)))) of money in"
  }
}

/// Net worth month by month. Moving the pointer over the chart picks a month and shows its
/// closing figure; VoiceOver gets the whole run as one sentence.
private struct NetWorthChart: View {
  let points: [OverviewModel.NetWorthPoint]
  let unitCode: String
  /// The month label under the pointer, nil when the pointer is elsewhere.
  @State private var selection: String?
  @Environment(\.ledgerFormatter) private var formatter

  private var selected: OverviewModel.NetWorthPoint? {
    guard let selection else { return nil }
    return points.first { formatter.shortMonth($0.month) == selection }
  }

  var body: some View {
    Chart {
      ForEach(points) { point in
        AreaMark(
          x: .value("Month", formatter.shortMonth(point.month)),
          y: .value("Net worth", OverviewModel.double(point.value))
        )
        .foregroundStyle(
          LinearGradient(colors: [LedgerTheme.accentSoft, .clear], startPoint: .top, endPoint: .bottom))
        .interpolationMethod(.monotone)
        LineMark(
          x: .value("Month", formatter.shortMonth(point.month)),
          y: .value("Net worth", OverviewModel.double(point.value))
        )
        .foregroundStyle(LedgerTheme.accent)
        .lineStyle(StrokeStyle(lineWidth: 2.25, lineCap: .round))
        .interpolationMethod(.monotone)
        if selected == nil, point.id == points.last?.id {
          PointMark(
            x: .value("Month", formatter.shortMonth(point.month)),
            y: .value("Net worth", OverviewModel.double(point.value))
          )
          .foregroundStyle(LedgerTheme.accent)
          .symbolSize(40)
        }
      }
      if let selected {
        RuleMark(x: .value("Month", formatter.shortMonth(selected.month)))
          .foregroundStyle(LedgerTheme.hairline)
          .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
          .annotation(
            position: .top, spacing: 0,
            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
          ) {
            readout(selected)
          }
        PointMark(
          x: .value("Month", formatter.shortMonth(selected.month)),
          y: .value("Net worth", OverviewModel.double(selected.value))
        )
        .foregroundStyle(LedgerTheme.accent)
        .symbolSize(70)
      }
    }
    .chartXSelection(value: $selection)
    // Net worth rarely sits near zero, so the scale follows the figures: the line shows how
    // it moved, and the axis labels say where it is.
    .chartYScale(domain: .automatic(includesZero: false))
    .chartYAxis {
      AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine().foregroundStyle(LedgerTheme.hairlineSoft)
        AxisValueLabel {
          if let number = value.as(Double.self) {
            Text(formatter.compactAxis(number, unitCode: unitCode))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
        }
      }
    }
    .chartXAxis {
      AxisMarks { _ in
        AxisValueLabel().font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Net worth over the last \(points.count) months")
    .accessibilityValue(summary)
  }

  /// The figure for the month under the pointer: a small solid card, so it stays sharp over
  /// the line and the backdrop.
  private func readout(_ point: OverviewModel.NetWorthPoint) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text(formatter.monthTitle(point.month))
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
      if let amount = try? CurrencyAmount(unitCode: unitCode, amount: point.value) {
        MoneyText(amount, size: .row, negativeIsAlert: true)
      }
    }
    .modifier(LedgerChartReadout())
  }

  private var summary: String {
    guard let first = points.first, let last = points.last,
      let start = try? CurrencyAmount(unitCode: unitCode, amount: first.value),
      let end = try? CurrencyAmount(unitCode: unitCode, amount: last.value)
    else { return "No data" }
    return
      "From \(formatter.parts(start).text) in \(formatter.shortMonth(first.month)) to \(formatter.parts(end).text) in \(formatter.shortMonth(last.month))"
  }
}

// MARK: - Cash flow

private struct CashFlowCard: View {
  let model: OverviewModel
  @Environment(\.ledgerFormatter) private var formatter

  private struct Bar: Identifiable {
    let month: String
    let series: String
    let value: Double
    let isCurrent: Bool
    var id: String { month + series }
  }

  private var bars: [Bar] {
    let last = model.month.trend.last?.id
    return model.month.trend.flatMap { point in
      [
        Bar(
          month: formatter.shortMonth(point.period.start), series: "Money in",
          value: OverviewModel.double(point.income), isCurrent: point.id == last),
        Bar(
          month: formatter.shortMonth(point.period.start), series: "Spending",
          value: OverviewModel.double(point.expense), isCurrent: point.id == last),
      ]
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Cash flow") { Text(ledgerCount(model.month.trend.count, "month", "months")) }
      HStack(spacing: LedgerTheme.Space.l) {
        key("Money in", LedgerTheme.positive)
        key("Spending", LedgerTheme.ink)
      }
      Chart(bars) { bar in
        BarMark(
          x: .value("Month", bar.month), y: .value("Amount", bar.value), width: .ratio(0.7)
        )
        .position(by: .value("Series", bar.series))
        .foregroundStyle(color(bar))
        .cornerRadius(2.5)
      }
      .chartLegend(.hidden)
      .chartYAxis(.hidden)
      .chartXAxis {
        AxisMarks { _ in
          AxisValueLabel().font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
        }
      }
      .frame(height: 120)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Cash flow, last six months")
      .accessibilityValue(summary)
    }
    .ledgerCard()
  }

  private func color(_ bar: Bar) -> Color {
    switch (bar.series == "Money in", bar.isCurrent) {
    case (true, true): LedgerTheme.positive
    case (true, false): LedgerTheme.positiveSoft
    case (false, true): LedgerTheme.ink
    case (false, false): LedgerTheme.inkSoft
    }
  }

  private func key(_ title: String, _ color: Color) -> some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      LedgerColorKey(color)
      Text(title).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
    }
  }

  private var summary: String {
    model.month.trend.compactMap { point -> String? in
      guard let income = try? CurrencyAmount(unitCode: model.unitCode, amount: point.income),
        let expense = try? CurrencyAmount(unitCode: model.unitCode, amount: point.expense)
      else { return nil }
      return
        "\(formatter.shortMonth(point.period.start)): in \(formatter.parts(income).text), spent \(formatter.parts(expense).text)"
    }.joined(separator: ". ")
  }
}

// MARK: - Spending

private struct SpendingCard: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let model: OverviewModel
  let monthPhrase: String
  var focus: FocusState<OverviewLink?>.Binding
  let showAll: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Where it went") {
        OverviewCardLink(
          title: "Insights", spokenName: "Open Insights",
          hint: "Shows every category on the Insights screen.", link: .insights, focus: focus,
          action: showAll)
      }
      if model.spending.isEmpty {
        Text("No spending \(monthPhrase).")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      ForEach(model.spending) { line in
        // The same tile a category has on every other screen: its symbol in its colour.
        LedgerEntriesLink(
          request: line.id == LedgerPeriodStatistics.uncategorizedID
            ? nil : LedgerEntriesRequest(categoryID: line.id, day: model.month.period.start),
          hint: "Shows these entries on the Transactions screen."
        ) {
          HStack(spacing: LedgerTheme.Space.m) {
            LedgerIconTile(
              .symbol(LedgerCategorySymbol.name(for: line.name, kind: .expense)),
              swatch: colours.swatch(for: line.name))
            VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
              HStack(spacing: LedgerTheme.Space.s) {
                Text(line.name).font(LedgerTheme.Typeface.body).foregroundStyle(LedgerTheme.ink).lineLimit(1)
                Spacer(minLength: LedgerTheme.Space.s)
                if let amount = try? CurrencyAmount(unitCode: model.unitCode, amount: line.amount) {
                  MoneyText(amount, size: .small, sign: .never, tone: .neutral)
                }
              }
              LedgerProgressTrack(
                fraction: line.share, tint: colours.color(for: line.name), height: 4)
            }
            Text(line.share.formatted(.percent.precision(.fractionLength(0))))
              .font(LedgerTheme.Typeface.caption)
              .monospacedDigit()
              .foregroundStyle(LedgerTheme.inkTertiary)
              .frame(minWidth: 36, alignment: .trailing)
          }
          .accessibilityElement(children: .combine)
        }
        .focused(focus, equals: .category(line.id))
        .id(OverviewLink.category(line.id))
      }
    }
    .ledgerCard()
  }
}

// MARK: - Budgets

private struct BudgetsCard: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let lines: [OverviewModel.BudgetLine]
  var focus: FocusState<OverviewLink?>.Binding
  let showAll: () -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Budgets") {
        OverviewCardLink(
          title: "All budgets", spokenName: "All budgets", hint: "Shows the Budgets screen.",
          link: .budgets, focus: focus, action: showAll)
      }
      // The budget closest to its limit leads, as a ring with what is left; the rest follow
      // as thin tracks.
      if let lead = lines.first {
        LedgerEntriesLink(request: request(lead), hint: Self.linkHint) {
          HStack(spacing: LedgerTheme.Space.m) {
            LedgerProgressRing(
              fraction: lead.fraction, tint: colours.color(for: lead.category))
            VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
              Text(lead.name).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
                .lineLimit(1)
              HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.xs) {
                MoneyText(lead.remaining, size: .figure, sign: .never, tone: .neutral)
                Text(lead.isOver ? "over" : "left")
                  .font(LedgerTheme.Typeface.secondary)
                  .foregroundStyle(lead.isOver ? LedgerTheme.negative : LedgerTheme.inkSecondary)
              }
              Text(spentOfAvailable(lead))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
            }
          }
          .accessibilityElement(children: .combine)
        }
        .focused(focus, equals: .budget(lead.id))
        .id(OverviewLink.budget(lead.id))
      }
      ForEach(lines.dropFirst()) { line in
        LedgerEntriesLink(request: request(line), hint: Self.linkHint) {
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
              Text(line.name).font(LedgerTheme.Typeface.body).foregroundStyle(LedgerTheme.ink).lineLimit(1)
              Spacer(minLength: LedgerTheme.Space.s)
              Text(status(line))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(line.isOver ? LedgerTheme.negative : LedgerTheme.inkTertiary)
            }
            LedgerProgressTrack(
              fraction: line.fraction, tint: colours.color(for: line.category), height: 6)
          }
          .accessibilityElement(children: .combine)
        }
        .focused(focus, equals: .budget(line.id))
        .id(OverviewLink.budget(line.id))
      }
    }
    .ledgerCard()
  }

  private static let linkHint = "Shows the budget's entries on the Transactions screen."

  private func request(_ line: OverviewModel.BudgetLine) -> LedgerEntriesRequest {
    .init(categoryID: line.categoryID, dates: line.dates)
  }

  private func spentOfAvailable(_ line: OverviewModel.BudgetLine) -> String {
    "\(formatter.parts(line.spent, sign: .never).text) of \(formatter.parts(line.available, sign: .never).text) spent"
  }

  private func status(_ line: OverviewModel.BudgetLine) -> String {
    let spent = formatter.parts(line.spent, sign: .never).text
    let available = formatter.parts(line.available, sign: .never).text
    if line.isOver {
      return "\(spent) of \(available), over by \(formatter.parts(line.remaining, sign: .never).text)"
    }
    return "\(spent) of \(available)"
  }
}

// MARK: - Recent

private struct RecentCard: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let lines: [OverviewModel.RecentLine]
  var focus: FocusState<OverviewLink?>.Binding
  let showAll: () -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      LedgerCardHeader("Recent") {
        OverviewCardLink(
          title: "All transactions", spokenName: "All transactions",
          hint: "Shows the Transactions screen.", link: .transactions, focus: focus, action: showAll)
      }
      if lines.isEmpty {
        Text("No transactions yet.")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      ForEach(lines) { line in
        LedgerEntriesLink(
          request: LedgerEntriesRequest(entryID: line.id), hint: "Shows it on the Transactions screen."
        ) {
          HStack(spacing: LedgerTheme.Space.m) {
            LedgerIconTile(
              .symbol(LedgerCategorySymbol.name(for: line.category, kind: line.kind)),
              swatch: colours.swatch(for: line.category, isMoneyIn: line.kind == .income || line.isRefund))
            VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
              Text(line.title).font(LedgerTheme.Typeface.body).foregroundStyle(LedgerTheme.ink).lineLimit(1)
              Text(line.detail).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: LedgerTheme.Space.s)
            VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
              MoneyText(line.amount, size: .row, sign: line.sign)
              Text(formatter.date(line.day, style: .medium))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
            }
          }
          .frame(minHeight: LedgerTheme.Metrics.tableRow)
          .accessibilityElement(children: .combine)
        }
        .focused(focus, equals: .entry(line.id))
        .id(OverviewLink.entry(line.id))
        if line.id != lines.last?.id { Divider().overlay(LedgerTheme.hairlineSoft) }
      }
    }
    .ledgerCard()
  }
}
