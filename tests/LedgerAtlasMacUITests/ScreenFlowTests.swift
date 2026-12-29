import AppKit
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI
@testable import LedgerCore

// What a person does on a screen, done with the mouse and keyboard in the app's own window.
// Demo or made-up data only.

extension MountedRoot {
  /// Everything on screen as VoiceOver names it: label, then value.
  func spoken(in window: NSWindow? = nil) -> [String] {
    inProcessAccessibilityTree(of: window ?? self.window).map { "\($0.spokenName) \($0.value)" }
  }

  fileprivate func shows(_ text: String) -> Bool { spoken().contains { $0.contains(text) } }

  /// Whether the list is down to the day of a bar's button, "Thursday, November 12 · Out ₹240.00".
  /// The button back to the whole month names the day that was chosen.
  fileprivate func showsOnlyTheDay(of bar: String) -> Bool {
    let title = bar.components(separatedBy: " · ")[0].components(separatedBy: ", ")
    return title.count > 1 && shows("not only \(title[1]),")
  }

  /// Waits for a sheet to open (or to close) after a click or a key.
  fileprivate func sheet(isOpen: Bool) async throws -> NSWindow? {
    for _ in 0..<30 where (window.attachedSheet != nil) != isOpen {
      try await Task.sleep(for: .milliseconds(100))
    }
    return window.attachedSheet
  }

  /// A window over a ledger that was just started: no accounts, no entries.
  fileprivate static func withNewLedger(showing destination: AppDestination) async throws -> MountedRoot {
    try await MountedRoot(
      showing: destination, size: NSSize(width: 1120, height: 740), appWindow: true,
      readsInProcess: true,
      prepareLedger: { url in
        let folder = url.deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(url.lastPathComponent) {
          try FileManager.default.removeItem(at: file)
        }
        _ = try LedgerStoreLifecycle.create(at: url)
      })
  }
}

/// Sends a key to `window` as the keyboard does: shortcuts first, then the focused field.
@MainActor
private func sendKey(_ characters: String, keyCode: UInt16, into window: NSWindow) {
  guard
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: characters, charactersIgnoringModifiers: characters,
      isARepeat: false, keyCode: keyCode)
  else { return }
  if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
  pump(0.3)
}

@MainActor
private func textField(in window: NSWindow) -> NSTextField? {
  func find(_ view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, field.isEditable { return field }
    return view.subviews.lazy.compactMap(find).first
  }
  return window.contentView.flatMap(find)
}

// MARK: - No ledger, and a new one

/// Picking a screen before a ledger is open used to change only the highlighted row.
@MainActor
@Test func aScreenPickedWithoutALedgerSaysWhyItIsEmpty() async throws {
  let transactions = try await MountedRoot(
    showing: .ledger, withLedger: false, appWindow: true, readsInProcess: true)
  defer { transactions.close() }
  #expect(transactions.shows(LedgerWelcomeView.waitingText("Transactions")), "\(transactions.spoken())")

  let overview = try await MountedRoot(
    showing: .overview, withLedger: false, appWindow: true, readsInProcess: true)
  defer { overview.close() }
  #expect(!overview.shows("has nothing to show until a ledger is open"))
}

@MainActor
@Test func aNewLedgerStartsWithTheNextStepNotWithZeros() async throws {
  let root = try await MountedRoot.withNewLedger(showing: .overview)
  defer { root.close() }
  #expect(root.shows("Your ledger is ready"), "\(root.spoken())")
  #expect(!root.shows("Net worth"))
  #expect(root.click(named: "Set up accounts"))
  try await root.settle()
  #expect(root.shows("No accounts yet"), "\(root.spoken())")
}

// MARK: - Sidebar

@MainActor
@Test func aSidebarFolderOpensFromItsHeading() async throws {
  let root = try await MountedRoot(showing: .overview, appWindow: true, readsInProcess: true)
  defer { root.close() }
  let screen = AppDestination.receipts.accessibilityLabel
  func hasRow() -> Bool {
    // A sidebar row's words are read as its value, not its name.
    inProcessAccessibilityTree(of: root.window).contains {
      $0.spokenName == screen || $0.value == screen
    }
  }
  #expect(!hasRow(), "the folder starts open")
  #expect(root.click(named: AppDestination.SidebarSection.organise.rawValue))
  try await root.settle()
  #expect(hasRow(), "the folder didn't open: \(root.spoken())")
}

