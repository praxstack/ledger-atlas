import AppKit
import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #174: the menu bar's quick entry writes through the window's ledger, and only while it is open
/// and unlocked.
@MainActor
@Test func quickEntryNeedsAnOpenUnlockedLedger() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("quick.sqlite")
  _ = try LedgerStoreLifecycle.create(at: url)
  let journey = LedgerJourney()
  let formatter = LedgerDisplayFormatter(settings: LedgerProductSettings())
  let quick = LedgerQuickEntry()
  #expect(quick.availability == .noLedger)
  quick.use(.init(journey: journey, isLocked: false, formatter: formatter))
  #expect(quick.availability == .noLedger)

  try journey.beginEditing(url)
  let origin = try LedgerOrigin.macNative()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "4", count: 64)),
    name: "Synthetic wallet", currencyUnit: "INR", origin: origin)
  try journey.createAccount(account)
  let day = try SourceLocalDate(year: 2026, month: 3, day: 4)
  func save(_ submissionID: String) -> NativeEntrySaveResult {
    quick.save(
      submissionID: submissionID, amount: "42.50", kind: .expense, accountID: account.id,
      categoryID: nil, note: "Tea", day: day, tags: .empty)
  }

  quick.use(.init(journey: journey, isLocked: true, formatter: formatter))
  #expect(quick.availability == .locked)
  #expect(quick.snapshot == nil)
  guard case .notSaved = save("a") else {
    Issue.record("a locked ledger took an entry")
    return
  }
  #expect(journey.snapshot?.transactions.isEmpty == true)

  quick.use(.init(journey: journey, isLocked: false, formatter: formatter))
  #expect(quick.availability == .ready)
  guard case .saved = save(UUID().uuidString) else {
    Issue.record("the entry was not saved")
    return
  }
  #expect(quick.snapshot?.transactions.count == 1)
  #expect(journey.lastEntryChange?.change.name == "Add Entry")
  quick.use(nil)
  #expect(quick.availability == .noLedger)
}

/// The menu bar item is there only while the setting is on, and opens the entry panel.
@MainActor
@Test func theMenuBarItemFollowsItsSetting() throws {
  let suite = "LedgerMenuBarItemTests.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let menuBar = LedgerMenuBarItem(defaults: defaults, quickEntry: LedgerQuickEntry())
  menuBar.update()
  #expect(menuBar.item == nil)

  defaults.set(true, forKey: LedgerQuickEntry.shownKey)
  menuBar.update()
  let item = try #require(menuBar.item)
  #expect(item.button?.accessibilityLabel() == "New transaction")
  #expect(item.button?.image != nil)
  menuBar.update()
  #expect(menuBar.item === item)

  // Closing it keeps the same form, and with it what was typed.
  menuBar.pressed()
  let panel = try #require(menuBar.panel)
  #expect(panel.isVisible && panel.canBecomeKey && !panel.canBecomeMain)
  #expect(panel.styleMask.contains(.nonactivatingPanel))
  menuBar.pressed()
  #expect(!panel.isVisible)
  Thread.sleep(forTimeInterval: 0.4)
  menuBar.pressed()
  #expect(menuBar.panel === panel && panel.isVisible)

  defaults.set(false, forKey: LedgerQuickEntry.shownKey)
  menuBar.update()
  #expect(menuBar.item == nil && menuBar.panel == nil && !panel.isVisible)
}
