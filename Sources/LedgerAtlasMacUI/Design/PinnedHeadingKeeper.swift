import AppKit
import SwiftUI

/// Sits behind a pinned list heading and has its list watched, so that the heading at the top is
/// always the one whose rows are on show, and the next one pushes it out.
struct PinnedHeadingWatch: NSViewRepresentable {
  func makeNSView(context: Context) -> Finder { Finder() }
  func updateNSView(_ view: Finder, context: Context) { view.keeper?.headingsChanged() }

  final class Finder: NSView {
    private(set) weak var keeper: PinnedHeadingKeeper?

    // A row that is made, used again or taken away: also when the list is given other entries
    // and stays as long and where it was.
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil, let table = enclosingScrollView?.documentView as? NSTableView {
        keeper = PinnedHeadingKeeper.watch(table)
      }
      keeper?.headingsChanged()
    }
  }
}

/// Has the next heading push the pinned one out, and puts the right heading at the top of a list
/// after a long jump.
///
/// macOS leaves the pinned heading where it is until the next one is about 15 points from the top,
/// which is then half hidden under it, and swaps the two. Here both are drawn where a push would
/// have them.
///
/// When a list jumps past a whole section in one step and the next heading lands just under the
/// top (seen at 15 and 18 points), macOS keeps the heading that was there before: "Friday,
/// October 23" stood over the entries of the 18th. A plain list does the same (measured on
/// macOS 26). Going to the start of the section and back puts it right; turning
/// `floatsGroupRows` off and on, a new layout or a scroll by one point doesn't.
@MainActor
final class PinnedHeadingKeeper: NSObject {
  private static let keepers = NSMapTable<NSTableView, PinnedHeadingKeeper>.weakToStrongObjects()

  static func watch(_ table: NSTableView) -> PinnedHeadingKeeper? {
    if let keeper = keepers.object(forKey: table) { return keeper }
    guard let scroll = table.enclosingScrollView else { return nil }
    let keeper = PinnedHeadingKeeper(table, in: scroll)
    keepers.setObject(keeper, forKey: table)
    return keeper
  }

  private weak var table: NSTableView?
  private var isMending = false
  private var isWaiting = false
  private var isPlacing = false
  private var settling: Task<Void, Never>?
  /// Headings drawn away from the place macOS gives them.
  private let pushed = NSHashTable<NSTableRowView>.weakObjects()
  /// The person holds the scroller or has fingers on the trackpad. The list isn't moved under
  /// their hand; it is checked when they let go.
  private var isHeld = false

