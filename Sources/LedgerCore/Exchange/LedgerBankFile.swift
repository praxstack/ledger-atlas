import Foundation

/// A statement or activity file from a bank, a card or another app: CSV, QIF or OFX/QFX (#174).
///
/// Reading decides nothing about the ledger. It turns the file into rows of a day, a signed amount
/// and what the bank wrote; `LedgerBankImportPlan` then compares them with the ledger. OFX says what
/// every value means. A CSV or QIF file doesn't, so its columns, the order of day and month, and
/// which way a plain amount points are guessed from the whole file and can be changed.
public enum LedgerBankFile: Equatable, Sendable {
  /// A table the person may need to map.
  case table(Table)
  /// QIF: the fields are named, but not the order of day and month.
  case qif([QIFRecord])
  /// OFX and QFX: nothing to choose.
  case ofx(Statement)

  public enum Error: Swift.Error, Equatable, Sendable {
    case unreadable
    case noEntries
    case tooManyRows
    /// The entries belong to more than one account, and an import goes into one.
    case severalAccounts
  }

  public static let maximumBytes = 32 << 20
  public static let maximumRows = 50_000

  /// One movement on the account.
  public struct Row: Equatable, Sendable {
    /// Where it is in the file: the line of a table, or the nth entry.
    public let position: Int
    public let day: SourceLocalDate
    /// Below zero when money left the account.
    public let amount: ExactDecimal
    public let payee: String
    public let memo: String
    /// The bank's own ID for the entry (OFX).
    public let reference: String?
    /// The category written in the file: "Food" or "Food:Groceries".
    public let category: String?
    /// QIF: the other account of a transfer.
    public let transferAccount: String?
    /// The file has a column for the direction, but it says nothing known here and the amount has
    /// no minus, so `amount` counting as money in is only a guess.
    public let isDirectionUnclear: Bool

    public init(
      position: Int, day: SourceLocalDate, amount: ExactDecimal, payee: String, memo: String = "",
      reference: String? = nil, category: String? = nil, transferAccount: String? = nil,
      isDirectionUnclear: Bool = false
    ) {
      self.position = position
      self.day = day
      self.amount = amount
      self.payee = payee
      self.memo = memo
      self.reference = reference
      self.category = category
      self.transferAccount = transferAccount
      self.isDirectionUnclear = isDirectionUnclear
    }

    /// What the entry's note will say.
    public var note: String {
      if payee.isEmpty { return memo }
      let adds = !memo.isEmpty && !payee.localizedCaseInsensitiveContains(memo)
      return adds ? "\(payee) · \(memo)" : payee
    }
  }

  public struct Statement: Equatable, Sendable {
    public var rows: [Row]
    /// Lines that hold no entry, such as totals, or could not be read.
    public var skipped: Int
    /// Entries divided over several categories or accounts. They are left out whole, because the
    /// total alone would be filed as one expense and would lose a part moved to another account.
    public var splitEntries = 0
    public var currency: String?
    /// Money came in and went out. When only a sign says which, one known line is worth a look.
    public var goesBothWays: Bool {
      rows.contains { $0.amount.isNegative } && rows.contains { $0.amount.isPositive }
    }

    package init(rows: [Row], skipped: Int, currency: String? = nil) {
      self.rows = rows
      self.skipped = skipped
      self.currency = currency
    }
  }

  public enum DateOrder: String, CaseIterable, Sendable {
    case dayMonthYear, monthDayYear, yearMonthDay
  }

  // MARK: Opening

  public init(data: Data) throws {
    guard data.count <= Self.maximumBytes, let text = Self.text(data) else { throw Error.unreadable }
    let start = text.prefix(4_096).uppercased()
    if start.contains("OFXHEADER") || start.contains("<OFX>") {
      self = .ofx(try Self.ofxStatement(text))
    } else if text.drop(while: \.isWhitespace).hasPrefix("!") {
      let records = try Self.qifRecords(text)
      guard !records.isEmpty else { throw Error.noEntries }
      self = .qif(records)
    } else {
      self = .table(try Table(text: text))
    }
  }

