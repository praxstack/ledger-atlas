import AppKit
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI
@testable import LedgerCore

// Other screens lead to the entries behind a figure. Demo data only.

/// What the root view keeps for Transactions.
@MainActor @Observable
private final class Routing {
  var request: LedgerEntriesRequest?
  var account: String?
  var selected: Set<String> = []
  /// What the list asked to edit.
  var edited: [String] = []
}

/// Transactions' list, sent to by `routing` as by the root view.
private struct RoutedList: View {
  let ledger: LedgerStore.LedgerReadSnapshot
  var transactions: [LedgerTransactionSnapshot]
  var purchases: [LedgerSplitPurchase] = []
  var lineIDs: Set<String> = []
  @Bindable var routing: Routing

  var body: some View {
    NavigationStack {
      LedgerBrowseList(
        transactions: transactions, hiddenIDs: [], splitLineIDs: lineIDs,
        accounts: ledger.accounts, categories: ledger.categories, splitPurchases: purchases,
        selectedIDs: $routing.selected, copy: { _ in }, editEntry: { routing.edited.append($0) })
    }
    .environment(\.ledgerEntriesRequest, $routing.request)
    .environment(\.ledgerFocusedAccount, $routing.account)
  }
}

extension MountedRoot {
  /// A window to put a list in, and the demo ledger it was opened with.
  fileprivate static func withDemoLedger() async throws -> (MountedRoot, LedgerStore.LedgerReadSnapshot)
  {
    let root = try await MountedRoot(
      showing: .overview, size: NSSize(width: 1240, height: 740), appWindow: true,
      readsInProcess: true)
    let ledger = try LedgerStore.openReadOnly(
      at: root.directory.appendingPathComponent("Demo Household.sqlite")
    ).readSnapshot()
    return (root, ledger)
  }

  fileprivate func show(_ list: RoutedList) async throws {
    window.contentViewController = NSHostingController(rootView: list)
    window.setContentSize(NSSize(width: 1240, height: 740))
    try await settle()
  }

  fileprivate func pressReturn() throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
        keyCode: 36))
    window.sendEvent(event)
  }

  fileprivate func hasFilter(_ name: String) -> Bool {
    spoken().contains { $0.contains("Remove filter: \(name)") }
  }

  fileprivate func wait(until isTrue: () -> Bool) async throws {
    for _ in 0..<40 where !isTrue() { try await Task.sleep(for: .milliseconds(100)) }
  }
}

/// The sidebar's account and the one in the Filter menu are the same one, whichever changes.
@MainActor
@Test func theSidebarsAccountAndTheFilterFollowEachOther() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  let account = try #require(ledger.accounts.first { $0.lifecycle == .active })
  let routing = Routing()
  try await root.show(RoutedList(ledger: ledger, transactions: ledger.transactions, routing: routing))
  #expect(!root.hasFilter(account.name))

  routing.account = account.id
  try await root.wait { root.hasFilter(account.name) }
  #expect(root.hasFilter(account.name), "\(root.spoken())")

  #expect(root.click(named: "Remove filter: \(account.name)"))
  try await root.wait { routing.account == nil }
  #expect(routing.account == nil)
  #expect(!root.hasFilter(account.name))

  // A row on Accounts asks for the same.
  routing.account = account.id
  routing.request = LedgerEntriesRequest(accountID: account.id)
  try await root.wait { routing.request == nil && root.hasFilter(account.name) }
  #expect(routing.request == nil, "the request still waits")
  #expect(routing.account == account.id)
  #expect(root.hasFilter(account.name), "\(root.spoken())")
}

/// The list leaves out what it doesn't show, so an entry stays selected only in its own month.
@MainActor
@Test func anEntryInAnotherMonthIsShownAndSelected() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  func month(_ entry: LedgerTransactionSnapshot) -> LedgerBrowseMonth {
    LedgerBrowseMonth(containing: entry.currentRevision.draft.occurredAt.localDateTime.date)
  }
  let active = ledger.transactions.filter { $0.currentRevision.lifecycle == .active }
  let oldest = try #require(active.min { month($0) < month($1) })
  try #require(active.contains { month($0) > month(oldest) }, "the demo ledger has one month")
  let routing = Routing()
  // It is asked for before the list has read the ledger, as from another screen.
  routing.request = LedgerEntriesRequest(entryID: oldest.id)
  try await root.show(RoutedList(ledger: ledger, transactions: ledger.transactions, routing: routing))
  try await root.wait { routing.request == nil && routing.selected == [oldest.id] }
  #expect(routing.request == nil, "the request still waits")
  #expect(routing.selected == [oldest.id])
}

