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
/// next heading already lay under the pinned one. Scrolling there in small steps was right, so
/// this goes to the start of the section first and then back, before anything is drawn.
@MainActor
final class PinnedHeadingKeeper: NSObject {
  private static let keepers = NSMapTable<NSTableView, PinnedHeadingKeeper>.weakToStrongObjects()

  static func watch(_ table: NSTableView) {
    guard keepers.object(forKey: table) == nil, let scroll = table.enclosingScrollView else {
      return
    }
    keepers.setObject(PinnedHeadingKeeper(table, in: scroll), forKey: table)
  }

  private weak var table: NSTableView?
  private var isMending = false
  private var isWaiting = false
  /// The person holds the scroller or has fingers on the trackpad. The list isn't moved under
  /// their hand; it is checked when they let go.
  private var isHeld = false

  private init(_ table: NSTableView, in scroll: NSScrollView) {
    self.table = table
    super.init()
    scroll.contentView.postsBoundsChangedNotifications = true
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification,
      object: scroll.contentView)
    center.addObserver(
      self, selector: #selector(willHold), name: NSScrollView.willStartLiveScrollNotification,
      object: scroll)
    center.addObserver(
      self, selector: #selector(didLetGo), name: NSScrollView.didEndLiveScrollNotification,
      object: scroll)
  }

  @objc private func didScroll() {
    if !isHeld { checkSoon() }
  }

  @objc private func willHold() { isHeld = true }

  @objc private func didLetGo() {
    isHeld = false
    checkSoon()
  }

  /// On the next turn, when the list has finished the scroll it is in.
  private func checkSoon() {
    guard !isWaiting, !isMending else { return }
    isWaiting = true
    Task { [weak self] in
      self?.isWaiting = false
      self?.check()
    }
  }

  private func check() {
    guard !isHeld, let table, let scroll = table.enclosingScrollView,
      let heading = headingToPin(in: table, scroll)
    else { return }
    isMending = true
    defer { isMending = false }
    let clip = scroll.contentView
    let place = clip.bounds.origin
    func move(to y: CGFloat) {
      clip.scroll(to: NSPoint(x: place.x, y: y))
      scroll.reflectScrolledClipView(clip)
      table.layoutSubtreeIfNeeded()
    }
    move(to: table.rect(ofRow: heading).minY - scroll.contentInsets.top)
    move(to: place.y)
    if headingToPin(in: table, scroll) != nil {
      // Has the list choose its pinned heading anew.
      table.floatsGroupRows = false
      table.floatsGroupRows = true
    }
  }

  /// The heading that belongs at the top while another one is there; nil when all is well.
  private func headingToPin(in table: NSTableView, _ scroll: NSScrollView) -> Int? {
    var pinned: Int?
    table.enumerateAvailableRowViews { view, row in
      if view.isFloating { pinned = row }
    }
    guard let pinned, table.floatsGroupRows else { return nil }
    let top = scroll.contentView.bounds.minY + scroll.contentInsets.top
    let first = table.row(at: NSPoint(x: table.bounds.midX, y: max(top + 1, 0)))
    guard first >= 0 else { return nil }
    // macOS brings the next heading to the top a little early; that one is right as well.
    guard let current = (0...first).last(where: { Self.isHeading($0, in: table) }),
      pinned < current || table.rect(ofRow: pinned).minY > top + Self.earliness
    else { return nil }
    return current
  }

  private static let earliness: CGFloat = 16

  private static func isHeading(_ row: Int, in table: NSTableView) -> Bool {
    if let outline = table as? NSOutlineView, let item = outline.item(atRow: row) {
      return outline.delegate?.outlineView?(outline, isGroupItem: item) ?? false
    }
    return table.delegate?.tableView?(table, isGroupRow: row) ?? false
  }
}
