import Foundation

/// Finds one entry to pick, such as the one a receipt belongs to, by what its row in Transactions
/// shows: the name, category, account, tags and amount, and also the date. Deleted entries are
/// never offered.
public struct LedgerEntryFinder: Sendable {
  private let browser: LedgerBrowser
  /// Every way to write a day that has entries, as `phrase(_:)` reads it, between bars.
  private let days: [SourceLocalDate: String]
  /// The words with letters in each month's names, folded.
  private let monthNames: Set<String>
  /// How many words a date can have: a day, a year and the longest month's name.
  private let longestDate: Int

  /// `locale` names the months and puts the day or the month first in "5/8/2026".
  public init(_ browser: LedgerBrowser, locale: Locale) {
    self.browser = browser
    let names = DateFormatter()
    names.locale = locale
    names.calendar = Calendar(identifier: .gregorian)
    // "Sep" is typed even where it is shown as "Sept".
    let months =
      [
        names.shortMonthSymbols, names.monthSymbols, names.shortStandaloneMonthSymbols,
        names.standaloneMonthSymbols,
      ].map { $0 ?? [] } + [(names.monthSymbols ?? []).map { String($0.prefix(3)) }]
    let phrases = months.joined().map(Self.phrase)
    monthNames = Set(phrases.map(Self.letters))
    longestDate = 2 + (phrases.map { $0.split(separator: " ").count }.max() ?? 1)
    let monthFirst =
      DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: locale)
      .map { ($0.firstIndex(of: "M") ?? $0.endIndex) < ($0.firstIndex(of: "d") ?? $0.endIndex) }
      ?? false
    var days: [SourceLocalDate: String] = [:]
    for entry in browser.entries where entry.lifecycle != .tombstoned {
      let date = entry.occurredAt.date
      if days[date] == nil { days[date] = Self.phrases(date, months: months, monthFirst: monthFirst) }
    }
    self.days = days
  }

  /// At most `limit` entries that have every word typed: first the ones with the words in the
  /// entry itself, then the ones on a day that was typed. Newest first in both. Nothing typed
  /// finds nothing.
  public func matches(_ typed: String, limit: Int = 20) -> [LedgerBrowseEntry] {
    let words = typed.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return [] }
    let whole = LedgerTextSearch(typed)
    let dated = day(in: words)
    let rest = dated.map { LedgerTextSearch($0.rest) }
    var found: [LedgerBrowseEntry] = []
    var onDay: [LedgerBrowseEntry] = []
    for entry in browser.entries where entry.lifecycle != .tombstoned {
      if has(whole, entry) {
        found.append(entry)
        if found.count == limit { return found }
      } else if let dated, let rest, onDay.count < limit,
        dated.days.contains(entry.occurredAt.date), rest.isEmpty || has(rest, entry)
      {
        onDay.append(entry)
      }
    }
    return Array((found + onDay).prefix(limit))
  }

  private func has(_ words: LedgerTextSearch, _ entry: LedgerBrowseEntry) -> Bool {
    words.matches(
      entry.searchText,
      amounts: [entry.amount.amount, browser.splitTotal(of: entry)].compactMap { $0 })
  }

  /// The longest run of words that names a day with entries, those days, and the other words.
  /// "coffee 5 aug" is the 5th of August and "coffee", so the 15th isn't found.
  private func day(in words: [String]) -> (days: Set<SourceLocalDate>, rest: String)? {
    let phrases = words.map(Self.phrase)
    for length in stride(from: min(longestDate, words.count), to: 0, by: -1) {
      for start in 0...(words.count - length) {
        let run = phrases[start..<(start + length)]
        guard !run.contains(""), case let phrase = run.joined(separator: " "), namesADay(phrase)
        else { continue }
        // A month may be half typed, but "aug 1" isn't the 10th.
        let wanted = " " + phrase + (phrase.last?.isLetter == true ? "" : " ")
        let matching = Set(days.lazy.filter { $0.value.contains(wanted) }.map(\.key))
        guard !matching.isEmpty else { continue }
        let rest = words[..<start] + words[(start + length)...]
        return (matching, rest.joined(separator: " "))
      }
    }
    return nil
  }

  /// A month, a year or a date in numbers. "5" or "1,250" alone is more likely an amount. Checked
  /// before looking through the days, so other words cost nothing.
  private func namesADay(_ phrase: String) -> Bool {
    let parts = phrase.split(separator: " ")
    let letters = Self.letters(phrase)
    if !letters.isEmpty {
      return (parts.count > 1 || phrase.count >= 3) && monthNames.contains { $0.hasPrefix(letters) }
    }
    return parts.count == 3 || parts.count == 1 && phrase.count == 4
  }

  private static func letters(_ phrase: String) -> String {
    phrase.split(separator: " ").filter { !$0.allSatisfy(\.isNumber) }.joined(separator: " ")
  }

  private static func phrases(
    _ date: SourceLocalDate, months: [[String]], monthFirst: Bool
  ) -> String {
    let (year, month, day) = (date.year, date.month, date.day)
    func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
    var written = ["\(year) \(two(month)) \(two(day))"]
    for names in months where names.count >= month {
      let name = phrase(names[month - 1])
      written += ["\(day) \(name) \(year)", "\(name) \(day) \(year)", "\(name) \(year)"]
    }
    for (day, month) in [("\(day)", "\(month)"), (two(day), two(month))] {
      let start = monthFirst ? "\(month) \(day)" : "\(day) \(month)"
      written += ["\(start) \(year)", "\(start) \(two(year % 100))"]
    }
    return "| " + Set(written).sorted().joined(separator: " | ") + " |"
  }

  /// Folded words and numbers without what stands between them: "Aug 5, 2026" and "aug 5 2026"
  /// read the same.
  private static func phrase(_ text: String) -> String {
    LedgerTextSearch.folded(text)
      .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
  }
}
