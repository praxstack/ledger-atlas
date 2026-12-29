import AppKit
internal import CSQLite
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore
internal import MMImport

/// A guided capture of the real app for release notes and CI, run only when the
/// `LEDGER_ATLAS_DEMO_TOUR` environment variable is set. It writes a synthetic demo ledger to app
/// storage, opens it through the normal lifecycle, shows each screen and saves a PNG of the
/// window. No personal data is involved: every name and amount below is made up.
package enum LedgerDemoTour {
  package static var isRequested: Bool {
    !(ProcessInfo.processInfo.environment["LEDGER_ATLAS_DEMO_TOUR"] ?? "").isEmpty
  }

  /// With the tour: the file name of a made-up backup in the app's temporary folder to import
  /// instead of touring (scripts/ci/make-synthetic-backup.py). A bare name, never a path.
  package static var fullSizeBackupName: String? {
    guard let name = ProcessInfo.processInfo.environment["LEDGER_ATLAS_DEMO_IMPORT"],
      !name.isEmpty, !name.contains("/"), name != "..", name != "."
    else { return nil }
    return name
  }

  /// With the tour: only reopen the ledger the last launch left, the way a launch does after an
  /// update, and say how it went (scripts/ci/upgrade-check.sh). Nothing in it is changed.
  package static var isUpgradeCheck: Bool {
    !(ProcessInfo.processInfo.environment["LEDGER_ATLAS_DEMO_UPGRADE"] ?? "").isEmpty
  }

  /// Screens shown in the tour, in order. Onboarding, import review and About come last because
  /// they describe the empty and import states, or the app, rather than the open ledger.
  package static let destinations: [AppDestination] = [
    .overview, .ledger, .accounts, .categories, .tags, .transfers, .recurrence, .installments, .budgets,
    .insights, .search, .receipts, .backupRestore, .localAccess, .settings, .onboarding,
    .importReview, .about,
  ]

  /// The tour only runs where no ledger exists yet (a fresh CI runner), so it can never touch
  /// a person's ledgers. Returns the demo ledger's URL in app storage.
  package static func demoLedgerURL(in ledgers: URL) throws -> URL? {
    let existing = try FileManager.default.contentsOfDirectory(atPath: ledgers.path)
      .filter { !$0.hasPrefix(".") }
    guard existing.isEmpty else { return nil }
    return ledgers.appendingPathComponent("Demo Household.sqlite")
  }

  /// Removes the demo ledger and everything the store kept beside it. Matching by prefix is safe
  /// only here: the tour runs in an otherwise empty ledgers folder (`demoLedgerURL`).
  package static func removeDemoLedger(at url: URL) {
    let directory = url.deletingLastPathComponent()
    let stem = url.lastPathComponent
    for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    where name.hasPrefix(stem) {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
  }

  /// A made-up Money Manager v19 backup: one account, one category, one expense.
  package static func writeMoneyManagerBackup(to url: URL, newer: Bool = false) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
      sqlite3_close(database)
      throw CocoaError(.fileWriteUnknown)
    }
    defer { sqlite3_close(database) }
    let sql = """
      PRAGMA user_version=19;
      CREATE TABLE ASSETS (uid TEXT); CREATE TABLE ZCATEGORY (uid TEXT);
      CREATE TABLE CURRENCY (uid TEXT, ISO TEXT);
      CREATE TABLE INOUTCOME (uid TEXT, assetUid TEXT, currencyUid TEXT, DO_TYPE TEXT, ctgUid TEXT, ZMONEY TEXT, WDATE TEXT, ZDATE TEXT, NOTE TEXT);
      INSERT INTO ASSETS VALUES ('asset'); INSERT INTO ZCATEGORY VALUES ('category');
      INSERT INTO CURRENCY VALUES ('currency', 'USD');
      INSERT INTO INOUTCOME VALUES ('transaction', 'asset', 'currency', '1', 'category', '12.30', '2025-02-03', '1738547200000', 'demo');
      """
    // What happened on the phone since: one entry corrected and two added.
    let changes = """
      UPDATE INOUTCOME SET ZMONEY='14.80' WHERE uid='transaction';
      INSERT INTO INOUTCOME VALUES
        ('second', 'asset', 'currency', '1', 'category', '4.00', '2025-02-04', '1738633600000', 'lunch'),
        ('third', 'asset', 'currency', '1', 'category', '9.50', '2025-02-05', '1738720000000', 'cab');
      """
    guard sqlite3_exec(database, newer ? sql + changes : sql, nil, nil, nil) == SQLITE_OK else {
      throw CocoaError(.fileWriteUnknown)
    }
  }

  package static func outputDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "LedgerAtlasDemoTour", isDirectory: true)
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Saves what the window shows, without needing screen-recording permission.
  @MainActor
  package static func capture(to url: URL) -> Bool {
    guard
      let window = NSApplication.shared.windows.first(where: {
        $0.isVisible && $0.contentView != nil && $0.frame.width > 400
      }),
      let view = window.contentView?.superview ?? window.contentView,
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
    else { return false }
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: url)) != nil
  }

  /// Screens photographed again halfway down, in light and in dark, to see that the toolbar
  /// stays readable over what scrolls under it. The last two are short: they are here for dark.
  package static let scrolled: [AppDestination] = [
    .overview, .ledger, .insights, .accounts, .search, .budgets, .localAccess,
  ]

  /// Scrolls the screen (the widest scroll view, so not the sidebar) to its middle.
  @MainActor
  package static func scrollToMiddle() {
    func scrollViews(in view: NSView) -> [NSScrollView] {
      ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }
    guard
      let content = NSApplication.shared.windows.first(where: {
        $0.isVisible && $0.contentView != nil && $0.frame.width > 400
      })?.contentView,
      let main = scrollViews(in: content).max(by: { $0.frame.width < $1.frame.width }),
      let document = main.documentView
    else { return }
    let travel = max(0, document.frame.height - main.contentView.bounds.height)
    main.contentView.scroll(to: NSPoint(x: main.contentView.bounds.origin.x, y: travel / 2))
    main.reflectScrolledClipView(main.contentView)
  }

  /// How the window is laid out, for the tour's log. `cacheDisplay` can't show these faults and
  /// nobody watches every recording, so CI reads the "layout" lines (scripts/ci/demo-tour.sh):
  /// the split view must lie inside the window, and the band macOS paints behind the toolbar
  /// must not hang below it over a screen's first lines.
  @MainActor
  package static func layoutReport(_ screen: String, in given: NSWindow? = nil) -> [String] {
    let shown =
      given
      ?? NSApplication.shared.windows.first(where: {
        $0.isVisible && $0.contentView != nil && $0.frame.width > 400
      })
    guard let window = shown, let frameView = window.contentView?.superview ?? window.contentView
    else { return ["layout \(screen): no window"] }
    let height = frameView.bounds.height
    /// Top edge, bottom edge: points down from the top of the window.
    func span(_ view: NSView) -> (top: CGFloat, bottom: CGFloat) {
      let rect = view.convert(view.bounds, to: nil)
      return (height - rect.maxY, height - rect.minY)
    }
    func describe(_ view: NSView) -> String {
      let (top, bottom) = span(view)
      return "\(type(of: view)) \(Int(top.rounded()))–\(Int(bottom.rounded())) of \(Int(height.rounded()))"
    }
    let toolbarBottom = height - window.contentLayoutRect.maxY
    var faults: [String] = []
    var bands: [String] = []
    func walk(_ view: NSView) {
      guard !view.isHidden else { return }
      let (top, bottom) = span(view)
      if view is NSSplitView, top < -1 || bottom > height + 1 {
        faults.append("overflow \(describe(view))")
      }
      let name = String(describing: type(of: view))
      if name.contains("ScrollPocket") || name.contains("TitlebarBackground")
        || name.contains("TitlebarDecoration")
      {
        bands.append(describe(view))
        // A list under a filter bar has a scroll pocket of its own; the title bar's plate
        // belongs at the top edge and nowhere else.
        if name.contains("TitlebarBackground"), abs(top) > 1 {
          faults.append("band \(describe(view))")
        }
      }
      for subview in view.subviews { walk(subview) }
    }
    walk(frameView)
    let state =
      "toolbar \(Int(toolbarBottom.rounded())), full height \(window.styleMask.contains(.fullSizeContentView))"
    return ["layout \(screen): \(faults.isEmpty ? "ok" : faults.joined(separator: "; ")) (\(state))"]
      + (bands.isEmpty ? [] : ["bands \(screen): \(bands.joined(separator: "; "))"])
  }

  /// Gives the window its default width, with its right edge on the screen. GitHub's screens are
  /// narrower than that window, so the tour's other photographs show an overflow menu a person
  /// doesn't see; a window may still be wider than its screen.
  @MainActor
  package static func widenToDefaultWidth() {
    guard
      let window = NSApplication.shared.windows.first(where: {
        $0.isVisible && $0.contentView != nil && $0.frame.width > 400
      })
    else { return }
    var frame = window.frame
    frame.size.width = LedgerAtlasRootView.defaultWindowSize.width
    if let screen = window.screen { frame.origin.x = screen.frame.maxX - frame.width }
    window.setFrame(frame, display: true)
  }

  /// Whether every button of the toolbar shows, for the tour's log (scripts/ci/demo-tour.sh
  /// reads it): one that doesn't fit goes into the overflow menu. The items that only divide
  /// the toolbar into sections are named too, but are no fault.
  @MainActor
  package static func toolbarReport() -> String {
    guard
      let window = NSApplication.shared.windows.first(where: {
        $0.isVisible && $0.contentView != nil && $0.frame.width > 400
      }), let toolbar = window.toolbar
    else { return "toolbar: no window" }
    let shown = Set((toolbar.visibleItems ?? []).map { ObjectIdentifier($0) })
    let hidden = toolbar.items.filter { !shown.contains(ObjectIdentifier($0)) }
    func divides(_ item: NSToolbarItem) -> Bool {
      item is NSTrackingSeparatorToolbarItem
        || [.space, .flexibleSpace].contains(item.itemIdentifier)
        || item.itemIdentifier.rawValue.localizedCaseInsensitiveContains("separator")
    }
    func describe(_ item: NSToolbarItem) -> String {
      let name = [item.label, item.toolTip ?? "", item.itemIdentifier.rawValue]
        .first { !$0.isEmpty } ?? "unnamed"
      return "\(type(of: item)) \(name)"
    }
    let buttons = hidden.filter { !divides($0) }.map(describe)
    let dividers = hidden.filter(divides).map(describe)
    return "toolbar at \(Int(window.frame.width)) pt: "
      + (buttons.isEmpty ? "ok" : "hidden \(buttons.joined(separator: ", "))")
      + " (\(shown.count) of \(toolbar.items.count) items"
      + (dividers.isEmpty ? ")" : ", dividers left out: \(dividers.joined(separator: ", ")))")
  }

  private static func key(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// Writes a small, made-up household ledger: seven accounts in three groups (one hidden, one
  /// an investment), a category tree with a subcategory, about three months of income and
  /// spending, transfers (one in another currency), a monthly rent rule and a groceries budget.
  /// `withBalanceReceipt` also saves a made-up balance-match receipt beside the ledger, so the
  /// tour and its captures show the Import Review receipt (#172). The sample ledger a person
  /// opens from the welcome screen goes without one: it was never imported from Money Manager.
  ///
  /// The three months end with the one holding `today`, and nothing is dated after it, so
  /// the sample a person opens is up to date. Without `today` the months are August to October
  /// 2026, which the tests' fixed pictures and figures rely on.
  ///
  /// `withBinaryNoise` stores entries as an iPhone backup does, 420.00 as 420.00000000000582.
  /// The tour uses it, so its photographs show that no total carries the extra digits.
  package static func makeDemoLedger(
    at url: URL, withBalanceReceipt: Bool = true, today: SourceLocalDate? = nil,
    withBinaryNoise: Bool = false
  ) throws {
    let lastDay = try today ?? SourceLocalDate(year: 2026, month: 10, day: 31)
    /// A day of the made-up months, where 10 is the month of `lastDay`.
    func date(_ month: Int, _ day: Int) throws -> SourceLocalDate {
      let months = lastDay.year * 12 + lastDay.month - 1 + month - 10
      return try SourceLocalDate(year: months / 12, month: months % 12 + 1, day: day)
    }
    let store = try LedgerStoreLifecycle.create(at: url).store
    let app = LedgerApplication(store: store)
    let origin = try LedgerOrigin(id: key("demo-origin"), label: "local")
    // Account groups, so the Accounts screen shows grouped cards with subtotals.
    let groups = try ["Cash & Bank", "Cards", "Savings & Investments"].enumerated().map {
      try LedgerAccountGroup(id: key("group-\($0.element)"), name: $0.element, displayOrder: $0.offset)
    }
    for group in groups { try app.createAccountGroup(group) }
    func account(
      _ name: String, _ unit: String, group: Int?, order: Int, hidden: Bool = false,
      variant: LedgerAccountVariant = .standard
    ) throws -> LedgerAccount {
      try LedgerAccount(
        id: StableLedgerID.account(origin: origin, localKey: key("account-\(name)")),
        name: name, currencyUnit: unit, origin: origin, groupID: group.map { groups[$0].id },
        displayOrder: order, hidden: hidden, variant: variant)
    }
    func category(
      _ name: String, _ kind: LedgerCategoryKind, parent: LedgerCategory? = nil
    ) throws -> LedgerCategory {
      try LedgerCategory(
        id: StableLedgerID.category(origin: origin, localKey: key("category-\(name)")),
        name: name, kind: kind, origin: origin, parentID: parent?.id)
    }
    let cash = try account("Cash", "INR", group: 0, order: 0)
    let bank = try account("Everyday Bank", "INR", group: 0, order: 1)
    let card = try account("Rewards Card", "INR", group: 1, order: 0)
    let travel = try account("Travel Wallet", "USD", group: nil, order: 0)
    let savings = try account("Emergency Savings", "INR", group: 2, order: 0)
    let fund = try account("Index Fund", "INR", group: 2, order: 1, variant: .investment)
    let oldWallet = try account("Old Wallet", "INR", group: 0, order: 2, hidden: true)
    for item in [cash, bank, card, travel, savings, fund, oldWallet] {
      try app.createAccount(item)
    }
    let salary = try category("Salary", .income)
    let food = try category("Food", .expense)
    let groceries = try category("Groceries", .expense, parent: food)
    let rent = try category("Rent", .expense)
    let transport = try category("Transport", .expense)
    let fun = try category("Entertainment", .expense)
    let charges = try category("Bank charges", .expense)
    for item in [salary, food, groceries, rent, transport, fun, charges] {
      try app.createCategory(item)
    }

    let zone = try SourceTimeZone(ianaIdentifier: "Asia/Kolkata")
    func when(_ month: Int, _ day: Int, _ hour: Int = 12) throws -> SourceTemporal {
      try SourceTemporal(
        resolving: SourceLocalDateTime(
          date: date(month, day), hour: hour, minute: 0,
          second: 0, millisecond: 0),
        in: zone, precision: .minute, ambiguityPolicy: .reject)
    }
    func inr(_ value: String) throws -> CurrencyAmount {
      try CurrencyAmount(unitCode: "INR", amount: try ExactDecimal(value))
    }
    var sequence = 0
    let tags = try ["Household", "Weekend", "Work"].map {
      try LedgerTag(id: key("tag-\($0)"), name: $0, origin: origin)
    }
    for tag in tags { try app.createTag(tag) }
    func add(
      _ kind: LedgerTransactionKind, _ account: LedgerAccount, _ category: LedgerCategory?,
      _ amount: String, _ month: Int, _ day: Int, note: String? = nil, tag: LedgerTag? = nil
    ) throws {
      sequence += 1
      guard try date(month, day) <= lastDay else { return }
      let draft = try LedgerTransactionDraft(
        effects: [
          try LedgerTransactionEffect(
            accountID: account.id, direction: kind == .income ? .increase : .decrease,
            amount: try inr(withBinaryNoise ? amount + "000000000582" : amount))
        ], categoryID: category?.id, kind: kind, occurredAt: try when(month, day),
        note: note, origin: origin)
      _ = try app.createTransaction(
        idempotencyKey: key("demo-\(sequence)"), draft: draft,
        createdAt: UTCInstant(epochMilliseconds: 1_790_000_000_000 + Int64(sequence)),
        tags: try LedgerTagLinks(tag.map { [$0.id] } ?? []))
    }
    // Most entries say who was paid, some with words in angle brackets; Entertainment has no notes.
    let spending: [(LedgerCategory, LedgerAccount, [String], notes: [String])] = [
      (
        food, card, ["420.00", "185.50", "640.00", "312.25", "275.00"],
        ["Corner Cafe", "Tea House", "Noodle Bar <Dining, Friends>", "Corner Cafe", "Lunch Box"]
      ),
      (
        groceries, bank, ["1840.00", "2215.75", "1390.40"],
        ["Fresh Basket", "Weekly market <Home>", "Fresh Basket"]
      ),
      (
        transport, cash, ["120.00", "95.00", "260.00", "80.00"],
        ["Metro card", "Auto", "Airport bus", "Auto"]
      ),
      (fun, card, ["899.00", "450.00"], []),
    ]
    try add(.income, savings, nil, "150000.00", 8, 1, note: "Opening balance")
    try add(.income, fund, nil, "220000.00", 8, 1, note: "Opening balance")
    for month in 8...10 {
      try add(.income, bank, salary, "85000.00", month, 1, note: "Monthly salary")
      try add(.expense, bank, rent, "24000.00", month, 3, note: "Flat rent")
      for (index, (category, account, amounts, notes)) in spending.enumerated() {
        for (offset, amount) in amounts.enumerated() {
          try add(
            .expense, account, category, amount, month, 4 + index * 6 + offset,
            note: notes.indices.contains(offset) ? notes[offset] : nil,
            tag: [tags[0], tags[1], nil][(offset + index) % 3])
        }
      }
      guard try date(month, 15) <= lastDay else { continue }
      _ = try app.createTransfer(
        idempotencyKey: key("demo-transfer-\(month)"), sourceAccountID: bank.id,
        destinationAccountID: cash.id, sourceAmount: try inr("3000.00"),
        destinationAmount: try inr("3000.00"), conversion: nil, fee: nil, feeAccountID: nil,
        feeCategoryID: nil, occurredAt: try when(month, 15), origin: origin,
        createdAt: UTCInstant(epochMilliseconds: 1_790_100_000_000 + Int64(month)))
    }
    // A currency transfer: 41,625 INR left the bank and 500 USD arrived in the travel wallet.
    let sent = try inr("41625.00")
    let received = try CurrencyAmount(unitCode: "USD", amount: try ExactDecimal("500.00"))
    _ = try app.createTransfer(
      idempotencyKey: key("demo-fx"), sourceAccountID: bank.id, destinationAccountID: travel.id,
      sourceAmount: sent, destinationAmount: received,
      conversion: try LedgerConversion(
        sourceAmount: sent, convertedAmount: received,
        rate: try LedgerConversion.impliedRate(sourceAmount: sent, convertedAmount: received, scale: 4),
        rateScale: 4, rounding: .halfEven),
      fee: try inr("150.00"), feeAccountID: bank.id, feeCategoryID: charges.id,
      occurredAt: try when(9, 20), origin: origin,
      createdAt: UTCInstant(epochMilliseconds: 1_790_200_000_000))
    for (index, body) in ["Pay electricity before the 10th", "Trip budget: 500 USD"].enumerated() {
      try app.saveMemo(
        LedgerMemo(
          id: key("memo-\(index)"), body: body,
          date: try date(9 + index, min(5, lastDay.day)), origin: origin))
    }
    // This month's rent is already entered once its day has come, so the rule starts with the next.
    let nextRent = try date(lastDay.day < 3 ? 10 : 11, 3)
    let rule = try LedgerRecurrenceRule(
      id: StableLedgerID.recurrenceRule(origin: origin, localKey: key("rule-rent")),
      origin: origin, accountID: bank.id, categoryID: rent.id, kind: .expense,
      amount: try inr("24000.00"), frequency: .monthly, interval: 1, dayOfMonth: 3,
      timeZone: zone, start: nextRent)
    try app.createRecurrence(rule)
    try app.createBudget(
      LedgerBudget(
        id: StableLedgerID.budget(origin: origin, localKey: key("budget-groceries")),
        origin: origin, name: "Groceries", categoryID: groceries.id,
        amount: try inr("6000.00"), period: .monthly, rollover: true,
        start: try date(8, 1)))
    if withBalanceReceipt {
      try writeDemoBalanceReceipt(for: store.readSnapshot(), besideLedgerAt: url, today: today)
    }
  }

  /// A made-up receipt over the demo ledger's own balances: most accounts match, one differs
  /// by a rupee (explained by a preserved entry), the hidden one has no Money Manager figure and
  /// one is left out of Money Manager's totals.
  package static func writeDemoBalanceReceipt(
    for snapshot: LedgerStore.LedgerReadSnapshot, besideLedgerAt url: URL,
    today: SourceLocalDate? = nil
  ) throws {
    let sheet = try LedgerAccountBalanceSheet(
      accounts: snapshot.accounts, transactions: snapshot.transactions)
    let accounts = snapshot.accounts.sorted { ($0.displayOrder, $0.name) < ($1.displayOrder, $1.name) }
    let one = try ExactDecimal("1")
    var rows: [ImportBalanceReceipt.Row] = []
    var differs = false
    for account in accounts {
      guard let balance = sheet.balances[account.id] else { continue }
      let ledger = balance.amount.description
      if account.hidden {
        rows.append(
          .init(
            ledgerAccountID: account.id, name: account.name, currencyUnit: account.currencyUnit,
            ledgerBalance: ledger, sourceBalance: nil,
            outcome: .notStored(reason: "an entry's amount is not an exact decimal"),
            hiddenInSource: true))
      } else if !differs, account.currencyUnit == "INR", balance.amount.isPositive {
        differs = true
        rows.append(
          .init(
            ledgerAccountID: account.id, name: account.name, currencyUnit: account.currencyUnit,
            ledgerBalance: ledger, sourceBalance: try balance.amount.subtracting(one).description,
            outcome: .differs(difference: one.description), notImportedEntryCount: 1))
      } else {
        rows.append(
          .init(
            ledgerAccountID: account.id, name: account.name, currencyUnit: account.currencyUnit,
            ledgerBalance: ledger, sourceBalance: ledger, outcome: .equal,
            excludedFromTotalsInSource: !account.includeInTotals))
      }
    }
    let throughDay = today.map {
      String(format: "%04d-%02d-%02d", $0.year, $0.month, $0.day)
    }
    try ImportBalanceReceipt(
      importedAtEpochMilliseconds: today == nil
        ? 1_792_000_000_000 : UTCInstant.currentEpochMilliseconds(),
      throughDay: throughDay ?? "2026-10-23", rows: rows
    ).write(besideLedgerAt: url)
  }
}
