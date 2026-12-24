import Foundation

/// The HTTP side of the phone and iPad view, with no networking in it, so every rule is
/// testable: the Mac app's listener hands each raw request here and writes back the bytes.
///
/// The rules:
/// - Only GET and HEAD. Nothing can change the ledger, so there is nothing to POST.
/// - The Host header must name the exact address and port the Mac listens on. A page on
///   another site that points a name at this address (DNS rebinding) is refused.
/// - A device pairs by opening the address the Mac shows, which carries a 256-bit pairing key
///   (`/pair?k=…`). The gate answers with a session cookie (HttpOnly, SameSite=Strict) and sends
///   the browser on to `/`, so the key leaves the address bar. Every page needs that cookie.
/// - Keys and cookies are compared in constant time and live only in memory: a new pairing key
///   and no sessions each time the view starts.
/// - Every answer forbids caching, framing, scripts and outside requests.
public final class LedgerWebGate: @unchecked Sendable {
  public struct Response: Equatable, Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
      self.status = status
      self.headers = headers
      self.body = body
    }

    public var reason: String {
      switch status {
      case 200: "OK"
      case 303: "See Other"
      case 400: "Bad Request"
      case 401: "Unauthorized"
      case 404: "Not Found"
      case 405: "Method Not Allowed"
      case 421: "Misdirected Request"
      default: "Error"
      }
    }

    /// The response as bytes on the wire. `includeBody` is false for HEAD.
    public func serialized(includeBody: Bool = true) -> Data {
      var lines = ["HTTP/1.1 \(status) \(reason)"]
      var all = LedgerWebGate.securityHeaders
      for (name, value) in headers { all[name] = value }
      all["Content-Length"] = String(body.count)
      all["Connection"] = "close"
      for name in all.keys.sorted() { lines.append("\(name): \(all[name]!)") }
      var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
      if includeBody { data.append(body) }
      return data
    }
  }

  /// The cookie that carries a paired device's session.
  public static let cookieName = "ledger_atlas_session"
  /// Most devices paired at once. Pairing one more forgets the oldest.
  public static let maximumSessions = 8

  static let securityHeaders: [String: String] = [
    "Cache-Control": "no-store",
    "Pragma": "no-cache",
    "Content-Security-Policy":
      "default-src 'none'; style-src 'unsafe-inline'; img-src data:; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
    "Cross-Origin-Opener-Policy": "same-origin",
    "Cross-Origin-Resource-Policy": "same-origin",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
  ]

  /// The key in the pairing address. It works once: a successful pair replaces it, so a link
  /// left in a browser's history or a chat can't pair another device.
  public var pairingKey: String { lock.withLock { key } }
  /// `host:port` the listener is bound to; requests naming anything else are refused.
  public let authority: String

  private let lock = NSLock()
  private var sessions: [String] = []
  private var key: String

  public init(authority: String, pairingKey: String = LedgerWebGate.randomKey()) {
    self.authority = authority.lowercased()
    self.key = pairingKey
  }

  /// The address a device opens to pair: shown on the Mac and in its QR code.
  public var pairingURL: URL {
    URL(string: "http://\(authority)/pair?k=\(pairingKey)")!
  }

  /// 32 random bytes from the system's secure generator, as lowercase hex.
  public static func randomKey() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
      .joined()
  }

  /// Answers one raw HTTP request. `page` builds the page for a route; it runs only for a
  /// paired device.
  public func respond(
    to request: String, page: @Sendable (LedgerWebRoute) async -> LedgerWebPage
  ) async -> (response: Response, includeBody: Bool) {
    guard let parsed = Self.parse(request) else { return (Self.text(400, "Bad request"), true) }
    let includeBody = parsed.method != "HEAD"
    guard parsed.method == "GET" || parsed.method == "HEAD" else {
      var refused = Self.text(405, "This view is read-only.")
      refused = Response(status: refused.status, headers: refused.headers.merging(["Allow": "GET, HEAD"]) { $1 }, body: refused.body)
      return (refused, includeBody)
    }
    guard parsed.host == authority else { return (Self.text(421, "Wrong address"), includeBody) }
    guard let components = URLComponents(string: "http://localhost" + parsed.target) else {
      return (Self.text(400, "Bad request"), includeBody)
    }

    if components.path == "/pair" {
      let offered = components.queryItems?.first { $0.name == "k" }?.value ?? ""
      guard let session = redeem(offered) else {
        // A paired device reopening a spent link just goes to its pages.
        if isPaired(cookieHeader: parsed.cookie) {
          return (Response(status: 303, headers: ["Location": "/"]), includeBody)
        }
        return (Self.html(401, LedgerWebHTML.notPaired()), includeBody)
      }
      return (
        Response(
          status: 303,
          headers: [
            "Location": "/",
            "Set-Cookie": "\(Self.cookieName)=\(session); Path=/; HttpOnly; SameSite=Strict",
          ]),
        includeBody
      )
    }
    if components.path == "/favicon.ico" || components.path == "/robots.txt" {
      return (Self.text(404, "Not found"), includeBody)
    }
    guard isPaired(cookieHeader: parsed.cookie) else {
      return (Self.html(401, LedgerWebHTML.notPaired()), includeBody)
    }
    guard let route = LedgerWebRoute(target: parsed.target) else {
      return (Self.text(404, "Not found"), includeBody)
    }
    let built = await page(route)
    return (Self.html(200, LedgerWebHTML.document(built)), includeBody)
  }

  /// Forgets every paired device.
  public func forgetSessions() {
    lock.withLock { sessions.removeAll() }
  }

  public var sessionCount: Int { lock.withLock { sessions.count } }

  // MARK: Sessions

  /// Checks the offered pairing key and, when it matches, replaces the key and opens a
  /// session, in one step so two requests can't both use one key.
  private func redeem(_ offered: String) -> String? {
    let session = Self.randomKey()
    let next = Self.randomKey()
    return lock.withLock {
      guard Self.constantTimeEquals(offered, key) else { return nil }
      key = next
      sessions.append(session)
      if sessions.count > Self.maximumSessions { sessions.removeFirst(sessions.count - Self.maximumSessions) }
      return session
    }
  }

  private func isPaired(cookieHeader: String?) -> Bool {
    guard let cookieHeader else { return false }
    let offered = cookieHeader.split(separator: ";").compactMap { pair -> String? in
      let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      return parts.count == 2 && parts[0] == Self.cookieName ? parts[1] : nil
    }
    let known = lock.withLock { sessions }
    // Check every offered value against every session without stopping early.
    var match = false
    for value in offered {
      for session in known where Self.constantTimeEquals(value, session) { match = true }
    }
    return match
  }

  // MARK: Parsing

  struct ParsedRequest: Equatable {
    let method: String
    let target: String
    let host: String?
    let cookie: String?
  }

  static func parse(_ request: String) -> ParsedRequest? {
    let head = request.components(separatedBy: "\r\n\r\n").first ?? request
    let lines = head.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" })
    guard let first = lines.first else { return nil }
    let parts = first.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else { return nil }
    var host: String?
    var cookie: String?
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      switch name {
      case "host": host = value.lowercased()
      case "cookie": cookie = cookie.map { $0 + "; " + value } ?? value
      default: break
      }
    }
    return ParsedRequest(method: parts[0], target: parts[1], host: host, cookie: cookie)
  }

  static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    var difference = UInt8(truncatingIfNeeded: a.count ^ b.count)
    for index in 0..<max(a.count, b.count) {
      let x = index < a.count ? a[index] : 0
      let y = index < b.count ? b[index] : 0
      difference |= x ^ y
    }
    return difference == 0 && a.count == b.count
  }

  private static func text(_ status: Int, _ message: String) -> Response {
    Response(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(message.utf8))
  }

  private static func html(_ status: Int, _ document: String) -> Response {
    Response(status: status, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(document.utf8))
  }
}
