import AppKit
import LedgerCore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// The header over Transactions with one currency's figures and a bar for each day.
@MainActor
private func periodHeader(
  spent: String, earned: String, others: [LedgerBrowseTotal] = []
) throws -> TransactionPeriodHeader {
  let totals =
    [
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
    rootView:
      header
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
      rootView:
        header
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
  /// Where its text and band are drawn, which `PinnedHeadingKeeper` moves within the row.
  let drawnTop: CGFloat
  let isFloating: Bool

  var isPinned: Bool { abs(top - ownTop) > 2 }
  var description: String {
    "row \(row) '\(text)' at \(Int(top)), drawn at \(Int(drawnTop)) (own place \(Int(ownTop)), floating \(isFloating))"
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
        row: row, text: spokenText(of: view), top: place.minY - top, height: place.height,
        ownTop: own - top, drawnTop: place.minY - top - view.bounds.minY,
        isFloating: view.isFloating)
    }.sorted { $0.top < $1.top }
}

/// Asks the list's own delegate, so that no row off screen has to be made for the answer.
@MainActor
func isHeading(_ row: Int, in list: NSTableView) -> Bool {
  if let outline = list as? NSOutlineView, let item = outline.item(atRow: row) {
    return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
  }
  return list.delegate?.tableView?(list, isGroupRow: row) ?? false
}

