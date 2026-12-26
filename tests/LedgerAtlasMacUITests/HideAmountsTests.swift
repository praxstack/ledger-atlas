import AppKit
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

// #173 Hide amounts. Synthetic data only: the screens show the made-up demo ledger.

private func rupees(_ literal: String) throws -> CurrencyAmount {
  try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(literal))
}

/// Swift Testing's #expect can't take `contains(where:)` with a key path: it reads as throwing.
private func hasDigit(_ text: String) -> Bool { text.contains(where: \.isNumber) }

@Test func hiddenFiguresShowOneFixedMaskWhateverTheirSizeOrSign() throws {
  let shown = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  let hidden = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"), hidesAmounts: true)
  let amount = try rupees("-483676.30")

  let visible = shown.parts(amount, sign: .always)
  let parts = hidden.parts(amount, sign: .always)
  #expect(!hasDigit(parts.text))
  #expect(parts.sign == .none)
  // A fixed mask: lakhs and single rupees look the same, so the width says nothing.
  #expect(parts.whole == LedgerDisplayFormatter.hiddenAmountMask)
  #expect(parts.fraction.isEmpty)
  #expect(parts.leading == visible.leading)
  let small = try rupees("5")
  #expect(parts == hidden.parts(small, sign: .always))
  #expect(hidden.amount(amount) == hidden.amount(small))
  #expect(hidden.plain(amount) == hidden.plain(small))
  #expect(hidden.figure("Balance ₹12 of ₹3,000") == "Balance ₹••••• of ₹•••••")

  #expect(!hasDigit(hidden.amount(amount)))
  #expect(!hasDigit(hidden.plain(amount)))
  #expect(hidden.plain(amount).hasSuffix(" INR"))
  #expect(!hasDigit(hidden.compactAxis(450_000, unitCode: "INR")))
  #expect(hidden.compactAxis(450_000, unitCode: "INR") == hidden.compactAxis(1, unitCode: "INR"))
  #expect(hidden.currencySymbol(for: "INR") == "₹")
  // Text that is not a figure passes through only when amounts are shown.
  #expect(shown.figure("12 accounts") == "12 accounts")
}

