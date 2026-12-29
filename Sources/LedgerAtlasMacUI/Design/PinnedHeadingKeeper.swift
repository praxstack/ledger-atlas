import AppKit
import SwiftUI

/// Sits behind a pinned list heading and has its list watched, so that the heading at the top is
/// always the one whose rows are on show.
struct PinnedHeadingWatch: NSViewRepresentable {
  func makeNSView(context: Context) -> Finder { Finder() }
  func updateNSView(_ view: Finder, context: Context) {}

  final class Finder: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard window != nil, let table = enclosingScrollView?.documentView as? NSTableView else {
        return
      }
      PinnedHeadingKeeper.watch(table)
    }
  }
}

/// Puts the right heading at the top of a list after a long jump.
///
/// macOS can keep the old heading when a list jumps in one step: "Friday, October 23" stood over
/// the entries of the 18th in a test, and the packaged app's tour showed the same. Both times the
/// next heading already lay under the pinned one. The check runs on the turn after the scroll, so
/// the old heading may show for a moment.
@MainActor
final class PinnedHeadingKeeper: NSObject {
  enum Repair { case chooseAnew, comeBackInSteps }
  /// Both, tried in this order. The tests measure each alone, to keep only what is needed.
  static var repairs: [Repair] = [.chooseAnew, .comeBackInSteps]

  private static let keepers = NSMapTable<NSTableView, PinnedHeadingKeeper>.weakToStrongObjects()

  static func watch(_ table: NSTableView) {
    guard keepers.object(forKey: table) == nil, let scroll = table.enclosingScrollView else {
      return
    }
    keepers.setObject(PinnedHeadingKeeper(table, in: scroll), forKey: table)
  }

  static func isWatching(_ table: NSTableView) -> Bool { keepers.object(forKey: table) != nil }

  private weak var table: NSTableView?
  private var isMending = false
  private var isWaiting = false
  /// The person holds the scroller or has fingers on the trackpad: the list isn't moved under
  /// their hand.
  private var isHeld = false

  private init(_ table: NSTableView, in scroll: NSScrollView) {
    self.table = table
    super.init()
    scroll.contentView.postsBoundsChangedNotifications = true
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(checkSoon), name: NSView.boundsDidChangeNotification,
      object: scroll.contentView)
    center.addObserver(
      self, selector: #selector(willHold), name: NSScrollView.willStartLiveScrollNotification,
      object: scroll)
    center.addObserver(
      self, selector: #selector(didLetGo), name: NSScrollView.didEndLiveScrollNotification,
      object: scroll)
  }

  @objc private func willHold() { isHeld = true }

  @objc private func didLetGo() {
    isHeld = false
    checkSoon()
  }

  /// On the next turn, when the list has finished the scroll it is in.
  @objc private func checkSoon() {
    guard !isWaiting, !isMending else { return }
    isWaiting = true
    Task { [weak self] in
      self?.isWaiting = false
      self?.check()
    }
  }

  private func check() {
    guard let table, let scroll = table.enclosingScrollView else { return }
    isMending = true
    defer { isMending = false }
    for repair in Self.repairs {
      guard let heading = headingToPin(in: table, scroll) else { return }
      switch repair {
      case .chooseAnew:
        table.floatsGroupRows = false
        table.layoutSubtreeIfNeeded()
        table.floatsGroupRows = true
        table.layoutSubtreeIfNeeded()
      case .comeBackInSteps:
        if !isHeld { comeBack(to: heading, in: table, scroll) }
      }
    }
  }

  /// Goes to the start of the section and back to the same row, not the same height: rows that
  /// macOS had only estimated may get their real height on the way.
  private func comeBack(to heading: Int, in table: NSTableView, _ scroll: NSScrollView) {
    let clip = scroll.contentView
    let place = clip.bounds.origin
    let row = table.row(at: NSPoint(x: table.bounds.midX, y: max(place.y, 0)))
    let offset = row >= 0 ? place.y - table.rect(ofRow: row).minY : 0
    func move(to y: CGFloat) {
      clip.scroll(to: NSPoint(x: place.x, y: y))
      scroll.reflectScrolledClipView(clip)
      table.layoutSubtreeIfNeeded()
    }
    move(to: table.rect(ofRow: heading).minY - scroll.contentInsets.top)
    move(to: row >= 0 ? table.rect(ofRow: row).minY + offset : place.y)
  }

  /// The heading that belongs at the top while an older one is there; nil when all is well.
  private func headingToPin(in table: NSTableView, _ scroll: NSScrollView) -> Int? {
    guard table.floatsGroupRows else { return nil }
    let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
    let first = table.row(at: NSPoint(x: table.bounds.midX, y: max(top + 1, 0)))
    guard first >= 0, let current = (0...first).last(where: { Self.isHeading($0, in: table) })
    else { return nil }
    // Several may float while one day follows another. Wrong is one from before the current
    // section that still covers the top, or one from far below. macOS brings the next heading up
    // a little early, which is right.
    var isWrong = false
    // Looked for among the views: a heading that floats far from its own place may not be among
    // the rows the list calls available.
    for view in Self.rowViews(in: scroll) where view.isFloating && !view.isHiddenOrHasHiddenAncestor
    {
      let row = table.row(for: view)
      let bottom = view.convert(view.bounds, to: table).maxY
      if row < current ? bottom > top + 1 : table.rect(ofRow: row).minY > top + Self.earliness {
        isWrong = true
      }
    }
    return isWrong ? current : nil
  }

  private static func rowViews(in view: NSView) -> [NSTableRowView] {
    ((view as? NSTableRowView).map { [$0] } ?? []) + view.subviews.flatMap(rowViews)
  }

  private static let earliness: CGFloat = 16

  private static func isHeading(_ row: Int, in table: NSTableView) -> Bool {
    if let outline = table as? NSOutlineView, let item = outline.item(atRow: row) {
      return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    return table.delegate?.tableView?(table, isGroupRow: row) ?? false
  }
}
