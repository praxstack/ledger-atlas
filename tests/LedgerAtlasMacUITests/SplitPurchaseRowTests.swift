import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// `entry` split in two with the name "Weekly market", as Transactions lists it. Nothing is written.
struct DemoSplit {
  /// One part of a made-up split: what it was, its category in the demo ledger and its amount.
  typealias Part = (what: String, category: String, amount: String)

  let purchase: LedgerSplitPurchase
  let lines: [LedgerTransactionSnapshot]

  init(_ entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot) throws {
    let paid = entry.currentRevision.draft.effects[0].amount
    let first = try CurrencyAmount(unitCode: paid.unitCode, amount: ExactDecimal("1.00"))
    let rest = try CurrencyAmount(
      unitCode: paid.unitCode, amount: paid.amount.subtracting(first.amount))
    let categories = ledger.categories.filter { $0.kind == .expense && $0.lifecycle == .active }
    try self.init(
      entry, note: "Weekly market\nReceipt in the kitchen drawer", purchaseKey: "a",
      lineKeys: ["1", "2"],
      parts: [(nil, categories[0].id, rest), (nil, categories[1].id, first)])
  }

  /// `entry` split over `parts`, which have to add up to what was paid.
  init(
    _ entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot, note: String,
    purchaseKey: String, lineKeys: [String], parts: [Part]
  ) throws {
    let unit = entry.currentRevision.draft.effects[0].amount.unitCode
    try self.init(
      entry, note: note, purchaseKey: purchaseKey, lineKeys: lineKeys,
      parts: parts.map { part in
        let category = try #require(ledger.categories.first { $0.name == part.category })
        let amount = try CurrencyAmount(unitCode: unit, amount: ExactDecimal(part.amount))
        return (part.what, category.id, amount)
      })
  }

  private init(
    _ entry: LedgerTransactionSnapshot, note: String, purchaseKey: String, lineKeys: [String],
    parts: [(what: String?, categoryID: String, amount: CurrencyAmount)]
  ) throws {
    let draft = entry.currentRevision.draft
    let paid = draft.effects[0]
    let purchaseID = String(repeating: purchaseKey, count: 64)
    purchase = try LedgerSplitPurchase(
      id: purchaseID, accountID: paid.accountID, parentAmount: paid.amount,
      lines: parts.enumerated().map { index, part in
        try LedgerSplitLine(
          id: String(repeating: lineKeys[index], count: 64), amount: part.amount,
          categoryID: part.categoryID, description: part.what, displayOrder: index)
      }, occurredAt: draft.occurredAt, note: note, origin: draft.origin)
    lines = try parts.enumerated().map { index, part in
      let id = try StableLedgerID.transaction(
        origin: draft.origin, localKey: String(repeating: lineKeys[index], count: 64))
      return try LedgerTransactionSnapshot(
        id: id,
        currentRevision: LedgerTransactionRevision(
          id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
          revision: 1, predecessorID: nil,
          draft: LedgerTransactionDraft(
            effects: [
              LedgerTransactionEffect(
                accountID: paid.accountID, direction: .decrease, amount: part.amount)
            ], categoryID: part.categoryID, kind: .expense, occurredAt: draft.occurredAt, note: note,
            sourceLiterals: [
              LedgerSourceLiteral(field: "split.purchaseID", literal: purchaseID),
              LedgerSourceLiteral(field: "split.note", literal: note),
            ], origin: draft.origin), lifecycle: .active,
          createdAt: UTCInstant(epochMilliseconds: 0)))
    }
  }
}

/// Transactions with one split purchase, alone on its day, and five earlier entries, so its month
/// is the one on show.
@MainActor
func demoSplitList(
  splitting entry: LedgerTransactionSnapshot, in ledger: LedgerStore.LedgerReadSnapshot,
  selected: Set<String>
) throws -> some View {
  let split = try DemoSplit(entry, in: ledger)
  let day = entry.currentRevision.draft.occurredAt.localDay
  let others = ledger.transactions.filter { $0.currentRevision.draft.occurredAt.localDay < day }
    .prefix(5)
  return splitList([split], and: Array(others), in: ledger, selected: selected)
}

