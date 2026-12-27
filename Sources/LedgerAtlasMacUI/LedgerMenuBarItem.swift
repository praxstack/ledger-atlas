import AppKit
import LedgerCore
import SwiftUI

/// The menu bar item for quick entry, there only while Settings says so (#174). It is AppKit's own
/// status item rather than a SwiftUI `MenuBarExtra` scene: a second scene would keep the app
/// running after its window closes, and be set up at launch for everyone, also with the item off.
///
/// Its form opens in a panel that takes the keyboard without making Ledger Atlas the active app, so
/// the app in use stays in front. Clicking elsewhere hides the panel; what was typed stays in it
/// until it is saved, the day changes or another ledger opens.
@MainActor
public final class LedgerMenuBarItem: NSObject, NSWindowDelegate {
  public static let shared = LedgerMenuBarItem()

  /// What the form in the panel was made for.
  private struct Purpose: Equatable {
    let day: SourceLocalDate
    let ledger: URL?
  }

  private let defaults: UserDefaults
  private let quickEntry: LedgerQuickEntry
  private var isWatching = false
  private var purpose: Purpose?
  private var hiddenAt = Date.distantPast
  private var topLeft: NSPoint?
  private(set) var item: NSStatusItem?
  private(set) var panel: NSPanel?

  init(defaults: UserDefaults = .standard, quickEntry: LedgerQuickEntry = .shared) {
    self.defaults = defaults
    self.quickEntry = quickEntry
  }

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
      panel?.orderOut(nil)
      panel = nil
      item.map(NSStatusBar.system.removeStatusItem)
      item = nil
    }
  }

  @objc func pressed() {
    if panel?.isVisible == true { return hide() }
    // The same click that made the panel lose the keyboard, and so hide, isn't a new one.
    guard Date().timeIntervalSince(hiddenAt) > 0.3 else { return }
    show()
  }

  private func show() {
    let purpose = Purpose(day: EntryDateField.today(), ledger: quickEntry.ledgerURL)
    let panel = self.purpose == purpose ? self.panel ?? makePanel() : makePanel()
    self.panel = panel
    self.purpose = purpose
    panel.layoutIfNeeded()
    if let button = item?.button, let bar = button.window {
      let anchor = bar.convertToScreen(button.convert(button.bounds, to: nil))
      let screen = bar.screen?.visibleFrame ?? anchor
      let gap = LedgerTheme.Space.s
      let x = min(anchor.minX, screen.maxX - panel.frame.width - gap)
      let topLeft = NSPoint(x: max(x, screen.minX + gap), y: anchor.minY - gap)
      self.topLeft = topLeft
      panel.setFrameTopLeftPoint(topLeft)
    }
    panel.makeKeyAndOrderFront(nil)
  }

  private func hide() {
    hiddenAt = Date()
    panel?.orderOut(nil)
  }

  private func makePanel() -> NSPanel {
    let content = NSHostingController(
      rootView: LedgerQuickEntryPanel(quickEntry: quickEntry) { [weak self] in
        self?.hide()
        Self.openApp()
      }
      .background(LedgerTheme.canvas, in: .rect(cornerRadius: LedgerTheme.Radius.card))
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.card)
          .strokeBorder(LedgerTheme.hairline)
      })
    content.sizingOptions = .preferredContentSize
    let panel = QuickEntryWindow(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: true)
    panel.title = "New transaction"
    panel.contentViewController = content
    panel.setContentSize(content.view.fittingSize)
    panel.isReleasedWhenClosed = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.delegate = self
    panel.onEscape = { [weak self] in self?.hide() }
    return panel
  }

  /// The form grows downwards, away from the menu bar.
  public func windowDidResize(_ notification: Notification) {
    if let panel, let topLeft { panel.setFrameTopLeftPoint(topLeft) }
  }

  /// Clicking anywhere else hides the panel, but not opening something that belongs to it.
  public func windowDidResignKey(_ notification: Notification) {
    guard let panel, panel.isVisible, panel.attachedSheet == nil,
      panel.childWindows?.isEmpty ?? true
    else { return }
    hide()
  }

  /// The app quits with its one window, so while it runs the window is there, if not in front.
  private static func openApp() {
    NSApplication.shared.activate(ignoringOtherApps: true)
    let window = NSApplication.shared.windows.first {
      $0.canBecomeMain || $0.isMiniaturized
    }
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
  }
}

/// A panel without a title bar can't take the keyboard unless it says so.
private final class QuickEntryWindow: NSPanel {
  var onEscape: () -> Void = {}
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func cancelOperation(_ sender: Any?) { onEscape() }
}
