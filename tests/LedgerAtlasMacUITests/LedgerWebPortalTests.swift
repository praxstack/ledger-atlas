import Foundation
import LedgerCore
import LedgerStore
import LedgerWeb
import Network
import Testing

@testable import LedgerAtlasMacUI

// MARK: Pages from a ledger

private let origin = try! LedgerOrigin(id: String(repeating: "7", count: 64), label: "tests")

private func key(_ seed: String) -> String { String(repeating: seed, count: 64 / seed.count) }

private func entry(
  _ seed: String, _ account: LedgerAccount, _ direction: LedgerEffectDirection, _ literal: String,
  kind: LedgerTransactionKind, category: LedgerCategory? = nil, month: Int, day: Int,
  note: String? = nil, literals: [LedgerSourceLiteral] = []
) throws -> LedgerTransactionSnapshot {
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: month, day: day)),
    in: SourceTimeZone(fixedOffsetSeconds: 19_800), precision: .minute)
  let draft = try LedgerTransactionDraft(
    effects: [
      try LedgerTransactionEffect(
        accountID: account.id, direction: direction,
        amount: try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal)))
    ], categoryID: category?.id, kind: kind, occurredAt: when, note: note,
    sourceLiterals: literals, origin: origin)
  let id = try StableLedgerID.transaction(origin: origin, localKey: key(seed))
  let revision = try LedgerTransactionRevision(
    id: try StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
    predecessorID: nil, draft: draft, createdAt: UTCInstant(epochMilliseconds: 0))
  return try LedgerTransactionSnapshot(id: id, currentRevision: revision)
}

private struct Fixture {
  let snapshot: LedgerStore.LedgerReadSnapshot
  let bank: LedgerAccount
  let wallet: LedgerAccount
  let hidden: LedgerAccount

  init() throws {
    bank = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("a")), name: "Everyday Bank",
      currencyUnit: "INR", origin: origin)
    wallet = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("b")), name: "Wallet <cash>",
      currencyUnit: "INR", origin: origin)
    hidden = try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key("c")), name: "Old card",
      currencyUnit: "INR", origin: origin, hidden: true)
    let food = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("f")), name: "Food", kind: .expense,
      origin: origin)
    let rent = try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key("e")), name: "Rent", kind: .expense,
      origin: origin)
    let transactions = [
      try entry("1", bank, .increase, "100000", kind: .income, month: 10, day: 1, note: "Salary"),
      try entry("2", bank, .decrease, "30000", kind: .expense, category: rent, month: 11, day: 2),
      try entry("3", wallet, .decrease, "250", kind: .expense, category: food, month: 11, day: 5, note: "Chai & samosa"),
      try entry("4", bank, .increase, "100000", kind: .income, month: 11, day: 1, note: "Salary"),
    ]
    snapshot = LedgerStore.LedgerReadSnapshot(
      accounts: [bank, wallet, hidden], transactions: transactions,
      revisionHistory: transactions.map(\.currentRevision), undisplayedImportedEventCount: 0,
      categories: [food, rent])
  }

  func input(hidesAmounts: Bool = false) -> LedgerWebPages.Input {
    LedgerWebPages.Input(
      snapshot: snapshot, ledgerName: "Home",
      settings: LedgerProductSettings(
        localeIdentifier: "en_IN", timeZoneIdentifier: "Asia/Kolkata", hidesAmounts: hidesAmounts),
      // 20 Nov 2026, 12:00 in India.
      now: Date(timeIntervalSince1970: 1_795_156_200))
  }
}

@Test func phoneSearchFindsTheWholePaymentNoteOnEachSplitLine() throws {
  let fixture = try Fixture()
  let input = fixture.input()
  let literals = [
    try LedgerSourceLiteral(field: "split.purchaseID", literal: key("9")),
    try LedgerSourceLiteral(field: "split.note", literal: "Café market"),
  ]
  let lines = [
    try entry("5", fixture.bank, .decrease, "20", kind: .expense, month: 11, day: 5,
      note: "Tea", literals: literals),
    try entry("6", fixture.bank, .decrease, "30", kind: .expense, month: 11, day: 5,
      note: "Rice", literals: literals),
  ]
  let snapshot = LedgerStore.LedgerReadSnapshot(
    accounts: [fixture.bank], transactions: lines, revisionHistory: lines.map(\.currentRevision),
    undisplayedImportedEventCount: 0)
  let page = LedgerWebPages.page(
    for: .entries(day: "2026-11-05", accountID: fixture.bank.id, query: "CAFE MARKET"),
    input: .init(snapshot: snapshot, ledgerName: "Home", settings: input.settings, now: input.now))
  guard case let .entries(search) = page else {
    Issue.record("Expected an entries page")
    return
  }
  #expect(search.matchCount == 2)
}

