import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// The header over Transactions with one currency's figures and a bar for each day.
@MainActor
private func periodHeader(
  spent: String, earned: String, others: [LedgerBrowseTotal] = []
) throws -> TransactionPeriodHeader {
  let totals = [
    LedgerBrowseTotal(
      unitCode: "INR", income: try ExactDecimal(earned), expense: try ExactDecimal(spent))
  ] + others
  return TransactionPeriodHeader(
    period: .month(LedgerBrowseMonth(year: 2026, month: 12)), totals: totals, days: [],
    comparison: "₹150.00 less than by this day in November", months: [], showsBars: true,
    isCompact: false, selectedDay: .constant(nil), showMonth: { _ in }, showAllTime: {})
}

/// The header drawn at one width, on white.
@MainActor
private func draw(_ header: TransactionPeriodHeader, width: CGFloat) throws -> NSBitmapImageRep {
  let size = NSSize(width: width, height: 150)
  let view = NSHostingView(
    rootView: header
      .environment(\.ledgerFormatter, LedgerDisplayFormatter(locale: Locale(identifier: "en_IN")))
      .environment(\.colorScheme, .light)
      .frame(width: size.width, height: size.height, alignment: .topLeading)
      .background(Color.white))
  let window = NSWindow(
    contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
    defer: false)
  window.isReleasedWhenClosed = false
  window.contentView = view
  defer { window.close() }
  view.layoutSubtreeIfNeeded()
  let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
  view.cacheDisplay(in: view.bounds, to: picture)
  return picture
}

/// How many points of the first `width` points of two pictures differ clearly.
private func differences(
  _ a: NSBitmapImageRep, _ b: NSBitmapImageRep, inFirst width: Int
) -> Int {
  let scale = a.pixelsWide / max(1, Int(a.size.width))
  var count = 0
  for x in 0..<width {
    for y in 0..<Int(a.size.height) {
      let first = a.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.deviceRGB)
      let second = b.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.deviceRGB)
      guard let first, let second else {
        count += 1
        continue
      }
      if abs(first.greenComponent - second.greenComponent) > 0.2 { count += 1 }
    }
  }
  return count
}

/// The captions over the figures stay on one line at every width, with the bars and without:
/// the three figures look just as they do with all the room in the world.
@MainActor
@Test(arguments: [("33182.90", "85000.00", 460), ("1234567.89", "9876543.21", 540)])
func theFiguresOverTransactionsNeverWrap(spent: String, earned: String, width: Int) throws {
  let header = try periodHeader(spent: spent, earned: earned)
  let roomy = try draw(header, width: 2_400)
  // From the narrowest with all three figures to a wide window; 829 is the list in a window of
  // the default 1,120 points.
  for listWidth in [640, 700, 766, 829, 870, 900, 960, 1_000, 1_100, 1_300] {
    let picture = try draw(header, width: CGFloat(listWidth))
    let changed = differences(picture, roomy, inFirst: width)
    #expect(changed == 0, "\(changed) points differ with \(spent) in a list \(listWidth) wide")
  }
}

/// In the narrowest window with the inspector open, whatever figures are shown fit whole: the
/// strip beyond the header's own width stays empty.
@MainActor
@Test(arguments: ["33182.90", "1234567.89"])
func theFiguresOverTransactionsFitTheNarrowestWindow(amount: String) throws {
  let header = try periodHeader(spent: amount, earned: amount)
  for width in [CGFloat(290), 330, 400, 480] {
    // Fixed to the narrow width inside a wider picture, so anything that sticks out is drawn.
    let view = NSHostingView(
      rootView: header
        .environment(\.ledgerFormatter, LedgerDisplayFormatter(locale: Locale(identifier: "en_IN")))
        .environment(\.colorScheme, .light)
        .frame(width: width, height: 150, alignment: .topLeading)
        .frame(width: 900, height: 150, alignment: .topLeading)
        .background(Color.white))
    view.frame = NSRect(x: 0, y: 0, width: 900, height: 150)
    view.layoutSubtreeIfNeeded()
    let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: picture)
    let scale = picture.pixelsWide / 900
    var outside = 0
    for x in Int(width) + 2..<900 {
      for y in 0..<150 {
        let colour = picture.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.deviceRGB)
        if let colour, colour.greenComponent < 0.8 { outside += 1 }
      }
    }
    #expect(outside == 0, "\(outside) points of \(amount) are drawn past a header \(width) wide")
  }
}

