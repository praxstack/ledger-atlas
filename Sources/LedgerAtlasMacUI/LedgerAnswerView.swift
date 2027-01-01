import Charts
import LedgerCore
import SwiftUI

/// The answer to a question, above the entries it was added up from: how the question was read,
/// the figure, how it compares, and where it went.
struct LedgerAnswerView: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let answer: LedgerAnswer
  let reworded: String?
  let categoryNames: [String: String]
  let showTextMatches: () -> Void
  /// The month under the pointer.
  @State private var selection: String?
  @Environment(\.ledgerFormatter) private var formatter

  private var question: LedgerQuestion { answer.question }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
        Text(reading)
          .font(LedgerTheme.Typeface.captionEmphasis)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .accessibilityAddTraits(.isHeader)
        figure
        if let comparison {
          Text(comparison)
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
      .accessibilityElement(children: .combine)
      if answer.months.count > 1 {
        monthChart.ledgerCard(padding: LedgerTheme.Space.l)
      }
      if answer.categories.count > 1 || (question.measure == .topCategories && !answer.categories.isEmpty) {
        categoryRows.ledgerCard(padding: LedgerTheme.Space.l)
      }
      HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.m) {
        Text(source)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
        Spacer(minLength: LedgerTheme.Space.m)
        Button("Show text matches", action: showTextMatches)
          .buttonStyle(LedgerSecondaryButtonStyle())
          .help("Look for these words in entries instead")
      }
    }
    .padding(.vertical, LedgerTheme.Space.s)
  }

  // MARK: Words

  /// "Spent on Rent · last month · 1 Oct 2027 – 31 Oct 2027": the question as it was understood.
  private var reading: String {
    let kind = question.isIncome ? "income" : "spending"
    var what: String
    switch question.measure {
    case .spent: what = "Spent"
    case .received: what = "Received"
    case .net: what = "Income minus spending"
    case .count: what = question.countsBoth ? "Entries" : question.isIncome ? "Income entries" : "Expenses"
    case .largest: what = question.isIncome ? "Largest income" : "Largest expense"
    case .monthlyAverage:
      what = answer.amount == nil || answer.isRounded ? "Average monthly \(kind)" : "\(kind.capitalized) this month so far"
    case .topCategories: what = "Where your \(kind) \(question.isIncome ? "came from" : "went")"
    }
    if let category = question.category { what += " on \(category.name)" }
    if !question.words.isEmpty { what += " matching “\(question.words.joined(separator: " "))”" }
    if let tag = question.tag { what += " tagged \(tag.name)" }
    if let account = question.account { what += " with \(account.name)" }
    return ([what, question.period.words] + (question.period.range.map { [dates($0)] } ?? []))
      .joined(separator: " · ")
  }

  private func dates(_ range: LedgerLocalDateRange) -> String {
    let last = LedgerPeriodRule.date(fromDays: LedgerPeriodRule.days(from: range.end) - 1)
    return range.start == last
      ? formatter.date(last) : "\(formatter.date(range.start)) – \(formatter.date(last))"
  }

  @ViewBuilder private var figure: some View {
    if let amount = answer.amount {
      if question.measure == .count {
        Text(answer.count == 1 ? "1 entry" : "\(answer.count.formatted()) entries")
          .font(LedgerTheme.Typeface.display)
          .foregroundStyle(LedgerTheme.ink)
      } else {
        HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
          if answer.isRounded {
            Text("About").font(LedgerTheme.Typeface.cardTitle).foregroundStyle(LedgerTheme.inkSecondary)
          }
          ViewThatFits(in: .horizontal) {
            money(amount, size: .hero)
            money(amount, size: .large)
          }
        }
      }
    } else {
      Text("Nothing found")
        .font(LedgerTheme.Typeface.figureLarge)
        .foregroundStyle(LedgerTheme.ink)
    }
  }

  private func money(_ amount: CurrencyAmount, size: MoneyText.Size) -> MoneyText {
    MoneyText(
      amount, size: size, sign: answer.isNet ? .always : .never, tone: .neutral,
      negativeIsAlert: answer.isNet)
  }

  private var comparison: String? {
    guard let amount = answer.amount else { return "No entries match this question." }
    if question.measure == .count {
      return answer.isNet
        ? "income minus spending is \(formatter.parts(amount, sign: .always).text)"
        : "adding up to \(formatter.parts(amount, sign: .never).text)"
    }
    if question.measure == .monthlyAverage {
      guard let months = answer.averagedMonths else {
        return "There is no whole month to average yet."
      }
      return months == 1 ? "over one whole month" : "over \(months) whole months"
    }
    guard let previous = answer.previous, let earlier = question.period.previous,
      let change = try? amount.amount.subtracting(previous.amount)
    else { return nil }
    if !change.isPositive, !change.isNegative { return "The same as \(earlier.words)" }
    let isMore = change.isPositive
    guard let size = isMore ? change : (try? previous.amount.subtracting(amount.amount)),
      let difference = try? CurrencyAmount(unitCode: amount.unitCode, amount: size)
    else { return nil }
    return
      "\(formatter.parts(difference, sign: .never).text) \(isMore ? "more" : "less") than \(earlier.words)"
  }

  private var source: String {
    let lines = answer.transactionIDs.count
    let entries =
      answer.count == 0
      ? nil
      : question.measure == .largest
        ? "The largest entries are listed below."
        : "Added up from the \(lines == 1 ? "entry" : "\(lines.formatted()) entries") below."
    return [
      entries,
      question.measure == .count && lines != answer.count ? "A split purchase counts once." : nil,
      answer.hasOtherCurrencies ? "Entries in other currencies are not added in." : nil,
      reworded.map { "Apple Intelligence on this Mac read your question as “\($0)”" },
    ].compactMap { $0 }.joined(separator: " ")
  }

  // MARK: Pictures

  private func label(_ month: LedgerAnswer.Month) -> String {
    String(format: "%04d-%02d", month.start.year, month.start.month)
  }

  private var monthChart: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Month by month")
      Chart {
        ForEach(answer.months) { month in
          BarMark(
            x: .value("Month", label(month)), y: .value("Amount", OverviewModel.double(month.amount)),
            width: .ratio(0.6)
          )
          .foregroundStyle(
            selection == nil || selection == label(month) ? LedgerTheme.accent : LedgerTheme.accentSoft)
          .cornerRadius(3)
        }
        if let selected = answer.months.first(where: { label($0) == selection }) {
          RuleMark(x: .value("Month", label(selected)))
            .foregroundStyle(LedgerTheme.hairline)
            .annotation(
              position: .top, spacing: 0,
              overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
            ) {
              readout(selected)
            }
        }
      }
      .chartXSelection(value: $selection)
      .chartXAxis {
        AxisMarks { value in
          AxisValueLabel {
            if let text = value.as(String.self), let month = answer.months.first(where: { label($0) == text }) {
              Text(shortName(month))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
            }
          }
        }
      }
      .chartYAxis {
        AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
          AxisGridLine().foregroundStyle(LedgerTheme.hairlineSoft)
          AxisValueLabel {
            if let number = value.as(Double.self) {
              Text(formatter.compactAxis(number, unitCode: answer.amount?.unitCode ?? ""))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
            }
          }
        }
      }
      .frame(height: 140)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Month by month")
      .accessibilityValue(spokenMonths)
    }
  }

  private func readout(_ month: LedgerAnswer.Month) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text("\(shortName(month)) \(String(month.start.year))")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
      if let unit = answer.amount?.unitCode,
        let amount = try? CurrencyAmount(unitCode: unit, amount: month.amount)
      {
        money(amount, size: .row)
      }
    }
    .modifier(LedgerChartReadout())
  }

  private func shortName(_ month: LedgerAnswer.Month) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = formatter.locale
    return calendar.shortStandaloneMonthSymbols[month.start.month - 1]
  }

  private var spokenMonths: String {
    guard let unit = answer.amount?.unitCode else { return "" }
    return answer.months.compactMap { month in
      (try? CurrencyAmount(unitCode: unit, amount: month.amount)).map {
        "\(shortName(month)) \(month.start.year): \(formatter.parts($0, sign: .negativeOnly).text)"
      }
    }.joined(separator: ", ")
  }

  private var categoryRows: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader(question.isIncome ? "Where it came from" : "Where it went")
      ForEach(answer.categories) { row in
        let category = row.categoryID.flatMap { categoryNames[$0] }
        let name = category ?? "Uncategorized"
        HStack(spacing: LedgerTheme.Space.m) {
          LedgerIconTile(
            .symbol(
              LedgerCategorySymbol.name(for: name, kind: question.isIncome ? .income : .expense)),
            swatch: colours.swatch(for: category, isMoneyIn: question.isIncome))
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
              Text(name).font(LedgerTheme.Typeface.body).foregroundStyle(LedgerTheme.ink).lineLimit(1)
              Text(row.share.formatted(.percent.precision(.fractionLength(0))))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
              Spacer(minLength: LedgerTheme.Space.s)
              MoneyText(row.amount, size: .row, sign: .never, tone: .neutral)
            }
            LedgerProgressTrack(
              fraction: row.share, tint: colours.swatch(for: category, isMoneyIn: question.isIncome).color,
              height: 4)
          }
        }
        .accessibilityElement(children: .combine)
      }
    }
  }
}

