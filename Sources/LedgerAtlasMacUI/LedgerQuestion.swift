import Foundation
import LedgerCore

/// A question about the ledger, read into parts the app can compute: what to measure, about
/// what, and when. The reading is always shown beside the answer, so a misreading is visible.
struct LedgerQuestion: Equatable, Sendable {
  enum Measure: String, CaseIterable, Sendable {
    case spent, received, net, count, largest, monthlyAverage, topCategories
  }

  struct Named: Equatable, Sendable {
    let ids: Set<String>
    let name: String
  }

  struct Period: Equatable, Sendable {
    /// "last month", "October 2026", "all time".
    let words: String
    /// Nil for the whole ledger.
    let range: LedgerLocalDateRange?
    /// The same length of time just before, once this period is over; nil while it still runs,
    /// because half a month next to a whole one says nothing.
    var previous: Earlier?

    struct Earlier: Equatable, Sendable {
      let words: String
      let range: LedgerLocalDateRange
    }

    static let allTime = Period(words: "all time", range: nil)
  }

  var measure: Measure
  /// The question is about money in ("my biggest income"); otherwise it is about spending.
  var isIncome = false
  /// A count of "transactions", with no word for money in or out, takes both.
  var countsBoth = false
  /// Includes the category's subcategories, as Insights does.
  var category: Named?
  var tag: Named?
  var account: Named?
  /// Words found in no name; they are looked for in the entries, as Search does.
  var words: [String] = []
  var period: Period
}

/// The names a question can mention. Built from one ledger snapshot.
struct LedgerQuestionNames: Sendable {
  fileprivate struct Name: Sendable {
    let named: LedgerQuestion.Named
    let words: [String]
  }

  fileprivate let categories: [Name]
  fileprivate let tags: [Name]
  fileprivate let accounts: [Name]
  /// Categories that hold money in, so "how much salary" is about income.
  fileprivate let incomeCategoryIDs: Set<String>

  init(categories: [LedgerCategory], tags: [LedgerTag], accounts: [LedgerAccount]) {
    let tree = CategoryTree(categories)
    self.categories = Self.names(
      categories.map { ($0.name, tree.descendantIDs(of: $0.id).union([$0.id])) })
    self.tags = Self.names(tags.map { ($0.name, [$0.id]) })
    self.accounts = Self.names(accounts.map { ($0.name, [$0.id]) })
    incomeCategoryIDs = Set(categories.filter { $0.kind == .income }.map(\.id))
  }

  /// One entry per distinct name: two categories called "Food" are asked about together.
  private static func names(_ items: [(name: String, ids: Set<String>)]) -> [Name] {
    var merged: [[String]: (name: String, ids: Set<String>)] = [:]
    for item in items {
      let words = LedgerQuestionReader.words(in: item.name)
      // A single word such as "Net" can't be told from the question's own words; "Going out" can.
      guard !words.isEmpty, words.count > 1 || !LedgerQuestionReader.isGrammar(words[0]) else { continue }
      merged[words, default: (item.name, [])].ids.formUnion(item.ids)
    }
    return merged.map { Name(named: .init(ids: $0.value.ids, name: $0.value.name), words: $0.key) }
      .sorted { ($1.words.count, $0.named.name) < ($0.words.count, $1.named.name) }
  }
}

/// Reads a typed question with plain rules: the same words always give the same reading, on
/// every Mac and with no model. A word that changes what is asked and that the rules can't
/// honour ("can", "than", a second month) makes the question unclear. It is never skipped,
/// because the answer would then be exact and about something else. An unclear question may go
/// to the on-device model (`LedgerQuestionModel`), which only rewrites it into words these
/// rules know.
enum LedgerQuestionReader {
  enum Reading: Equatable, Sendable {
    /// Ordinary search text.
    case search
    /// Looks like a question, but the rules don't understand it.
    case unclear
    case question(LedgerQuestion)
  }