  /// Banks still write UTF-16 and Windows-1252 files.
  static func text(_ data: Data) -> String? {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
      return String(data: data, encoding: .utf16)
    }
    let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
    guard !body.contains(0) else { return nil }
    return String(data: body, encoding: .utf8) ?? String(data: body, encoding: .windowsCP1252)
  }

  // MARK: Values

  /// A day written as numbers or with the month's name. `order` is used only where the text itself
  /// doesn't settle it.
  static func day(_ text: String, order: DateOrder) -> SourceLocalDate? {
    // "2026-03-01T10:00", "01/03/2026 10:00:00": the day comes first. A "T" in a month's name
    // ("03-OCT-2026") is not the start of a time.
    let characters = Array(text)
    let time = characters.indices.first { index in
      characters[index] == "T" && index > 0 && index + 1 < characters.count
        && characters[index - 1].isASCIIDigit && characters[index + 1].isASCIIDigit
    }
    var parts = characters[..<(time ?? characters.count)].split { !$0.isLetter && !$0.isNumber }.map { String($0) }
    if parts.count == 1, let packed = parts.first, packed.count == 8, packed.allSatisfy(\.isASCIIDigit)
    {
      parts = [String(packed.prefix(4)), String(packed.dropFirst(4).prefix(2)), String(packed.suffix(2))]
    }
    guard parts.count >= 3 else { return nil }
    let first = Array(parts.prefix(3))
    func number(_ part: String) -> Int? {
      part.count <= 4 && !part.isEmpty && part.allSatisfy(\.isASCIIDigit) ? Int(part) : nil
    }
    func year(_ part: String) -> Int? {
      guard let value = number(part) else { return nil }
      return switch part.count {
      case 4: value
      // A statement is about the past: 98 is 1998 and 26 is 2026.
      case 1, 2: value >= 70 ? 1900 + value : 2000 + value
      default: nil
      }
    }
    let named = first.firstIndex { month(named: $0) != nil }
    if let named, let month = month(named: first[named]) {
      let others = first.indices.filter { $0 != named }.map { first[$0] }
      let yearFirst = others[0].count == 4
      guard let day = number(others[yearFirst ? 1 : 0]), let year = year(others[yearFirst ? 0 : 1])
      else { return nil }
      return try? SourceLocalDate(year: year, month: month, day: day)
    }
    let order = first[0].count == 4 ? .yearMonthDay : order
    let (y, m, d) =
      switch order {
      case .dayMonthYear: (first[2], first[1], first[0])
      case .monthDayYear: (first[2], first[0], first[1])
      case .yearMonthDay: (first[0], first[1], first[2])
      }
    guard let year = year(y), let month = number(m), let day = number(d) else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }

  private static func month(named text: String) -> Int? {
    guard text.count >= 3, text.allSatisfy(\.isLetter) else { return nil }
    let names = [
      "january", "february", "march", "april", "may", "june", "july", "august", "september",
      "october", "november", "december",
    ]
    let wanted = text.lowercased()
    return names.firstIndex { $0.hasPrefix(wanted) || wanted == "sept" && $0 == "september" }
      .map { $0 + 1 }
  }

  /// The order that reads the most of these days, and whether another order reads as many of them,
  /// so that only the person can tell.
  static func dateOrder(_ texts: [String], preferring preferred: DateOrder) -> (DateOrder, Bool) {
    let sample = texts.prefix(2_000)
    let other: DateOrder = preferred == .monthDayYear ? .dayMonthYear : .monthDayYear
    func read(_ order: DateOrder) -> [SourceLocalDate?] { sample.map { day($0, order: order) } }
    func count(_ days: [SourceLocalDate?]) -> Int { days.count { $0 != nil } }
    let (mine, theirs) = (read(preferred), read(other))
    let most = max(count(mine), count(theirs))
    // "26/03/14" with the year first is rare, so it is taken only where nothing else reads.
    if count(read(.yearMonthDay)) > most { return (.yearMonthDay, false) }
    if count(mine) == count(theirs) { return (preferred, mine != theirs) }
    return (count(mine) == most ? preferred : other, false)
  }

  /// An amount as banks write one: "1,250.50", "1.250,50", "(12.00)", "-₹12", "12.00 DR".
  /// `decimalComma` settles "1.250", which is 1.25 in one country and 1250 in another.
  static func amount(_ text: String, decimalComma: Bool) -> ExactDecimal? {
    var body = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
      .replacingOccurrences(of: "\u{2212}", with: "-")
    // "500/-" is how whole rupees are written; any other "/" is a date or a reference.
    body = body.replacingOccurrences(of: "/-", with: "")
    guard body.contains(where: \.isASCIIDigit), !body.contains("/") else { return nil }
    var negative = false
    if body.hasPrefix("("), body.hasSuffix(")") {
      negative = true
      body = String(body.dropFirst().dropLast())
    }
    let mark = body.reversed().prefix { !$0.isASCIIDigit }.filter(\.isLetter)
    if ["RD", "D"].contains(String(mark)) { negative = true }
    if let last = body.lastIndex(where: { $0.isASCIIDigit || $0 == ")" || $0 == "-" }) {
      body = String(body[...last])
    }
    if body.contains("-") {
      // One minus, before or after the digits; a second one means this is not an amount.
      guard body.filter({ $0 == "-" }).count == 1 else { return nil }
      // "-12.00 DR" says it twice; it is still money out.
      negative = true
    }
    // Currency signs, codes and spaces around or inside the number.
    let digits = body.filter { $0.isASCIIDigit || $0 == "." || $0 == "," }
      .trimmingCharacters(in: CharacterSet(charactersIn: decimalComma ? "." : ","))
    var literal = digits
    if decimalComma {
      let parts = digits.split(separator: ",", omittingEmptySubsequences: false)
      guard parts.count <= 2 else { return nil }
      guard Self.isGrouped(parts[0], by: ".") else { return nil }
      literal = parts[0].filter { $0 != "." } + (parts.count == 2 ? ".\(parts[1])" : "")
    } else {
      // "Rs.250" leaves a point before the number.
      while literal.hasPrefix("."), literal.filter({ $0 == "." }).count > 1 || body.contains("RS.") {
        literal.removeFirst()
      }
      let parts = literal.split(separator: ".", omittingEmptySubsequences: false)
      guard parts.count <= 2, Self.isGrouped(parts[0], by: ",") else { return nil }
      literal = literal.filter { $0 != "," }
    }
    if literal.hasSuffix(".") { literal.removeLast() }
    if literal.hasPrefix(".") { literal = "0" + literal }
    guard let value = try? ExactDecimal(literal) else { return nil }
    guard negative, value.isPositive else { return value }
    return try? ExactDecimal("-" + literal)
  }

  /// Thousands (1,234,567) or lakhs (12,34,567), or no separator at all.
  private static func isGrouped(_ whole: some StringProtocol, by separator: Character) -> Bool {
    let groups = whole.split(separator: separator, omittingEmptySubsequences: false)
    guard groups.count > 1 else { return true }
    guard let last = groups.last, last.count == 3, let head = groups.first else { return false }
    let middle = groups.dropFirst().dropLast()
    return (1...3).contains(head.count)
      && (middle.allSatisfy { $0.count == 3 } || middle.allSatisfy { $0.count == 2 })
  }

  /// Whether these amounts put a comma before the cents: "1.250,50" or "12,5".
  static func usesDecimalComma(_ texts: [String]) -> Bool {
    var comma = 0
    var point = 0
    for text in texts.prefix(2_000) {
      let digits = text.filter { $0.isASCIIDigit || $0 == "." || $0 == "," }
      guard let last = digits.lastIndex(where: { $0 == "." || $0 == "," }) else { continue }
      let after = digits.distance(from: last, to: digits.endIndex) - 1
      let other: Character = digits[last] == "," ? "." : ","
      // "1,250" alone says nothing, "1,25" and "1.250,00" do.
      guard after != 3 || digits.contains(other) else { continue }
      if digits[last] == "," { comma += 1 } else { point += 1 }
    }
    return comma > point
  }

  /// One line of text, as a note can hold it.
  static func clean(_ text: String) -> String {
    let line = text.split { $0.isWhitespace || $0.isNewline }.joined(separator: " ")
    return String(line.unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(1_000))
  }
}