/// Shown when a question isn't understood: what can be asked, one click away.
struct LedgerQuestionHelp: View {
  let isRewording: Bool
  /// Words of the question that nothing in the ledger mentions.
  let unknown: [String]
  let ask: (String) -> Void

  private var title: String {
    if isRewording { return "Reading your question…" }
    guard !unknown.isEmpty else { return "I can’t read that question yet" }
    return "Nothing here mentions \(unknown.map { "“\($0)”" }.formatted(.list(type: .or)))"
  }

  private var message: String {
    if isRewording { return "Apple Intelligence is reading it on this Mac. Nothing is sent anywhere." }
    return unknown.isEmpty
      ? "Ask about spending, income or savings, with one category, tag, account or word, and one time."
      : "No entry, category, tag or account has it. Check the spelling, or ask another way."
  }

  var body: some View {
    LedgerEmptyState(title, systemImage: "text.bubble", message: message) {
      if isRewording {
        ProgressView().controlSize(.small)
      } else {
        LedgerQuestionExamples(ask: ask)
      }
    }
  }
}

/// Questions to try.
struct LedgerQuestionExamples: View {
  let ask: (String) -> Void

  var body: some View {
    VStack(spacing: LedgerTheme.Space.s) {
      ForEach(LedgerAsker.examples, id: \.self) { example in
        Button(example) { ask(example) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityHint("Asks this question")
      }
    }
  }
}