/// The demo ledger's October payments of 899, 450 and 260 split over 5, 3 and 2 categories, for a
/// photograph.
@MainActor
func demoSplitsOfManySizes(in ledger: LedgerStore.LedgerReadSnapshot) throws -> some View {
  func paid(_ amount: String) throws -> LedgerTransactionSnapshot {
    let value = try ExactDecimal(amount)
    let entries = ledger.transactions.filter {
      let draft = $0.currentRevision.draft
      return draft.kind == .expense && draft.effects.first?.amount.amount == value
        && draft.occurredAt.localDay.month == 10
    }
    return try #require(entries.first, "the demo ledger has no October payment of \(amount)")
  }
  let splits = [
    try DemoSplit(
      paid("899.00"), in: ledger, note: "HyperMart", purchaseKey: "a",
      lineKeys: ["1", "2", "3", "4", "5"],
      parts: [
        ("Vegetables and milk", "Groceries", "380.00"), ("Lunch at the counter", "Food", "210.00"),
        ("Puzzle", "Entertainment", "159.00"), ("Parking", "Transport", "100.00"),
        ("Card fee", "Bank charges", "50.00"),
      ]),
    try DemoSplit(
      paid("450.00"), in: ledger, note: "FreshCart", purchaseKey: "b", lineKeys: ["6", "7", "8"],
      parts: [
        ("Fruit", "Groceries", "230.00"), ("Sandwiches", "Food", "140.00"),
        ("Delivery", "Transport", "80.00"),
      ]),
    try DemoSplit(
      paid("260.00"), in: ledger, note: "Airport", purchaseKey: "c", lineKeys: ["9", "d"],
      parts: [("Bus", "Transport", "200.00"), ("Tea", "Food", "60.00")]),
  ]
  return splitList(splits, and: [], in: ledger, selected: [])
}

@MainActor
private func splitList(
  _ splits: [DemoSplit], and others: [LedgerTransactionSnapshot],
  in ledger: LedgerStore.LedgerReadSnapshot, selected: Set<String>
) -> some View {
  let lines = splits.flatMap(\.lines)
  return NavigationStack {
    LedgerBrowseList(
      transactions: lines + others, hiddenIDs: [], splitLineIDs: Set(lines.map(\.id)),
      accounts: ledger.accounts, categories: ledger.categories,
      splitPurchases: splits.map(\.purchase), selectedIDs: .constant(selected), copy: { _ in })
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
  let day = formatter.dayTitle(split.purchase.occurredAt.localDateTime.date, today: nil)
  #expect(spoken.contains { $0.contains(day) }, "\(day) is missing from: \(spoken)")
  // It has no heading of its own at the end of the list any more.
  #expect(!spoken.contains { $0.contains("Split purchases") })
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

/// A refund names one part of a split purchase; the purchase finds it, and the refund the part.
@MainActor
@Test func aSplitPurchaseFindsTheRefundsOfItsParts() async throws {
  let mounted = try await MountedRoot(showing: .ledger, readsInProcess: true)
  defer { mounted.close() }
  let ledger = try LedgerStore.openReadOnly(
    at: mounted.directory.appendingPathComponent("Demo Household.sqlite")
  ).readSnapshot()
  let expenses = ledger.transactions.filter {
    $0.currentRevision.draft.kind == .expense && LedgerJourney.splitProblem(for: $0) == nil
  }
  let entry = try #require(expenses.first)
  let other = try #require(expenses.last { $0.id != entry.id })
  let split = try DemoSplit(entry, in: ledger)

  func refund(of paid: LedgerTransactionSnapshot, _ key: String) throws
    -> LedgerTransactionSnapshot
  {
    let draft = paid.currentRevision.draft
    let id = try StableLedgerID.transaction(
      origin: draft.origin, localKey: String(repeating: key, count: 64))
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil,
        draft: .refund(
          draft.effects[0].amount, into: draft.effects[0].accountID, categoryID: draft.categoryID,
          of: paid.id, occurredAt: draft.occurredAt, origin: draft.origin),
        lifecycle: .active, createdAt: UTCInstant(epochMilliseconds: 0)))
  }
  let ofPart = try refund(of: split.lines[1], "e")
  let ofOther = try refund(of: other, "f")
  let transactions = split.lines + [other, ofPart, ofOther]
  let browser = LedgerBrowser(
    transactions: transactions, countingWithoutRows: Set(split.lines.map(\.id)))

  let found = LedgerBrowseList.refunds(
    ofSplit: split.purchase.id, in: browser, transactions: transactions)
  #expect(found.map(\.id) == [ofPart.id])
  let paidFor = LedgerBrowseList.related(
    to: ofPart.id, in: browser, transactions: transactions)
  #expect(paidFor.map(\.id) == [split.lines[1].id])
  let ofPlain = LedgerBrowseList.related(to: other.id, in: browser, transactions: transactions)
  #expect(ofPlain.map(\.id) == [ofOther.id])
}