extension Character {
  fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}

// MARK: - CSV

extension LedgerBankFile {
  public struct Table: Equatable, Sendable {
    /// The titles of the columns, or "Column 1" where the file has none.
    public let columns: [String]
    public let rows: [[String]]
    /// The file's line of the first row, counted from 1.
    let firstLine: Int
    public let suggested: Mapping
    /// The days could be read in two ways ("03/04/2026"), so the person should check the order.
    public let dateOrderIsAmbiguous: Bool

    /// What each column means. Indexes into `columns`.
    public struct Mapping: Equatable, Sendable {
      public var date: Int?
      public var payee: Int?
      public var memo: Int?
      public var category: Int?
      /// Either one column of amounts, or one for money out and one for money in.
      public var amount: Int?
      public var moneyOut: Int?
      public var moneyIn: Int?
      /// A column that says DR or CR. Where it says anything else, the amount keeps its own sign.
      public var direction: Int?
      public var dateOrder: DateOrder
      public var decimalComma: Bool
      /// In a single amount column, spending is written without a minus, as card statements do.
      public var spendingIsPositive: Bool

      public var isComplete: Bool { date != nil && (amount != nil || moneyOut != nil || moneyIn != nil) }
    }

    init(text: String, preferring preferred: DateOrder = Table.regionalOrder()) throws {
      let lines = try Self.cells(text)
      guard !lines.isEmpty else { throw Error.noEntries }
      // Banks write the account and the period above the table.
      let header = lines.prefix(60).firstIndex { line in
        let roles = line.cells.map(Role.init(title:))
        return roles.contains(.date)
          && roles.contains { [.amount, .moneyOut, .moneyIn].contains($0) }
      }
      let widest = lines.map(\.cells.count).max() ?? 0
      if let header {
        var titles = lines[header].cells.map { LedgerBankFile.clean($0) }
        while titles.count < widest { titles.append("") }
        columns = titles.enumerated().map { $1.isEmpty ? "Column \($0 + 1)" : $1 }
        rows = lines[(header + 1)...].map(\.cells)
        firstLine = header + 1 < lines.count ? lines[header + 1].number : 0
      } else {
        columns = (0..<widest).map { "Column \($0 + 1)" }
        rows = lines.map(\.cells)
        firstLine = lines[0].number
      }
      guard !rows.isEmpty else { throw Error.noEntries }
      (suggested, dateOrderIsAmbiguous) = Self.suggestion(
        titles: header.map { lines[$0].cells } ?? [], rows: rows, width: widest,
        preferring: preferred)
    }

