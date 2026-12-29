import LedgerCore
import SwiftUI

/// The top of Transactions: which month is on show, what was spent in it, how that compares with
/// the month before, and a bar for each day. It sits straight on the backdrop.
struct TransactionPeriodHeader: View {
  enum Period: Equatable {
    case month(LedgerBrowseMonth)
    case allTime
    /// A search or a review list, which looks at every month.
    case results
  }

  let period: Period
  let totals: [LedgerBrowseTotal]
  /// The days with entries of the month on show.
  let days: [LedgerBrowseDay]
  let comparison: String?
  /// The months with entries, for the menu.
  let months: [LedgerBrowseMonthSummary]
  let showsBars: Bool
  /// Smaller figures, for a short window or beside the calendar.
  let isCompact: Bool
  @Binding var selectedDay: SourceLocalDate?
  let showMonth: (LedgerBrowseMonth) -> Void
  let showAllTime: () -> Void

  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerToday) private var today
  @Environment(\.ledgerMonthStartDay) private var startDay
  @State private var pointedDay: SourceLocalDate?

  private var month: LedgerBrowseMonth? {
    if case .month(let month) = period { return month }
    return nil
  }

  /// The month today is in.
  private var current: LedgerBrowseMonth? {
    today.map { LedgerBrowseMonth(containing: $0, startDay: startDay) }
  }

  private var unit: String? {
    TransactionPresentation.leadingUnit(days: days, months: months, totals: totals)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      navigation
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .bottom, spacing: LedgerTheme.Space.xxl) {
          // First pick of the width: a spacer here would be offered half of it.
          figures(.all).frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
          if let month, showsBars { bars(month).frame(width: 300) }
        }
        figures(.all)
        figures(.withoutNet)
        figures(.spendingOnly)
      }
    }
  }

  // MARK: Which month

  private var navigation: some View {
    HStack(spacing: LedgerTheme.Space.s) {
      if let month {
        step("Previous month", symbol: "chevron.left", to: month, offset: -1, key: "[")
      }
      periodMenu
      if let month {
        step("Next month", symbol: "chevron.right", to: month, offset: 1, key: "]")
      }
      Spacer(minLength: LedgerTheme.Space.s)
      if let selectedDay {
        Button("Show whole month") { self.selectedDay = nil }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityLabel(
            "Show whole month, not only \(formatter.date(selectedDay, style: .long))")
      }
      if let current, let month, month != current {
        Button("This month") { showMonth(current) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .help("Go to \(formatter.monthTitle(current))")
      }
    }
  }

  private var periodMenu: some View {
    Menu {
      if let current {
        Button("This month") { showMonth(current) }
      }
      Button("All time", action: showAllTime)
      Divider()
      ForEach(years, id: \.self) { year in
        Menu(String(year)) {
          ForEach(months.filter { $0.month.year == year }) { summary in
            Button(formatter.monthTitle(summary.month)) { showMonth(summary.month) }
          }
        }
      }
    } label: {
      HStack(spacing: LedgerTheme.Space.xs) {
        Text(title).font(LedgerTheme.Typeface.cardTitle)
        Image(systemName: "chevron.down").font(LedgerTheme.Typeface.captionEmphasis)
      }
      .foregroundStyle(LedgerTheme.ink)
      .contentShape(.rect)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("Choose another month, or all time")
    .accessibilityLabel("Period")
    .accessibilityValue(title)
  }

  private var years: [Int] {
    var seen = Set<Int>()
    return months.map(\.month.year).filter { seen.insert($0).inserted }
  }

  private var title: String {
    switch period {
    case .month(let month): formatter.monthTitle(month)
    case .allTime: "All time"
    case .results: "Results from all time"
    }
  }

  private func step(
    _ label: String, symbol: String, to month: LedgerBrowseMonth, offset: Int, key: KeyEquivalent
  ) -> some View {
    let target = LedgerMonthGrid.month(month, movedBy: offset)
    return Button {
      if let target { showMonth(target) }
    } label: {
      Image(systemName: symbol)
    }
    .buttonStyle(LedgerSecondaryButtonStyle())
    .disabled(target == nil)
    .keyboardShortcut(key, modifiers: .command)
    .accessibilityLabel(label)
    .help(label)
  }

  // MARK: Figures

  /// How many figures there is room for.
  private enum Figures { case all, withoutNet, spendingOnly }

  @ViewBuilder private func figures(_ shown: Figures) -> some View {
    let lead = totals.first { $0.unitCode == unit }
    let others = totals.filter { $0.unitCode != unit }
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
      if let lead, let figures = LedgerBrowseList.summaryFigures(lead) {
        HStack(alignment: .lastTextBaseline, spacing: LedgerTheme.Space.xxl) {
          LedgerSummaryFigure(
            "Spending",
            MoneyText(
              figures.expense, size: isCompact || shown != .all ? .large : .hero,
              sign: .negativeOnly,
              tone: .neutral))
          if shown != .spendingOnly {
            LedgerSummaryFigure("Money in", MoneyText(figures.income, size: .row, sign: .always))
          }
          if shown == .all {
            LedgerSummaryFigure("Net", MoneyText(figures.net, size: .row, sign: .always))
          }
        }
        .accessibilityElement(children: .combine)
      } else if !totals.isEmpty {
        quiet(LedgerBrowseList.describe(totals, formatter: formatter))
      }
      if !others.isEmpty, lead != nil {
        quiet(
          "Also " + LedgerBrowseList.describe(others, formatter: formatter, omittingZero: true),
          lines: nil
        )
        .modifier(KeepsToGivenWidth())
      }
      if let comparison { quiet(comparison).modifier(KeepsToGivenWidth()) }
    }
  }

  private func quiet(_ text: String, lines: Int? = 1) -> some View {
    Text(text)
      .font(LedgerTheme.Typeface.caption)
      .monospacedDigit()
      .foregroundStyle(LedgerTheme.inkSecondary)
      .lineLimit(lines)
  }

  /// A line under the figures takes the width there is and doesn't ask for more, so a long one
  /// never costs the header a figure or the bars. Other currencies wrap instead of being cut.
  private struct KeepsToGivenWidth: ViewModifier {
    func body(content: Content) -> some View {
      content.frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
  }

  // MARK: Bars

  /// Spending by day. Pressing a day shows only that day. VoiceOver reads each day with entries;
  /// the keyboard reaches single days in Calendar.
  private func bars(_ month: LedgerBrowseMonth) -> some View {
    let dates = month.dates
    let shares = TransactionPresentation.dailyShares(month, days: days, unitCode: unit)
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
      GeometryReader { proxy in
        let slot = proxy.size.width / CGFloat(max(shares.count, 1))
        HStack(alignment: .bottom, spacing: 0) {
          ForEach(Array(shares.enumerated()), id: \.offset) { index, share in
            bar(dates[index], share: share, slot: slot, height: proxy.size.height)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .contentShape(.rect)
        .onContinuousHover { phase in
          switch phase {
          case .active(let point): pointedDay = Self.day(at: point.x, slot: slot, in: dates)
          case .ended: pointedDay = nil
          }
        }
        .onTapGesture { point in
          guard let date = Self.day(at: point.x, slot: slot, in: dates),
            days.contains(where: { $0.date == date })
          else { return }
          pick(date)
        }
      }
      .frame(height: isCompact ? 32 : 56)
      Text(caption)
        .font(LedgerTheme.Typeface.caption)
        .monospacedDigit()
        .foregroundStyle(LedgerTheme.inkSecondary)
        .lineLimit(1)
        .accessibilityHidden(true)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Spending by day")
  }

  /// One day's bar, over the whole height the bars have. A day with entries is a button for
  /// VoiceOver; the mouse is read by all bars together, so the gaps between them count too.
  private func bar(_ date: SourceLocalDate, share: Double, slot: CGFloat, height: CGFloat)
    -> some View
  {
    let day = days.first { $0.date == date }
    let isSelected = selectedDay == date
    return UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
      .fill(colour(of: date))
      .frame(width: max(2, slot - 3), height: max(2, height * share))
      .frame(width: slot, height: height, alignment: .bottom)
      .accessibilityElement()
      .accessibilityLabel(day.map(spoken) ?? "")
      .accessibilityHint(isSelected ? "Shows the whole month." : "Shows only this day.")
      .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction { pick(date) }
      .accessibilityHidden(day == nil)
  }

  private func pick(_ date: SourceLocalDate) {
    selectedDay = selectedDay == date ? nil : date
  }

  /// The day and what was spent on it, as the line under the bars says it.
  private func spoken(_ day: LedgerBrowseDay) -> String {
    let money = LedgerBrowseList.describe(day.totals, formatter: formatter, omittingZero: true)
    return [formatter.dayTitle(day.date, today: today), money].filter { !$0.isEmpty }
      .joined(separator: " · ")
  }

  private func colour(of day: SourceLocalDate) -> Color {
    if day == selectedDay || (selectedDay == nil && day == pointedDay) {
      return LedgerTheme.accent
    }
    return LedgerTheme.inkSoft
  }

  static func day(at x: CGFloat, slot: CGFloat, in dates: [SourceLocalDate]) -> SourceLocalDate? {
    guard slot > 0, x >= 0 else { return nil }
    let index = Int(x / slot)
    return index < dates.count ? dates[index] : nil
  }

  private var caption: String {
    guard let date = pointedDay ?? selectedDay else { return "Spending by day" }
    return days.first { $0.date == date }.map(spoken)
      ?? "\(formatter.dayTitle(date, today: today)) · nothing"
  }
}

/// Transactions by month: a row for each, with what was spent, what came in and what was left.
/// Pressing one opens it.
struct TransactionMonthsList: View {
  let months: [LedgerBrowseMonthSummary]
  /// Room for money in and net beside the spending.
  let isWide: Bool
  let show: (LedgerBrowseMonth) -> Void
  @Environment(\.ledgerFormatter) private var formatter

  private struct Year: Identifiable {
    let id: Int
    let months: [LedgerBrowseMonthSummary]
  }

  private var years: [Year] {
    var result: [Year] = []
    var start = 0
    for index in months.indices
    where index + 1 == months.count || months[index + 1].month.year != months[index].month.year {
      result.append(Year(id: months[index].month.year, months: Array(months[start...index])))
      start = index + 1
    }
    return result
  }

  private func spent(_ summary: LedgerBrowseMonthSummary, _ unit: String?) -> Double {
    summary.totals.first { $0.unitCode == unit }?.expense.map(OverviewModel.double) ?? 0
  }

  var body: some View {
    // The bars compare months in the currency most of them use.
    let unit = TransactionPresentation.mostUsedUnit(months)
    let largest = months.map { spent($0, unit) }.max() ?? 0
    List {
      ForEach(years) { year in
        Section {
          ForEach(year.months) { summary in
            Button {
              show(summary.month)
            } label: {
              row(summary, unit: unit, share: largest > 0 ? spent(summary, unit) / largest : 0)
            }
            .buttonStyle(.plain)
            .ledgerHoverHighlight(outset: LedgerTheme.Space.xs)
            .accessibilityLabel(spoken(summary))
            .accessibilityHint("Opens this month.")
          }
        } header: {
          Text(String(year.id))
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .accessibilityAddTraits(.isHeader)
            .ledgerPinnedHeader()
        }
      }
    }
    .scrollContentBackground(.hidden)
  }

  private func lead(_ summary: LedgerBrowseMonthSummary, unit: String?) -> LedgerBrowseTotal? {
    summary.totals.first { $0.unitCode == unit } ?? summary.totals.first
  }

  /// "12 transactions · also Out $40.00".
  private func detail(_ summary: LedgerBrowseMonthSummary, unit: String?) -> String {
    let lead = lead(summary, unit: unit)
    let others = LedgerBrowseList.describe(
      summary.totals.filter { $0 != lead }, formatter: formatter, omittingZero: true)
    return ledgerCount(summary.count, "transaction", "transactions")
      + (others.isEmpty ? "" : " · also \(others)")
  }

  private func row(_ summary: LedgerBrowseMonthSummary, unit: String?, share: Double) -> some View {
    let figures = lead(summary, unit: unit).flatMap { LedgerBrowseList.summaryFigures($0) }
    return HStack(spacing: LedgerTheme.Space.l) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(formatter.monthTitle(summary.month))
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
        Text(detail(summary, unit: unit))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      .lineLimit(1)
      // A month named by its two dates is longer; the bars still start under each other.
      .frame(minWidth: summary.month.startDay == 1 ? 150 : 190, alignment: .leading)
      LedgerProgressTrack(fraction: share, tint: LedgerTheme.inkSecondary)
        .frame(minWidth: 40)
      if let figures {
        LedgerSummaryFigure(
          "Spending", MoneyText(figures.expense, size: .row, sign: .negativeOnly, tone: .neutral)
        )
        .frame(width: 130, alignment: .leading)
        if isWide {
          LedgerSummaryFigure("Money in", MoneyText(figures.income, size: .row, sign: .always))
            .frame(width: 130, alignment: .leading)
          LedgerSummaryFigure("Net", MoneyText(figures.net, size: .row, sign: .always))
            .frame(width: 130, alignment: .leading)
        }
      }
      Image(systemName: "chevron.right")
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.inkTertiary)
        .accessibilityHidden(true)
    }
    .frame(minHeight: LedgerTheme.Metrics.tableRow)
    .contentShape(.rect)
  }

  private func spoken(_ summary: LedgerBrowseMonthSummary) -> String {
    let money = LedgerBrowseList.describe(summary.totals, formatter: formatter, omittingZero: true)
    return [
      formatter.monthTitle(summary.month),
      ledgerCount(summary.count, "transaction", "transactions"),
      formatter.hidesAmounts ? LedgerDisplayFormatter.hiddenAmountLabel : money,
    ].filter { !$0.isEmpty }.joined(separator: ", ")
  }
}
