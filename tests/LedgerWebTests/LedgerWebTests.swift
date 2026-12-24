import Foundation
import Testing

@testable import LedgerWeb

// MARK: Routes

@Test func routesParseEveryPageAndRefuseUnknownPaths() {
  #expect(LedgerWebRoute(target: "/") == .overview)
  #expect(LedgerWebRoute(target: "/entries") == .entries(day: nil, accountID: nil, query: nil))
  #expect(
    LedgerWebRoute(target: "/entries?d=2026-12-01&a=acct-1&q=rent+%26+bills")
      == .entries(day: "2026-12-01", accountID: "acct-1", query: "rent & bills"))
  #expect(LedgerWebRoute(target: "/insights?d=2026-02-28") == .insights(day: "2026-02-28"))
  #expect(LedgerWebRoute(target: "/insights?d=2026-02-30") == .insights(day: nil), "not a real day")
  #expect(LedgerWebRoute(target: "/insights?d=9999-12-01") == .insights(day: nil), "too far ahead to report on")
  #expect(LedgerWebRoute(target: "/entries?d=0001-01-01") == .entries(day: nil, accountID: nil, query: nil))
  #expect(LedgerWebRoute(target: "/insights?d=2200-12-31") == .insights(day: "2200-12-31"))
  #expect(LedgerWebRoute(target: "/insights?d=26-2-3") == .insights(day: nil))
  #expect(LedgerWebRoute(target: "/entries?q=%20%20") == .entries(day: nil, accountID: nil, query: nil))
  #expect(LedgerWebRoute(target: "/pair") == nil)
  #expect(LedgerWebRoute(target: "/api/transactions") == nil)
  #expect(LedgerWebRoute(target: "/entries/../etc") == nil)
}

@Test func routeTargetsRoundTripAnySearchText() {
  for query in ["a+b", "rent & bills", "50% off", "café #2", "x=y", "₹ 500", "<script>"] {
    let route = LedgerWebRoute.entries(day: "2026-12-01", accountID: "id with space", query: query)
    #expect(LedgerWebRoute(target: route.target) == route, "\(query) → \(route.target)")
  }
  #expect(LedgerWebRoute.overview.target == "/")
  #expect(LedgerWebRoute.insights(day: nil).target == "/insights")
}

@Test func routeValuesAreCut() {
  let long = String(repeating: "a", count: 5_000)
  guard case let .entries(_, _, query) = LedgerWebRoute(target: "/entries?q=\(long)") else {
    Issue.record("no route")
    return
  }
  #expect(query?.count == LedgerWebRoute.maximumValueLength)
}

// MARK: Gate

private let authority = "192.168.1.20:52001"

private func request(
  _ target: String, method: String = "GET", host: String? = authority, cookie: String? = nil
) -> String {
  var lines = ["\(method) \(target) HTTP/1.1"]
  if let host { lines.append("Host: \(host)") }
  if let cookie { lines.append("Cookie: \(cookie)") }
  lines.append("User-Agent: test")
  return lines.joined(separator: "\r\n") + "\r\n\r\n"
}

private let samplePage = LedgerWebPage.unavailable(message: "sample page body")

private func pair(_ gate: LedgerWebGate) async -> String {
  let (response, _) = await gate.respond(to: request("/pair?k=\(gate.pairingKey)")) { _ in samplePage }
  let cookie = response.headers["Set-Cookie"] ?? ""
  return String(cookie.split(separator: ";").first ?? "")
}

@Test func pairingSetsAStrictHttpOnlyCookieAndLeavesTheKeyBehind() async throws {
  let gate = LedgerWebGate(authority: authority)
  let redeemed = gate.pairingKey
  let (response, _) = await gate.respond(to: request("/pair?k=\(redeemed)")) { _ in samplePage }
  #expect(response.status == 303)
  #expect(response.headers["Location"] == "/")
  let cookie = try #require(response.headers["Set-Cookie"])
  #expect(cookie.hasPrefix("\(LedgerWebGate.cookieName)="))
  #expect(cookie.contains("HttpOnly"))
  #expect(cookie.contains("SameSite=Strict"))
  #expect(!cookie.contains(redeemed), "the session is not the pairing key")
  #expect(gate.sessionCount == 1)
  #expect(gate.pairingURL.absoluteString == "http://\(authority)/pair?k=\(gate.pairingKey)")
  #expect(gate.pairingKey.count == 64)
}