    /// Month first only where people write it that way.
    public static func regionalOrder(_ locale: Locale = .current) -> DateOrder {
      ["US", "PH", "PW", "FM", "MH", "PR", "GU"].contains(locale.region?.identifier ?? "")
        ? .monthDayYear : .dayMonthYear
    }

    public func texts(in column: Int?) -> [String] {
      guard let column else { return [] }
      return rows.compactMap { column < $0.count ? $0[column] : nil }.filter { !$0.isEmpty }
    }

    /// The rows as `mapping` reads them.
    public func statement(_ mapping: Mapping) -> Statement {
      func cell(_ row: [String], _ column: Int?) -> String {
        guard let column, column < row.count else { return "" }
        return row[column]
      }
      func amount(_ row: [String]) -> ExactDecimal? {
        func value(_ column: Int?) -> ExactDecimal? {
          LedgerBankFile.amount(cell(row, column), decimalComma: mapping.decimalComma)
        }
        func magnitude(_ value: ExactDecimal) -> ExactDecimal {
          value.isNegative ? value.opposite : value
        }
        if mapping.amount == nil {
          // Two columns; banks fill the unused one with 0 or leave it empty.
          if let out = value(mapping.moneyOut), out != .zero { return magnitude(out).opposite }
          return value(mapping.moneyIn).map(magnitude)
        }
        guard let value = value(mapping.amount) else { return nil }
        guard mapping.direction == nil else {
          return switch Self.isMoneyIn(cell(row, mapping.direction)) {
          case true?: magnitude(value)
          case false?: magnitude(value).opposite
          case nil: value
          }
        }
        return mapping.spendingIsPositive ? value.opposite : value
      }
      let usesWords = mapping.amount != nil && mapping.direction != nil
        && !Self.signsAgree(rows: rows[...], mapping: mapping)
      var result = Statement(rows: [], skipped: 0, currency: nil)
      for (index, row) in rows.enumerated() where row.contains(where: { !$0.isEmpty }) {
        guard let day = LedgerBankFile.day(cell(row, mapping.date), order: mapping.dateOrder),
          let amount = amount(row), amount != .zero
        else {
          result.skipped += 1
          continue
        }
        let category = LedgerBankFile.clean(cell(row, mapping.category))
        result.rows.append(
          Row(
            position: firstLine + index, day: day, amount: amount,
            payee: LedgerBankFile.clean(cell(row, mapping.payee)),
            memo: LedgerBankFile.clean(cell(row, mapping.memo)),
            category: category.isEmpty ? nil : category,
            isDirectionUnclear: usesWords && !amount.isNegative
              && Self.isMoneyIn(cell(row, mapping.direction)) == nil))
      }
      return result
    }

