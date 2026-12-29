import Foundation
import LedgerCore

/// Formats canonical values for display in the user's chosen locale (MACV2-13).
///
/// This type only goes one way: canonical value → display text. It has no parsing API on
/// purpose. Display text depends on locale ("1.234,50 €" vs "€1,234.50"), so reading it
/// back would change financial truth. Inputs are parsed by the entry forms with invariant
/// rules, never from formatted output.
public struct LedgerDisplayFormatter: Sendable {
  public let locale: Locale
  /// Hide amounts (#173): every number in a figure this formatter produces becomes the same
  /// fixed mask, whatever its size, and its sign goes too, so a hidden figure says nothing about
  /// how big it is or which way it went. Exports never use a hiding formatter.
  public let hidesAmounts: Bool

  public init(locale: Locale, hidesAmounts: Bool = false) {
    self.locale = locale
    self.hidesAmounts = hidesAmounts
  }

  public init(settings: LedgerProductSettings) {
    self.init(locale: settings.locale, hidesAmounts: settings.hidesAmounts)
  }

  /// What VoiceOver says in place of a hidden figure.
  public static let hiddenAmountLabel = "Amount hidden"

  /// What every hidden number shows. Fixed length, so its width reveals nothing.
  public static let hiddenAmountMask = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}"

  /// `text` with every number (and its sign) replaced by the fixed mask when amounts are
  /// hidden.
  public func figure(_ text: String) -> String {
    hidesAmounts ? Self.redacted(text) : text
  }

  /// An amount as plain text ("1234.50 INR"), for summaries and captions that don't use the
  /// money typography. Hidden like every other figure.
  public func plain(_ value: ExactDecimal, unitCode: String? = nil) -> String {
    let shown = value.withoutBinaryNoise.rawLiteral
    return figure(unitCode.map { "\(shown) \($0)" } ?? shown)
  }

  public func plain(_ value: CurrencyAmount) -> String {
    plain(value.amount, unitCode: value.unitCode)
  }

  /// What a transfer between currencies received and at what rate, or nil when amounts are
  /// hidden. Views read it here, never from the entry, so no screen can forget to hide it.
  func conversion(of entry: LedgerBrowseEntry) -> String? {
    hidesAmounts ? nil : entry.conversion
  }

  /// A sign, an optional currency symbol, then digits with their grouping and decimal
  /// separators. Everything but the symbol becomes the mask, so "−₹4,83,676.30" and "₹5" read
  /// the same.
  private static let numberRun = try! NSRegularExpression(
    pattern: "[+\\-\u{2212}]?(\\p{Sc}[\u{00A0}\u{202F} ]?)?[+\\-\u{2212}]?\\p{N}(?:[\\p{N}.,'\u{2019}\u{00A0}\u{202F}]*\\p{N})?"
  )

  static func redacted(_ text: String) -> String {
    let range = NSRange(text.startIndex..., in: text)
    let masked = numberRun.stringByReplacingMatches(
      in: text, range: range, withTemplate: "$1" + hiddenAmountMask)
    // Any numeral the pattern missed still goes.
    return String(masked.map { $0.isNumber ? "\u{2022}" : $0 })
  }

  /// Decimal holds 38 significant digits; longer canonical values are shown verbatim.
  static let maximumFormattedDigits = 38

  /// `value` as it is shown: see `ExactDecimal.withoutBinaryNoise`.
  static func shown(_ value: CurrencyAmount) -> CurrencyAmount {
    (try? CurrencyAmount(unitCode: value.unitCode, amount: value.amount.withoutBinaryNoise)) ?? value
  }

  /// A localized currency string. Fraction digits never drop below the scale of the amount as
  /// it was entered, so nothing a person typed is rounded.
  public func amount(_ value: CurrencyAmount) -> String {
    let value = Self.shown(value)
    let canonical = value.amount.description
    guard let prepared = numberFormatter(for: value) else { return figure("\(value.unitCode) \(canonical)") }
    return figure(
      prepared.formatter.string(from: prepared.decimal as NSDecimalNumber) ?? "\(value.unitCode) \(canonical)")
  }

  /// How a signed amount shows its direction.
  public enum SignStyle: Sendable {
    /// Only negative amounts get a sign (balances, totals).
    case negativeOnly
    /// Every non-zero amount gets "+" or "−" (transactions, cash flow).
    case always
    /// No sign at all (a budget's limit, an amount already labelled "spent").
    case never
  }

  /// The amount split for the money typography (`MoneyText`). The sign is the true minus
  /// sign (U+2212), never a hyphen, and `parts.text` is what VoiceOver reads.
  public func parts(_ value: CurrencyAmount, sign style: SignStyle = .negativeOnly) -> MoneyParts {
    let shown = unhiddenParts(value, sign: style)
    guard hidesAmounts else { return shown }
    // The direction and size are part of the figure too, so a hidden amount shows no sign and
    // the same fixed mask for every value.
    return MoneyParts(
      sign: .none, leading: shown.leading, whole: Self.hiddenAmountMask, fraction: "",
      trailing: shown.trailing)
  }

  private func unhiddenParts(_ value: CurrencyAmount, sign style: SignStyle) -> MoneyParts {
    let value = Self.shown(value)
    let negative = value.amount.isNegative
    let sign: MoneyParts.Sign =
      switch style {
      case .never: .none
      case .negativeOnly: negative ? .minus : .none
      case .always: negative ? .minus : (value.amount.isPositive ? .plus : .none)
      }
    let canonical = value.amount.description
    let magnitude = canonical.hasPrefix("-") ? String(canonical.dropFirst()) : canonical
    guard let unsigned = try? CurrencyAmount(unitCode: value.unitCode, amount: ExactDecimal(magnitude)),
      let prepared = numberFormatter(for: unsigned),
      let text = prepared.formatter.string(from: prepared.decimal as NSDecimalNumber)
    else {
      return MoneyParts(sign: sign, leading: "\(value.unitCode) ", whole: magnitude, fraction: "", trailing: "")
    }
    return MoneyParts(
      formatted: text, decimalSeparator: prepared.formatter.currencyDecimalSeparator, sign: sign)
  }

  /// Rupee amounts always use Indian digit grouping (₹4,83,676.30), whatever the display
  /// locale, because that is how rupee figures are read. Other currencies follow `locale`.
  func numberingLocale(for unitCode: String) -> Locale {
    guard unitCode == "INR", locale.region?.identifier != "IN" else { return locale }
    let language = locale.language.languageCode?.identifier ?? "en"
    return Locale(identifier: "\(language)_IN")
  }

  private func numberFormatter(for value: CurrencyAmount) -> (formatter: NumberFormatter, decimal: Decimal)? {
    let canonical = value.amount.description
    let digits = canonical.filter(\.isNumber)
    guard digits.count <= Self.maximumFormattedDigits,
      let decimal = Decimal(string: canonical, locale: Locale(identifier: "en_US_POSIX"))
    else { return nil }
    let scale = canonical.split(separator: ".", maxSplits: 1).dropFirst().first?.count ?? 0
    let formatter = NumberFormatter()
    formatter.locale = numberingLocale(for: value.unitCode)
    formatter.numberStyle = .currency
    formatter.currencyCode = value.unitCode
    if value.unitCode == "INR" { formatter.currencySymbol = "₹" }
    let fraction = max(formatter.maximumFractionDigits, scale)
    formatter.minimumFractionDigits = fraction
    formatter.maximumFractionDigits = fraction
    return (formatter, decimal)
  }

  /// A localized date. The civil date is formatted as itself: no time zone can move it to
  /// the previous or next day.
  public func date(_ date: SourceLocalDate, style: DateFormatter.Style = .medium) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = Self.utc
    formatter.dateStyle = style
    formatter.timeStyle = .none
    return formatter.string(from: Self.instant(atNoonOf: date))
  }

  /// "Nov" for chart axes, in the display locale.
  public func shortMonth(_ date: SourceLocalDate) -> String {
    templated("MMM", date)
  }

  /// "November", in the display locale.
  public func monthName(_ date: SourceLocalDate) -> String {
    templated("MMMM", date)
  }

  /// "November 2026" for screen subtitles.
  public func monthTitle(_ date: SourceLocalDate) -> String {
    templated("MMMMyyyy", date)
  }

  /// "Mon" for a calendar column, in the display locale. 1 = Sunday … 7 = Saturday.
  public func shortWeekday(_ weekday: Int) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.calendar = Calendar(identifier: .gregorian)
    let symbols = formatter.shortStandaloneWeekdaySymbols ?? []
    return symbols.indices.contains(weekday - 1) ? symbols[weekday - 1] : ""
  }

  /// "November 2026", or the first and last day of a month that starts on another day than the 1st,
  /// as Insights names it.
  public func monthTitle(_ month: LedgerBrowseMonth) -> String {
    if month.startDay > 1, let first = month.dates.first, let last = month.dates.last {
      return "\(date(first)) – \(date(last))"
    }
    return (try? SourceLocalDate(year: month.year, month: month.month, day: 1)).map(monthTitle)
      ?? "\(month.month)/\(month.year)"
  }

  /// "Today, Monday 28 December" for a day heading; the year only when it isn't this one.
  public func dayTitle(_ date: SourceLocalDate, today: SourceLocalDate?) -> String {
    let day = templated(today?.year == date.year ? "EEEEdMMMM" : "EEEEdMMMMyyyy", date)
    guard let today else { return day }
    if date == today { return "Today, \(day)" }
    return date == (try? LedgerSchedule.addingDays(-1, to: today)) ? "Yesterday, \(day)" : day
  }

  private func templated(_ template: String, _ date: SourceLocalDate) -> String {
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = Self.utc
    formatter.setLocalizedDateFormatFromTemplate(template)
    return formatter.string(from: Self.instant(atNoonOf: date))
  }

  /// A short axis label: lakh and crore for rupees ("₹4.5L", "₹1.2Cr"), thousands and
  /// millions otherwise ("$450K", "$1.2M"). Only for chart axes; figures use `parts`.
  public func compactAxis(_ value: Double, unitCode: String) -> String {
    let symbol = currencySymbol(for: unitCode)
    // A hidden axis says nothing about scale: every label is the same.
    if hidesAmounts { return symbol + Self.hiddenAmountMask }
    let sign = value < 0 ? "\u{2212}" : ""
    let magnitude = abs(value)
    let steps: [(Double, String)] =
      unitCode == "INR" ? [(1e7, "Cr"), (1e5, "L"), (1e3, "K")] : [(1e9, "B"), (1e6, "M"), (1e3, "K")]
    for (size, suffix) in steps where magnitude >= size {
      let scaled = magnitude / size
      let text = scaled >= 10 ? String(Int(scaled.rounded())) : String(format: "%.1f", scaled)
      return sign + symbol + text.replacingOccurrences(of: ".0", with: "") + suffix
    }
    return sign + symbol + String(Int(magnitude.rounded()))
  }

  /// The currency symbol the formatter uses for `unitCode` ("₹", "$", "€").
  public func currencySymbol(for unitCode: String) -> String {
    guard let amount = try? CurrencyAmount(unitCode: unitCode, amount: ExactDecimal("0")) else {
      return unitCode
    }
    let parts = unhiddenParts(amount, sign: .never)
    let symbol = parts.leading.isEmpty ? parts.trailing : parts.leading
    return symbol.trimmingCharacters(in: .whitespaces)
  }

  private static let utc = TimeZone(identifier: "UTC")!

  private static func instant(atNoonOf date: SourceLocalDate) -> Date {
    let days = LedgerPeriodRule.days(from: date)
    return Date(timeIntervalSince1970: TimeInterval(days) * 86_400 + 43_200)
  }
}

/// "1 category", "4 categories": a count that agrees with its noun.
func ledgerCount(_ count: Int, _ one: String, _ many: String) -> String {
  "\(count) \(count == 1 ? one : many)"
}