@Test func hideAmountsIsSavedAndOffByDefault() throws {
  #expect(LedgerProductSettings().hidesAmounts == false)
  let on = LedgerProductSettings(hidesAmounts: true)
  let decoded = try JSONDecoder().decode(
    LedgerProductSettings.self, from: JSONEncoder().encode(on))
  #expect(decoded.hidesAmounts)
  // Settings saved before #173 have no such field and keep amounts shown.
  let older = try JSONDecoder().decode(LedgerProductSettings.self, from: Data(#"{"amountColors":"monochrome"}"#.utf8))
  #expect(!older.hidesAmounts)
  #expect(LedgerDisplayFormatter(settings: on).hidesAmounts)
}

@MainActor
private func spokenFigures(on destination: AppDestination, hidesAmounts: Bool) async throws
  -> [String]
{
  // A money figure as any screen might spell it: a currency symbol before a digit, a grouped
  // number with paise or cents, or a literal with its currency code.
  let moneyPattern = try Regex(
    #"[₹$€£]\s?\d|\d[\d,]*\.\d{2}(?!\d)|\d+(\.\d+)?\s(INR|USD|EUR|GBP)\b"#)
  let settings = LedgerProductSettings(startScreen: destination, hidesAmounts: hidesAmounts)
  let mounted = try await MountedRoot(showing: destination, settings: settings)
  defer { mounted.close() }
  #expect(!mounted.readTimedOut, "the Accessibility read timed out")
  #expect(!mounted.showsNoLedgerPrompt, "\(destination) still shows the open-a-ledger prompt")
  return mounted.accessibilityElements()
    .flatMap { [$0.label, $0.title, $0.value, $0.placeholder, $0.linkedTitle] }
    .filter { $0.contains(moneyPattern) }
}

/// The acceptance check: with Hide amounts on, nothing on any screen, read the way VoiceOver
/// reads it, spells out an amount.
@MainActor
@Test(arguments: LedgerDemoTour.destinations)
func hideAmountsLeavesNoFigureOnAnyScreen(_ destination: AppDestination) async throws {
  let leaks = try await spokenFigures(on: destination, hidesAmounts: true)
  #expect(leaks.isEmpty, "\(destination.rawValue) still shows amounts: \(leaks)")
}

/// The check above only means something if the pattern finds the demo ledger's amounts when
/// they are shown.
@MainActor
@Test func theFigurePatternFindsAmountsWhenTheyAreShown() async throws {
  let figures = try await spokenFigures(on: .overview, hidesAmounts: false)
  #expect(!figures.isEmpty, "the pattern found no amount on the overview with amounts shown")
}

/// A transfer between currencies also says what arrived and at what rate, in its row and in the
/// details beside the list. The demo ledger's one such transfer sits far down the list, where
/// the check above doesn't reach, so show it alone. With amounts shown both places say it, which
/// proves the hidden run looks in the right place.
@MainActor
@Test(arguments: [false, true])
func aCurrencyTransferHidesWhatArrivedAndItsRate(hidesAmounts: Bool) async throws {
  // Mounting the app first also switches on SwiftUI's in-process Accessibility tree.
  let mounted = try await MountedRoot(showing: .ledger, readsInProcess: true)
  defer { mounted.close() }
  let ledger = try LedgerStore.openReadOnly(
    at: mounted.directory.appendingPathComponent("Demo Household.sqlite")
  ).readSnapshot()
  let entry = try #require(
    LedgerBrowser(transactions: ledger.transactions).entries.first { $0.conversion != nil })
  #expect(entry.conversion == "received 500.00 USD, rate 83.25 INR per USD")

  let formatter = LedgerDisplayFormatter(
    locale: Locale(identifier: "en_IN"), hidesAmounts: hidesAmounts)
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1240, height: 600), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(
    rootView: NavigationStack {
      LedgerBrowseList(
        transactions: ledger.transactions.filter { $0.id == entry.id }, hiddenIDs: [],
        accounts: ledger.accounts, categories: ledger.categories, splitPurchases: [],
        selectedIDs: .constant([entry.id]), copy: { _ in }, tombstone: { _ in })
    }
    .environment(\.ledgerFormatter, formatter))
  window.setContentSize(NSSize(width: 1240, height: 600))
  window.makeKeyAndOrderFront(nil)
  defer { window.close() }

  // The details open a moment after the list; "Accounts" is a line only they have.
  var spoken: [String] = []
  for _ in 0..<40 {
    try await Task.sleep(for: .milliseconds(200))
    spoken = inProcessAccessibilityTree(of: window).map { "\($0.spokenName) \($0.value)" }
    if spoken.contains(where: { $0.contains("Accounts") }),
      spoken.contains(where: { $0.contains("Transfer") })
    {
      break
    }
  }
  #expect(spoken.contains { $0.contains("Accounts") }, "the details never opened: \(spoken)")
  if hidesAmounts {
    let leaks = spoken.filter { $0.contains("500.00") || $0.contains("83.25") }
    #expect(leaks.isEmpty, "a hidden transfer still says \(leaks)")
  } else {
    let lines = spoken.filter { $0.contains("received 500.00 USD, rate 83.25") }
    #expect(lines.count >= 2, "the row and the details should both say it: \(spoken)")
    // Both name the account the money left first.
    let routes = spoken.filter { $0.contains("Everyday Bank → Travel Wallet") }
    #expect(routes.count >= 2, "the row and the details should both say the direction: \(spoken)")
  }
}

/// The amount correction field takes the selected entry's own amount and never keeps another
/// entry's, because Save would write that amount onto the selected entry.
@MainActor
@Test func theCorrectionFieldNeverKeepsAnotherEntrysAmount() throws {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("correction-field-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let url = directory.appendingPathComponent("Demo.sqlite")
  try LedgerDemoTour.makeDemoLedger(at: url)
  let transactions = try LedgerStoreLifecycle.open(at: url).store.readSnapshot().transactions
  let entry = try #require(transactions.first)
  let amount = try #require(entry.currentRevision.draft.effects.first).amount.amount.rawLiteral

  #expect(LedgerView.amountToCorrect(entry.id, in: transactions, hidesAmounts: false) == amount)
  #expect(LedgerView.amountToCorrect(entry.id, in: transactions, hidesAmounts: true).isEmpty)
  #expect(LedgerView.amountToCorrect(nil, in: transactions, hidesAmounts: false).isEmpty)
}
