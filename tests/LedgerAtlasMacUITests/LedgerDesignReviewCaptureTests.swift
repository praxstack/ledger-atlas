import AppKit
import ApplicationServices
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

// Synthetic data only: every capture shows the made-up demo ledger.

/// The design-review set: every screen a person reaches from the sidebar, the Transactions
/// screen with a row selected and its inspector open, the welcome screen, the lock screen and
/// the forms that correct an entry, goals, a card statement, a weekly budget and months from
/// the 15th, each in light and dark, with the window active so the title
/// bar, toolbar and selection show as they do in use. These feed the screenshot council and the before/after page.
///
/// The PNGs and an index go to `$LEDGER_ATLAS_TEST_ARTIFACTS/design-review`, which CI uploads
/// as the `design-review` artifact. Each capture is checked the same way as the traceability
/// set: not blank, light and dark differ, and no home-folder path on screen.
@MainActor
@Test func designReviewCaptureSet() async throws {
  let output = try reviewDirectory()
  var index: [[String: String]] = []
  FullSizeTestWindow.drawsAsActive = true
  // An accessory process is never made the active app on the runner, so its title bar,
  // traffic lights and selections draw in the inactive grey. A regular app can be.
  NSApplication.shared.setActivationPolicy(.regular)
  defer {
    FullSizeTestWindow.drawsAsActive = false
    NSApplication.shared.setActivationPolicy(.accessory)
  }

  func record(
    _ root: MountedRoot, _ name: String, note: String, after prepare: () -> Void = {}
  ) throws {
    var pair: [Data] = []
    for appearance in CaptureAppearance.allCases {
      root.window.appearance = NSAppearance(named: appearance.name)
      activate(root.window)
      prepare()
      // The toolbar and its glass settle a moment after a change of appearance.
      pump(1.2)
      let (png, method) = try #require(windowPNG(root.window), "\(name) could not be captured")
      let text = root.accessibilityElements().map { "\($0.spokenName) \($0.value)" }
      expectUsableReviewCapture(png, text: text, for: name)
      let file = "\(name)-\(appearance.rawValue).png"
      try png.write(to: output.appendingPathComponent(file))
      index.append([
        "file": file, "screen": name, "appearance": appearance.rawValue, "note": note,
        "capture_method": method, "window_active": root.window.isKeyWindow ? "true" : "false",
        "app_active": NSApplication.shared.isActive ? "true" : "false",
      ])
      pair.append(png)
    }
    #expect(pair[0] != pair[1], "\(name): light and dark captures are identical")
  }

  for (number, destination) in LedgerDemoTour.destinations.enumerated() {
    let name = String(format: "%02d-%@", number + 1, destination.rawValue)
    captureLog("review \(name)")
    let root = try await MountedRoot(
      showing: destination, size: captureSize, appWindow: true, readsInProcess: true)
    defer { root.close() }
    #expect(!root.showsNoLedgerPrompt, "\(destination) never showed the demo ledger")
    try record(root, name, note: "\(destination.sidebarTitle) with the demo ledger open.")

    if destination == .ledger {
      // At this width the views are one menu in the toolbar.
      #expect(
        root.chooseMenuItem("Calendar", from: "Ledger view"), "no Calendar view: \(root.spoken())")
      try await root.settle()
      try record(
        root, name + "-calendar", note: "Transactions as a month calendar.")
      #expect(root.chooseMenuItem("Months", from: "Ledger view"), "no Months view: \(root.spoken())")
      try await root.settle()
      try record(root, name + "-months", note: "Transactions with a row for each month.")
      // The same screen with an entry selected and its inspector open. Sidebar, table and a
      // 320 pt inspector need about 1,270 pt and the runner's display is 1,024 pt wide, so this
      // window starts with the sidebar hidden, as a person on a small screen would have it.
      let wide = try await MountedRoot(
        showing: .ledger, size: captureSize, appWindow: true, readsInProcess: true,
        columns: .detailOnly)
      defer { wide.close() }
      let hide = LedgerBrowseList.hideInspectorTitle
      if !wide.accessibilityElements().contains(where: { $0.spokenName == hide }),
        !wide.click(named: LedgerBrowseList.showInspectorTitle)
      {
        // The toolbar button can sit in the overflow menu at this width; ⌥⌘I is the same toggle.
        if let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [.command, .option],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: wide.window.windowNumber,
          context: nil, characters: "i", charactersIgnoringModifiers: "i", isARepeat: false,
          keyCode: 34)
        {
          captureLog("toolbar toggle not found; ⌥⌘I handled: \(wide.window.performKeyEquivalent(with: event))")
        }
      }
      try await wide.settle()
      #expect(selectFirstEntry(in: wide.window), "no entry row to select with the inspector open")
      captureLog(
        "ledger window with inspector \(wide.window.frame), content min \(wide.window.contentMinSize), "
          + "fitting \(wide.window.contentView?.fittingSize ?? .zero)")
      #expect(
        wide.accessibilityElements().contains(where: { $0.spokenName == hide }),
        "the inspector did not open, so this capture would repeat the plain Transactions shot")
      try record(
        wide, String(format: "%02d-%@-inspector", number + 1, destination.rawValue),
        note: "Transactions with the sidebar hidden, an entry selected and the inspector open.")
      // Showing it is remembered; later tests start undecided again.
      UserDefaults.standard.removeObject(forKey: LedgerBrowseList.inspectorDefaultsKey)
    }
  }

  captureLog("review welcome")
  let welcome = try await MountedRoot(
    showing: .overview, withLedger: false, size: captureSize, appWindow: true, readsInProcess: true)
  defer { welcome.close() }
  try record(welcome, "19-welcome", note: "First launch: no ledger open yet.")

  let lock = LedgerAppLock(reader: { _ in nil }, writer: { _, _ in }, kdfIterations: 1_000)
  try lock.setPasscode("2468")
  lock.lock()
  captureLog("review lock")
  let locked = try await MountedRoot(
    showing: .overview, appLock: lock, size: captureSize, appWindow: true, readsInProcess: true)
  defer { locked.close() }
  try record(locked, "20-locked", note: "App Lock on: ledger content hidden until unlock.")

  // The two forms that correct an entry, which no screen above opens.
  let (ledger, expense) = try demoExpense()
  let edit = EditEntryForm(
    entry: expense, accounts: ledger.accounts, categories: ledger.categories,
    transactions: ledger.transactions, hidesAmounts: false, onSave: { _, _ in nil })
  let offered = RefundForm(
    entry: expense, accounts: ledger.accounts, categories: ledger.categories,
    transactions: ledger.transactions, hidesAmounts: false, onSave: { _ in nil })
  let refund = try #require(offered)
  let forms = [("21-edit-entry", AnyView(edit)), ("22-refund", AnyView(refund))]
  for (name, form) in forms {
    captureLog("review \(name)")
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 460), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = NSHostingController(rootView: form)
    defer { window.close() }
    for appearance in CaptureAppearance.allCases {
      window.appearance = NSAppearance(named: appearance.name)
      activate(window)
      pump(1)
      let (png, method) = try #require(windowPNG(window), "\(name) could not be captured")
      let file = "\(name)-\(appearance.rawValue).png"
      try png.write(to: output.appendingPathComponent(file))
      index.append([
        "file": file, "screen": name, "appearance": appearance.rawValue,
        "note": "The form over the entry list, on a demo expense.", "capture_method": method,
      ])
    }
  }

  // What the demo ledger has none of: goals, a card statement, a weekly budget, a payment split
  // over two categories, and months that start on the 15th.
  func expect(_ texts: [String], in root: MountedRoot, _ name: String) {
    let shown = root.accessibilityElements().map { "\($0.spokenName) \($0.value)" }
    for text in texts {
      #expect(shown.contains { $0.contains(text) }, "\(name) doesn't show “\(text)”: \(shown)")
    }
  }
  func plans(
    _ name: String, showing screen: AppDestination, add: @escaping (URL) throws -> Void,
    expects: [String], note: String
  ) async throws {
    captureLog("review \(name)")
    let root = try await MountedRoot(
      showing: screen, size: captureSize, appWindow: true, readsInProcess: true, prepareLedger: add)
    defer { root.close() }
    expect(expects, in: root, name)
    try record(root, name, note: note)
  }
  try await plans(
    "23-goals", showing: .budgets, add: PlansDemo.addGoals, expects: [PlansDemo.goal, "₹1,50,000.00 saved"],
    note: "Budgets with two savings goals, one with a date.")
  try await plans(
    "24-weekly-budget", showing: .budgets, add: PlansDemo.addCardAndBudget,
    expects: [PlansDemo.weeklyBudget, "₹1,104.50 left, ends Nov 22, 2026", "inside another one's category"], note: "Budgets with a weekly budget.")
  try await plans(
    "25-card-statement", showing: .accounts, add: PlansDemo.addCardAndBudget,
    expects: ["Pay ₹10,680.25 by", "goes on the next statement"], note: "Accounts with a card statement to pay.")

  captureLog("review 26-split")
  // Every window starts undecided, and then the width decides.
  func setInspector(open: Bool, in root: MountedRoot) async throws {
    UserDefaults.standard.set(open ? 1 : 0, forKey: LedgerBrowseList.inspectorDefaultsKey)
    try await root.settle()
  }
  defer { UserDefaults.standard.removeObject(forKey: LedgerBrowseList.inspectorDefaultsKey) }
  let split = try await MountedRoot(
    showing: .ledger, size: captureSize, appWindow: true, readsInProcess: true,
    prepareLedger: PlansDemo.addCardAndBudget, columns: .detailOnly)
  defer { split.close() }
  try await setInspector(open: true, in: split)
  #expect(selectFirstEntry(in: split.window), "no entry row to select")
  expect([PlansDemo.split, "Film tickets"], in: split, "26-split")
  try record(split, "26-split", note: "A payment split over Food and Entertainment, selected.")

  captureLog("review 27-month-from-15")
  let fromThe15th = try await MountedRoot(
    showing: .ledger, size: captureSize, appWindow: true, readsInProcess: true,
    prepareLedger: PlansDemo.addCardAndBudget, columns: .detailOnly,
    settings: .init(periodStartDay: 15, startScreen: .ledger))
  defer { fromThe15th.close() }
  // Closed, or it takes the room of the bars this picture is about.
  try await setInspector(open: false, in: fromThe15th)
  try record(
    fromThe15th, "27-month-from-15", note: "Transactions with months that start on the 15th.")
  #expect(fromThe15th.click(named: "Previous month"))
  try await fromThe15th.settle()
  #expect(fromThe15th.chooseMenuItem("Months", from: "Ledger view"), "no Months view")
  try await fromThe15th.settle()
  try record(
    fromThe15th, "27-month-from-15-months", note: "The same, with a row for each month.")
  #expect(fromThe15th.chooseMenuItem("Calendar", from: "Ledger view"), "no Calendar view")
  try await fromThe15th.settle()
  try record(fromThe15th, "27-month-from-15-calendar", note: "The same, as a calendar.")
  let day = try #require(
    inProcessAccessibilityTree(of: fromThe15th.window).map(\.spokenName).first {
      $0.contains(" 2026, ") && $0.contains(" transaction")
    }, "no day with entries")
  #expect(fromThe15th.click(named: day))
  #expect(fromThe15th.chooseMenuItem("List", from: "Ledger view"), "no List view")
  try await setInspector(open: true, in: fromThe15th)
  expect(["Show whole month", "This month"], in: fromThe15th, "27-month-from-15-narrow")
  try record(
    fromThe15th, "27-month-from-15-narrow",
    note: "One day of an earlier month, with the inspector open and the list at its narrowest.")

  let data = try JSONSerialization.data(
    withJSONObject: ["captures": index, "window": ["width": 1000, "height": 700]],
    options: [.prettyPrinted, .sortedKeys])
  try data.write(to: output.appendingPathComponent("index.json"))
  #expect(index.count >= 2 * (LedgerDemoTour.destinations.count + 12))
}

