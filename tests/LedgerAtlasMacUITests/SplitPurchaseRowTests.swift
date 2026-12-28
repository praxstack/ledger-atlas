import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// `entry` split in two with the name "Weekly market", as Transactions lists it. Nothing is written.
struct DemoSplit {
  let purchase: LedgerSplitPurchase
  let lines: [LedgerTransactionSnapshot]

  init(_ entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot) throws {
    let draft = entry.currentRevision.draft
    let paid = draft.effects[0]
    let first = try CurrencyAmount(unitCode: paid.amount.unitCode, amount: ExactDecimal("1.00"))
    let rest = try CurrencyAmount(
      unitCode: paid.amount.unitCode, amount: paid.amount.amount.subtracting(first.amount))
    let categories = ledger.categories.filter { $0.kind == .expense && $0.lifecycle == .active }
    let parts = [(rest, categories[0].id), (first, categories[1].id)]
    let purchaseID = String(repeating: "a", count: 64)
    let note = "Weekly market\nReceipt in the kitchen drawer"
    purchase = try LedgerSplitPurchase(
      id: purchaseID, accountID: paid.accountID, parentAmount: paid.amount,
      lines: parts.enumerated().map { index, part in
        try LedgerSplitLine(
          id: String(repeating: String(index + 1), count: 64), amount: part.0, categoryID: part.1,
          displayOrder: index)
      }, occurredAt: draft.occurredAt, note: note, origin: draft.origin)
    lines = try parts.enumerated().map { index, part in
      let id = try StableLedgerID.transaction(
        origin: draft.origin, localKey: String(repeating: String(index + 1), count: 64))
      return try LedgerTransactionSnapshot(
        id: id,
        currentRevision: LedgerTransactionRevision(
          id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
          revision: 1, predecessorID: nil,
          draft: LedgerTransactionDraft(
            effects: [
              LedgerTransactionEffect(
                accountID: paid.accountID, direction: .decrease, amount: part.0)
            ], categoryID: part.1, kind: .expense, occurredAt: draft.occurredAt, note: note,
            sourceLiterals: [
              LedgerSourceLiteral(field: "split.purchaseID", literal: purchaseID),
              LedgerSourceLiteral(field: "split.note", literal: note),
            ], origin: draft.origin), lifecycle: .active,
          createdAt: UTCInstant(epochMilliseconds: 0)))
    }
  }
}

/// Transactions with one split purchase, alone on its day, and five entries of other days.
@MainActor
func demoSplitList(
  splitting entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot,
  selected: Set<String>
) throws -> some View {
  let split = try DemoSplit(entry, in: ledger)
  let day = entry.currentRevision.draft.occurredAt.localDay
  let others = ledger.transactions.filter { $0.currentRevision.draft.occurredAt.localDay != day }
    .prefix(5)
  return NavigationStack {
    LedgerBrowseList(
      transactions: split.lines + others, hiddenIDs: [], splitLineIDs: Set(split.lines.map(\.id)),
      accounts: ledger.accounts, categories: ledger.categories,
      splitPurchases: [split.purchase], selectedIDs: .constant(selected), copy: { _ in })
  }
}