  private init(_ table: NSTableView, in scroll: NSScrollView) {
    self.table = table
    super.init()
    scroll.contentView.postsBoundsChangedNotifications = true
    table.postsFrameChangedNotifications = true
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification,
      object: scroll.contentView)
    // Rows came, went or changed height, or the list is wider or narrower.
    center.addObserver(
      self, selector: #selector(rowsChanged), name: NSView.frameDidChangeNotification,
      object: table)
    center.addObserver(
      self, selector: #selector(willHold), name: NSScrollView.willStartLiveScrollNotification,
      object: scroll)
    center.addObserver(
      self, selector: #selector(didLetGo), name: NSScrollView.didEndLiveScrollNotification,
      object: scroll)
  }

  @objc private func didScroll() {
    // At once, so the headings move with the rows, and again when the list has chosen which
    // headings it pins.
    placeHeadings()
    headingsChanged()
    checkSoon()
  }

  @objc private func rowsChanged() {
    headingsChanged()
    checkSoon()
  }

  /// On the next turn, when the list has laid out its rows. Which headings are pinned macOS may
  /// only settle when it draws, so they are looked at once more after that.
  func headingsChanged() {
    guard !isPlacing else { return }
    isPlacing = true
    Task { [weak self] in
      self?.isPlacing = false
      self?.table?.layoutSubtreeIfNeeded()
      self?.placeHeadings()
    }
    settling?.cancel()
    settling = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(30))
      guard !Task.isCancelled else { return }
      self?.placeHeadings()
    }
  }

  /// Draws each pinned heading at the top or in its own place, whichever is lower, and never over
  /// the next one. Only what the row view draws moves: its frame stays macOS's.
  private func placeHeadings() {
    guard let table, let scroll = table.enclosingScrollView else { return }
    let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
    var placed: Set<NSTableRowView> = []
    if table.floatsGroupRows {
      for view in Self.rowViews(in: scroll) where view.isFloating {
        let row = table.row(for: view)
        guard row >= 0 else { continue }
        let frame = view.convert(view.bounds, to: table)
        var place = max(top, table.rect(ofRow: row).minY)
        // A heading further down than the pinned one is tall can't touch it.
        let end = Self.row(at: top + frame.height, in: table) ?? row
        if end > row, let next = (row + 1...end).first(where: { Self.isHeading($0, in: table) }) {
          place = min(place, table.rect(ofRow: next).minY - frame.height)
        }
        Self.draw(view, lower: place - frame.minY)
        placed.insert(view)
        pushed.add(view)
      }
    }
    for view in pushed.allObjects where !placed.contains(view) {
      Self.draw(view, lower: 0)
      pushed.remove(view)
    }
  }

  private static func draw(_ view: NSTableRowView, lower points: CGFloat) {
    let origin = NSPoint(x: view.bounds.minX, y: view.isFlipped ? -points : points)
    if abs(view.bounds.minY - origin.y) > 0.1 { view.setBoundsOrigin(origin) }
  }

  @objc private func willHold() { isHeld = true }

  @objc private func didLetGo() {
    isHeld = false
    checkSoon()
  }

  /// On the next turn, when the list has finished the scroll it is in.
  @objc private func checkSoon() {
    guard !isHeld, !isWaiting, !isMending else { return }
    isWaiting = true
    Task { [weak self] in
      self?.isWaiting = false
      self?.check()
    }
  }

  private func check() {
    guard !isHeld, let table, table.floatsGroupRows, let scroll = table.enclosingScrollView,
      let heading = headingToPin(in: table, scroll)
    else { return }
    isMending = true
    defer { isMending = false }
    let clip = scroll.contentView
    let place = clip.bounds.origin
    // Back to the same row, not the same height: rows that macOS had only estimated may get
    // their real height on the way.
    let row = Self.row(at: place.y, in: table)
    let offset = row.map { place.y - table.rect(ofRow: $0).minY }
    func move(to y: CGFloat) {
      clip.scroll(to: NSPoint(x: place.x, y: y))
      scroll.reflectScrolledClipView(clip)
      table.layoutSubtreeIfNeeded()
    }
    move(to: table.rect(ofRow: heading).minY - scroll.contentInsets.top)
    if let row, let offset {
      move(to: table.rect(ofRow: row).minY + offset)
    } else {
      move(to: place.y)
    }
  }

  /// The heading that belongs at the top while an older or a much later one covers it; nil when
  /// all is well.
  private func headingToPin(in table: NSTableView, _ scroll: NSScrollView) -> Int? {
    let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
    let floating = Self.rowViews(in: scroll).filter {
      $0.isFloating && !$0.isHiddenOrHasHiddenAncestor
    }
    guard !floating.isEmpty, let first = Self.row(at: top + 1, in: table),
      let current = (0...first).last(where: { Self.isHeading($0, in: table) })
    else { return nil }
    let isWrong = floating.contains { view in
      let row = table.row(for: view)
      // An older one may float on while it is pushed out. macOS brings the next one to the top
      // a little early.
      return row < current
        ? view.convert(view.bounds, to: table).maxY > top + 1
        : table.rect(ofRow: row).minY > top + 16
    }
    return isWrong ? current : nil
  }

  /// The last row that starts at or above this height, by the rows' own places. The table's
  /// `row(at:)` answers with the floating heading at the top, whatever is under it.
  private static func row(at y: CGFloat, in table: NSTableView) -> Int? {
    var low = 0
    var high = table.numberOfRows
    while low < high {
      let middle = (low + high) / 2
      if table.rect(ofRow: middle).minY <= y { low = middle + 1 } else { high = middle }
    }
    return low > 0 ? low - 1 : nil
  }

  private static func rowViews(in view: NSView) -> [NSTableRowView] {
    if let row = view as? NSTableRowView { return [row] }
    return view.subviews.flatMap(rowViews)
  }

  private static func isHeading(_ row: Int, in table: NSTableView) -> Bool {
    if let outline = table as? NSOutlineView, let item = outline.item(atRow: row) {
      return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    return table.delegate?.tableView?(table, isGroupRow: row) ?? false
  }
}