    /// What a direction column says: money in, money out, or nothing it is known for. Whole words
    /// only, so "DEPOSIT" is not read as a debit nor "CHECK_PAID" as a credit.
    static func isMoneyIn(_ text: String) -> Bool? {
      let words = text.uppercased().split { !$0.isLetter }.map(String.init)
      // Paying a credit card is not a credit.
      let isCard = zip(words, words.dropFirst()).contains { $0 == "CREDIT" && $1 == "CARD" }
      let moneyIn = !isCard && words.contains { ["C", "CR", "CREDIT", "CREDITS", "DEPOSIT", "DEPOSITS"].contains($0) }
      let moneyOut = words.contains {
        ["D", "DR", "DB", "DEBIT", "DEBITS", "W", "WD", "WDL", "WITHDRAWAL", "WITHDRAWALS"].contains($0)
      }
      return moneyIn == moneyOut ? nil : moneyIn
    }

    // MARK: Columns

    enum Role: Equatable {
      case date, valueDate, payee, memo, category, amount, moneyOut, moneyIn, direction, other

      init(title: String) {
        let words = title.lowercased().split { !$0.isLetter }.map(String.init)
        let text = words.joined(separator: " ")
        func has(_ choices: String...) -> Bool { choices.contains { words.contains($0) } }
        func says(_ choices: String...) -> Bool { choices.contains { text.contains($0) } }
        self =
          if has("balance", "saldo") { .other }
          else if has("date", "dt", "datum", "fecha", "posted", "day") {
            says("value date", "value dt") ? .valueDate : .date
          }
          else if (has("dr") && has("cr")) || text == "type" || says("transaction type", "debit credit", "credit debit") {
            .direction
          }
          else if has("debit", "debits", "withdrawal", "withdrawals", "withdrawl", "dr", "spent")
            || says("paid out", "money out", "outflow")
          { .moneyOut }
          else if has("credit", "credits", "deposit", "deposits", "cr", "received")
            || says("paid in", "money in", "inflow")
          { .moneyIn }
          else if has("amount", "amt", "betrag", "importe", "montant", "value") { .amount }
          else if has("category") { .category }
          else if has("memo", "note", "notes", "comment", "comments") { .memo }
          else if has(
            "description", "narration", "particulars", "payee", "merchant", "details", "remarks",
            "name", "beneficiary", "counterparty")
          { .payee }
          else { .other }
      }
    }