@Test func aPairingKeyWorksOnce() async {
  let gate = LedgerWebGate(authority: authority)
  let used = gate.pairingKey
  let first = await gate.respond(to: request("/pair?k=\(used)")) { _ in samplePage }
  #expect(first.response.status == 303)
  #expect(gate.pairingKey != used, "a successful pair replaces the key")
  #expect(gate.pairingURL.absoluteString.hasSuffix(gate.pairingKey))
  let again = await gate.respond(to: request("/pair?k=\(used)")) { _ in samplePage }
  #expect(again.response.status == 401, "the old key no longer pairs")
  #expect(again.response.headers["Set-Cookie"] == nil)
  #expect(gate.sessionCount == 1)
  let wrong = gate.pairingKey
  _ = await gate.respond(to: request("/pair?k=nope")) { _ in samplePage }
  #expect(gate.pairingKey == wrong, "a wrong key leaves the current one alone")
  let next = await gate.respond(to: request("/pair?k=\(gate.pairingKey)")) { _ in samplePage }
  #expect(next.response.status == 303, "the new key pairs the next device")
  #expect(gate.sessionCount == 2)

  let cookie = String((first.response.headers["Set-Cookie"] ?? "").split(separator: ";").first ?? "")
  let reopened = await gate.respond(to: request("/pair?k=\(used)", cookie: cookie)) { _ in samplePage }
  #expect(reopened.response.status == 303, "a paired device reopening the spent link goes to its pages")
  #expect(reopened.response.headers["Location"] == "/")
  #expect(reopened.response.headers["Set-Cookie"] == nil)
  #expect(gate.sessionCount == 2)
}

@Test func pagesNeedAPairedSession() async {
  let gate = LedgerWebGate(authority: authority)
  let unpaired = await gate.respond(to: request("/")) { _ in samplePage }
  #expect(unpaired.response.status == 401)
  #expect(!String(decoding: unpaired.response.body, as: UTF8.self).contains("sample page body"))

  let wrongKey = await gate.respond(to: request("/pair?k=nope")) { _ in samplePage }
  #expect(wrongKey.response.status == 401)
  #expect(wrongKey.response.headers["Set-Cookie"] == nil)

  let forged = await gate.respond(to: request("/", cookie: "\(LedgerWebGate.cookieName)=\(gate.pairingKey)")) { _ in
    samplePage
  }
  #expect(forged.response.status == 401, "the pairing key is not a session")

  let cookie = await pair(gate)
  let paired = await gate.respond(to: request("/", cookie: "other=1; " + cookie)) { _ in samplePage }
  #expect(paired.response.status == 200)
  #expect(String(decoding: paired.response.body, as: UTF8.self).contains("sample page body"))

  gate.forgetSessions()
  let forgotten = await gate.respond(to: request("/", cookie: cookie)) { _ in samplePage }
  #expect(forgotten.response.status == 401)
}

@Test func gatePassesTheRouteToThePageSource() async {
  let gate = LedgerWebGate(authority: authority)
  let cookie = await pair(gate)
  let seen = RouteBox()
  _ = await gate.respond(to: request("/entries?d=2026-11-01&q=tea", cookie: cookie)) { route in
    await seen.set(route)
    return samplePage
  }
  #expect(await seen.route == .entries(day: "2026-11-01", accountID: nil, query: "tea"))
  let missing = await gate.respond(to: request("/admin", cookie: cookie)) { _ in samplePage }
  #expect(missing.response.status == 404)
}

private actor RouteBox {
  var route: LedgerWebRoute?
  func set(_ route: LedgerWebRoute) { self.route = route }
}