/// What a list on screen is given, and what it asked to have deleted.
@MainActor @Observable
private final class ListedLedger {
  var transactions: [LedgerTransactionSnapshot]
  var splits: [LedgerSplitPurchase] = []
  var splitLineIDs: Set<String> = []
  var purchaseLineIDs: Set<String> = []
  var selectedIDs: Set<String> = []
  var deletedEntries: [String] = []
  var deletedSplits: [String] = []

  init(_ transactions: [LedgerTransactionSnapshot]) { self.transactions = transactions }
}

private struct ListedLedgerView: View {
  @Bindable var ledger: ListedLedger

  var body: some View {
    NavigationStack {
      LedgerBrowseList(
        transactions: ledger.transactions, hiddenIDs: [], splitLineIDs: ledger.splitLineIDs,
        purchaseLineIDs: ledger.purchaseLineIDs, accounts: [], categories: [], splitPurchases: ledger.splits,
        selectedIDs: $ledger.selectedIDs, copy: { _ in },
        tombstone: { ledger.deletedEntries.append($0) },
        closeSplit: { ledger.deletedSplits.append($0.id) })
    }
  }
}

/// The list in a window of its own, used through its table and the keyboard.
@MainActor
private struct ListWindow {
  let ledger: ListedLedger
  let window: NSWindow

  init(_ transactions: [LedgerTransactionSnapshot]) throws {
    ledger = ListedLedger(transactions)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // The frame, because the window shrinks to fit what it holds.
    window.contentViewController = NSHostingController(
      rootView: ListedLedgerView(ledger: ledger).frame(width: 1000, height: 600))
    window.setContentSize(NSSize(width: 1000, height: 600))
    window.makeKeyAndOrderFront(nil)
  }

  /// What the list shows and has selected, for a failed check.
  var state: String {
    let rows = ledgerTable(in: window.contentView).map {
      "\($0.numberOfRows) rows, selected \(Array($0.selectedRowIndexes))"
    }
    return """
      \(rows ?? "no list"), entries picked \(ledger.selectedIDs.count), \
      first responder \(window.firstResponder.map { "\(type(of: $0))" } ?? "none"), \
      key window \(window.isKeyWindow)
      """
  }

  /// Presses ⌫ in the list.
  func pressDelete() throws {
    let list = try #require(ledgerTable(in: window.contentView), "the list isn't there")
    #expect(window.makeFirstResponder(list))
    // SwiftUI learns of the new focus on the next turn, and a key before that reaches nobody.
    pump(0.3)
    try press("\u{7f}", keyCode: 51)
  }

  func press(_ characters: String, keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: keyCode))
    if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    pump(0.3)
  }
}

/// The table of a list, at any depth.
@MainActor
private func ledgerTable(in view: NSView?) -> NSTableView? {
  guard let view else { return nil }
  if let table = view as? NSTableView { return table }
  return view.subviews.lazy.compactMap { ledgerTable(in: $0) }.first
}