// MARK: - Correcting an entry

/// Opens a form in its own window, the size it has as a sheet.
@MainActor
private func formWindow(_ form: some View) async throws -> NSWindow {
  _ = NSApplication.shared
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 480, height: 460), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(rootView: form)
  window.makeKeyAndOrderFront(nil)
  try await Task.sleep(for: .milliseconds(600))
  pump(0.3)
  return window
}

/// The amount is retyped and Return saves: only the amount changes (#271).
@MainActor
@Test func correctingAnAmountChangesNothingElse() async throws {
  let (ledger, entry) = try demoExpense()
  final class Saved { var edits: [LedgerEntryEdit] = [] }
  let saved = Saved()
  let window = try await formWindow(
    EditEntryForm(
      entry: entry, accounts: ledger.accounts, categories: ledger.categories,
      transactions: ledger.transactions, hidesAmounts: false,
      onSave: { _, edit in
        saved.edits.append(edit)
        return nil
      }))
  defer { window.close() }
  let original = LedgerEntryEdit(entry.currentRevision.draft)
  let shown = EntryEditFields(original, hidesAmounts: false).amount
  func amountField(_ view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, field.isEditable, field.stringValue == shown { return field }
    return view.subviews.lazy.compactMap(amountField).first
  }
  let field = try #require(window.contentView.flatMap(amountField), "no field shows \(shown)")
  #expect(window.makeFirstResponder(field))
  field.currentEditor()?.selectAll(nil)
  field.currentEditor()?.insertText("1234.50")
  pump(0.3)
  sendKey("\r", keyCode: 36, into: window)
  var expected = original
  expected.amount = try ExactDecimal("1234.50")
  #expect(saved.edits == [expected])
}

/// The refund form opens on all that is left, into the account that paid (#269).
@MainActor
@Test func aRefundStartsWithAllThatIsLeft() async throws {
  let (ledger, entry) = try demoExpense()
  final class Saved { var refunds: [EntryRefundRequest] = [] }
  let saved = Saved()
  let offered = RefundForm(
    entry: entry, accounts: ledger.accounts, categories: ledger.categories,
    transactions: ledger.transactions, hidesAmounts: false,
    onSave: { request in
      saved.refunds.append(request)
      return nil
    })
  let form = try #require(offered)
  let window = try await formWindow(form)
  defer { window.close() }
  sendKey("\r", keyCode: 36, into: window)
  let refund = try #require(saved.refunds.first, "Return didn't save the refund")
  let paid = try #require(entry.currentRevision.draft.movement.first)
  #expect(refund.transactionID == entry.id)
  #expect(refund.accountID == paid.accountID)
  #expect(refund.amount == paid.amount.amount)
}

// MARK: - Editing

/// Receipts and Installments aren't here: the demo ledger has none, so they show New instead. A
/// toolbar button is read by its title, not by the longer label its content has.
@MainActor
@Test(arguments: [
  AppDestination.accounts, .categories, .tags, .budgets, .recurrence, .transfers,
])
func everyListScreenBeginsEditingFromItsToolbar(destination: AppDestination) async throws {
  let root = try await MountedRoot(showing: destination, appWindow: true, readsInProcess: true)
  defer { root.close() }
  #expect(root.click(named: "Edit"), "no Edit button: \(root.spoken())")
  try await root.settle()
  #expect(
    !inProcessAccessibilityTree(of: root.window).contains { $0.spokenName == "Edit" },
    "still read-only after Edit")
}

/// The demo ledger has no installment plan, so the screen is empty and read-only: its New button
/// has to begin editing first and then open the form.
@MainActor
@Test func anEmptyScreensNewButtonOpensTheFormFromReadOnly() async throws {
  let root = try await MountedRoot(showing: .installments, appWindow: true, readsInProcess: true)
  defer { root.close() }
  #expect(root.click(named: "New installment plan"), "no New button: \(root.spoken())")
  let form = try #require(try await root.sheet(isOpen: true), "the form didn't open")
  sendKey("\u{1b}", keyCode: 53, into: form)
}