    static func suggestion(
      titles: [String], rows: [[String]], width: Int, preferring preferred: DateOrder
    ) -> (Mapping, Bool) {
      // Which column is which shows in the first rows. What decides amounts and dates is read
      // from all of them: the only minus or the only day after the 12th may come late.
      func texts(_ column: Int?, sampled: Bool = false) -> [String] {
        guard let column else { return [] }
        return (sampled ? rows.prefix(500) : rows[...])
          .compactMap { column < $0.count ? $0[column] : nil }.filter { !$0.isEmpty }
      }
      let roles = titles.map(Role.init(title:))
      func first(_ role: Role) -> Int? { roles.firstIndex(of: role) }
      var mapping = Mapping(
        date: first(.date) ?? first(.valueDate), payee: first(.payee), memo: first(.memo),
        category: first(.category), amount: first(.amount), moneyOut: first(.moneyOut),
        moneyIn: first(.moneyIn), direction: first(.direction), dateOrder: preferred,
        decimalComma: false, spendingIsPositive: false)
      if titles.isEmpty {
        // No titles: the column of days, the column of amounts, and the longest text.
        let columns = Array(0..<width)
        func share(_ column: Int, _ reads: (String) -> Bool) -> Double {
          let values = texts(column, sampled: true)
          return values.isEmpty ? 0 : Double(values.count(where: reads)) / Double(values.count)
        }
        mapping.date = columns.first {
          share($0) { text in DateOrder.allCases.contains { LedgerBankFile.day(text, order: $0) != nil } } > 0.6
        }
        mapping.amount = columns.first {
          $0 != mapping.date
            && share($0) { LedgerBankFile.amount($0, decimalComma: $0.contains(",") && !$0.contains(".")) != nil && !$0.contains(where: \.isLetter) } > 0.6
        }
        mapping.payee = columns.filter { $0 != mapping.date && $0 != mapping.amount }
          .max { a, b in
            func letters(_ c: Int) -> Int { texts(c, sampled: true).reduce(0) { $0 + $1.count(where: \.isLetter) } }
            return letters(a) < letters(b)
          }
      }
      // One amount column says it all, unless the file also splits money out and in.
      if mapping.moneyOut != nil, mapping.moneyIn != nil { mapping.amount = nil }
      if mapping.amount != nil { (mapping.moneyOut, mapping.moneyIn) = (nil, nil) }
      if mapping.payee == nil { (mapping.payee, mapping.memo) = (mapping.memo, nil) }
      let money = texts(mapping.amount) + texts(mapping.moneyOut) + texts(mapping.moneyIn)
      mapping.decimalComma = LedgerBankFile.usesDecimalComma(money)
      if mapping.direction != nil {
        // A "type" column is only a direction when it says so, and it adds nothing where the
        // amounts carry their own minus and agree with it.
        let says = texts(mapping.direction).count { Self.isMoneyIn($0) != nil }
        if says == 0 || says < texts(mapping.direction).count / 2
          || Self.signsAgree(rows: rows[...], mapping: mapping)
        {
          mapping.direction = nil
        }
      }
      if mapping.amount != nil, mapping.direction == nil {
        // A card lists what it was charged without a minus, and a payment to it with one. A bank
        // account's file is mostly spending with a minus. So the commoner sign is the spending.
        var (plain, minus) = (0, 0)
        for text in texts(mapping.amount) {
          guard let value = LedgerBankFile.amount(text, decimalComma: mapping.decimalComma) else {
            continue
          }
          if value.isPositive { plain += 1 } else if value.isNegative { minus += 1 }
        }
        mapping.spendingIsPositive = plain > minus || minus == 0
      }
      let (order, ambiguous) = LedgerBankFile.dateOrder(texts(mapping.date), preferring: preferred)
      mapping.dateOrder = order
      return (mapping, ambiguous)
    }

    /// Whether the file writes money out with a minus wherever its direction column says so, and
    /// money in without one.
    private static func signsAgree(rows: ArraySlice<[String]>, mapping: Mapping) -> Bool {
      guard let column = mapping.amount, let direction = mapping.direction else { return false }
      var hasMinus = false
      for row in rows where column < row.count && direction < row.count {
        guard
          let value = LedgerBankFile.amount(row[column], decimalComma: mapping.decimalComma),
          value != .zero, let isMoneyIn = isMoneyIn(row[direction])
        else { continue }
        guard value.isNegative != isMoneyIn else { return false }
        if value.isNegative { hasMinus = true }
      }
      return hasMinus
    }

    // MARK: Cells

    /// RFC 4180, with whichever separator the file uses. Line numbers are the file's own. A quote
    /// that is never closed would take the lines after it into one cell, so such a file is refused.
    static func cells(_ text: String) throws -> [(number: Int, cells: [String])] {
      let separator = Self.separator(text)
      var lines: [(number: Int, cells: [String])] = []
      var cells: [String] = []
      var cell = ""
      var quoted = false
      var number = 1
      var start = 1
      func trimmed(_ cell: String) -> String { cell.trimmingCharacters(in: .whitespacesAndNewlines) }
      func endLine() throws {
        cells.append(trimmed(cell))
        cell = ""
        if cells.contains(where: { !$0.isEmpty }) {
          guard lines.count < LedgerBankFile.maximumRows else { throw Error.tooManyRows }
          lines.append((start, cells))
        }
        cells = []
      }
      var characters = text.makeIterator()
      var next = characters.next()
      while let character = next {
        next = characters.next()
        if quoted {
          if character == "\"" {
            if next == "\"" {
              cell.append("\"")
              next = characters.next()
            } else {
              quoted = false
              // The quote that closes a cell ends it. After several lines, anything else means the
              // opening one was a stray and this one opens another cell.
              if cell.contains(where: \.isNewline), let next, next != separator, !next.isWhitespace {
                throw Error.unreadable
              }
            }
          } else {
            if character.isNewline { number += 1 }
            cell.append(character)
          }
        } else if character == "\"", trimmed(cell).isEmpty {
          cell = ""
          quoted = true
        } else if character == separator {
          cells.append(trimmed(cell))
          cell = ""
        } else if character.isNewline {
          try endLine()
          number += 1
          start = number
        } else {
          cell.append(character)
        }
      }
      guard !quoted else { throw Error.unreadable }
      try endLine()
      return lines
    }