/// Splitting the selected entry selects the purchase, so Delete asks about the whole of it and
/// never means its first line.
@MainActor
@Test func deleteAfterSplittingTheSelectedEntryMeansThePurchase() throws {
  let whole = try expense("1", day: 2, amount: "100")
  let other = try expense("3", day: 1, amount: "5")
  let list = try ListWindow([whole, other])
  defer { list.window.close() }
  pump(0.6)
  list.ledger.selectedIDs = [whole.id]
  pump(0.6)

  // The first line of a split keeps the entry's ID.
  let first = try expense("1", day: 2, amount: "60", purchase: purchaseID)
  let second = try expense("2", day: 2, amount: "40", purchase: purchaseID)
  #expect(first.id == whole.id)
  list.ledger.splits = [try purchase(of: [first, second], paid: "100")]
  list.ledger.splitLineIDs = [first.id, second.id]
  list.ledger.transactions = [first, second, other]
  pump(0.6)
  #expect(list.ledger.selectedIDs.isEmpty, "the first line stayed selected as if it were the whole")

  try list.pressDelete()
  #expect(list.ledger.deletedEntries.isEmpty)
  #expect(list.ledger.deletedSplits == [purchaseID], "\(list.state)")
}

/// A heading that is half pushed out comes back, or goes, when the entries change under it and
/// nobody scrolls.
@MainActor
@Test func headingsAreRightAfterTheEntriesChangeWithoutAScroll() async throws {
  let entries = try (1...14).map {
    try expense(String($0, radix: 16), day: $0, amount: "\($0 * 10)")
  }
  let list = try ListWindow(entries)
  defer { list.window.close() }
  try await Task.sleep(for: .milliseconds(1_000))
  let table = try #require(ledgerTable(in: list.window.contentView), "the list isn't there")
  let scroll = try #require(table.enclosingScrollView)
  let heading = try #require(
    (0..<table.numberOfRows).filter { isHeading($0, in: table) }.dropFirst(3).first)
  let target = table.rect(ofRow: heading).minY - 20 - scroll.contentInsets.top
  scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: target))
  scroll.reflectScrolledClipView(scroll.contentView)
  try await Task.sleep(for: .milliseconds(600))
  #expect(misplacedHeadings(in: table).isEmpty, "\(misplacedHeadings(in: table))")
  #expect(
    drawnHeadings(in: table).contains { $0.isFloating && $0.drawnTop < -2 },
    "no heading is being pushed out, so this checks nothing: \(drawnHeadings(in: table))")

  // A second entry on the day being read, then without the day under it, then without most.
  let second = try expense("f", day: 11, amount: "5")
  let changes: [(String, [LedgerTransactionSnapshot])] = [
    ("one more", entries + [second]), ("a day less", entries.filter { $0.id != entries[9].id }),
    ("three days", Array(entries.suffix(3))), ("all again", entries),
  ]
  for (name, changed) in changes {
    list.ledger.transactions = changed
    try await Task.sleep(for: .milliseconds(1_000))
    let wrong = misplacedHeadings(in: table)
    #expect(wrong.isEmpty, "\(name): \(wrong)")
  }
}

/// In To Review the lines of a split are rows, and deleting one would delete the whole purchase.
@MainActor
@Test func deleteLeavesALineOfASplitInToReviewAlone() throws {
  let line = try expense("1", day: 2, amount: "60", purchase: purchaseID)
  let other = try expense("3", day: 1, amount: "5")
  let list = try ListWindow([line, other])
  defer { list.window.close() }
  list.ledger.purchaseLineIDs = [line.id]
  pump(0.6)
  list.ledger.selectedIDs = [line.id]
  pump(0.6)
  try list.pressDelete()
  #expect(list.ledger.deletedEntries.isEmpty && list.ledger.deletedSplits.isEmpty)
  #expect(list.ledger.selectedIDs == [line.id])
}

@MainActor
@Test func hidingLaterEntriesDropsAPickedLaterDay() throws {
  let today = try SourceLocalDate(year: 2026, month: 2, day: 3)
  let later = try SourceLocalDate(year: 2026, month: 2, day: 4)
  #expect(LedgerBrowseList.day(later, hidingAfter: today) == nil)
  #expect(LedgerBrowseList.day(today, hidingAfter: today) == today)
  #expect(LedgerBrowseList.day(nil, hidingAfter: today) == nil)
}