/// In a narrow window the views side by side pushed New into the toolbar's overflow menu.
/// 900 points is the narrowest the app allows; under 612 points of height it isn't a real window.
@MainActor
@Test func aNarrowWindowKeepsNewInTheToolbar() async throws {
  let root = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 900, height: 700), appWindow: true,
    readsInProcess: true)
  defer { root.close() }
  #expect(!root.shows("Calendar"), "the views are still side by side: \(root.spoken())")
  #expect(root.chooseMenuItem("Calendar", from: "Ledger view"), "no menu of views")
  try await root.settle()
  #expect(root.shows("Calendar"), "picking Calendar changed nothing: \(root.spoken())")
  #expect(root.click(named: "New"), "New is not in the toolbar: \(root.spoken())")
  #expect(try await root.sheet(isOpen: true) != nil, "New opened nothing")
}

/// The view picker's shape must not follow the width of the screen it sits in: the picker and the
/// inspector change that width, so the two could keep changing each other.
@MainActor
@Test func calendarAndTheInspectorFitANarrowWindowTogether() async throws {
  let root = try await MountedRoot(
    showing: .ledger, size: captureSize, appWindow: true, readsInProcess: true)
  defer {
    root.close()
    UserDefaults.standard.removeObject(forKey: LedgerBrowseList.inspectorDefaultsKey)
  }
  #expect(root.chooseMenuItem("Calendar", from: "Ledger view"), "no menu of views")
  try await root.settle()
  // The choice is shared by every window, as when it is made in another one.
  UserDefaults.standard.set(1, forKey: LedgerBrowseList.inspectorDefaultsKey)
  try await root.settle()
  #expect(root.shows("Select a transaction to see its details"), "no inspector: \(root.spoken())")
  #expect(root.window.frame.width < LedgerBrowseList.viewTabsMinimumWindowWidth)
}

/// Escape leaves a form without saving; Return saves it, and only once it can be saved.
@MainActor
@Test func aFormAnswersEscapeAndReturn() async throws {
  let root = try await MountedRoot(showing: .accounts, appWindow: true, readsInProcess: true)
  defer { root.close() }
  #expect(root.click(named: "Edit"))
  try await root.settle()

  #expect(root.click(named: "New account group"))
  let first = try #require(try await root.sheet(isOpen: true), "New group opened nothing")
  sendKey("\r", keyCode: 36, into: first)
  #expect(root.window.attachedSheet != nil, "Return saved a group without a name")
  sendKey("\u{1b}", keyCode: 53, into: first)
  #expect(try await root.sheet(isOpen: false) == nil, "Escape left the form open")

  #expect(root.click(named: "New account group"))
  let second = try #require(try await root.sheet(isOpen: true), "New group opened nothing")
  let field = try #require(textField(in: second), "the form has no text field")
  #expect(second.makeFirstResponder(field))
  field.currentEditor()?.insertText("Holiday money")
  pump(0.3)
  sendKey("\r", keyCode: 36, into: second)
  #expect(try await root.sheet(isOpen: false) == nil, "Return didn't save the group")
  try await root.settle()
  #expect(root.shows("Holiday money"), "the new group isn't listed: \(root.spoken())")
}

// MARK: - Calendar

@MainActor
@Test func pickingADayInTheCalendarNarrowsTheListAndPickingItAgainDoesNot() async throws {
  let root = try await MountedRoot(showing: .ledger, appWindow: true, readsInProcess: true)
  defer { root.close() }
  #expect(root.click(named: "Calendar"), "no Calendar view: \(root.spoken())")
  try await root.settle()
  let day = try #require(
    inProcessAccessibilityTree(of: root.window).map(\.spokenName).first {
      $0.contains(" 2026, ") && $0.contains(" transaction")
    }, "no day with entries: \(root.spoken())")
  #expect(!root.shows("Show whole month"))
  #expect(root.click(named: day))
  try await root.settle()
  #expect(root.shows("Show whole month"), "picking \(day) changed nothing")
  #expect(root.click(named: day))
  try await root.settle()
  #expect(!root.shows("Show whole month"))
}