@Test func onlyReadingMethodsAreAllowed() async {
  let gate = LedgerWebGate(authority: authority)
  let cookie = await pair(gate)
  for method in ["POST", "PUT", "DELETE", "PATCH", "OPTIONS"] {
    let answer = await gate.respond(to: request("/", method: method, cookie: cookie)) { _ in samplePage }
    #expect(answer.response.status == 405, "\(method)")
    #expect(answer.response.headers["Allow"] == "GET, HEAD")
  }
  let head = await gate.respond(to: request("/", method: "HEAD", cookie: cookie)) { _ in samplePage }
  #expect(head.response.status == 200)
  #expect(!head.includeBody)
  let wire = head.response.serialized(includeBody: head.includeBody)
  #expect(String(decoding: wire, as: UTF8.self).hasSuffix("\r\n\r\n"))
}

@Test func requestsForAnotherHostAreRefused() async {
  let gate = LedgerWebGate(authority: authority)
  let cookie = await pair(gate)
  for host in [nil, "evil.example", "192.168.1.20", "192.168.1.20:1", "localhost:52001"] as [String?] {
    let answer = await gate.respond(to: request("/", host: host, cookie: cookie)) { _ in samplePage }
    #expect(answer.response.status == 421, "\(host ?? "no host")")
  }
  let pairing = await gate.respond(to: request("/pair?k=\(gate.pairingKey)", host: "evil.example")) { _ in samplePage }
  #expect(pairing.response.status == 421, "DNS rebinding can't pair either")
  let upper = await gate.respond(to: request("/", host: authority.uppercased(), cookie: cookie)) { _ in samplePage }
  #expect(upper.response.status == 200, "host names compare without case")
}

@Test func malformedRequestsAreRefused() async {
  let gate = LedgerWebGate(authority: authority)
  for raw in ["", "GET\r\n\r\n", "GET / \r\n\r\n", "GET http://x/ HTTP/1.1\r\nHost: \(authority)\r\n\r\n", "garbage"] {
    let answer = await gate.respond(to: raw) { _ in samplePage }
    #expect(answer.response.status == 400, "\(raw.debugDescription)")
  }
}

@Test func everyAnswerForbidsCachingFramingAndScripts() async {
  let gate = LedgerWebGate(authority: authority)
  let cookie = await pair(gate)
  for target in ["/", "/nothing-here", "/pair?k=bad"] {
    let answer = await gate.respond(to: request(target, cookie: cookie)) { _ in samplePage }
    let head = String(decoding: answer.response.serialized(), as: UTF8.self)
      .components(separatedBy: "\r\n\r\n")[0]
    #expect(head.contains("Cache-Control: no-store"))
    #expect(head.contains("Content-Security-Policy: default-src 'none'"))
    #expect(!head.contains("script-src"), "no script source is ever allowed")
    #expect(head.contains("X-Frame-Options: DENY"))
    #expect(head.contains("Referrer-Policy: no-referrer"))
    #expect(head.contains("Connection: close"))
    #expect(head.contains("Content-Length: \(answer.response.body.count)"))
  }
}

@Test func sessionsAreCapped() async {
  let gate = LedgerWebGate(authority: authority)
  let first = await pair(gate)
  for _ in 0..<LedgerWebGate.maximumSessions { _ = await pair(gate) }
  #expect(gate.sessionCount == LedgerWebGate.maximumSessions)
  let oldest = await gate.respond(to: request("/", cookie: first)) { _ in samplePage }
  #expect(oldest.response.status == 401, "pairing one more forgets the oldest")
}

@Test func keysAreRandomAndComparedExactly() {
  let keys = Set((0..<50).map { _ in LedgerWebGate.randomKey() })
  #expect(keys.count == 50)
  #expect(keys.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
  #expect(LedgerWebGate.constantTimeEquals("abc", "abc"))
  #expect(!LedgerWebGate.constantTimeEquals("abc", "abd"))
  #expect(!LedgerWebGate.constantTimeEquals("abc", "abcd"))
  #expect(!LedgerWebGate.constantTimeEquals("", "a"))
}

