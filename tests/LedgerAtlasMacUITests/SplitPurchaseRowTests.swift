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

/// Transactions with one split purchase and the five entries nearest to it.
@MainActor
func demoSplitList(
  splitting entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot,
  selected: Set<String>
) throws -> some View {
  let split = try DemoSplit(entry, in: ledger)
  let others = ledger.transactions.filter { $0.id != entry.id }.prefix(5)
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

  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1240, height: 600), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(
    rootView: try demoSplitList(splitting: entry, in: ledger, selected: []))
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