/// VoiceOver finds each day with entries among the bars, where its bar is, and pressing one lists
/// only that day.
@MainActor
@Test func eachDaysBarIsAButtonThatShowsTheDay() async throws {
  let root = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 1_400, height: 900), appWindow: true,
    readsInProcess: true)
  defer { root.close() }
  func days() -> [String] {
    inProcessAccessibilityTree(of: root.window)
      .filter { $0.role == "AXButton" && $0.spokenName.contains("day") }
      .map(\.spokenName).filter { $0.contains(" · ") }
  }
  let all = days()
  let day = try #require(all.first, "no day among the bars: \(root.spoken())")
  #expect(all.count > 1 && Set(all).count == all.count, "\(all)")
  // Side by side, each where its bar is.
  let elements = try all.map { try #require(inProcessElement(in: root.window, named: $0)) }
  let frames = elements.map {
    ($0.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
  }
  #expect(
    zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 1 && $0.width < 12 },
    "\(frames)")

  let list = try #require(mainTable(in: root.window))
  let rows = list.numberOfRows
  func listed() -> Int { mainTable(in: root.window)?.numberOfRows ?? -1 }
  #expect(pressInProcess(elements[0]), "\(day) can't be pressed")
  try await root.settle()
  #expect(listed() < rows, "pressing \(day) left \(listed()) of \(rows) rows")
  #expect(root.showsOnlyTheDay(of: day), "pressing \(day) shows another day: \(root.spoken())")
  let again = try #require(inProcessElement(in: root.window, named: day))
  #expect(pressInProcess(again))
  try await root.settle()
  #expect(listed() == rows, "pressing \(day) again left \(listed()) of \(rows) rows")

  // The mouse does the same on the bar.
  let bar = NSPoint(x: frames[0].midX, y: frames[0].midY)
  #expect(sendClick(at: root.window.convertPoint(fromScreen: bar), in: root.window))
  try await root.settle()
  let under = root.window.contentView?.superview?.hitTest(bar).map { "\(type(of: $0))" }
  #expect(
    listed() < rows,
    """
    clicking at \(bar) in \(root.window.frame) left \(listed()) rows; the bar is \(frames[0]), \
    the list \(list.convert(list.visibleRect, to: nil)), under the pointer \(under ?? "nothing")
    """)
  #expect(root.showsOnlyTheDay(of: day), "clicking \(day) shows another day: \(root.spoken())")
}

/// With months from the 15th the buttons go through the month's own days, over two calendar months.
@MainActor
@Test func theBarsButtonsFollowTheDayAMonthStarts() async throws {
  let root = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 1_400, height: 900), appWindow: true,
    readsInProcess: true, prepareLedger: PlansDemo.addCardAndBudget,
    settings: .init(periodStartDay: 15, startScreen: .ledger))
  defer { root.close() }
  #expect(root.click(named: "Previous month"))
  try await root.settle()
  // 15 October to 14 November, in that order; the ledger has entries on both sides.
  let days = inProcessAccessibilityTree(of: root.window)
    .filter { $0.role == "AXButton" && $0.spokenName.contains(" · ") }
    .map(\.spokenName).filter { $0.contains("day, October ") || $0.contains("day, November ") }
  let october = days.filter { $0.contains("day, October ") }
  let november = days.filter { $0.contains("day, November ") }
  #expect(!october.isEmpty && !november.isEmpty, "\(days) in \(root.spoken())")
  #expect(days == october + november, "\(days)")
  #expect(Set(days).count == days.count, "\(days)")
  #expect(!days.contains { $0.contains("October 3 ") || $0.contains("November 18 ") }, "\(days)")

  let list = try #require(mainTable(in: root.window))
  let rows = list.numberOfRows
  let day = try #require(november.last)
  #expect(root.click(named: day))
  try await root.settle()
  #expect(list.numberOfRows < rows, "pressing \(day) left \(list.numberOfRows) of \(rows) rows")
  #expect(root.showsOnlyTheDay(of: day), "pressing \(day) shows another day: \(root.spoken())")
}