    /// The separator that splits the most lines into the same number of cells.
    static func separator(_ text: String) -> Character {
      let lines = text.split(whereSeparator: \.isNewline).prefix(200)
      func score(_ separator: Character) -> Int {
        var byCount: [Int: Int] = [:]
        for line in lines {
          var quoted = false
          var count = 0
          for character in line {
            if character == "\"" { quoted.toggle() } else if character == separator, !quoted { count += 1 }
          }
          if count > 0 { byCount[count, default: 0] += 1 }
        }
        return byCount.values.max() ?? 0
      }
      let choices: [Character] = [",", ";", "\t", "|"]
      return choices.max { score($0) < score($1) || score($0) == score($1) && choices.firstIndex(of: $0)! > choices.firstIndex(of: $1)! } ?? ","
    }
  }
}

// MARK: - QIF

extension LedgerBankFile {
  public struct QIFRecord: Equatable, Sendable {
    let position: Int
    let date: String
    let amount: String
    let payee: String
    let memo: String
    let category: String
    /// The parts the entry is divided into; an entry of one part is an ordinary one.
    let parts: Int
  }

  /// The bank, cash and card lists of a QIF file. Categories, prices and investments are left out.
  /// A file with the entries of several accounts names each one before its list.
  static func qifRecords(_ text: String) throws -> [QIFRecord] {
    var records: [QIFRecord] = []
    var fields: [Character: String] = [:]
    var parts = 0
    var isEntryList = false
    var isAccount = false
    var account = ""
    var accounts: Set<String> = []
    for line in text.split(whereSeparator: \.isNewline) {
      let line = line.trimmingCharacters(in: .whitespaces)
      guard let mark = line.first else { continue }
      let value = String(line.dropFirst())
      switch mark {
      case "!":
        let title = value.lowercased().trimmingCharacters(in: .whitespaces)
        isEntryList = ["type:bank", "type:cash", "type:ccard", "type:oth a", "type:oth l"].contains(title)
        isAccount = title == "account"
        (fields, parts) = ([:], 0)
      case "^":
        if isAccount { account = fields["N"] ?? "" }
        if isEntryList, let date = fields["D"], let amount = fields["T"] ?? fields["U"] {
          guard records.count < maximumRows else { throw Error.tooManyRows }
          accounts.insert(account)
          guard accounts.count == 1 else { throw Error.severalAccounts }
          records.append(
            QIFRecord(
              position: records.count + 1, date: date, amount: amount,
              payee: clean(fields["P"] ?? ""), memo: clean(fields["M"] ?? ""),
              category: clean(fields["L"] ?? ""), parts: parts))
        }
        (fields, parts) = ([:], 0)
      default:
        // The first line of each kind is the entry's own; later ones belong to its split.
        if mark == "S" { parts += 1 }
        if fields[mark] == nil { fields[mark] = value }
      }
    }
    return records
  }

  static func qifStatement(_ records: [QIFRecord], order: DateOrder) -> Statement {
    let decimalComma = usesDecimalComma(records.map(\.amount))
    var result = Statement(rows: [], skipped: 0, currency: nil)
    for record in records {
      guard let day = day(record.date, order: order),
        let amount = amount(record.amount, decimalComma: decimalComma), amount != .zero
      else {
        result.skipped += 1
        continue
      }
      guard record.parts < 2 else {
        result.splitEntries += 1
        continue
      }
      // "Food:Groceries/Class" is a category, "[Savings]" the other account of a transfer.
      let isTransfer = record.category.hasPrefix("[") && record.category.contains("]")
      let category = record.category.split(separator: "/").first.map(String.init) ?? ""
      result.rows.append(
        Row(
          position: record.position, day: day, amount: amount, payee: record.payee,
          memo: record.memo, category: isTransfer || category.isEmpty ? nil : category,
          transferAccount: isTransfer
            ? record.category.dropFirst().split(separator: "]").first.map(String.init) : nil))
    }
    return result
  }