/// One line of a split purchase has no row of its own: the purchase is shown.
@MainActor
@Test func aLineOfASplitShowsItsPurchase() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  let entry = try #require(
    ledger.transactions.first {
      $0.currentRevision.draft.kind == .expense && LedgerJourney.splitProblem(for: $0) == nil
    })
  let split = try DemoSplit(entry, in: ledger)
  let others = ledger.transactions.filter { $0.id != entry.id }
  let routing = Routing()
  routing.request = LedgerEntriesRequest(entryID: split.lines[0].id)
  try await root.show(
    RoutedList(
      ledger: ledger, transactions: split.lines + others, purchases: [split.purchase],
      lineIDs: Set(split.lines.map(\.id)), routing: routing))
  try await root.wait { routing.request == nil && routing.selected.isEmpty }
  #expect(routing.selected.isEmpty, "a line without a row is selected")
  #expect(root.spoken().contains { $0.contains("Weekly market") }, "\(root.spoken())")
}

/// Return on a split purchase asks for one of its lines, which opens the purchase's own form.
@MainActor
@Test func returnEditsASplitPurchase() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  let entry = try #require(
    ledger.transactions.first {
      $0.currentRevision.draft.kind == .expense && LedgerJourney.splitProblem(for: $0) == nil
    })
  let split = try DemoSplit(entry, in: ledger)
  let lineIDs = Set(split.lines.map(\.id))
  let routing = Routing()
  try await root.show(
    RoutedList(
      ledger: ledger, transactions: split.lines, purchases: [split.purchase], lineIDs: lineIDs,
      routing: routing))
  try #require(selectFirstEntry(in: root.window))
  try root.pressReturn()
  try await root.wait { !routing.edited.isEmpty }
  #expect(routing.edited.count == 1)
  #expect(routing.edited.allSatisfy(lineIDs.contains))
}

/// A budget can count a week. Its entries are those days', not the month's.
@MainActor
@Test func aBudgetsDaysAreShownAsTheyAreCounted() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  let week = try SourceLocalDate(year: 2026, month: 11, day: 2)...SourceLocalDate(
    year: 2026, month: 11, day: 8)
  let title = "\(formatter.date(week.lowerBound)) – \(formatter.date(week.upperBound))"
  let routing = Routing()
  let list = RoutedList(ledger: ledger, transactions: ledger.transactions, routing: routing)
  root.window.contentViewController = NSHostingController(
    rootView: list.environment(\.ledgerFormatter, formatter))
  root.window.setContentSize(NSSize(width: 1240, height: 740))
  try await root.settle()
  routing.request = LedgerEntriesRequest(dates: week)
  try await root.wait { root.hasFilter(title) }
  #expect(root.hasFilter(title), "\(root.spoken())")

  // A budget that runs with the month needs no filter: the month itself is shown.
  let month = LedgerBrowseMonth(year: 2026, month: 11).dates
  let (first, last) = (try #require(month.first), try #require(month.last))
  routing.request = LedgerEntriesRequest(dates: first...last)
  try await root.wait { routing.request == nil && !root.hasFilter(title) }
  #expect(!root.spoken().contains { $0.contains("Remove filter:") }, "\(root.spoken())")
}

/// A budget and a month's spending count entries dated after today, so their entries are all
/// shown. A balance doesn't, so an account's list still stops at today.
@MainActor
@Test func aPeriodsLaterEntriesAreShownWithIt() async throws {
  let (root, ledger) = try await MountedRoot.withDemoLedger()
  defer { root.close() }
  let november = LedgerBrowser(transactions: ledger.transactions).entries
    .map(\.occurredAt.date)
    .filter { $0.year == 2026 && $0.month == 11 }.sorted()
  let (today, last) = (try #require(november.first), try #require(november.last))
  try #require(today < last)
  let routing = Routing()
  let list = RoutedList(ledger: ledger, transactions: ledger.transactions, routing: routing)
  root.window.contentViewController = NSHostingController(
    rootView: list.environment(\.ledgerToday, today))
  root.window.setContentSize(NSSize(width: 1240, height: 740))
  try await root.settle()
  func says(_ words: String) -> Bool { root.spoken().contains { $0.contains(words) } }

  routing.request = LedgerEntriesRequest(day: today)
  try await root.wait { says("Hide entries dated after today") }
  #expect(says("Hide entries dated after today"), "\(root.spoken())")

  routing.request = LedgerEntriesRequest()
  try await root.wait { says("Show entries dated after today") }
  #expect(says("Show entries dated after today"), "\(root.spoken())")

  routing.request = LedgerEntriesRequest(dates: today...last)
  try await root.wait { says("Hide entries dated after today") }
  #expect(says("Hide entries dated after today"), "\(root.spoken())")
}

/// Return on an entry while the ledger is read-only begins editing and opens the form, once.
@MainActor
@Test func returnEditsAnEntryFromReadOnly() async throws {
  let root = try await MountedRoot(showing: .ledger, appWindow: true, readsInProcess: true)
  defer { root.close() }
  try #require(selectFirstEntry(in: root.window))
  try root.pressReturn()
  try await root.wait { root.window.attachedSheet != nil }
  let form = try #require(root.window.attachedSheet, "no form: \(root.spoken())")
  #expect(root.click(named: "Cancel", in: form))
  try await root.wait { root.window.attachedSheet == nil }
  #expect(root.window.attachedSheet == nil)
  // Longer than the request is remembered.
  try await Task.sleep(for: .seconds(3.5))
  #expect(root.window.attachedSheet == nil, "the form opened again")
}