// MARK: HTML

private let header = LedgerWebHeader(ledgerName: "Home <ledger>", updated: "17:40", hidesAmounts: false)

private func overview(name: String = "Groceries") -> LedgerWebOverview {
  LedgerWebOverview(
    header: header,
    netWorth: LedgerWebAmount("₹4,83,676.30"),
    netWorthChange: LedgerWebAmount("+₹1,200.00", tone: .positive),
    monthTitle: "December 2026",
    month: LedgerWebCashFlow(
      income: LedgerWebAmount("₹90,000.00", tone: .positive), expense: LedgerWebAmount("₹41,250.00"),
      net: LedgerWebAmount("+₹48,750.00", tone: .positive)),
    spending: [LedgerWebBar(name: name, amount: "₹8,000.00", share: 0.4)],
    budgets: [
      LedgerWebBudget(
        name: "Food", spent: "₹9,000.00", limit: "₹8,000.00",
        remaining: LedgerWebAmount("₹1,000.00", tone: .negative), fraction: 1.125)
    ],
    recent: [LedgerWebEntry(title: "Chai", detail: "Food · Cash", amount: LedgerWebAmount("−₹20.00"))],
    groups: [
      LedgerWebAccountGroup(
        name: "Bank", subtotal: "₹4,00,000.00",
        accounts: [LedgerWebAccount(id: "acct 1", name: "HDFC", balance: LedgerWebAmount("₹4,00,000.00"))])
    ])
}

@Test func overviewShowsItsFiguresAndLinksAccountsToTheirEntries() {
  let html = LedgerWebHTML.document(.overview(overview()))
  for text in ["₹4,83,676.30", "+₹1,200.00", "December 2026", "Groceries", "Chai", "HDFC", "₹1,000.00</span> over"] {
    #expect(html.contains(text), "\(text)")
  }
  #expect(html.contains(#"href="/entries?a=acct%201""#))
  #expect(html.contains(#"<a href="/" aria-current="page">Overview</a>"#))
  #expect(html.contains("width:40.0%"))
  #expect(html.contains("width:100.0%"), "an overspent budget's bar stops at full")
  #expect(html.contains("Read-only"))
}

@Test func ledgerTextIsEscapedEverywhere() {
  let hostile = #"<script>alert(1)</script>" onmouseover="x"#
  let html = LedgerWebHTML.document(.overview(overview(name: hostile)))
  #expect(!html.contains("<script>"))
  #expect(!html.contains(#"" onmouseover=""#))
  #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;&quot; onmouseover=&quot;x"))
  #expect(html.contains("Home &lt;ledger&gt;"))
  #expect(LedgerWebHTML.escape("a&b'c\u{0}d\u{1B}") == "a&amp;b&#39;cd")
}

@Test func noPageCarriesScriptsOrOutsideResources() {
  let pages: [LedgerWebPage] = [
    .overview(overview()),
    .entries(entriesPage()),
    .insights(
      LedgerWebInsights(
        header: header,
        period: LedgerWebPeriod(title: "November 2026", day: "2026-11-01", previousDay: nil, nextDay: "2026-12-01"),
        cashFlow: overview().month, spending: [], income: [],
        trend: [
          LedgerWebTrendPoint(label: "Nov", income: "₹1", expense: "₹2", incomeShare: 0.5, expenseShare: 1)
        ],
        budgets: [])),
    .unavailable(message: "No ledger"),
  ]
  for page in pages {
    let html = LedgerWebHTML.document(page)
    #expect(html.hasPrefix("<!doctype html>"))
    #expect(!html.lowercased().contains("<script"))
    #expect(!html.contains("http://") && !html.contains("https://"), "no outside requests")
    #expect(!html.contains("method=\"post\""))
  }
  #expect(!LedgerWebHTML.notPaired().contains("<script"))
}