  static func read(
    _ text: String, names: LedgerQuestionNames, today: SourceLocalDate, rule: LedgerPeriodRule
  ) -> Reading {
    var words = Self.words(in: text)
    guard words.count >= 2 else { return .search }
    let isPolite = ["can", "could", "will", "would"].contains(words[0]) && words[1] == "you"
    if isPolite { words.removeFirst(2) }
    let asks = isPolite || text.contains("?") || words.first.map(openers.contains) == true
    guard asks || !Set(words).isDisjoint(with: measureNouns) else { return .search }

    let period = takePeriod(&words, today: today, rule: rule)
    // Names go first, so "income tax" is a category and not a question about income.
    var category = take(names.categories, from: &words)
    var tag = take(names.tags, from: &words)
    var account = take(names.accounts, from: &words)
    let measured = Self.measure(words)
    let isReadable = Self.isReadable(words, measured, isAboutAccount: account != nil, isAboutTag: tag != nil)
    let joins = !Set(words).isDisjoint(with: ["and", "or", "plus"])
    // A second period or a second name of the same sort: only one of the two could be answered.
    var others = words
    let repeats =
      takePeriod(&others, today: today, rule: rule) != nil
      || (category != nil && take(names.categories, from: &others) != nil)
      || (tag != nil && take(names.tags, from: &others) != nil)
      || (account != nil && take(names.accounts, from: &others) != nil)

    words.removeAll(where: isGrammar)
    // "food" finds "Food & Dining" when only one category has that word.
    if category == nil { category = takePart(names.categories, from: &words) }
    if tag == nil { tag = takePart(names.tags, from: &words) }
    if account == nil { account = takePart(names.accounts, from: &words) }
    if account != nil { words.removeAll { ["account", "accounts", "card"].contains($0) } }
    if tag != nil { words.removeAll { ["tag", "tagged"].contains($0) } }

    let subjects = [category, tag, account].compactMap { $0 }.count + words.count
    // Without a question word, "total" or "income" alone is more likely a search.
    guard asks || (measured != nil && (period != nil || subjects > words.count)) else { return .search }
    guard isReadable, !repeats, !(joins && subjects > 1), words.count <= 3 else { return .unclear }
    // "October 5" is a day, and only whole months are read.
    if let period, months.contains(where: { period.words.lowercased().contains($0) }),
      words.contains(where: { Int($0.prefix { $0.isNumber }).map((1...31).contains) == true })
    {
      return .unclear
    }
    // "How much" alone says too little.
    let parts = [measured != nil, period != nil, subjects > 0].filter { $0 }.count
    guard measured?.isExplicit == true || parts >= 2 else { return .unclear }

    var question = LedgerQuestion(
      measure: measured?.measure ?? .spent, isIncome: measured?.isIncome ?? false,
      countsBoth: measured?.countsBoth ?? false, category: category, tag: tag, account: account,
      words: words, period: period ?? .allTime)
    if let ids = category?.ids {
      if ids.isSubset(of: names.incomeCategoryIDs) {
        question.isIncome = true
        if question.measure == .spent { question.measure = .received }
      }
      // "In the food category" is about food, not about which category.
      if question.measure == .topCategories { question.measure = question.isIncome ? .received : .spent }
    }
    // What was saved "on food" is not income minus spending on food.
    if question.measure == .net, category != nil || !words.isEmpty { return .unclear }
    return .question(question)
  }

  // MARK: Words