/// Going to another month leaves the selection behind: Delete must not remove what isn't shown.
@MainActor
@Test func deleteLeavesAnEntryOfAnotherMonthAlone() throws {
  let shown = try expense("1", month: 2, day: 2, amount: "100")
  let earlier = try expense("3", day: 1, amount: "5")
  let list = try ListWindow([shown, earlier])
  defer { list.window.close() }
  pump(0.6)
  list.ledger.selectedIDs = [shown.id]
  pump(0.6)
  try list.press("[", keyCode: 33, .command)
  #expect(list.ledger.selectedIDs.isEmpty)
  try list.pressDelete()
  #expect(list.ledger.deletedEntries.isEmpty)

  // The key does reach the list: an entry that is on screen goes.
  list.ledger.selectedIDs = [earlier.id]
  pump(0.6)
  try list.pressDelete()
  #expect(list.ledger.deletedEntries == [earlier.id])
}

/// A saved entry shows: on the first of a month the list goes to the new month with it.
@MainActor
@Test func theListGoesToTheMonthOfANewEntry() throws {
  let first = try expense("1", month: 1, day: 31, amount: "5")
  let new = try expense("2", month: 2, day: 1, amount: "7")
  let other = try expense("3", month: 3, day: 1, amount: "9")
  let before = LedgerBrowser(transactions: [first])
  #expect(LedgerBrowseList.dayAdded(to: before, since: before) == nil)
  #expect(
    LedgerBrowseList.dayAdded(to: LedgerBrowser(transactions: [first, new]), since: before)
      == new.currentRevision.draft.occurredAt.localDay)
  // An entry the app added by itself waits in To Review and moves nothing.
  #expect(
    LedgerBrowseList.dayAdded(
      to: LedgerBrowser(transactions: [first, new]), since: before, exceptFor: [new.id]) == nil)
  // An import adds many days at once and moves nothing.
  #expect(
    LedgerBrowseList.dayAdded(to: LedgerBrowser(transactions: [first, new, other]), since: before)
      == nil)

  // On screen: only an entry the list shows can be deleted, so ⌫ proves which month is there.
  let list = try ListWindow([first])
  defer { list.window.close() }
  pump(0.6)
  list.ledger.transactions = [first, new]
  pump(0.6)
  list.ledger.selectedIDs = [new.id]
  pump(0.6)
  try list.pressDelete()
  #expect(list.ledger.deletedEntries == [new.id], "\(list.state)")
}

@MainActor
@Test func aPickedDayGoesWhenEveryMonthIsSearched() throws {
  let day = try SourceLocalDate(year: 2026, month: 2, day: 3)
  let picked = LedgerBrowseFilter(day: day)
  var words = picked
  words.text = "coffee"
  var review = picked
  review.onlyIDs = ["1"]
  func kept(_ new: LedgerBrowseFilter, _ coversAllTime: Bool) -> SourceLocalDate? {
    LedgerBrowseList.day(in: new, after: picked, coversAllTime: coversAllTime)
  }
  #expect(kept(picked, false) == day)
  #expect(kept(words, true) == nil)
  // The calendar searches its own month, so there the day stays.
  #expect(kept(words, false) == day)
  // What waits for a look can be on any day.
  #expect(kept(review, true) == nil && kept(review, false) == nil)
}

private let purchaseID = String(repeating: "a", count: 64)