@MainActor
@Test func aSplitPurchaseSaysItsNameCategoriesAndTotalOnItsDay() async throws {
  // Mounting the app first also switches on SwiftUI's in-process Accessibility tree.
  let mounted = try await MountedRoot(showing: .ledger, readsInProcess: true)
  defer { mounted.close() }
  let ledger = try LedgerStore.openReadOnly(
    at: mounted.directory.appendingPathComponent("Demo Household.sqlite")
  ).readSnapshot()
  let entry = try #require(
    ledger.transactions.first {
      $0.currentRevision.draft.kind == .expense && LedgerJourney.splitProblem(for: $0) == nil
    })
  let split = try DemoSplit(entry, in: ledger)
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))

  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1240, height: 600), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(
    rootView: try demoSplitList(splitting: entry, in: ledger, selected: [])
      .environment(\.ledgerFormatter, formatter))
  window.setContentSize(NSSize(width: 1240, height: 600))
  window.makeKeyAndOrderFront(nil)
  defer { window.close() }

  var row: String?
  var spoken: [String] = []
  for _ in 0..<40 {
    try await Task.sleep(for: .milliseconds(200))
    spoken = inProcessAccessibilityTree(of: window).map { "\($0.spokenName) \($0.value)" }
    row = spoken.first { $0.contains("Weekly market") }
    if row != nil { break }
  }
  let said = try #require(row, "the split purchase isn't listed: \(spoken)")
  #expect(said.contains("Split purchase, 2 parts"))
  for id in split.purchase.lines.map(\.categoryID) {
    let name = try #require(ledger.categories.first { $0.id == id }?.name)
    #expect(said.contains(name), "\(name) is missing from: \(said)")
  }
  let total = formatter.parts(SplitPurchaseRow.spent(split.purchase), sign: .always).text
  #expect(said.contains(total), "\(total) is missing from: \(said)")
  // Nothing else in this list has its day, so the day's heading is there for the purchase.
  let day = formatter.date(split.purchase.occurredAt.localDateTime.date, style: .full)
  #expect(spoken.contains { $0.contains(day) }, "\(day) is missing from: \(spoken)")
  // It has no heading of its own at the end of the list any more.
  #expect(!spoken.contains { $0.contains("Split purchases") })
}

@Test func theNameOfASplitPurchaseIsTheFirstLineOfItsNote() throws {
  #expect(try purchase(note: "\n  Weekly market \nMore").headline == "Weekly market")
  #expect(try purchase(note: " \n ").headline == nil)
  #expect(try purchase(note: nil).headline == nil)
}

@MainActor
@Test func aSplitPurchaseIsOnlySelectedOnItsOwn() {
  let a = LedgerBrowseList.splitTag("a")
  let b = LedgerBrowseList.splitTag("b")
  func pick(_ rows: Set<String>) -> (entries: Set<String>, split: String?) {
    LedgerBrowseList.selection(rows, splitIDs: ["a", "b"])
  }
  #expect(pick([a]).entries.isEmpty && pick([a]).split == "a")
  // An older split has its first line's ID, which is still a different row.
  #expect(pick(["a"]).entries == ["a"] && pick(["a"]).split == nil)
  // ⌘A or a range: only the entries stay, so a bulk change never meets a split's lines.
  #expect(pick([a, b, "1", "2"]).entries == ["1", "2"] && pick([a, b, "1", "2"]).split == nil)
  #expect(pick([a, b]).entries.isEmpty && pick([a, b]).split == nil)
  #expect(pick([]).entries.isEmpty && pick([]).split == nil)
}

/// Splitting the selected entry selects the purchase, so the inspector never shows its first line
/// as if it were the whole expense, and Delete never means that line.
@MainActor
@Test func splittingTheSelectedEntrySelectsThePurchase() throws {
  let whole = try expense("1", day: 2, amount: "100")
  let line = try expense("1", day: 2, amount: "60", purchase: purchaseID)
  let second = try expense("2", day: 2, amount: "40", purchase: purchaseID)
  let other = try expense("3", day: 1, amount: "5")

  let before = LedgerBrowser(transactions: [whole, other])
  #expect(LedgerBrowseList.splitReplacing([whole.id], in: before) == nil)

  let after = LedgerBrowser(
    transactions: [line, second, other], countingWithoutRows: [line.id, second.id])
  #expect(line.id == whole.id)
  #expect(LedgerBrowseList.splitReplacing([whole.id], in: after) == purchaseID)
  #expect(LedgerBrowseList.splitReplacing([other.id], in: after) == nil)
  #expect(LedgerBrowseList.splitReplacing([], in: after) == nil)
}