/// What is wrong with the headings. The day being read is at the top, over its rows, and every
/// other heading is in its own place. macOS changes days up to 15 points early, also in a plain
/// list and before anything was scrolled, so there the next day may be the one at the top.
@MainActor
func misplacedHeadings(in list: NSTableView) -> [String] {
  guard let scroll = list.enclosingScrollView else { return ["no scroll view"] }
  let drawn = drawnHeadings(in: list)
  let visible = scroll.contentView.convert(scroll.contentView.bounds, to: list)
  let top = visible.minY + scroll.contentInsets.top
  let headings = (0..<list.numberOfRows).filter { isHeading($0, in: list) }
  let current = headings.last { list.rect(ofRow: $0).minY <= top + 1 }
  let next = headings.first { list.rect(ofRow: $0).minY > top + 1 }
    .flatMap { list.rect(ofRow: $0).minY <= top + 15 ? $0 : nil }
  let expected = [current, next].compactMap { $0 }

  var problems = drawn.filter { $0.row < 0 || ($0.isPinned && !expected.contains($0.row)) }
    .map { "\($0) has left its place" }
  let atTheTop = drawn.filter { abs($0.top) <= 4 }
  if atTheTop.count != 1 || !expected.contains(atTheTop[0].row) {
    problems.append("at the top: \(atTheTop), not row \(expected)")
  }
  func rowViews(in view: NSView) -> [NSTableRowView] {
    (view as? NSTableRowView).map { [$0] } ?? view.subviews.flatMap(rowViews)
  }
  problems += rowViews(in: scroll).filter { !$0.isFloating && abs($0.bounds.minY) > 0.1 }
    .map { "row \(list.row(for: $0)) isn't pinned and is drawn \(-$0.bounds.minY) lower" }
  // The next heading comes up with its own rows, also where macOS already has it at the top.
  problems += drawn.filter { $0.ownTop > 0 && abs($0.drawnTop - $0.ownTop) > 1 }
    .map { "\($0) isn't drawn over its rows" }
  let bands = drawn.sorted { $0.drawnTop < $1.drawnTop }
  for (upper, lower) in zip(bands, bands.dropFirst())
  where upper.drawnTop + upper.height > lower.drawnTop + 1 {
    problems.append("\(upper) covers \(lower)")
  }
  return problems.isEmpty ? [] : problems + ["all: \(drawn)"]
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

/// The list of the screen on show: the table of the widest scroll view, so not the sidebar.
@MainActor
func mainTable(in window: NSWindow) -> NSTableView? {
  func scrollViews(in view: NSView) -> [NSScrollView] {
    ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
  }
  return window.contentView.map(scrollViews)?.filter { $0.documentView is NSTableView }
    .max { $0.frame.width < $1.frame.width }?.documentView as? NSTableView
}

/// The row at the top edge and how far it is scrolled past it.
@MainActor
func placeAtTop(of list: NSTableView) -> (row: Int, offset: CGFloat) {
  let top = list.enclosingScrollView?.contentView.bounds.minY ?? 0
  // Not `row(at:)`, which answers with the floating heading.
  let row = (0..<list.numberOfRows).last { list.rect(ofRow: $0).minY <= top } ?? -1
  return (row, row >= 0 ? top - list.rect(ofRow: row).minY : top)
}

/// Scrolling keeps the day being read at the top, and only that one: with the wheel, a page at a
/// time, and in one jump. In the app's whole window, 1,024 points wide.
@MainActor
@Test func onlyTheDayBeingReadStaysAtTheTop() async throws {
  let mounted = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 1_024, height: 680), appWindow: true,
    readsInProcess: true)
  defer { mounted.close() }
  let list = try #require(mainTable(in: mounted.window))
  let scroll = try #require(list.enclosingScrollView)
  let clip = scroll.contentView
  try await Task.sleep(for: .milliseconds(500))
  #expect(!drawnHeadings(in: list).isEmpty, "no heading was found on screen")

  // Which day each heading's row is, so that a heading can't show another day's name.
  var days: [Int: String] = [:]
  func check(_ step: String) {
    var wrong = misplacedHeadings(in: list)
    for heading in drawnHeadings(in: list) where heading.row >= 0 {
      let known = days[heading.row]
      let isTaken = days.contains { $0.key != heading.row && $0.value == heading.text }
      if heading.text.isEmpty || isTaken || (known != nil && known != heading.text) {
        wrong.append("\(heading) has another day's name, of \(days)")
      }
      if known == nil { days[heading.row] = heading.text }
    }
    #expect(wrong.isEmpty, "\(step): \(wrong)")
  }

  check("at rest")
  let start = clip.bounds.minY
  for step in 1...40 {
    try turnWheel(scroll, by: 12)
    try await Task.sleep(for: .milliseconds(60))
    check("wheel step \(step)")
  }
  #expect(clip.bounds.minY > start + 200, "the wheel moved the list to \(clip.bounds.minY) only")

  jump(scroll, to: 0)
  try await Task.sleep(for: .milliseconds(500))
  for page in 1...3 {
    scroll.pageDown(nil)
    try await Task.sleep(for: .milliseconds(600))
    check("page \(page)")
  }

  // One long turn of the wheel, as a flick sends it.
  jump(scroll, to: 0)
  try await Task.sleep(for: .milliseconds(500))
  for flick in 1...4 {
    try turnWheel(scroll, by: 215)
    try await Task.sleep(for: .milliseconds(400))
    check("flick \(flick)")
  }

  // Straight from the top to just before the next heading. With it 15 or 18 points below the
  // top, macOS alone keeps the old day.
  let headings = (1..<list.numberOfRows).filter { isHeading($0, in: list) }
  for heading in headings.dropFirst().prefix(4) {
    for gap in [CGFloat(15), 16, 18, 20, 24] {
      jump(scroll, to: 0)
      try await Task.sleep(for: .milliseconds(300))
      let target = list.rect(ofRow: heading).minY - gap - scroll.contentInsets.top
      clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
      scroll.reflectScrolledClipView(clip)
      let before = placeAtTop(of: list)
      try await Task.sleep(for: .milliseconds(400))
      check("row \(heading) \(gap) points below the top")
      let after = placeAtTop(of: list)
      #expect(
        before.row == after.row && abs(before.offset - after.offset) <= 1,
        "the list went from \(before) to \(after)")
    }
  }

  for fraction in [0.15, 0.3, 0.5, 0.75, 1] {
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(500))
    jump(scroll, to: fraction)
    try await Task.sleep(for: .milliseconds(500))
    check("jump to \(fraction)")
  }
}

/// The same right after changing to Transactions, before its list has settled.
@MainActor
@Test func theDayIsRightWhenScrolledStraightAfterOpening() async throws {
  let mounted = try await MountedRoot(
    showing: .overview, size: NSSize(width: 1_024, height: 680), appWindow: true,
    readsInProcess: true)
  defer { mounted.close() }
  let sidebar = try #require(mounted.sidebarList())
  #expect(mounted.window.makeFirstResponder(sidebar))
  mounted.press(String(UnicodeScalar(NSDownArrowFunctionKey)!), keyCode: 125)

  // The first moment there are days to scroll through.
  var found: NSTableView?
  for _ in 0..<500 where found == nil {
    try await Task.sleep(for: .milliseconds(10))
    if let list = mainTable(in: mounted.window), list !== sidebar, list.numberOfRows > 10 {
      found = list
    }
  }
  let list = try #require(found, "Transactions didn't open")
  let scroll = try #require(list.enclosingScrollView)
  jump(scroll, to: 0.3)
  try await Task.sleep(for: .milliseconds(1_000))
  let wrong = misplacedHeadings(in: list)
  #expect(wrong.isEmpty, "\(wrong)")
}