private func expense(
  _ digit: String, month: Int = 1, day: Int, amount: String, purchase: String? = nil
) throws -> LedgerTransactionSnapshot {
  let origin = try LedgerOrigin(id: String(repeating: "c", count: 64), label: "local")
  let id = try StableLedgerID.transaction(
    origin: origin, localKey: String(repeating: digit, count: 64))
  let when = try SourceTemporal(
    resolving: SourceLocalDateTime(
      date: SourceLocalDate(year: 2026, month: month, day: day), hour: 9),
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

/// Opens every row of a list that has lines, one right after the other, selects the one with the
/// most, and waits until each row is in its place.
///
/// It waits with `Task.sleep`, not `pump`: called from a test, `pump` turns the run loop but holds
/// back the main queue, and SwiftUI and AppKit finish a list's changes there.
@MainActor
func openGroupsAndSelectTheLargest(in window: NSWindow) async throws {
  let list = try #require(
    ledgerTable(in: window.contentView) as? NSOutlineView, "the list can't open its rows")
  var largest = (row: 0, lines: 0)
  // From the last row up, so that opening one doesn't move the rows still to come.
  for row in (0..<list.numberOfRows).reversed() {
    let item = list.item(atRow: row)
    guard list.isExpandable(item), !list.isItemExpanded(item) else { continue }
    let rows = list.numberOfRows
    list.expandItem(item)
    for _ in 0..<40 where list.numberOfRows == rows {
      try await Task.sleep(for: .milliseconds(50))
    }
    let added = list.numberOfRows - rows
    largest.row += added
    if added > largest.lines { largest = (row, added) }
  }
  guard largest.lines > 0 else {
    Issue.record("none of \(list.numberOfRows) rows opened")
    return
  }
  list.selectRowIndexes([largest.row], byExtendingSelection: false)
  #expect(window.makeFirstResponder(list) && list.selectedRow == largest.row)

  try await Task.sleep(for: .milliseconds(600))
  for _ in 0..<30 where !misplacedRows(in: list).isEmpty {
    try await Task.sleep(for: .milliseconds(100))
  }
  let misplaced = misplacedRows(in: list)
  #expect(misplaced.isEmpty, "rows drawn in the wrong place: \(misplaced)")
}

/// The rows on screen whose view isn't where the list has the row.
@MainActor
private func misplacedRows(in list: NSTableView) -> [String] {
  let visible = list.rows(in: list.visibleRect)
  return (visible.location..<(visible.location + visible.length)).compactMap { row in
    // A pinned day header leaves its place while its day scrolls.
    guard let view = list.rowView(atRow: row, makeIfNecessary: false), !view.isFloating else {
      return nil
    }
    let place = list.rect(ofRow: row)
    return abs(view.frame.minY - place.minY) <= 2
      ? nil : "row \(row) at \(view.frame), not \(place)"
  }
}

/// Every purchase opened one right after the other, as a quick hand does it: the lines stay apart.
/// Its picture goes to the test artifacts.
@MainActor
@Test func splitsOpenedQuicklyKeepTheirLinesApart() async throws {
  let mounted = try await MountedRoot(showing: .ledger, readsInProcess: true)
  defer { mounted.close() }
  let ledger = try LedgerStore.openReadOnly(
    at: mounted.directory.appendingPathComponent("Demo Household.sqlite")
  ).readSnapshot()
  let window = FullSizeTestWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(
    rootView: try demoSplitsOfManySizes(in: ledger).frame(width: 1000, height: 640))
  window.makeKeyAndOrderFront(nil)
  defer { window.close() }
  for _ in 0..<40 where (ledgerTable(in: window.contentView)?.numberOfRows ?? 0) == 0 {
    try await Task.sleep(for: .milliseconds(100))
  }
  try await Task.sleep(for: .milliseconds(800))

  try await openGroupsAndSelectTheLargest(in: window)
  if let folder = ProcessInfo.processInfo.environment["LEDGER_ATLAS_TEST_ARTIFACTS"] {
    let url = URL(fileURLWithPath: folder).appendingPathComponent("splits-opened-quickly.png")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #require(windowPNG(window)).png.write(to: url)
  }

  // With nothing selected the inspector no longer names the parts, so only the list can.
  let list = try #require(ledgerTable(in: window.contentView))
  list.deselectAll(nil)
  try await Task.sleep(for: .milliseconds(500))
  let spoken = inProcessAccessibilityTree(of: window).map { "\($0.spokenName) \($0.value)" }
  for line in ["Vegetables and milk", "Lunch at the counter", "Puzzle", "Parking", "Card fee"] {
    #expect(spoken.contains { $0.contains(line) }, "\(line) is missing from: \(spoken)")
  }
}

private func purchase(
  of lines: [LedgerTransactionSnapshot], paid: String
) throws -> LedgerSplitPurchase {
  let draft = lines[0].currentRevision.draft
  return try LedgerSplitPurchase(
    id: purchaseID, accountID: draft.effects[0].accountID,
    parentAmount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(paid)),
    lines: lines.enumerated().map { index, line in
      try LedgerSplitLine(
        id: line.id, amount: line.currentRevision.draft.effects[0].amount,
        categoryID: String(repeating: "d", count: 64), displayOrder: index)
    }, occurredAt: draft.occurredAt, note: nil, origin: draft.origin)
}
