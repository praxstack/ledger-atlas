import Foundation

/// Turns a page into one self-contained HTML document: no scripts, no fonts, no images, no
/// requests to anywhere. Every value from the ledger is escaped. The look follows DESIGN.md:
/// calm cards, tabular figures, green for money in, red only for alerts, teal for the current
/// tab, light and dark from the device.
public enum LedgerWebHTML {
  public static func document(_ page: LedgerWebPage) -> String {
    switch page {
    case let .overview(overview):
      return shell(title: "Overview", tab: .overview, header: overview.header, body: body(overview))
    case let .entries(entries):
      return shell(title: "Entries", tab: .entries, header: entries.header, body: body(entries))
    case let .insights(insights):
      return shell(title: "Insights", tab: .insights, header: insights.header, body: body(insights))
    case let .unavailable(message):
      return shell(
        title: "Ledger Atlas", tab: nil, header: nil,
        body: #"<section class="card empty"><h2>Nothing to show yet</h2><p>"# + escape(message)
          + "</p></section>")
    }
  }

  /// The page a phone sees when it has not paired, or its pairing ended.
  public static func notPaired() -> String {
    shell(
      title: "Pair with your Mac", tab: nil, header: nil,
      body: #"""
        <section class="card empty"><h2>Pair with your Mac</h2>
        <p>On your Mac, open Ledger Atlas, go to Phone &amp; iPad, and scan the code or open the address it shows. Each code pairs one device, so scan the new one for the next device. Pairing ends when the Mac locks, sleeps, opens another ledger, or nobody looks for 15 minutes.</p></section>
        """#)
  }

  // MARK: Pages

  private static func body(_ page: LedgerWebOverview) -> String {
    var html = #"<section class="hero card"><p class="label">Net worth</p>"#
    html += #"<p class="figure hero-figure">\#(money(page.netWorth))</p>"#
    if let change = page.netWorthChange {
      html += #"<p class="sub">\#(money(change)) since last month</p>"#
    }
    html += "</section>"
    html += cashFlow(page.month, title: page.monthTitle)
    if !page.spending.isEmpty {
      html += card("Spending this month", bars(page.spending))
    }
    if !page.budgets.isEmpty {
      html += card("Budgets", budgets(page.budgets))
    }
    if !page.recent.isEmpty {
      html += card(
        "Recent", list(page.recent),
        footer: #"<a class="more" href="/entries">All entries</a>"#)
    }
    for group in page.groups {
      html += accountGroup(group)
    }
    return html
  }

  private static func body(_ page: LedgerWebEntries) -> String {
    var html = periodNav(page.period) { day in
      LedgerWebRoute.entries(day: day, accountID: page.accountID, query: page.query.isEmpty ? nil : page.query).target
    }
    html += #"<form class="filters card" method="get" action="/entries" role="search">"#
    html += #"<input type="hidden" name="d" value="\#(escape(page.period.day))">"#
    html += #"<label class="field"><span>Account</span><select name="a">"#
    html += #"<option value="">All accounts</option>"#
    for account in page.accounts {
      let selected = account.id == page.accountID ? " selected" : ""
      html += #"<option value="\#(escape(account.id))"\#(selected)>\#(escape(account.name))</option>"#
    }
    html += "</select></label>"
    html += #"<label class="field"><span>Search</span><input type="search" name="q" value="\#(escape(page.query))" placeholder="Note, category or account" autocomplete="off"></label>"#
    html += #"<button type="submit">Show</button></form>"#
    let noun = page.matchCount == 1 ? "entry" : "entries"
    html += #"<p class="count">\#(page.matchCount) \#(noun)</p>"#
    if page.days.isEmpty {
      html += #"<section class="card empty"><p>No entries match in \#(escape(page.period.title)).</p></section>"#
    }
    for day in page.days {
      html += #"<section class="card day"><h2 class="day-title">\#(escape(day.title))</h2>\#(list(day.entries))</section>"#
    }
    if page.omittedCount > 0 {
      html += #"<p class="note">\#(page.omittedCount) older entries in this month are not shown. Search or pick an account to narrow the list.</p>"#
    }
    return html
  }

  private static func body(_ page: LedgerWebInsights) -> String {
    var html = periodNav(page.period) { LedgerWebRoute.insights(day: $0).target }
    html += cashFlow(page.cashFlow, title: nil)
    html += card(
      "Spending by category",
      page.spending.isEmpty ? #"<p class="muted">No spending this month.</p>"# : bars(page.spending))
    if !page.income.isEmpty {
      html += card("Income by category", bars(page.income, tone: .positive))
    }
    if !page.trend.isEmpty {
      html += card("Six months", trend(page.trend))
    }
    if !page.budgets.isEmpty {
      html += card("Budgets", budgets(page.budgets))
    }
    return html
  }

  // MARK: Parts

  private enum Tab: CaseIterable {
    case overview, entries, insights

    var title: String {
      switch self {
      case .overview: "Overview"
      case .entries: "Entries"
      case .insights: "Insights"
      }
    }

    var href: String {
      switch self {
      case .overview: "/"
      case .entries: "/entries"
      case .insights: "/insights"
      }
    }
  }

  private static func shell(title: String, tab: Tab?, header: LedgerWebHeader?, body: String) -> String {
    var html = #"""
      <!doctype html>
      <html lang="en"><head><meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
      <meta name="color-scheme" content="light dark">
      <meta name="robots" content="noindex, nofollow">
      <meta name="referrer" content="no-referrer">
      <title>\#(escape(title)) · Ledger Atlas</title>
      <style>\#(style)</style></head><body>
      <header class="top"><div class="bar-row"><p class="brand">Ledger Atlas</p><p class="badge">Read-only</p></div>
      """#
    if let header {
      var meta = escape(header.ledgerName) + " · Updated " + escape(header.updated)
      if header.hidesAmounts { meta += " · Amounts hidden on your Mac" }
      html += #"<p class="meta">\#(meta)</p>"#
    }
    if let tab {
      html += #"<nav class="tabs" aria-label="Pages">"#
      for item in Tab.allCases {
        let current = item == tab ? #" aria-current="page""# : ""
        html += #"<a href="\#(item.href)"\#(current)>\#(item.title)</a>"#
      }
      html += "</nav>"
    }
    html += "</header><main>" + body + "</main>"
    html += #"<footer>A read-only view from your Mac. Nothing here can change your ledger.</footer></body></html>"#
    return html
  }

  private static func card(_ title: String, _ content: String, footer: String = "") -> String {
    #"<section class="card"><h2>\#(escape(title))</h2>\#(content)\#(footer)</section>"#
  }

  private static func cashFlow(_ flow: LedgerWebCashFlow, title: String?) -> String {
    var html = #"<section class="card">"#
    if let title { html += "<h2>" + escape(title) + "</h2>" }
    html += #"<dl class="flow">"#
    html += #"<div><dt>Money in</dt><dd>\#(money(flow.income))</dd></div>"#
    html += #"<div><dt>Money out</dt><dd>\#(money(flow.expense))</dd></div>"#
    html += #"<div><dt>Net</dt><dd>\#(money(flow.net))</dd></div>"#
    return html + "</dl></section>"
  }

  private static func list(_ entries: [LedgerWebEntry]) -> String {
    var html = #"<ul class="rows">"#
    for entry in entries {
      html += #"<li><div class="what"><p class="title">\#(escape(entry.title))</p>"#
      if !entry.detail.isEmpty { html += #"<p class="detail">\#(escape(entry.detail))</p>"# }
      html += #"</div><p class="figure">\#(money(entry.amount))</p></li>"#
    }
    return html + "</ul>"
  }

  private static func bars(_ bars: [LedgerWebBar], tone: LedgerWebTone = .plain) -> String {
    var html = #"<ul class="bars">"#
    for bar in bars {
      let indent = bar.depth > 0 ? #" class="sub""# : ""
      html += #"<li\#(indent)><div class="bar-row"><span>\#(escape(bar.name))</span><span class="figure \#(tone.rawValue)">\#(escape(bar.amount))</span></div>"#
      html += #"<div class="track" aria-hidden="true"><span class="fill \#(tone.rawValue)" style="width:\#(percent(bar.share))"></span></div></li>"#
    }
    return html + "</ul>"
  }

  private static func budgets(_ budgets: [LedgerWebBudget]) -> String {
    var html = #"<ul class="bars">"#
    for budget in budgets {
      let tone = budget.isOver ? "negative" : "accent"
      html += #"<li><div class="bar-row"><span>\#(escape(budget.name))</span><span class="figure">\#(escape(budget.spent)) of \#(escape(budget.limit))</span></div>"#
      html += #"<div class="track" aria-hidden="true"><span class="fill \#(tone)" style="width:\#(percent(min(budget.fraction, 1)))"></span></div>"#
      let word = budget.isOver ? "over" : "left"
      html += #"<p class="detail">\#(money(budget.remaining)) \#(word)</p></li>"#
    }
    return html + "</ul>"
  }

  private static func trend(_ points: [LedgerWebTrendPoint]) -> String {
    var html = #"<ul class="trend">"#
    for point in points {
      html += #"<li><span class="month">\#(escape(point.label))</span><div class="pair">"#
      html += #"<div class="track"><span class="fill positive" style="width:\#(percent(point.incomeShare))"></span></div>"#
      html += #"<div class="track"><span class="fill plain" style="width:\#(percent(point.expenseShare))"></span></div></div>"#
      html += #"<span class="figures"><span class="figure positive">+\#(escape(point.income))</span><span class="figure">−\#(escape(point.expense))</span></span></li>"#
    }
    return html + #"</ul><p class="legend"><span class="key positive"></span>Money in <span class="key plain"></span>Money out</p>"#
  }

  private static func accountGroup(_ group: LedgerWebAccountGroup) -> String {
    var html = #"<section class="card"><div class="bar-row group-head"><h2>\#(escape(group.name))</h2><span class="figure muted">\#(escape(group.subtotal))</span></div><ul class="rows">"#
    for account in group.accounts {
      let link = LedgerWebRoute.entries(day: nil, accountID: account.id, query: nil).target
      html += #"<li><a class="what" href="\#(escape(link))"><p class="title">\#(escape(account.name))</p></a><p class="figure">\#(money(account.balance))</p></li>"#
    }
    return html + "</ul></section>"
  }

  private static func periodNav(_ period: LedgerWebPeriod, link: (String) -> String) -> String {
    var html = #"<nav class="period card" aria-label="Month">"#
    if let previous = period.previousDay {
      html += #"<a href="\#(escape(link(previous)))" aria-label="Previous month">‹</a>"#
    } else {
      html += #"<span class="off" aria-hidden="true">‹</span>"#
    }
    html += #"<h1>\#(escape(period.title))</h1>"#
    if let next = period.nextDay {
      html += #"<a href="\#(escape(link(next)))" aria-label="Next month">›</a>"#
    } else {
      html += #"<span class="off" aria-hidden="true">›</span>"#
    }
    return html + "</nav>"
  }

  private static func money(_ amount: LedgerWebAmount) -> String {
    #"<span class="\#(amount.tone.rawValue)">\#(escape(amount.text))</span>"#
  }

  private static func percent(_ share: Double) -> String {
    let clamped = share.isFinite ? min(max(share, 0), 1) : 0
    return String(format: "%.1f%%", clamped * 100)
  }

  /// Escapes text for HTML element content and quoted attribute values.
  public static func escape(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.utf8.count)
    for character in text.unicodeScalars {
      switch character {
      case "&": result += "&amp;"
      case "<": result += "&lt;"
      case ">": result += "&gt;"
      case "\"": result += "&quot;"
      case "'": result += "&#39;"
      default:
        // Control characters other than tab and newline have no place on the page.
        if character.value < 0x20, character != "\t", character != "\n" { continue }
        result.unicodeScalars.append(character)
      }
    }
    return result
  }

  // MARK: Style

  /// Tokens from DESIGN.md §3.1 (light and dark).
  static let style = """
    :root{--canvas:#F5F5F4;--card:#FFFFFF;--recessed:#F0F0EE;--ink:#1D1D1F;--ink2:#515154;--ink3:#69696D;\
    --hair:rgba(0,0,0,.08);--field:rgba(0,0,0,.06);--accent:#09747D;--accent-soft:rgba(9,116,125,.11);\
    --pos:#1B774A;--neg:#BA3E2B}
    @media (prefers-color-scheme:dark){:root{--canvas:#121315;--card:#1C1E21;--recessed:#0D0E10;--ink:#F5F5F7;\
    --ink2:#C7C7CC;--ink3:#9E9EA3;--hair:rgba(255,255,255,.09);--field:rgba(255,255,255,.10);--accent:#4FC3CE;\
    --accent-soft:rgba(79,195,206,.16);--pos:#4CC985;--neg:#FF7A66}}
    @media (prefers-contrast:more){:root{--hair:rgba(127,127,127,.5)}}
    *{box-sizing:border-box}
    html{-webkit-text-size-adjust:100%}
    body{margin:0;background:var(--canvas);color:var(--ink);font:-apple-system-body;font-family:-apple-system,system-ui,sans-serif;\
    line-height:1.4;padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)}
    p,h1,h2,ul,dl,dd{margin:0;padding:0}
    ul{list-style:none}
    a{color:var(--accent);text-decoration:none}
    a:focus-visible,button:focus-visible,select:focus-visible,input:focus-visible{outline:3px solid var(--accent);outline-offset:2px}
    .top{position:sticky;top:0;z-index:1;background:var(--canvas);padding:12px 16px 0;border-bottom:1px solid var(--hair)}
    .brand{font-weight:700;font-size:1.06rem}
    .badge{font-size:.8rem;color:var(--ink2);background:var(--field);border-radius:999px;padding:2px 10px}
    .meta{font-size:.85rem;color:var(--ink3);margin-top:2px;overflow-wrap:anywhere}
    .tabs{display:flex;gap:4px;margin-top:10px}
    .tabs a{flex:1;text-align:center;padding:10px 4px;color:var(--ink2);font-weight:600;border-bottom:2px solid transparent;min-height:44px}
    .tabs a[aria-current=page]{color:var(--accent);border-bottom-color:var(--accent)}
    main{max-width:760px;margin:0 auto;padding:16px;display:grid;gap:12px}
    .card{background:var(--card);border:1px solid var(--hair);border-radius:14px;padding:16px}
    h1{font-size:1.15rem;font-weight:700}
    h2{font-size:1rem;font-weight:600;margin-bottom:8px}
    .label{color:var(--ink3);font-size:.9rem}
    .figure{font-variant-numeric:tabular-nums;white-space:nowrap}
    .hero-figure{font-size:2.1rem;font-weight:600;letter-spacing:-.01em;margin:2px 0}
    .sub,.muted,.detail,.count,.note,.legend{color:var(--ink2);font-size:.88rem}
    .positive{color:var(--pos)}.negative{color:var(--neg)}.plain{color:inherit}
    .flow{display:grid;grid-template-columns:repeat(3,1fr);gap:8px}
    .flow dt{color:var(--ink3);font-size:.82rem}.flow dd{font-variant-numeric:tabular-nums;font-weight:600;overflow-wrap:anywhere}
    .rows li{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:10px 0;border-top:1px solid var(--hair);min-height:44px}
    .rows li:first-child{border-top:0}
    .what{min-width:0;flex:1;color:inherit}
    .title{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .detail{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar-row{display:flex;justify-content:space-between;align-items:baseline;gap:12px}
    .group-head h2{margin-bottom:0}
    .bars li{padding:8px 0}
    .bars li.sub{padding-left:16px;font-size:.92rem}
    .track{height:8px;border-radius:4px;background:var(--field);margin-top:6px;overflow:hidden}
    .fill{display:block;height:100%;border-radius:4px;background:var(--ink3)}
    .fill.positive{background:var(--pos)}.fill.negative{background:var(--neg)}.fill.accent{background:var(--accent)}
    .trend li{display:grid;grid-template-columns:3.2em 1fr auto;align-items:center;gap:8px;padding:6px 0}
    .trend .track{margin-top:3px;height:6px}
    .trend .figures{display:grid;text-align:right;font-size:.82rem}
    .month{color:var(--ink3);font-size:.85rem}
    .key{display:inline-block;width:8px;height:8px;border-radius:2px;margin:0 4px 0 10px;background:var(--ink3)}
    .key.positive{background:var(--pos);margin-left:0}
    .period{display:flex;align-items:center;justify-content:space-between;padding:8px}
    .period a,.period .off{font-size:1.6rem;line-height:1;min-width:44px;min-height:44px;display:flex;align-items:center;justify-content:center;border-radius:10px}
    .period a{background:var(--field)}
    .period .off{color:var(--ink3);opacity:.4}
    .filters{display:grid;grid-template-columns:1fr 1fr auto;gap:8px;align-items:end}
    @media (max-width:520px){.filters{grid-template-columns:1fr 1fr}.filters button{grid-column:1/-1}}
    .field{display:grid;gap:4px;font-size:.82rem;color:var(--ink3)}
    select,input,button{font:inherit;font-size:1rem;color:var(--ink);background:var(--field);border:1px solid var(--hair);border-radius:8px;padding:10px;min-height:44px;width:100%}
    button{background:var(--accent);color:#fff;border:0;font-weight:600;padding:10px 16px}
    @media (prefers-color-scheme:dark){button{color:#0b2a2d}}
    .day-title{font-size:.9rem;color:var(--ink2);font-weight:600}
    .more{display:block;margin-top:8px;font-weight:600;min-height:44px;padding-top:10px}
    .empty p{color:var(--ink2)}
    footer{color:var(--ink3);font-size:.8rem;text-align:center;padding:8px 16px 28px}
    """
}
