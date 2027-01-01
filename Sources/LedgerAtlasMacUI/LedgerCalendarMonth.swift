import LedgerCore
import SwiftUI

extension EnvironmentValues {
  /// Today in the person's time zone, set by the root view (captures set their own day).
  @Entry var ledgerToday: SourceLocalDate? = nil
  /// The first day of the week from Settings: 1 = Sunday … 7 = Saturday.
  @Entry var ledgerFirstWeekday: Int = 1
  /// The day a month starts on from Settings, 1…31.
  @Entry var ledgerMonthStartDay: Int = 1
}

/// Transactions' Calendar: a month of squares under their weekdays, each with the day's money. The
/// month's name and figures are in the header above it (`TransactionPeriodHeader`).
/// Picking a day narrows the list below to it; picking it again shows the month.
struct LedgerCalendarMonth: View {
  let month: LedgerBrowseMonth
  /// The days of the month that have entries.
  let days: [LedgerBrowseDay]
  @Binding var selectedDay: SourceLocalDate?
  /// Days that went by without an entry (#174); pressing one adds an entry on it.
  var emptyDays: [SourceLocalDate] = []
  var addEntry: ((SourceLocalDate) -> Void)? = nil

  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerToday) private var today
  @Environment(\.ledgerFirstWeekday) private var firstWeekday

  private static let columns = Array(
    repeating: GridItem(.flexible(), spacing: LedgerTheme.Space.xs), count: 7)

  var body: some View {
    let byDate = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
    let unit = LedgerMonthGrid.leadingUnit(of: days)
    let largest = days.compactMap { spending($0, unit) }.max() ?? 0
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      if let grid = LedgerMonthGrid(month, firstWeekday: firstWeekday) {
        LazyVGrid(columns: Self.columns, spacing: LedgerTheme.Space.xs) {
          ForEach(grid.weekdays, id: \.self) { weekday in
            Text(formatter.shortWeekday(weekday))
              .font(LedgerTheme.Typeface.captionEmphasis)
              .foregroundStyle(LedgerTheme.inkTertiary)
              .lineLimit(1)
              .frame(maxWidth: .infinity)
              // Each day says its own weekday, so the headings would only repeat it.
              .accessibilityHidden(true)
          }
          ForEach(grid.cells) { cell in
            if let date = cell.day {
              if let day = byDate[date] {
                dayButton(day, unit: unit, largest: largest)
              } else if let addEntry, emptyDays.contains(date) {
                missingDay(date, add: addEntry)
              } else {
                emptyDay(date)
              }
            } else {
              Color.clear.frame(height: Self.squareHeight).accessibilityHidden(true)
            }
          }
        }
        if addEntry != nil, let text = LedgerMonthGrid.emptyDaysText(emptyDays.count) {
          Text(text)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
    }
  }

  private static let squareHeight: CGFloat = 44

  // MARK: Squares

  private func dayButton(_ day: LedgerBrowseDay, unit: String?, largest: Double) -> some View {
    let isSelected = selectedDay == day.date
    let total = day.totals.first { $0.unitCode == unit } ?? day.totals.first
    let share = largest > 0 ? (spending(day, unit) ?? 0) / largest : 0
    let spoken = spokenDay(day)
    return Button {
      selectedDay = isSelected ? nil : day.date
    } label: {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        HStack(spacing: LedgerTheme.Space.xs) {
          dayNumber(day.date)
          Spacer(minLength: 0)
          if let total, let figure = Self.figure(total, formatter: formatter) {
            figureText(figure.text, figure.isIncome ? LedgerTheme.positive : LedgerTheme.ink)
          }
        }
        // How the day's spending compares with the month's costliest day.
        if share > 0 {
          LedgerProgressTrack(fraction: share, tint: LedgerTheme.ink, height: 3)
        } else {
          Color.clear.frame(height: 3)
        }
      }
      .padding(.horizontal, LedgerTheme.Space.s)
      .frame(maxWidth: .infinity, minHeight: Self.squareHeight)
      // Before the card's fill, which is solid: laid after it, the hover would sit behind it.
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.control)
      // A soft accent fill and a solid accent outline, so the chosen day stays clear with
      // Increase Contrast on.
      .background(
        isSelected ? LedgerTheme.accentSoft : LedgerTheme.card,
        in: .rect(cornerRadius: LedgerTheme.Radius.control))
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.control)
          .strokeBorder(
            isSelected ? LedgerTheme.accent : LedgerTheme.hairline, lineWidth: isSelected ? 2 : 1)
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .help(spoken)
    .accessibilityLabel(spoken)
    .accessibilityHint(isSelected ? "Shows the whole month again." : "Shows only this day below.")
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// A dashed square: nothing was written down that day, which may be right or may be a gap.
  private func missingDay(_ date: SourceLocalDate, add: @escaping (SourceLocalDate) -> Void)
    -> some View
  {
    let spoken = "\(formatter.date(date, style: .full)), no entries"
    return Button {
      add(date)
    } label: {
      HStack {
        dayNumber(date, quiet: true)
        Spacer(minLength: 0)
        Image(systemName: "plus")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      .padding(.horizontal, LedgerTheme.Space.s)
      .frame(maxWidth: .infinity, minHeight: Self.squareHeight)
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.control)
          .strokeBorder(LedgerTheme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
      }
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.control)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .help("Add an entry on \(formatter.date(date, style: .long))")
    .accessibilityLabel(spoken)
    .accessibilityHint("Adds an entry on this day.")
  }

  private func emptyDay(_ date: SourceLocalDate) -> some View {
    HStack {
      dayNumber(date, quiet: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, LedgerTheme.Space.s)
    .frame(maxWidth: .infinity, minHeight: Self.squareHeight)
    // Nothing happened and nothing to press: VoiceOver goes from one day with entries to the next.
    .accessibilityHidden(true)
  }

  private func dayNumber(_ date: SourceLocalDate, quiet: Bool = false) -> some View {
    let isToday = date == today
    return Text("\(date.day)")
      .font(isToday ? LedgerTheme.Typeface.captionEmphasis : LedgerTheme.Typeface.caption)
      .monospacedDigit()
      .foregroundStyle(
        isToday ? LedgerTheme.onAccent : quiet ? LedgerTheme.inkTertiary : LedgerTheme.ink)
      .padding(.horizontal, isToday ? LedgerTheme.Space.xs + 1 : 0)
      .background {
        if isToday { Capsule().fill(LedgerTheme.accent) }
      }
      .fixedSize()
  }

  /// The day's spending, or its money in when nothing was spent, shortened like a chart axis.
  /// The exact figures are in the day's own list, its tooltip and what VoiceOver says.
  /// Spending is negative on a day with more refunded than spent.
  static func figure(_ total: LedgerBrowseTotal, formatter: LedgerDisplayFormatter)
    -> (text: String, isIncome: Bool)?
  {
    if let expense = total.expense.map(InsightsSurface.double), expense != 0 {
      return (formatter.compactAxis(expense, unitCode: total.unitCode), false)
    }
    if let income = total.income, income.isPositive {
      return (
        "+" + formatter.compactAxis(InsightsSurface.double(income), unitCode: total.unitCode), true
      )
    }
    return nil
  }

  private func figureText(_ text: String, _ color: Color) -> some View {
    Text(text)
      .font(LedgerTheme.Typeface.caption)
      .monospacedDigit()
      .foregroundStyle(color)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
  }

  private func spending(_ day: LedgerBrowseDay, _ unit: String?) -> Double? {
    day.totals.first { $0.unitCode == unit }?.expense.map(InsightsSurface.double)
  }

  private func spokenDay(_ day: LedgerBrowseDay) -> String {
    Self.spokenDay(day, formatter: formatter, today: today)
  }

  /// "Tuesday, 3 November 2026, today, 2 transactions, Out ₹450.00".
  static func spokenDay(_ day: LedgerBrowseDay, formatter: LedgerDisplayFormatter, today: SourceLocalDate?)
    -> String
  {
    let money = LedgerBrowseList.describe(day.totals, formatter: formatter, omittingZero: true)
    return [
      formatter.date(day.date, style: .full), day.date == today ? "today" : nil,
      ledgerCount(day.count, "transaction", "transactions"), money.isEmpty ? nil : money,
    ].compactMap { $0 }.joined(separator: ", ")
  }
}