@Test func overviewPageMatchesTheMacFigures() throws {
  let fixture = try Fixture()
  guard case let .overview(page) = LedgerWebPages.page(for: .overview, input: fixture.input()) else {
    Issue.record("not an overview")
    return
  }
  let model = try OverviewModel(
    snapshot: fixture.snapshot, today: SourceLocalDate(year: 2026, month: 11, day: 20), rule: LedgerPeriodRule())
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  #expect(page.netWorth.text == formatter.parts(model.netWorth).text)
  #expect(page.netWorth.text.contains("1,69,750"))
  #expect(page.monthTitle.contains("November"))
  #expect(page.month.income.tone == .positive)
  #expect(page.spending.map(\.name) == ["Rent", "Food"])
  #expect(page.recent.first?.title == "Chai & samosa")
  #expect(page.groups.flatMap(\.accounts).map(\.name) == ["Everyday Bank", "Wallet <cash>"])
  #expect(page.header.ledgerName == "Home")
  #expect(!page.header.hidesAmounts)

  let html = LedgerWebHTML.document(.overview(page))
  #expect(html.contains("Wallet &lt;cash&gt;"))
  #expect(html.contains("Chai &amp; samosa"))
}

/// Money Manager's marks: a deleted, a hidden and a left-out account add nothing to net worth on
/// the Mac or the phone view, while what was spent on them still counts as spending.
@Test func uncountedAccountsStayOutOfNetWorthButNotOutOfSpending() throws {
  let fixture = try Fixture()
  let deleted = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("1d")), name: "Closed card",
    currencyUnit: "INR", origin: origin, lifecycle: .tombstoned)
  let leftOut = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: key("1e")), name: "Family fund",
    currencyUnit: "INR", origin: origin, includeInTotals: false)
  let transactions = try fixture.snapshot.transactions + [
    entry("5", deleted, .increase, "4000", kind: .income, month: 11, day: 3),
    entry("6", leftOut, .increase, "2000", kind: .income, month: 11, day: 3),
    entry("7", fixture.hidden, .increase, "1000", kind: .income, month: 11, day: 3),
  ]
  let snapshot = LedgerStore.LedgerReadSnapshot(
    accounts: fixture.snapshot.accounts + [deleted, leftOut], transactions: transactions,
    revisionHistory: transactions.map(\.currentRevision), undisplayedImportedEventCount: 0,
    categories: fixture.snapshot.categories)
  let today = try SourceLocalDate(year: 2026, month: 11, day: 20)
  let model = try OverviewModel(snapshot: snapshot, today: today, rule: LedgerPeriodRule())
  let expected = try ExactDecimal("169750")
  #expect(model.netWorth.amount == expected)
  let charted = try LedgerNetWorthHistory.closing(
    accounts: snapshot.accounts, transactions: transactions, unitCode: "INR",
    before: [SourceLocalDate(year: 2026, month: 12, day: 1)])
  #expect(charted == [expected])

  let shared = fixture.input()
  let input = LedgerWebPages.Input(
    snapshot: snapshot, ledgerName: shared.ledgerName, settings: shared.settings, now: shared.now)
  guard case let .overview(page) = LedgerWebPages.page(for: .overview, input: input) else {
    Issue.record("not an overview")
    return
  }
  #expect(page.netWorth.text.contains("1,69,750"))
  #expect(page.month.income.text.contains("1,07,000"))
  #expect(page.groups.flatMap(\.accounts).map(\.name).contains("Family fund"))
  #expect(!page.groups.flatMap(\.accounts).map(\.name).contains("Closed card"))
}

@Test func aBalanceShownAsZeroHasNoNegativeColour() throws {
  let fixture = try Fixture()
  let expense = try entry(
    "5", fixture.wallet, .decrease, "0.00000000000582", kind: .expense, month: 11, day: 5)
  let snapshot = LedgerStore.LedgerReadSnapshot(
    accounts: [fixture.wallet], transactions: [expense], revisionHistory: [expense.currentRevision],
    undisplayedImportedEventCount: 0, categories: [])
  let shared = fixture.input()
  let input = LedgerWebPages.Input(
    snapshot: snapshot, ledgerName: shared.ledgerName, settings: shared.settings, now: shared.now)
  guard case let .overview(page) = LedgerWebPages.page(for: .overview, input: input) else {
    Issue.record("Missing overview")
    return
  }
  let account = try #require(page.groups.first?.accounts.first)
  for amount in [account.balance, page.netWorth, page.month.net] {
    #expect(amount.text == "₹0.00")
    #expect(amount.tone == .plain)
  }
}