  public static func qifDateOrder(
    _ records: [QIFRecord], preferring preferred: DateOrder = Table.regionalOrder()
  ) -> (order: DateOrder, isAmbiguous: Bool) {
    let (order, ambiguous) = dateOrder(records.map(\.date), preferring: preferred)
    return (order, ambiguous)
  }

  public static func statement(ofQIF records: [QIFRecord], order: DateOrder) -> Statement {
    qifStatement(records, order: order)
  }
}

// MARK: - OFX

extension LedgerBankFile {
  /// OFX 1 is SGML, whose values have no closing tag, and OFX 2 is XML. Both are read as a list of
  /// "<NAME>value", which is all a statement needs; nothing in the file is ever resolved or fetched.
  static func ofxStatement(_ text: String) throws -> Statement {
    var result = Statement(rows: [], skipped: 0, currency: nil)
    var fields: [String: String]?
    var count = 0
    var statements = 0
    // The account of the statement being read, and those that had entries.
    var account: [String] = []
    var accounts: Set<[String]> = []
    var rest = text[...]
    while let open = rest.firstIndex(of: "<") {
      let afterOpen = rest.index(after: open)
      guard let close = rest[afterOpen...].firstIndex(of: ">") else { break }
      let name = rest[afterOpen..<close].uppercased()
      rest = rest[rest.index(after: close)...]
      let end = rest.firstIndex(of: "<") ?? rest.endIndex
      let value = unescaped(rest[..<end])
      switch name {
      case "STMTRS", "CCSTMTRS":
        statements += 1
        account = []
      // An entry can name the other account of a transfer; only the statement's own counts.
      case "BANKID", "ACCTID", "ACCTTYPE":
        if fields == nil { account.append(value) }
      case "STMTTRN": fields = [:]
      case "/STMTTRN":
        count += 1
        guard count <= maximumRows else { throw Error.tooManyRows }
        accounts.insert(account.isEmpty ? ["\(statements)"] : account)
        guard accounts.count == 1 else { throw Error.severalAccounts }
        if let fields, let row = ofxRow(fields, position: count) { result.rows.append(row) } else {
          result.skipped += 1
        }
        fields = nil
      case "CURDEF" where !value.isEmpty: result.currency = value.uppercased()
      default:
        // PAYEE holds the name one level down, as NAME; the first of each wins.
        if !name.hasPrefix("/"), !value.isEmpty, fields?[name] == nil { fields?[name] = value }
      }
      rest = rest[end...]
    }
    guard count > 0 else { throw Error.noEntries }
    return result
  }

  private static func ofxRow(_ fields: [String: String], position: Int) -> Row? {
    guard let posted = fields["DTPOSTED"], let written = fields["TRNAMT"],
      let day = day(String(posted.prefix(8)), order: .yearMonthDay),
      let amount = amount(written, decimalComma: written.contains(",") && !written.contains(".")),
      amount != .zero
    else { return nil }
    return Row(
      position: position, day: day, amount: amount, payee: clean(fields["NAME"] ?? ""),
      memo: clean(fields["MEMO"] ?? ""), reference: fields["FITID"].map(clean))
  }

  private static func unescaped(_ text: Substring) -> String {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.contains("&") else { return value }
    for (name, character) in [
      ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "),
      ("&amp;", "&"),
    ] { value = value.replacingOccurrences(of: name, with: character) }
    return value
  }
}

extension ExactDecimal {
  static let zero = try! ExactDecimal("0")

  /// The same amount the other way.
  var opposite: ExactDecimal {
    let plain = rawLiteral.hasPrefix("-") || rawLiteral.hasPrefix("+")
      ? String(rawLiteral.dropFirst()) : rawLiteral
    return (try? ExactDecimal(isPositive ? "-" + plain : plain)) ?? self
  }
}
