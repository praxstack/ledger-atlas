import Foundation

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

  public init(day: SourceLocalDate, perEuro: [String: ExactDecimal]) {
    self.day = day
    self.perEuro = perEuro
  }

  /// Reads the bank's daily file. A file with no day, a currency listed twice, or a rate that isn't
  /// a positive number is refused whole: a wrong rate would be a wrong total.
  public init(ecbDailyFile data: Data) throws {
    guard data.count <= Self.maximumBytes, let text = String(data: data, encoding: .utf8) else {
      throw Error.unreadable
    }
    var day: SourceLocalDate?
    var rates: [String: ExactDecimal] = [:]
    for tag in text.split(separator: "<") where tag.hasPrefix("Cube") {
      if let time = Self.attribute("time", in: tag) {
        guard day == nil, let read = Self.day(time) else { throw Error.unreadable }
        day = read
      }
      guard let currency = Self.attribute("currency", in: tag) else { continue }
      guard currency.count == 3, currency.allSatisfy({ $0.isASCII && $0.isUppercase }),
        let literal = Self.attribute("rate", in: tag), literal.utf8.count <= 32,
        let rate = try? ExactDecimal(literal), rate.isPositive, rates[currency] == nil
      else { throw Error.unreadable }
      rates[currency] = rate
    }
    guard let day, !rates.isEmpty else { throw Error.unreadable }
    self.init(day: day, perEuro: rates)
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
          .divided(by: source, scale: 6, rounding: .halfEven),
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

  private static func attribute(_ name: String, in tag: Substring) -> String? {
    for quote in ["'", "\""] {
      guard let start = tag.range(of: " \(name)=\(quote)") else { continue }
      let rest = tag[start.upperBound...]
      guard let end = rest.range(of: quote) else { return nil }
      return String(rest[..<end.lowerBound])
    }
    return nil
  }

  private static func day(_ text: String) -> SourceLocalDate? {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0].count == 4, let year = Int(parts[0]),
      let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }
}