@Test func hideAmountsOnTheMacMasksThePhone() throws {
  let fixture = try Fixture()
  guard case let .overview(page) = LedgerWebPages.page(for: .overview, input: fixture.input(hidesAmounts: true))
  else {
    Issue.record("not an overview")
    return
  }
  #expect(page.header.hidesAmounts)
  #expect(page.netWorth.text.contains(LedgerDisplayFormatter.hiddenAmountMask))
  let html = LedgerWebHTML.document(.overview(page))
  #expect(!html.contains("1,69,750"))
  #expect(!html.contains("30,000"))
}

@Test func entriesPageFiltersByMonthAccountAndSearch() throws {
  let fixture = try Fixture()
  let november = LedgerWebPages.page(for: .entries(day: "2026-11-10", accountID: nil, query: nil), input: fixture.input())
  guard case let .entries(all) = november else {
    Issue.record("not entries")
    return
  }
  #expect(all.matchCount == 3)
  #expect(all.period.day == "2026-11-01")
  #expect(all.period.previousDay == "2026-10-01")
  #expect(all.period.nextDay == nil, "nothing after today's month")
  #expect(all.days.first?.entries.first?.title == "Chai & samosa", "newest first")

  guard case let .entries(wallet) = LedgerWebPages.page(
    for: .entries(day: "2026-11-10", accountID: fixture.wallet.id, query: nil), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(wallet.matchCount == 1)
  #expect(wallet.accountID == fixture.wallet.id)

  guard case let .entries(search) = LedgerWebPages.page(
    for: .entries(day: "2026-11-10", accountID: nil, query: "SAMOSA"), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(search.matchCount == 1)
  guard case let .entries(byCategory) = LedgerWebPages.page(
    for: .entries(day: "2026-11-10", accountID: nil, query: "rent"), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(byCategory.matchCount == 1)

  guard case let .entries(october) = LedgerWebPages.page(
    for: .entries(day: "2026-10-05", accountID: nil, query: nil), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(october.matchCount == 1)
  #expect(october.period.previousDay == nil, "nothing before the first entry")
  #expect(october.period.nextDay == "2026-11-01")

  guard case let .entries(unknownAccount) = LedgerWebPages.page(
    for: .entries(day: nil, accountID: "not-an-account", query: nil), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(unknownAccount.accountID == nil, "an unknown account shows everything")

  guard case let .entries(hiddenAccount) = LedgerWebPages.page(
    for: .entries(day: "2026-11-10", accountID: fixture.hidden.id, query: nil), input: fixture.input())
  else {
    Issue.record("not an entries page")
    return
  }
  #expect(hiddenAccount.accountID == nil, "a hidden account can't be picked by address")
  #expect(!hiddenAccount.accounts.map(\.id).contains(fixture.hidden.id))
}

@Test func customMonthStartsShowTheirDates() throws {
  let fixture = try Fixture()
  let input = LedgerWebPages.Input(
    snapshot: fixture.snapshot, ledgerName: "Home",
    settings: LedgerProductSettings(
      localeIdentifier: "en_IN", timeZoneIdentifier: "Asia/Kolkata", periodStartDay: 25),
    now: fixture.input().now)
  guard case let .insights(page) = LedgerWebPages.page(for: .insights(day: "2026-11-10"), input: input) else {
    Issue.record("not insights")
    return
  }
  #expect(page.period.title.contains("–"), "a 25th-to-24th month shows its dates: \(page.period.title)")
}

@Test func insightsPageAddsUpTheMonth() throws {
  let fixture = try Fixture()
  guard case let .insights(page) = LedgerWebPages.page(for: .insights(day: "2026-11-01"), input: fixture.input())
  else {
    Issue.record("not insights")
    return
  }
  #expect(page.spending.map(\.name) == ["Rent", "Food"])
  #expect(page.trend.count == 6)
  #expect(page.cashFlow.net.tone == .positive)
  #expect(page.cashFlow.net.text.hasPrefix("+"))
}

@Test func noLedgerSaysSo() {
  let page = LedgerWebPages.page(
    for: .overview,
    input: .init(snapshot: nil, ledgerName: "", settings: LedgerProductSettings(), now: Date()))
  guard case let .unavailable(message) = page else {
    Issue.record("expected unavailable")
    return
  }
  #expect(message.contains("No ledger is open"))
}

// MARK: The server

/// One request over a real socket, keeping cookies in a private jar.
private func fetch(_ url: URL, session: URLSession) async throws -> (Int, String) {
  let (data, response) = try await session.data(from: url)
  return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
}

private func freshSession() -> URLSession {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.timeoutIntervalForRequest = 5
  configuration.httpShouldSetCookies = true
  return URLSession(configuration: configuration)
}

@MainActor
@Test func portalPairsADeviceAndServesReadOnlyPages() async throws {
  let fixture = try Fixture()
  let input = fixture.input()
  let portal = LedgerWebPortal(idleTimeout: 30)
  let url = try await portal.start(scope: .thisMac) { route in LedgerWebPages.page(for: route, input: input) }
  defer { portal.stop() }
  #expect(url.host == "127.0.0.1")
  #expect(url.path == "/pair")
  let base = URL(string: "http://\(url.host!):\(url.port!)")!

  let stranger = freshSession()
  let (refused, refusedBody) = try await fetch(base.appending(path: "/"), session: stranger)
  #expect(refused == 401)
  #expect(!refusedBody.contains("Everyday Bank"))
  let (badKey, _) = try await fetch(base.appending(path: "/pair").appending(queryItems: [.init(name: "k", value: "x")]), session: stranger)
  #expect(badKey == 401)

  let phone = freshSession()
  let (paired, overview) = try await fetch(url, session: phone)  // follows the redirect to /
  #expect(paired == 200)
  // The key worked once: the Mac now shows a new one, and the old link pairs nobody else.
  let next = try #require(portal.url)
  #expect(next != url)
  let (reused, _) = try await fetch(url, session: freshSession())
  #expect(reused == 401)
  let (iPad, _) = try await fetch(next, session: freshSession())
  #expect(iPad == 200)
  #expect(overview.contains("Everyday Bank"))
  #expect(overview.contains("Net worth"))
  let (entriesStatus, entries) = try await fetch(
    base.appending(path: "/entries").appending(queryItems: [.init(name: "d", value: "2026-11-01")]), session: phone)
  #expect(entriesStatus == 200)
  #expect(entries.contains("Chai &amp; samosa"))
  let (insightsStatus, _) = try await fetch(base.appending(path: "/insights"), session: phone)
  #expect(insightsStatus == 200)

  var post = URLRequest(url: base.appending(path: "/"))
  post.httpMethod = "POST"
  let (_, postResponse) = try await phone.data(for: post)
  #expect((postResponse as? HTTPURLResponse)?.statusCode == 405)

  portal.stop()
  #expect(portal.url == nil)
  #expect((try? await fetch(base.appending(path: "/"), session: phone)) == nil, "nothing listens after stop")
}

/// #195: "ready" can arrive after stop(). It must not bring back a pairing address.
@Test func aListenerThatWasStoppedNeverGoesLive() throws {
  let portal = LedgerWebPortal(idleTimeout: 30)
  let stopped = try NWListener(using: .tcp)
  let wentLive = portal.goLive(LedgerWebGate(authority: "127.0.0.1:1"), on: stopped)
  #expect(!wentLive)
  #expect(portal.url == nil)
}

@MainActor
@Test func homeNetworkNeedsAPrivateAddress() async throws {
  for address in [nil, "8.8.8.8", "169.254.3.4", "not an address"] as [String?] {
    let portal = LedgerWebPortal(idleTimeout: 30, homeAddress: { address })
    await #expect(throws: LedgerWebPortal.Error.noHomeNetwork) {
      _ = try await portal.start(scope: .homeNetwork) { _ in .unavailable(message: "") }
    }
    #expect(portal.url == nil)
  }
}

@Test func peerAddressesDropTheInterfaceSuffix() {
  #expect(
    LedgerWebPortal.peerAddress(.hostPort(host: .ipv4(.init("192.168.1.9")!), port: 4000)) == "192.168.1.9")
  #expect(LedgerWebPortal.peerAddress(.hostPort(host: .ipv6(.loopback), port: 4000)) == "::1")
  #expect(LedgerWebPortal.peerAddress(.hostPort(host: .name("example.com", nil), port: 80)) == nil)
}

@MainActor
@Test func aNetworkChangeStopsTheView() async throws {
  let portal = LedgerWebPortal(idleTimeout: 30)
  _ = try await portal.start(scope: .thisMac) { _ in .unavailable(message: "") }
  defer { portal.stop() }
  portal.networkDidChange(to: "satisfied|en0|192.168.1.1|192.168.1.20")
  portal.networkDidChange(to: "satisfied|en0|192.168.1.1|192.168.1.20")
  #expect(portal.url != nil, "the same network keeps the view on")
  portal.networkDidChange(to: "satisfied|en0|10.0.0.1|192.168.1.20")
  #expect(portal.url == nil, "a different network stops it")
}