/// What came in and went out in other currencies wraps under the figures and is never cut, however
/// narrow the header is.
@MainActor
@Test(arguments: [(CGFloat(829), CGFloat(324)), (290, 0)])
func otherCurrenciesAreNeverCut(width: CGFloat, besideTheBars: CGFloat) throws {
  let formatter = LedgerDisplayFormatter(locale: Locale(identifier: "en_IN"))
  let others = try ["USD", "EUR", "GBP"].map {
    LedgerBrowseTotal(
      unitCode: $0, income: try ExactDecimal("123456.78"), expense: try ExactDecimal("234567.89"))
  }
  func height(_ view: some View, width: CGFloat) -> CGFloat {
    NSHostingController(rootView: view.environment(\.ledgerFormatter, formatter))
      .sizeThatFits(in: NSSize(width: width, height: 2_000)).height
  }
  let line = "Also " + LedgerBrowseList.describe(others, formatter: formatter, omittingZero: true)
  let whole = height(
    Text(line).font(LedgerTheme.Typeface.caption).monospacedDigit(), width: width - besideTheBars)
  let one = height(
    Text("Also").font(LedgerTheme.Typeface.caption).monospacedDigit(), width: width)
  #expect(whole > one * 1.5, "the line fits on one line, so this checks nothing")

  let without = height(try periodHeader(spent: "33182.90", earned: "85000.00"), width: width)
  let with = height(
    try periodHeader(spent: "33182.90", earned: "85000.00", others: others), width: width)
  let added = with - without - LedgerTheme.Space.xs
  #expect(abs(added - whole) <= 1.5, "\(added) points for a line that needs \(whole)")
}

// MARK: Day headings

/// A day's heading as it is drawn, with its row and where that row belongs.
struct DrawnHeading: CustomStringConvertible {
  let row: Int
  let text: String
  /// Points below the top of the list's visible part.
  let top: CGFloat
  let height: CGFloat
  let ownTop: CGFloat
  let isFloating: Bool

  var isPinned: Bool { abs(top - ownTop) > 2 }
  var description: String {
    "row \(row) '\(text)' at \(Int(top)) (own place \(Int(ownTop)), floating \(isFloating))"
  }
}

@MainActor
func spokenText(of element: NSObject, depth: Int = 0) -> String {
  guard depth < 12 else { return "" }
  if let label = inProcessProperty(element, "accessibilityLabel") as? String, !label.isEmpty {
    return label
  }
  let children = inProcessProperty(element, "accessibilityChildren") as? [NSObject] ?? []
  return children.map { spokenText(of: $0, depth: depth + 1) }.filter { !$0.isEmpty }
    .joined(separator: " ")
}

/// Every heading drawn in the visible part of the list, top to bottom, also one the list itself
/// no longer counts (row -1).
@MainActor
func drawnHeadings(in list: NSTableView) -> [DrawnHeading] {
  func rowViews(in view: NSView) -> [NSTableRowView] {
    ((view as? NSTableRowView).map { [$0] } ?? []) + view.subviews.flatMap(rowViews)
  }
  guard let scroll = list.enclosingScrollView else { return [] }
  let visible = scroll.contentView.convert(scroll.contentView.bounds, to: list)
  let top = visible.minY + scroll.contentInsets.top
  return rowViews(in: scroll).filter { $0.isGroupRowStyle && !$0.isHiddenOrHasHiddenAncestor }
    .compactMap { view -> DrawnHeading? in
      let place = view.convert(view.bounds, to: list)
      guard place.maxY > top + 1, place.minY < visible.maxY else { return nil }
      let row = list.row(for: view)
      let own = row >= 0 ? list.rect(ofRow: row).minY : -1
      return DrawnHeading(
        row: row, text: spokenText(of: view), top: place.minY - top, height: place.height, ownTop: own - top,
        isFloating: view.isFloating)
    }.sorted { $0.top < $1.top }
}

/// Asks the list's own delegate, so that no row off screen has to be made for the answer.
@MainActor
private func isHeading(_ row: Int, in list: NSTableView) -> Bool {
  if let outline = list as? NSOutlineView, let item = outline.item(atRow: row) {
    return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
  }
  return list.delegate?.tableView?(list, isGroupRow: row) ?? false
}

