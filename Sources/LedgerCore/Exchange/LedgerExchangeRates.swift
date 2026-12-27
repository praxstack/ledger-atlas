import Foundation

#if canImport(FoundationXML)
  import FoundationXML
#endif

/// One day's exchange rates, as the European Central Bank publishes them: how much of each
/// currency one euro buys. They are only for reading totals in one currency (#295). No rate is
/// ever written into a ledger, and no recorded amount is changed by one.
public struct LedgerExchangeRates: Codable, Equatable, Sendable {
  public enum Error: Swift.Error, Equatable, Sendable {
    case unreadable
  }

  /// The day the rates are for. Weekends and holidays have none, so it can be a few days ago.
  public let day: SourceLocalDate
  /// Currency code to how much of it one euro buys. The euro itself is not listed.
  public let perEuro: [String: ExactDecimal]

  public static let maximumBytes = 65_536
  /// Decimals kept until the one rounding that shows, so rounding twice never moves the total.
  private static let workingScale = 30

  public init(day: SourceLocalDate, perEuro: [String: ExactDecimal]) {
    self.day = day
    self.perEuro = perEuro
  }

  /// Reads the bank's daily file. A file that isn't whole, has no day, lists a currency twice, or
  /// has a rate that isn't a positive number is refused: a wrong rate would be a wrong total.
  public init(ecbDailyFile data: Data) throws {
    // The bank's file has no document type. Refusing one rules out entity tricks.
    guard data.count <= Self.maximumBytes, let text = String(data: data, encoding: .utf8),
      !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY")
    else { throw Error.unreadable }
    let reader = ECBDailyFileReader()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.delegate = reader
    // Not true for a file that breaks off, or for what the reader refused.
    guard parser.parse(), reader.openElements == 0, let day = reader.day else { throw Error.unreadable }
    self.init(day: day, perEuro: reader.rates)
    guard isUsable else { throw Error.unreadable }
  }

  /// Saved rates are held to the same rules as downloaded ones.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      day: try container.decode(SourceLocalDate.self, forKey: .day),
      perEuro: try container.decode([String: ExactDecimal].self, forKey: .perEuro))
    guard isUsable else { throw Error.unreadable }
  }

  private var isUsable: Bool {
    !perEuro.isEmpty
      && perEuro.allSatisfy { code, rate in
        code.count == 3 && code.allSatisfy { $0.isASCII && $0.isUppercase } && rate.isPositive
      }
  }

  public func covers(_ unitCode: String) -> Bool { rate(of: unitCode) != nil }

  /// What `amounts` come to together in `unitCode`, to a whole unit, because it is an estimate.
  /// Nil when a currency among them has no rate: a total that leaves one out would mislead.
  public func estimate(_ amounts: [String: ExactDecimal], in unitCode: String) -> CurrencyAmount? {
    guard let target = rate(of: unitCode), let zero = try? ExactDecimal("0") else { return nil }
    var total = zero
    for (unit, amount) in amounts.sorted(by: { $0.key < $1.key }) {
      if unit == unitCode {
        guard let sum = try? total.adding(amount) else { return nil }
        total = sum
        continue
      }
      guard let source = rate(of: unit),
        let converted = try? amount.multiplied(by: target)
          .divided(by: source, scale: Self.workingScale, rounding: .halfEven),
        let sum = try? total.adding(converted)
      else { return nil }
      total = sum
    }
    guard let one = try? ExactDecimal("1"),
      let whole = try? total.divided(by: one, scale: 0, rounding: .halfEven)
    else { return nil }
    return try? CurrencyAmount(unitCode: unitCode, amount: whole)
  }

  private func rate(of unitCode: String) -> ExactDecimal? {
    unitCode == "EUR" ? try? ExactDecimal("1") : perEuro[unitCode]
  }
}

/// Takes the day and the rates from `<Cube time='…'><Cube currency='…' rate='…'/>…</Cube>`.
private final class ECBDailyFileReader: NSObject, XMLParserDelegate {
  var day: SourceLocalDate?
  var rates: [String: ExactDecimal] = [:]
  /// Counted too, because Linux's parser calls a file that breaks off complete.
  var openElements = 0
  /// How deep the day's own element is, while it is open. Only rates inside it are the day's.
  private var dayDepth: Int?

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName: String?, attributes: [String: String] = [:]
  ) {
    openElements += 1
    guard elementName == "Cube" else { return }
    if let time = attributes["time"] {
      guard day == nil, let read = Self.day(time) else { return parser.abortParsing() }
      day = read
      dayDepth = openElements
    }
    guard let currency = attributes["currency"] else { return }
    guard dayDepth != nil, let literal = attributes["rate"], literal.utf8.count <= 32,
      let rate = try? ExactDecimal(literal), rates[currency] == nil
    else { return parser.abortParsing() }
    rates[currency] = rate
  }

  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    if openElements == dayDepth { dayDepth = nil }
    openElements -= 1
  }

  private static func day(_ text: String) -> SourceLocalDate? {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0].count == 4, let year = Int(parts[0]),
      let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }
}