  /// Lowercased words without accents or punctuation, in any script.
  static func words(in text: String) -> [String] {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
      .replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "'s", with: "")
      .split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }

  /// Equal, give or take a plural "s".
  private static func same(_ lhs: String, _ rhs: String) -> Bool {
    func stem(_ word: String) -> Substring { word.count > 3 && word.hasSuffix("s") ? word.dropLast() : word[...] }
    return lhs == rhs || stem(lhs) == stem(rhs)
  }

  private static let openers: Set<String> = [
    "how", "what", "whats", "which", "where", "when", "did", "do", "have", "show", "tell", "am", "is",
  ]
  /// Words that name a measure on their own, so "spent on food last month" is a question too.
  private static let measureNouns: Set<String> = [
    "spent", "spending", "earned", "income", "total", "average", "biggest", "largest", "net", "saved",
  ]
  private static let spendWords: Set<String> = [
    "spend", "spent", "spending", "expense", "expenses", "cost", "costs", "paid", "pay", "pays", "paying",
  ]
  private static let incomeWords: Set<String> = [
    "earn", "earned", "earning", "earnings", "income", "receive", "received",
  ]
  private static let largestWords: Set<String> = [
    "biggest", "largest", "highest", "priciest", "costliest", "expensive",
  ]
  private static let averageWords: Set<String> = ["average", "avg", "usually", "typically", "monthly"]
  /// Words that carry no meaning the rules would miss.
  private static let fillers: Set<String> = [
    "i", "me", "my", "we", "our", "us", "you", "did", "do", "does", "have", "had", "has", "was", "were",
    "is", "are", "be", "been", "am", "the", "a", "an", "on", "in", "at", "to", "for", "of", "from", "with",
    "by", "via", "using", "during", "over", "and", "so", "far", "all", "money", "much", "many", "how",
    "what", "whats", "which", "where", "show", "tell", "give", "please", "total", "amount", "up",
    "altogether", "overall", "ever", "time", "times", "often", "it", "that", "this", "there", "out", "get",
    "got", "go", "goes", "going", "went", "make", "made", "buy", "bought", "purchase", "purchases",
    "transaction", "transactions", "entry", "entries", "payment", "payments", "single", "one", "thing",
    "things", "per", "each", "every", "month", "most", "top", "category", "categories", "number",
    "save", "saved", "net", "left", "keep", "kept", "about", "lot", "gave", "given", "pays", "back",
  ]
  /// Words that change what is asked in a way the rules can't honour.
  private static let unreadable: Set<String> = [
    // What may happen, and what is owned or owed.
    "can", "could", "will", "would", "should", "afford", "owe", "owed", "balance", "budget", "worth",
    // Moves between accounts, which are neither spending nor income.
    "transfer", "transferred", "withdraw", "withdrew", "lend", "lent", "borrow", "borrowed",
    // Comparing, leaving out, or the other end of the scale.
    "more", "less", "than", "compare", "compared", "versus", "vs", "difference", "trend", "percent",
    "percentage", "except", "excluding", "without", "not", "smallest", "lowest", "cheapest", "least", "fewest",
    // Times that are no period above.
    "when", "before", "after", "between", "until", "till", "since", "next", "tomorrow", "ago", "last", "latest",
    "recently", "quarter", "weekend", "weekends", "daily", "weekly", "yearly", "annual", "annually",
    "why", "who", "whom",
  ]

  static func isGrammar(_ word: String) -> Bool {
    fillers.contains(word) || spendWords.contains(word) || incomeWords.contains(word)
      || largestWords.contains(word) || averageWords.contains(word)
  }

  private struct Measured {
    var measure: LedgerQuestion.Measure
    var isIncome = false
    var countsBoth = false
    /// Named by a word such as "spent"; "how much" alone only suggests spending.
    var isExplicit = true
  }

  /// The word pairs of a question, for phrases such as "how much".
  private static func has(_ first: String, _ second: String, in words: [String]) -> Bool {
    zip(words, words.dropFirst()).contains { $0 == first && $1 == second }
  }

  private static func hasAny(_ options: Set<String>, in words: [String]) -> Bool {
    words.contains(where: options.contains)
  }

  /// False when a word asks for something the rules don't compute.
  private static func isReadable(
    _ words: [String], _ measured: Measured?, isAboutAccount: Bool, isAboutTag: Bool
  ) -> Bool {
    if hasAny(unreadable, in: words) { return false }
    // "Is it paid?" wants a yes or a no.
    if let first = words.first, ["is", "are", "am", "was", "were"].contains(first) { return false }
    // "Have left" and "have to spend" are about money still there.
    if words.contains("left"), !has("left", "over", in: words) { return false }
    if hasAny(["have", "has", "had"], in: words), measured?.isExplicit != true { return false }
    if has("have", "to", in: words), !words.contains("did") { return false }
    // Earned and spent in one question are two figures.
    if hasAny(incomeWords, in: words), hasAny(spendWords, in: words), !isPaidToMe(words) { return false }
    // Which month, account or tag; how many days; how much a week; over 500; how much time, or of
    // something else; the first expense.
    for (word, next) in zip(words, words.dropFirst()) {
      if ["over", "under", "above", "below"].contains(word), next.first?.isNumber == true { return false }
      if word == "much", ["time", "of"].contains(next) { return false }
      if word == "first", ["transaction", "payment", "purchase", "entry"].contains(next) || spendWords.contains(next) {
        return false
      }
      if ["which", "what", "many"].contains(word),
        ["month", "months", "day", "days", "week", "weeks", "year", "years"].contains(next)
      {
        return false
      }
      if word == "many", ["category", "categories"].contains(next) { return false }
      if ["a", "per", "each", "every"].contains(word), ["day", "week", "year"].contains(next) { return false }
      if ["average", "typical"].contains(word), ["transaction", "purchase", "payment", "entry"].contains(next) {
        return false
      }
    }
    if !isAboutAccount, hasAny(["account", "accounts"], in: words), words.contains("which") { return false }
    if !isAboutTag, hasAny(["tag", "tags"], in: words), words.contains("which") { return false }
    return true
  }

  /// "Paid me", "was I paid" and "did we get paid" are money in, though "paid" is money out.
  private static func isPaidToMe(_ words: [String]) -> Bool {
    let isHowMuch = has("how", "much", in: words)
    for (word, next) in zip(words, words.dropFirst()) where ["me", "us"].contains(next) {
      if ["paid", "pay", "pays", "paying"].contains(word) { return true }
      // "Give me my spending" asks; "how much did Dad give me" is about money in.
      if isHowMuch, ["give", "gave", "given"].contains(word) { return true }
    }
    guard let paid = words.firstIndex(of: "paid"), paid > 1 else { return false }
    let isMe = hasAny(["i", "we"], in: words)
    if isMe, ["get", "got", "getting", "been"].contains(words[paid - 1]) { return true }
    return ["i", "we"].contains(words[paid - 1]) && ["was", "were", "am", "are"].contains(words[paid - 2])
  }

  private static func measure(_ words: [String]) -> Measured? {
    let paidToMe = isPaidToMe(words)
    let isHowMuch = has("how", "much", in: words)
    let isIncome =
      hasAny(incomeWords, in: words) || paidToMe
      || (isHowMuch && hasAny(["make", "made", "get", "got"], in: words) && !hasAny(spendWords, in: words))
    let isSpending = !isIncome && hasAny(spendWords.union(["buy", "bought", "purchase", "purchases"]), in: words)
    if hasAny(["category", "categories"], in: words)
      || (words.first == "where" && (words.contains("money") || hasAny(spendWords, in: words)))
    {
      return Measured(measure: .topCategories, isIncome: isIncome)
    }
    if has("how", "many", in: words) || has("how", "often", in: words) || has("number", "of", in: words) {
      return Measured(measure: .count, isIncome: isIncome, countsBoth: !isIncome && !isSpending)
    }
    if hasAny(largestWords, in: words)
      || (words.contains("top")
        && hasAny(["expenses", "purchases", "payments", "transactions", "entries"], in: words))
    {
      return Measured(measure: .largest, isIncome: isIncome)
    }
    if hasAny(averageWords, in: words)
      || ["a", "per", "each", "every"].contains(where: { has($0, "month", in: words) })
    {
      return Measured(measure: .monthlyAverage, isIncome: isIncome)
    }
    if hasAny(["save", "saved", "net"], in: words) || has("left", "over", in: words) {
      return Measured(measure: .net)
    }
    if isIncome { return Measured(measure: .received, isIncome: true) }
    if hasAny(spendWords, in: words) { return Measured(measure: .spent) }
    if isHowMuch || words.contains("total") { return Measured(measure: .spent, isExplicit: false) }
    return nil
  }

  // MARK: Names

  /// Finds the longest name written out in full and takes its words out of the question.
  private static func take(_ names: [LedgerQuestionNames.Name], from words: inout [String])
    -> LedgerQuestion.Named?
  {
    for name in names where name.words.count <= words.count {
      for start in 0...(words.count - name.words.count) {
        let part = words[start..<(start + name.words.count)]
        if zip(part, name.words).allSatisfy(same) {
          words.removeSubrange(start..<(start + name.words.count))
          return name.named
        }
      }
    }
    return nil
  }

  /// Words many accounts and things share: "gift cards" is not about the HDFC Card.
  private static let shared: Set<String> = [
    "card", "cards", "bank", "account", "accounts", "credit", "debit", "wallet", "savings",
  ]

  /// Finds a name by one of its words, when only one name has that word.
  private static func takePart(_ names: [LedgerQuestionNames.Name], from words: inout [String])
    -> LedgerQuestion.Named?
  {
    for (index, word) in words.enumerated() where word.count > 2 && !shared.contains(word) {
      let found = names.filter { $0.words.contains { same($0, word) } }
      if found.count == 1 {
        words.remove(at: index)
        return found[0].named
      }
    }
    return nil
  }

  /// Whether an entry's words mention `word`: the same word, or the start of a longer one
  /// ("electric" finds "electricity"). "Car" is not in "card", and "rent" is not in "parents".
  static func mentions(_ word: String, in text: [String]) -> Bool {
    // Scripts written without spaces come as one long word.
    if !word.allSatisfy(\.isASCII) { return text.contains { $0.contains(word) } }
    return text.contains {
      same($0, word) || (word.count >= 4 && $0.hasPrefix(word)) || (word.count >= 6 && $0.contains(word))
    }
  }

  // MARK: Periods

  private static let months = [
    "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
    "november", "december",
  ]
  private static let shortMonths: [String: Int] = [
    "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10,
    "nov": 11, "dec": 12,
  ]
  private static let numbers = [
    "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    "twelve": 12,
  ]

  private static func takePeriod(
    _ words: inout [String], today: SourceLocalDate, rule: LedgerPeriodRule
  ) -> LedgerQuestion.Period? {
    typealias Period = LedgerQuestion.Period
    let todayNumber = LedgerPeriodRule.days(from: today)
    func day(_ number: Int) -> SourceLocalDate { LedgerPeriodRule.date(fromDays: number) }
    func days(_ start: Int, _ end: Int) -> LedgerLocalDateRange {
      LedgerLocalDateRange(start: day(start), end: day(end))
    }
    func year(_ year: Int) -> LedgerLocalDateRange {
      LedgerLocalDateRange(start: civil(year, 1), end: civil(year + 1, 1))
    }
    func number(_ word: String) -> Int? { Int(word) ?? numbers[word] }

    for index in words.indices {
      let word = words[index]
      let next = index + 1 < words.count ? words[index + 1] : nil
      let before = index > 0 ? words[index - 1] : nil
      func taking(_ count: Int, _ period: Period) -> Period {
        words.removeSubrange(index..<(index + count))
        return period
      }
      switch word {
      case "today":
        return taking(1, Period(words: "today", range: days(todayNumber, todayNumber + 1)))
      case "yesterday":
        return taking(
          1,
          Period(
            words: "yesterday", range: days(todayNumber - 1, todayNumber),
            previous: .init(words: "the day before", range: days(todayNumber - 2, todayNumber - 1))))
      case "all" where next == "time":
        return taking(2, .allTime)
      case "this", "current":
        switch next {
        case "week": return taking(2, Period(words: "this week", range: rule.weekPeriod(containing: today)))
        case "month": return taking(2, Period(words: "this month", range: rule.monthPeriod(containing: today)))
        case "year": return taking(2, Period(words: "this year", range: year(today.year)))
        default: break
        }
      case "last", "past", "previous":
        switch next {
        case "week":
          let start = LedgerPeriodRule.days(from: rule.weekPeriod(containing: today).start)
          return taking(
            2,
            Period(
              words: "last week", range: days(start - 7, start),
              previous: .init(words: "the week before", range: days(start - 14, start - 7))))
        case "month":
          let last = rule.monthPeriod(before: rule.monthPeriod(containing: today))
          return taking(
            2,
            Period(
              words: "last month", range: last,
              previous: .init(words: "the month before", range: rule.monthPeriod(before: last))))
        case "year":
          return taking(
            2,
            Period(
              words: "last year", range: year(today.year - 1),
              previous: .init(words: String(today.year - 2), range: year(today.year - 2))))
        default:
          guard let next, let count = number(next), (1...600).contains(count), index + 2 < words.count
          else { break }
          switch words[index + 2] {
          case "day", "days", "week", "weeks":
            let isWeeks = words[index + 2].hasPrefix("week")
            let length = isWeeks ? count * 7 : count
            return taking(
              3,
              Period(
                words: "the last \(count) \(isWeeks ? "week" : "day")\(count == 1 ? "" : "s")",
                range: days(todayNumber + 1 - length, todayNumber + 1),
                previous: .init(
                  words: "the \(length) days before",
                  range: days(todayNumber + 1 - 2 * length, todayNumber + 1 - length))))
          case "month", "months":
            let current = rule.monthPeriod(containing: today)
            var first = current
            for _ in 1..<count { first = rule.monthPeriod(before: first) }
            return taking(
              3,
              Period(
                words: count == 1 ? "this month" : "the last \(count) months, this one included",
                range: LedgerLocalDateRange(start: first.start, end: current.end)))
          case "year", "years":
            return taking(
              3,
              Period(
                words: count == 1 ? "this year" : "the last \(count) years, this one included",
                range: LedgerLocalDateRange(
                  start: civil(today.year - count + 1, 1), end: civil(today.year + 1, 1))))
          default: break
          }
        }
      default:
        break
      }

      let isSince = before == "since"
      let hasPreposition = before.map(["in", "since", "during", "for", "of", "last", "this"].contains) == true
      // "October 2027" and "October of 2027".
      let saysOf = next == "of" && index + 2 < words.count
      let writtenYear = (saysOf ? words[index + 2] : next).flatMap(Int.init).flatMap { (1970...2200).contains($0) ? $0 : nil }
      // "may" and "march" are also ordinary words, so they need "in" before or a year after.
      if let month = months.firstIndex(of: word).map({ $0 + 1 }) ?? shortMonths[word],
        !["may", "march", "mar"].contains(word) || hasPreposition || writtenYear != nil
      {
        // Without a year, the latest such month that has begun; "last October" is never this one.
        let hasBegun = month < today.month || (month == today.month && before != "last")
        let inYear = writtenYear ?? (hasBegun ? today.year : today.year - 1)
        let title = "\(months[month - 1].capitalized) \(inYear)"
        let range = LedgerLocalDateRange(start: civil(inYear, month), end: civil(inYear, month + 1))
        words.removeSubrange(index..<(index + (writtenYear == nil ? 1 : saysOf ? 3 : 2)))
        if hasPreposition { words.remove(at: index - 1) }
        guard !isSince else {
          let end = max(day(todayNumber + 1), range.end)
          return Period(words: "since \(title)", range: LedgerLocalDateRange(start: range.start, end: end))
        }
        let earlier = month == 1 ? (inYear - 1, 12) : (inYear, month - 1)
        return Period(
          words: title, range: range,
          previous: range.end <= today
            ? .init(
              words: "\(months[earlier.1 - 1].capitalized) \(earlier.0)",
              range: LedgerLocalDateRange(start: civil(earlier.0, earlier.1), end: range.start)) : nil)
      }
      if let inYear = Int(word), (1970...2200).contains(inYear), hasPreposition || word.count == 4 && index == words.count - 1 {
        words.remove(at: index)
        if hasPreposition { words.remove(at: index - 1) }
        if isSince {
          return Period(
            words: "since \(inYear)",
            range: LedgerLocalDateRange(
              start: civil(inYear, 1), end: max(day(todayNumber + 1), civil(inYear + 1, 1))))
        }
        return Period(
          words: String(inYear), range: year(inYear),
          previous: inYear < today.year ? .init(words: String(inYear - 1), range: year(inYear - 1)) : nil)
      }
    }
    return nil
  }

  /// The first of a month; month 13 is January of the next year.
  private static func civil(_ year: Int, _ month: Int) -> SourceLocalDate {
    // The first of a month is always a valid date for the years accepted above.
    try! SourceLocalDate(year: month > 12 ? year + 1 : year, month: month > 12 ? 1 : month, day: 1)
  }
}