// MARK: - Helpers

/// The demo ledger, and an expense in it that has a category.
@MainActor
func demoExpense() throws -> (
  ledger: LedgerStore.LedgerReadSnapshot, entry: LedgerTransactionSnapshot
) {
  let demo = FileManager.default.temporaryDirectory.appendingPathComponent(
    "demo-expense-\(UUID().uuidString).sqlite")
  defer { try? FileManager.default.removeItem(at: demo) }
  try LedgerDemoTour.makeDemoLedger(at: demo, withBalanceReceipt: false)
  let ledger = try LedgerStore.openReadOnly(at: demo).readSnapshot()
  let entry = try #require(
    ledger.transactions.first {
      let draft = $0.currentRevision.draft
      return $0.currentRevision.lifecycle == .active && draft.kind == .expense && draft.categoryID != nil
        && draft.effects.count == 1
    })
  return (ledger, entry)
}

private func reviewDirectory() throws -> URL {
  let base =
    ProcessInfo.processInfo.environment["LEDGER_ATLAS_TEST_ARTIFACTS"].map {
      URL(fileURLWithPath: $0)
    } ?? FileManager.default.temporaryDirectory.appendingPathComponent("ledger-atlas-\(UUID())")
  let url = base.appendingPathComponent("design-review", isDirectory: true)
  try? FileManager.default.removeItem(at: url)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

/// Brings the app and the window to the front, so the window draws as the active one (full
/// title and toolbar colour, accent selection) instead of the dimmed inactive look.
/// The app is activated only when it isn't already: each activation can end the test runner's
/// run of the main loop (see `MountedRoot.keepTestRunLoopAlive`).
@MainActor
private func activate(_ window: NSWindow) {
  if !NSApplication.shared.isActive {
    NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
    NSApplication.shared.activate(ignoringOtherApps: true)
    pump(0.2)
  }
  if !NSApplication.shared.isActive {
    // Since macOS 14 activation is cooperative: the runner's frontmost app never yields, so
    // the request above is ignored. The test process is trusted for Accessibility (the
    // VoiceOver tests read the window through it), and Accessibility can make an app
    // frontmost directly.
    let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
    let result = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    captureLog("AX frontmost: \(result.rawValue), active after: \(NSApplication.shared.isActive)")
    pump(0.3)
  }
  window.makeKeyAndOrderFront(nil)
  window.makeMain()
  pump(0.2)
}

/// Selects the first entry row of the widest table that isn't the sidebar (the transactions
/// list), the way a click does. Returns false if there is no such row.
@MainActor
func selectFirstEntry(in window: NSWindow) -> Bool {
  func tables(in view: NSView) -> [NSTableView] {
    ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables)
  }
  guard let content = window.contentView else { return false }
  let candidates = tables(in: content).filter { $0.numberOfRows > 0 }
  guard let table = candidates.max(by: { $0.bounds.width < $1.bounds.width }) else { return false }
  for row in 0..<table.numberOfRows {
    if table.delegate?.tableView?(table, isGroupRow: row) == true { continue }
    let rect = table.rect(ofRow: row)
    guard !rect.isEmpty else { continue }
    table.scrollRowToVisible(row)
    let location = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    guard sendClick(at: location, in: window) else { return false }
    pump(0.5)
    if table.selectedRow < 0 {
      // The click didn't land (for example the row moved). Select it from the keyboard, which
      // SwiftUI's selection follows; selecting rows directly in AppKit would bypass it.
      window.makeFirstResponder(table)
      for type in [NSEvent.EventType.keyDown, .keyUp] {
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        if let event = NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: down, charactersIgnoringModifiers: down, isARepeat: false,
          keyCode: 125)
        {
          window.sendEvent(event)
        }
      }
      pump(0.5)
    }
    return table.selectedRow >= 0
  }
  return false
}

/// Not blank, not one colour, and no home-folder path. The design set has no per-screen
/// expectations: it shows whatever the screen shows, so the reviewers see the real state.
private func expectUsableReviewCapture(_ png: Data, text: [String], for name: String) {
  #expect(png.count > 20_000, "\(name): capture is only \(png.count) bytes; it looks blank")
  if let image = NSBitmapImageRep(data: png) {
    var seen = Set<UInt32>()
    let step = max(1, min(image.pixelsWide, image.pixelsHigh) / 40)
    for x in stride(from: 0, to: image.pixelsWide, by: step) {
      for y in stride(from: 0, to: image.pixelsHigh, by: step) {
        guard let colour = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let r = UInt32(colour.redComponent * 255), g = UInt32(colour.greenComponent * 255)
        let b = UInt32(colour.blueComponent * 255)
        seen.insert(r << 16 | g << 8 | b)
      }
    }
    #expect(seen.count > 8, "\(name): capture is almost one colour")
  }
  #expect(!text.joined(separator: "\n").contains("/Users/"), "\(name): a home-folder path is on screen")
}