/// A month is listed under its name and figures, the arrows and the row for a month in Months go to
/// another one, and the months the arrows pass stay as they are.
@MainActor
@Test func transactionsShowAMonthAtATime() async throws {
  let root = try await MountedRoot(showing: .ledger, appWindow: true, readsInProcess: true)
  defer { root.close() }
  func period() -> String? {
    inProcessAccessibilityTree(of: root.window).first { $0.spokenName == "Period" }?.value
  }
  let newest = try #require(period(), "no month: \(root.spoken())")
  #expect(root.shows("Spending"), "no figures: \(root.spoken())")
  #expect(root.click(named: "Previous month"))
  try await root.settle()
  let before = try #require(period())
  #expect(before != newest)

  #expect(root.click(named: "Months"), "no Months view: \(root.spoken())")
  try await root.settle()
  let row = try #require(
    inProcessAccessibilityTree(of: root.window).map(\.spokenName).first {
      $0.hasPrefix(newest) && $0.contains(" transactions")
    }, "\(newest) has no row: \(root.spoken())")
  #expect(root.click(named: row))
  try await root.settle()
  #expect(period() == newest)
}

@MainActor
@Test func aCalendarDaySaysItsDateItsCountAndItsMoney() throws {
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  let date = try SourceLocalDate(year: 2026, month: 11, day: 3)
  let browsed = LedgerBrowseDay(
    date: date, count: 2,
    totals: [.init(unitCode: "INR", income: try ExactDecimal("0"), expense: try ExactDecimal("450"))])
  let text = LedgerCalendarMonth.spokenDay(browsed, formatter: formatter, today: date)
  #expect(text.contains("3 November 2026"))
  #expect(text.contains(", today, 2 transactions, Out "))
  #expect(!text.contains("In "), "a day without money in doesn't say zero")
  let other = LedgerCalendarMonth.spokenDay(
    browsed, formatter: formatter, today: try SourceLocalDate(year: 2026, month: 11, day: 4))
  #expect(!other.contains("today"))
}

@MainActor
@Test func aCalendarDayWithMoreRefundedThanSpentShowsIt() throws {
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  func figure(in income: String, out expense: String) throws -> String? {
    let total = LedgerBrowseTotal(
      unitCode: "INR", income: try ExactDecimal(income), expense: try ExactDecimal(expense))
    return LedgerCalendarMonth.figure(total, formatter: formatter)?.text
  }
  #expect(try figure(in: "0", out: "-450") == "\u{2212}₹450")
  #expect(try figure(in: "90", out: "450") == "₹450")
  #expect(try figure(in: "90", out: "0") == "+₹90")
  #expect(try figure(in: "0", out: "0") == nil)
}

// MARK: - Accounts

@Test func theTotalsLeadWithTheCurrencyMostAccountsUse() throws {
  let zero = try ExactDecimal("0")
  func summary(_ unit: String, _ count: Int) -> LedgerBalanceSummary {
    LedgerBalanceSummary(unitCode: unit, assets: zero, liabilities: zero, net: zero, accountCount: count)
  }
  let ordered = AccountTotalsSummary.ordered([summary("EUR", 1), summary("USD", 1), summary("INR", 6)])
  #expect(ordered.map(\.unitCode) == ["INR", "EUR", "USD"])
}

@MainActor
@Test func onlyAnUnusualAccountNamesItsKind() throws {
  let origin = try LedgerOrigin.macNative()
  func account(_ variant: LedgerAccountVariant) throws -> LedgerAccount {
    try LedgerAccount(
      id: try StableLedgerID.account(origin: origin, localKey: String(repeating: "a", count: 64)),
      name: "Account", currencyUnit: "INR", origin: origin, variant: variant)
  }
  #expect(AccountRow.detail(for: try account(.standard)) == "INR")
  #expect(AccountRow.detail(for: try account(.loan)) == "Loan · INR")
}

// MARK: - Get Started

@MainActor
@Test func getStartedMarksOnlyTheStepsTheLedgerAlreadyHas() {
  let progress = LedgerGetStartedView.Progress(hasAccounts: true, hasBudget: true)
  let done = LedgerGetStartedView.laterSteps.map(\.id).filter(progress.isDone)
  #expect(done == ["accounts", "budget"])
  // Nothing in a ledger says a backup was made, so that step never claims it.
  let everything = LedgerGetStartedView.Progress(
    hasAccounts: true, hasEntries: true, hasBudget: true, hasPasscode: true)
  #expect(!everything.isDone("backup"))
}