private func entriesPage(query: String = "rent & bills") -> LedgerWebEntries {
  LedgerWebEntries(
    header: header,
    period: LedgerWebPeriod(title: "December 2026", day: "2026-12-01", previousDay: "2026-11-01", nextDay: nil),
    accounts: [.init(id: "a1", name: "Cash"), .init(id: "a2", name: "HDFC")],
    accountID: "a2", query: query,
    days: [
      LedgerWebDay(
        title: "Monday, 21 December 2026",
        entries: [LedgerWebEntry(title: "Rent", detail: "Housing · HDFC", amount: LedgerWebAmount("−₹20,000.00"))])
    ],
    matchCount: 401, omittedCount: 1)
}

@Test func entriesKeepTheFilterAcrossMonthsAndSayWhatIsLeftOut() {
  let html = LedgerWebHTML.document(.entries(entriesPage()))
  #expect(html.contains(#"<option value="a2" selected>HDFC</option>"#))
  #expect(html.contains(#"value="rent &amp; bills""#))
  #expect(html.contains(#"href="/entries?d=2026-11-01&amp;a=a2&amp;q=rent%20%26%20bills""#))
  #expect(html.contains(#"<span class="off" aria-hidden="true">›</span>"#), "no next month")
  #expect(html.contains("401 entries"))
  #expect(html.contains("1 older entries in this month are not shown"))
  #expect(html.contains(#"<input type="hidden" name="d" value="2026-12-01">"#))
}

@Test func hiddenAmountsAreSaidInTheHeader() {
  let hidden = LedgerWebHeader(ledgerName: "L", updated: "9:00", hidesAmounts: true)
  let page = LedgerWebEntries(
    header: hidden, period: entriesPage().period, accounts: [], accountID: nil, query: "", days: [],
    matchCount: 0, omittedCount: 0)
  let html = LedgerWebHTML.document(.entries(page))
  #expect(html.contains("Amounts hidden on your Mac"))
  #expect(html.contains("No entries match in December 2026."))
  #expect(html.contains("0 entries"))
}

@Test func barsAndSharesAreClamped() {
  #expect(LedgerWebBar(name: "x", amount: "1", share: 7).share == 1)
  #expect(LedgerWebBar(name: "x", amount: "1", share: -1).share == 0)
  #expect(LedgerWebBar(name: "x", amount: "1", share: .nan).share == 0)
  #expect(LedgerWebBudget(name: "b", spent: "", limit: "", remaining: .init(""), fraction: .infinity).fraction == 0)
}

// MARK: Addresses

@Test func onlyPrivateHomeAddressesQualify() {
  for address in ["10.0.0.4", "172.16.0.1", "172.31.255.255", "192.168.1.20"] {
    #expect(LedgerWebAddress.isPrivateIPv4(address), "\(address)")
  }
  for address in [
    "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.0.1", "169.254.10.1", "127.0.0.1", "0.0.0.0",
    "100.64.0.1", "192.168.1", "192.168.1.256", "a.b.c.d", "",
  ] {
    #expect(!LedgerWebAddress.isPrivateIPv4(address), "\(address)")
  }
  #expect(LedgerWebAddress.isLocalPeer("127.0.0.1"))
  #expect(LedgerWebAddress.isLocalPeer("::1"))
  #expect(LedgerWebAddress.isLocalPeer("::ffff:192.168.0.9"))
  #expect(!LedgerWebAddress.isLocalPeer("::ffff:8.8.8.8"))
  #expect(!LedgerWebAddress.isLocalPeer("2001:db8::1"))
}

@Test func wiFiIsPreferred() {
  let ordered = LedgerWebAddress.order([
    .init(interface: "bridge100", address: "192.168.64.1"),
    .init(interface: "en1", address: "10.0.0.2"),
    .init(interface: "en0", address: "192.168.1.20"),
  ])
  #expect(ordered.map(\.interface) == ["en0", "en1", "bridge100"])
  // Whatever this machine has, every candidate is private.
  #expect(LedgerWebAddress.candidates().allSatisfy { LedgerWebAddress.isPrivateIPv4($0.address) })
}
