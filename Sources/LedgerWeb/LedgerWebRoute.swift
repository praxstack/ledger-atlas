import Foundation

/// The pages of the phone and iPad view. Every route only reads: there is no route that
/// changes the ledger.
public enum LedgerWebRoute: Equatable, Sendable {
  case overview
  /// `day` is any day in the month to show (`YYYY-MM-DD`); nil opens on the Mac's current
  /// month.
  case entries(day: String?, accountID: String?, query: String?)
  case insights(day: String?)

  /// The route for a request target such as `/entries?d=2026-12-01&a=acct-1&q=rent`, or nil
  /// when no page lives there.
  public init?(target: String) {
    // A GET form sends spaces as "+"; URLComponents leaves them alone.
    guard let components = URLComponents(string: "http://localhost" + target.replacingOccurrences(of: "+", with: "%20"))
    else { return nil }
    let items = components.queryItems ?? []
    func value(_ name: String) -> String? {
      guard let raw = items.first(where: { $0.name == name })?.value else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.maximumValueLength))
    }
    switch components.path {
    case "/", "":
      self = .overview
    case "/entries":
      self = .entries(
        day: value("d").flatMap(Self.validDay), accountID: value("a"), query: value("q"))
    case "/insights":
      self = .insights(day: value("d").flatMap(Self.validDay))
    default:
      return nil
    }
  }

  /// The request target that opens this route, with its query encoded.
  public var target: String {
    let path: String
    let items: [(String, String?)]
    switch self {
    case .overview:
      return "/"
    case let .entries(day, accountID, query):
      path = "/entries"
      items = [("d", day), ("a", accountID), ("q", query)]
    case let .insights(day):
      path = "/insights"
      items = [("d", day)]
    }
    let query = items.compactMap { name, value in value.map { "\(name)=\(Self.encode($0))" } }
    return query.isEmpty ? path : path + "?" + query.joined(separator: "&")
  }

  /// Percent-encodes a query value, including "&", "=", "+" and "#", so any search text comes
  /// back intact.
  static func encode(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
  }

  /// RFC 3986 unreserved characters, ASCII only, so names in any script are encoded too.
  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  /// Search text and IDs longer than this are cut, so a crafted address cannot make the Mac
  /// do unbounded work.
  static let maximumValueLength = 200

  /// Years a page can show. The report arithmetic steps a few months either side of the
  /// asked-for day, so the far ends of the calendar (year 1, year 9999) are refused here.
  public static let years = 1900...2200

  /// `text` when it is a real calendar day written `YYYY-MM-DD` in `years`.
  static func validDay(_ text: String) -> String? {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
      let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
      Self.years.contains(year), (1...12).contains(month), day >= 1
    else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    guard let date = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
      let range = calendar.range(of: .day, in: .month, for: date), range.contains(day)
    else { return nil }
    return text
  }
}