@MainActor
@Test func getStartedOnlySpeaksOfHistoryWhenItWasImported() {
  func intro(_ ledger: Bool, _ imported: Bool) -> String {
    LedgerGetStartedView.intro(hasLedger: ledger, historyImported: imported)
  }
  #expect(intro(true, true).hasPrefix("Your history is here."))
  #expect(intro(true, false).hasPrefix("Your ledger is ready."))
  #expect(intro(false, false).hasPrefix("Start by bringing over"))
}

/// Get Started and About show themselves whatever the ledger's state is, so they have to say why
/// it didn't open (#312). With a ledger open they say nothing.
@MainActor
@Test(arguments: [AppDestination.onboarding, .about])
func aLedgerThatDidNotOpenIsExplainedHereToo(destination: AppDestination) async throws {
  @MainActor func explained(_ root: MountedRoot) -> Bool {
    root.accessibilityElements().contains {
      "\($0.spokenName) \($0.value)".contains("This file is not a Ledger Atlas ledger")
    }
  }
  let damaged = try await MountedRoot(
    showing: destination, readsInProcess: true,
    prepareLedger: { ledger in
      let folder = ledger.deletingLastPathComponent()
      for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
      }
      try Data("not a ledger".utf8).write(to: ledger)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledger.path)
    })
  defer { damaged.close() }
  for _ in 0..<20 where !explained(damaged) { try await damaged.settle() }
  #expect(explained(damaged))

  let opened = try await MountedRoot(showing: destination, readsInProcess: true)
  defer { opened.close() }
  #expect(!explained(opened))
}

// MARK: - Receipts

/// A receipt's total and prices are in the picture, where nothing can mask them, so with amounts
/// hidden the file isn't even read.
@MainActor
@Test(arguments: [false, true])
func hidingAmountsHidesTheReceiptItself(hidesAmounts: Bool) async throws {
  _ = NSApplication.shared
  final class Reads { var count = 0 }
  let reads = Reads()
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"), hidesAmounts: hidesAmounts)
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 480, height: 320), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  defer { window.close() }
  window.contentView = NSHostingView(
    rootView: ReceiptPreview(receiptID: "receipt", isPDF: false) {
      reads.count += 1
      return nil
    }
    .environment(\.ledgerFormatter, formatter))
  window.makeKeyAndOrderFront(nil)
  for _ in 0..<20 where !hidesAmounts && reads.count == 0 {
    try await Task.sleep(for: .milliseconds(100))
  }
  try await Task.sleep(for: .milliseconds(300))
  let spoken = inProcessAccessibilityTree(of: window).map { "\($0.spokenName) \($0.value)" }
  #expect(reads.count == (hidesAmounts ? 0 : 1))
  #expect(spoken.contains { $0.contains(ReceiptPreview.hiddenText) } == hidesAmounts, "\(spoken)")
}

@Test func aReceiptPreviewIsScaledDownAndABrokenFileIsNotDrawn() throws {
  let bitmap = try #require(
    NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 3_200, pixelsHigh: 800, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0))
  let photo = try #require(bitmap.representation(using: .png, properties: [:]))
  let drawn = try #require(ReceiptPreview.draw(photo, isPDF: false))
  #expect(drawn.image.width == ReceiptPreview.maximumPixels)
  #expect(drawn.image.height == 400)
  #expect(drawn.pages == 1)

  let pdf = NSMutableData()
  var box = CGRect(x: 0, y: 0, width: 300, height: 600)
  let consumer = try #require(CGDataConsumer(data: pdf))
  let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
  for _ in 0..<2 {
    context.beginPDFPage(nil)
    context.fill(CGRect(x: 20, y: 20, width: 100, height: 100))
    context.endPDFPage()
  }
  context.closePDF()
  let page = try #require(ReceiptPreview.draw(pdf as Data, isPDF: true))
  #expect(page.pages == 2)
  #expect(page.image.height > page.image.width)

  #expect(ReceiptPreview.draw(Data("not a picture".utf8), isPDF: false) == nil)
  #expect(ReceiptPreview.draw(Data("not a PDF".utf8), isPDF: true) == nil)
}
