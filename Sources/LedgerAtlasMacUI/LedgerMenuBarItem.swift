import AppKit
import SwiftUI

/// The menu bar item for quick entry, there only while Settings says so (#174). It is AppKit's own
/// status item rather than a SwiftUI `MenuBarExtra` scene: a second scene would keep the app
/// running after its window closes, and be set up at launch for everyone, also with the item off.
@MainActor
public final class LedgerMenuBarItem: NSObject {
  public static let shared = LedgerMenuBarItem()
  private let defaults: UserDefaults
  private var isWatching = false
  private(set) var item: NSStatusItem?
  private(set) var popover: NSPopover?

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  /// Shows the item if it is turned on, and follows the setting from then on.
  public func install() {
    guard !isWatching else { return }
    isWatching = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification,
      object: defaults)
    update()
  }

  /// Any thread may change a setting.
  @objc private nonisolated func settingsChanged() {
    Task { @MainActor in self.update() }
  }

  func update() {
    let isShown = defaults.bool(forKey: LedgerQuickEntry.shownKey)
    guard isShown != (item != nil) else { return }
    if isShown {
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      let title = "New transaction"
      item.button?.image = NSImage(
        systemSymbolName: "plus.forwardslash.minus", accessibilityDescription: title)
      item.button?.toolTip = title
      item.button?.setAccessibilityLabel(title)
      item.button?.target = self
      item.button?.action = #selector(pressed)
      self.item = item
    } else {
      popover?.close()
      popover = nil
      item.map(NSStatusBar.system.removeStatusItem)
      item = nil
    }
  }

  @objc func pressed() {
    if let popover, popover.isShown { return popover.performClose(nil) }
    guard let button = item?.button else { return }
    // A new form each time, so it opens on today and on the ledger that is open now.
    let content = NSHostingController(
      rootView: LedgerQuickEntryPanel { [weak self] in
        self?.popover?.close()
        Self.openApp()
      })
    content.sizingOptions = .preferredContentSize
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = content
    self.popover = popover
    // Typing goes to the active app only.
    NSApplication.shared.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    content.view.window?.makeKey()
  }

  /// The app quits with its one window, so while it runs the window is there, if not in front.
  private static func openApp() {
    NSApplication.shared.activate(ignoringOtherApps: true)
    let window = NSApplication.shared.windows.first { $0.canBecomeMain }
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }
}