/// What is wrong with the headings: the day being read has to be at the top, or be pushed out by
/// the next one, and no other may leave its own place.
@MainActor
func misplacedHeadings(in list: NSTableView) -> [String] {
  let drawn = drawnHeadings(in: list)
  guard let scroll = list.enclosingScrollView else { return ["no scroll view"] }
  let visible = scroll.contentView.convert(scroll.contentView.bounds, to: list)
  let top = visible.minY + scroll.contentInsets.top
  let current = (0..<list.numberOfRows).last { row in
    list.rect(ofRow: row).minY <= top + 1 && isHeading(row, in: list)
  }
  let wrong = drawn.filter { $0.row != current && ($0.row < 0 || $0.isPinned) }
  var problems = wrong.map {
    "\($0), while the day being read is row \(current ?? -1), of \(drawn)"
  }
  if let current {
    let next = drawn.first { $0.row > current }
    let isThere: Bool
    if let heading = drawn.first(where: { $0.row == current }) {
      let end = heading.top + heading.height
      let isPushedOut = heading.top < 0 && next.map { abs($0.top - end) <= 4 } == true
      isThere = abs(heading.top) <= 4 || isPushedOut
    } else {
      // Less than a point of it is left once the next heading has reached the top.
      isThere = next.map { $0.top <= 4 } == true
    }
    if !isThere {
      problems.append("the day being read, row \(current), isn't at the top: \(drawn)")
    }
  }
  return problems
}

@MainActor
func turnWheel(_ scroll: NSScrollView, by points: Int32) throws {
  let turn = try #require(
    CGEvent(
      scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -points, wheel2: 0,
      wheel3: 0))
  scroll.scrollWheel(with: try #require(NSEvent(cgEvent: turn)))
}

/// Moves the list in one go, as a click in the scroller's track does.
@MainActor
func jump(_ scroll: NSScrollView, to fraction: CGFloat) {
  let clip = scroll.contentView
  let insets = scroll.contentInsets
  let travel = max(
    0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height + insets.top + insets.bottom)
  clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: -insets.top + travel * fraction))
  scroll.reflectScrolledClipView(clip)
}

/// Transactions with October of the demo ledger, in a window as wide as the list is at 1,024.
@MainActor
func octoberWindow(_ mounted: MountedRoot) async throws -> (window: NSWindow, list: NSTableView) {
  let ledger = try LedgerStore.openReadOnly(
    at: mounted.directory.appendingPathComponent("Demo Household.sqlite")
  ).readSnapshot()
  let october = ledger.transactions.filter {
    $0.currentRevision.draft.occurredAt.localDay.month == 10
  }
  let window = FullSizeTestWindow(
    contentRect: NSRect(x: 0, y: 0, width: 766, height: 600), styleMask: [.titled],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(
    rootView: NavigationStack {
      LedgerBrowseList(
        transactions: october, hiddenIDs: [], accounts: ledger.accounts,
        categories: ledger.categories, splitPurchases: [], selectedIDs: .constant([]), copy: { _ in })
    }.frame(width: 766, height: 600))
  window.makeKeyAndOrderFront(nil)
  func table(in view: NSView?) -> NSTableView? {
    guard let view else { return nil }
    return (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first
  }
  for _ in 0..<40 where (table(in: window.contentView)?.numberOfRows ?? 0) == 0 {
    try await Task.sleep(for: .milliseconds(100))
  }
  try await Task.sleep(for: .milliseconds(800))
  return (window, try #require(table(in: window.contentView)))
}

/// Scrolling keeps the day being read at the top, and only that one: with the wheel, a page at a
/// time, and in one jump.
@MainActor
@Test func onlyTheDayBeingReadStaysAtTheTop() async throws {
  let mounted = try await MountedRoot(showing: .ledger, readsInProcess: true)
  defer { mounted.close() }
  let (window, list) = try await octoberWindow(mounted)
  defer { window.close() }
  let scroll = try #require(list.enclosingScrollView)
  let clip = scroll.contentView

  #expect((0..<list.numberOfRows).contains { isHeading($0, in: list) }, "the list has no headings")
  #expect(!drawnHeadings(in: list).isEmpty, "no heading was found on screen")

  let start = clip.bounds.minY
  for step in 1...40 {
    try turnWheel(scroll, by: 12)
    try await Task.sleep(for: .milliseconds(60))
    let wrong = misplacedHeadings(in: list)
    #expect(wrong.isEmpty, "wheel step \(step): \(wrong)")
  }
  #expect(clip.bounds.minY > start + 200, "the wheel moved the list to \(clip.bounds.minY) only")

  jump(scroll, to: 0)
  try await Task.sleep(for: .milliseconds(500))
  for page in 1...3 {
    scroll.pageDown(nil)
    try await Task.sleep(for: .milliseconds(600))
    let wrong = misplacedHeadings(in: list)
    #expect(wrong.isEmpty, "page \(page): \(wrong)")
  }

  for fraction in [0.15, 0.3, 0.5, 0.75, 1] {
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(500))
    jump(scroll, to: fraction)
    try await Task.sleep(for: .milliseconds(500))
    let wrong = misplacedHeadings(in: list)
    #expect(wrong.isEmpty, "jump to \(fraction): \(wrong)")
  }
}