/// Turning the page leaves the selected purchase behind: Delete must not remove what isn't shown.
@MainActor
@Test func aSplitPurchaseOnAnotherPageIsNotTheOneToDelete() throws {
  let lines = [
    try expense("1", day: 2, amount: "60", purchase: purchaseID),
    try expense("2", day: 2, amount: "40", purchase: purchaseID),
  ]
  let browser = LedgerBrowser(
    transactions: lines + [try expense("3", day: 1, amount: "5")],
    countingWithoutRows: Set(lines.map(\.id)))
  func shown(_ index: Int) -> Bool {
    LedgerBrowseList.isShown(
      splitPurchase: purchaseID,
      on: browser.page(mode: .daily, pageIndex: index, pageSize: 1))
  }
  #expect(shown(0))
  #expect(!shown(1))
  #expect(!LedgerBrowseList.isShown(splitPurchase: purchaseID, on: nil))
}

private let purchaseID = String(repeating: "a", count: 64)

private func expense(
  _ digit: String, day: Int, amount: String, purchase: String? = nil
) throws -> LedgerTransactionSnapshot {
  let origin = try LedgerOrigin(id: String(repeating: "c", count: 64), label: "local")
  let id = try StableLedgerID.transaction(
    origin: origin, localKey: String(repeating: digit, count: 64))
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(
      date: SourceLocalDate(year: 2026, month: 1, day: day), hour: 9),
    in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute)
  let money = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount))
  let literals = try purchase.map {
    [try LedgerSourceLiteral(field: "split.purchaseID", literal: $0)]
  }
  return try LedgerTransactionSnapshot(
    id: id,
    currentRevision: LedgerTransactionRevision(
      id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id, revision: 1,
      predecessorID: nil,
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: String(repeating: "b", count: 64), direction: .decrease, amount: money)
        ], categoryID: String(repeating: "d", count: 64), kind: .expense, occurredAt: when,
        note: nil, sourceLiterals: literals ?? [], origin: origin), lifecycle: .active,
      createdAt: UTCInstant(epochMilliseconds: 0)))
}

/// Opens the first row of a list that has lines and selects it, for a photograph. Says what it did.
@MainActor
func openAndSelectFirstGroup(in window: NSWindow) -> String {
  func table(in view: NSView?) -> NSTableView? {
    guard let view else { return nil }
    if let found = view as? NSTableView { return found }
    return view.subviews.lazy.compactMap { table(in: $0) }.first
  }
  guard let list = table(in: window.contentView) else { return "no list" }
  guard let outline = list as? NSOutlineView else { return "\(type(of: list)) can't open rows" }
  let before = outline.numberOfRows
  for row in 0..<before {
    outline.expandItem(outline.item(atRow: row))
    guard outline.numberOfRows > before else { continue }
    window.makeFirstResponder(outline)
    outline.selectRowIndexes([row], byExtendingSelection: false)
    return "opened row \(row), \(before) rows became \(outline.numberOfRows)"
  }
  return "none of \(before) rows opened"
}

private func purchase(note: String?) throws -> LedgerSplitPurchase {
  let origin = try LedgerOrigin(id: String(repeating: "c", count: 64), label: "local")
  let unit = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1.00"))
  let total = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("2.00"))
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(date: SourceLocalDate(year: 2026, month: 1, day: 2), hour: 9),
    in: SourceTimeZone(fixedOffsetSeconds: 0), precision: .minute)
  return try LedgerSplitPurchase(
    id: String(repeating: "a", count: 64), accountID: String(repeating: "b", count: 64),
    parentAmount: total,
    lines: ["1", "2"].enumerated().map { index, digit in
      try LedgerSplitLine(
        id: String(repeating: digit, count: 64), amount: unit,
        categoryID: String(repeating: "d", count: 64), displayOrder: index)
    }, occurredAt: when, note: note, origin: origin)
}
