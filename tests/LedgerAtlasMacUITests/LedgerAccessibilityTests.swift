import AppKit
import ApplicationServices
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

// Synthetic data only: every screen shows the made-up demo ledger.

/// MACV2-21 (#57): every screen, with a ledger open, gives each control a name VoiceOver can
/// speak. It reads the tree through the macOS Accessibility API, the same one VoiceOver uses,
/// from the real root view hosted in a window.
@MainActor
@Test(arguments: LedgerDemoTour.destinations)
func everyControlOnEveryScreenHasAVoiceOverLabel(_ destination: AppDestination) async throws {
  let mounted = try await MountedRoot(showing: destination)
  defer { mounted.close() }
  #expect(!mounted.readTimedOut, "the Accessibility read timed out")
  #expect(!mounted.showsNoLedgerPrompt, "\(destination) still shows the open-a-ledger prompt")
  expectEveryControlIsNamed(mounted.accessibilityElements(), on: "\(destination.rawValue)")
}

/// Guard for Increase Contrast: macOS raises contrast for system colours by itself, so the app may only
/// use system colours or the theme's tokens. A hand-mixed colour or a faded one (`opacity`)
/// wouldn't follow the setting and fails here. `LedgerTheme.swift` is the one exemption: it
/// defines every token with its own Increase Contrast value (`themeColoursHaveIncreaseContrastValues`).
@Test func everyColourFollowsIncreaseContrast() throws {
  let custom = ["Color(red:", "Color(white:", "Color(hue:", "NSColor(red:", "NSColor(white:",
                "NSColor(srgbRed:", "NSColor(name:", "Color(\"", "Color(#", ".opacity("]
  var offenders: [String] = []
  for (file, lines) in try appSources() where file != "LedgerTheme.swift" {
    for (index, line) in lines.enumerated() where custom.contains(where: line.contains) {
      offenders.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
    }
  }
  #expect(offenders.isEmpty, "\(offenders)")
}

/// The theme's colours follow Increase Contrast: every token resolves differently under the
/// high-contrast appearances, like the system colours do. The few that may not are listed,
/// with the reason, in `LedgerTheme.increaseContrastExceptions`.
@MainActor
@Test func themeColoursHaveIncreaseContrastValues() throws {
  for (name, color) in LedgerTheme.allTokens {
    for (normal, high) in themeAppearancePairs {
      let a = try resolvedThemeColor(color, normal), b = try resolvedThemeColor(color, high)
      if a == b, let reason = LedgerTheme.increaseContrastExceptions[name] {
        print("A11Y CONTRAST \(name) unchanged in \(high.rawValue): \(reason)")
        continue
      }
      #expect(a != b, "\(name) looks the same with Increase Contrast in \(normal.rawValue)")
    }
  }
}

/// Text colours are readable: 4.5:1 against the canvas and cards (WCAG AA for body text), and
/// 7:1 with Increase Contrast. Translucent tokens are measured over each background.
@MainActor
@Test func themeTextColoursMeetContrastMinimums() throws {
  for (name, color) in LedgerTheme.textTokens {
    for (normal, high) in themeAppearancePairs {
      for (appearance, minimum) in [(normal, 4.5), (high, 7.0)] {
        for (surfaceName, surface) in [
          ("canvas", LedgerTheme.canvas), ("card", LedgerTheme.card),
          ("recessed", LedgerTheme.recessed),
        ] {
          let background = try resolvedThemeColor(surface, appearance)
          let ratio = contrastRatio(try resolvedThemeColor(color, appearance), over: background)
          #expect(
            ratio >= minimum,
            "\(name) on \(surfaceName) in \(appearance.rawValue) is \(ratio):1, needs \(minimum):1")
        }
      }
    }
  }
}

/// A selected Transactions row keeps its own inks on the soft selection fill, so each of them has
/// to be readable there too, also while the pointer is over the row.
@MainActor
@Test func everyInkIsReadableOnASelectedTransaction() throws {
  for (name, color) in LedgerTheme.textTokens {
    for (normal, high) in themeAppearancePairs {
      for (appearance, minimum) in [(normal, 4.5), (high, 7.0)] {
        for isHovered in [false, true] {
          var background = composite(
            try resolvedThemeColor(LedgerTheme.selectionFill, appearance), strength: 1,
            over: try resolvedThemeColor(LedgerTheme.canvas, appearance))
          if LedgerHoverReader<EmptyView>.drawsFill(isHovered: isHovered, isSelected: true) {
            background = composite(
              try resolvedThemeColor(LedgerTheme.hoverFill, appearance), strength: 1,
              over: background)
          }
          let ratio = contrastRatio(try resolvedThemeColor(color, appearance), over: background)
          #expect(
            ratio >= minimum,
            """
            \(name) on a selected row\(isHovered ? " under the pointer" : "") in \
            \(appearance.rawValue) is \(ratio):1, needs \(minimum):1
            """)
        }
      }
    }
  }
}

/// The same for a row or a control under the pointer, on the canvas and on a card.
@MainActor
@Test func everyInkIsReadableUnderThePointer() throws {
  for (name, color) in LedgerTheme.textTokens {
    for (normal, high) in themeAppearancePairs {
      for (appearance, minimum) in [(normal, 4.5), (high, 7.0)] {
        for (surfaceName, surface) in [("canvas", LedgerTheme.canvas), ("card", LedgerTheme.card)] {
          let background = composite(
            try resolvedThemeColor(LedgerTheme.hoverFill, appearance), strength: 1,
            over: try resolvedThemeColor(surface, appearance))
          let ratio = contrastRatio(try resolvedThemeColor(color, appearance), over: background)
          #expect(
            ratio >= minimum,
            """
            \(name) under the pointer on the \(surfaceName) in \(appearance.rawValue) is \
            \(ratio):1, needs \(minimum):1
            """)
        }
      }
    }
  }
}

/// Text stays readable over the backdrop's colour field: every text colour reaches 4.5:1 at
/// every point of the field, glows overlapping included. The field is nothing under Increase
/// Contrast (`themeColoursHaveIncreaseContrastValues` covers the tokens), so the 7:1 check on
/// the plain canvas above already covers that look.
///
/// The glows' sizes across are fractions of the width, so one width stands for all; the walk
/// (`backdropFieldSamples`) covers three anyway.
@MainActor
@Test func themeTextColoursStayReadableOverTheBackdrop() throws {
  for (look, _) in themeAppearancePairs {
    let texts = try LedgerTheme.textTokens.map { ($0.name, try resolvedThemeColor($0.color, look)) }
    var worst = (ratio: Double.infinity, name: "", place: "")
    for (place, background) in try backdropFieldSamples(look) {
      for (name, text) in texts {
        let ratio = contrastRatio(text, over: background)
        if ratio < worst.ratio { worst = (ratio, name, place) }
      }
    }
    print("A11Y BACKDROP \(look.rawValue): lowest text contrast \(worst.ratio):1 (\(worst.name) at \(worst.place))")
    #expect(
      worst.ratio >= 4.5,
      "\(worst.name) over the backdrop in \(look.rawValue) is \(worst.ratio):1 at \(worst.place), needs 4.5:1")
  }
}

/// Category and account colours are keys, bars and icon tiles: graphics, which need 3:1 against
/// what is behind them (WCAG 1.4.11). Each palette colour reaches it on the canvas, on cards
/// and anywhere on the backdrop's colour field, in every look.
@MainActor
@Test func paletteColoursStandOutFromEverySurface() throws {
  for (normal, high) in themeAppearancePairs {
    for look in [normal, high] {
      var surfaces = try [
        ("canvas", resolvedThemeColor(LedgerTheme.canvas, look)),
        ("card", resolvedThemeColor(LedgerTheme.card, look)),
      ]
      surfaces += try backdropFieldSamples(look).map { ("the backdrop at \($0.place)", $0.color) }
      for (index, swatch) in LedgerTheme.palette.enumerated() {
        let color = try resolvedThemeColor(swatch.color, look)
        var worst = (ratio: Double.infinity, surface: "")
        for (name, surface) in surfaces {
          let ratio = contrastRatio(color, over: surface)
          if ratio < worst.ratio { worst = (ratio, name) }
        }
        #expect(
          worst.ratio >= 3,
          "palette colour \(index) on \(worst.surface) in \(look.rawValue) is \(worst.ratio):1, needs 3:1")
      }
    }
  }
}

/// The glows reach the canvas with nothing left: each is clear at its rim (so the field has no
/// hard edge) and the field ends where the lowest rim does.
@MainActor
@Test func backdropGlowsFadeOutInsideTheField() {
  for glow in LedgerBackdrop.glows {
    let width: CGFloat = 1000
    let rim = CGPoint(x: glow.centerX * width, y: glow.centerY + glow.radiusY)
    #expect(glow.strength(at: rim, in: width) == 0)
    #expect(glow.strength(at: CGPoint(x: glow.centerX * width, y: glow.centerY), in: width) == 1)
    #expect(glow.centerY + glow.radiusY <= LedgerBackdrop.fieldHeight)
  }
}

/// Text on the accent (primary buttons, the active filter chip) is readable in every look:
/// 4.5:1, and 7:1 with Increase Contrast.
@MainActor
@Test func onAccentTextMeetsContrastOverTheAccent() throws {
  for (normal, high) in themeAppearancePairs {
    for (appearance, minimum) in [(normal, 4.5), (high, 7.0)] {
      let accent = try resolvedThemeColor(LedgerTheme.accent, appearance)
      let ratio = contrastRatio(try resolvedThemeColor(LedgerTheme.onAccent, appearance), over: accent)
      #expect(
        ratio >= minimum,
        "onAccent on accent in \(appearance.rawValue) is \(ratio):1, needs \(minimum):1")
    }
  }
}

/// Each appearance picks its own look, and the test switch picks the high-contrast one.
@MainActor
@Test func themeVariantFollowsTheAppearance() throws {
  let aqua = try #require(NSAppearance(named: .aqua))
  let dark = try #require(NSAppearance(named: .darkAqua))
  #expect(LedgerTheme.variant(of: aqua) == .aqua)
  #expect(LedgerTheme.variant(of: dark) == .darkAqua)
  LedgerTheme.$resolvesIncreaseContrast.withValue(true) {
    #expect(LedgerTheme.variant(of: aqua) == .accessibilityHighContrastAqua)
    #expect(LedgerTheme.variant(of: dark) == .accessibilityHighContrastDarkAqua)
  }
}

/// One look of the theme: a base appearance, with or without Increase Contrast.
private struct ThemeLook: Sendable {
  let base: NSAppearance.Name
  let increaseContrast: Bool
  var rawValue: String { base.rawValue + (increaseContrast ? " + Increase Contrast" : "") }
}

private let themeAppearancePairs: [(ThemeLook, ThemeLook)] = [NSAppearance.Name.aqua, .darkAqua]
  .map { (ThemeLook(base: $0, increaseContrast: false), ThemeLook(base: $0, increaseContrast: true)) }

@MainActor
private func resolvedThemeColor(_ color: Color, _ look: ThemeLook) throws -> NSColor {
  let appearance = try #require(NSAppearance(named: look.base))
  var result = NSColor.clear
  LedgerTheme.$resolvesIncreaseContrast.withValue(look.increaseContrast) {
    appearance.performAsCurrentDrawingAppearance {
      result = NSColor(color).usingColorSpace(.sRGB) ?? .clear
    }
  }
  return result
}

/// The colours the backdrop shows across its colour field in `look`: the canvas with every glow
/// laid over it, sampled in 10 pt steps down and 100 steps across at three window widths.
@MainActor
private func backdropFieldSamples(_ look: ThemeLook) throws -> [(place: String, color: NSColor)] {
  let canvas = try resolvedThemeColor(LedgerTheme.canvas, look)
  let glows = try LedgerBackdrop.glows.map { ($0, try resolvedThemeColor($0.color, look)) }
  var samples: [(place: String, color: NSColor)] = []
  for width in [CGFloat(700), 1200, 2400] {
    for column in 0...100 {
      for y in stride(from: CGFloat(0), through: LedgerBackdrop.fieldHeight, by: 10) {
        let point = CGPoint(x: width * CGFloat(column) / 100, y: y)
        var color = canvas
        for (glow, wash) in glows {
          color = composite(wash, strength: glow.strength(at: point, in: width), over: color)
        }
        samples.append(("x \(Int(point.x)) of \(Int(width)), y \(Int(y))", color))
      }
    }
  }
  return samples
}

/// `color` laid over an opaque `background` at `strength` of its own alpha, the way the
/// backdrop's gradients fade a glow toward its rim.
private func composite(_ color: NSColor, strength: CGFloat, over background: NSColor) -> NSColor {
  let alpha = color.alphaComponent * strength
  func channel(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat { top * alpha + bottom * (1 - alpha) }
  return NSColor(
    srgbRed: channel(color.redComponent, background.redComponent),
    green: channel(color.greenComponent, background.greenComponent),
    blue: channel(color.blueComponent, background.blueComponent), alpha: 1)
}

/// WCAG 2 contrast of `foreground` composited over an opaque `background`.
private func contrastRatio(_ foreground: NSColor, over background: NSColor) -> Double {
  func channel(_ f: CGFloat, _ b: CGFloat) -> Double {
    let value = Double(f * foreground.alphaComponent + b * (1 - foreground.alphaComponent))
    return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
  }
  func backgroundChannel(_ b: CGFloat) -> Double {
    let value = Double(b)
    return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
  }
  let fg =
    0.2126 * channel(foreground.redComponent, background.redComponent)
    + 0.7152 * channel(foreground.greenComponent, background.greenComponent)
    + 0.0722 * channel(foreground.blueComponent, background.blueComponent)
  let bg =
    0.2126 * backgroundChannel(background.redComponent)
    + 0.7152 * backgroundChannel(background.greenComponent)
    + 0.0722 * backgroundChannel(background.blueComponent)
  return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
}

@MainActor
private func expectEveryControlIsNamed(_ elements: [SpokenElement], on screen: String) {
  let summary = Dictionary(grouping: elements, by: \.role).mapValues(\.count)
    .sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
  print("A11Y \(screen): \(elements.count) elements: \(summary)")
  #expect(elements.count > 5, "\(screen) exposed almost nothing to VoiceOver")
  let unlabeled = elements.filter { $0.isControl && $0.spokenName.isEmpty }
  for element in unlabeled {
    print("A11Y UNLABELED \(screen): \(element.debugDescription)")
  }
  #expect(unlabeled.isEmpty, "\(screen): \(unlabeled.map(\.debugDescription))")
}

/// Keyboard: with nothing focused, Tab walks through more than one control on the ledger
/// screen, and reaches both the search field and the transaction list.
@MainActor
@Test func tabWalksTheLedgerScreenControls() async throws {
  let mounted = try await MountedRoot(showing: .ledger)
  defer { mounted.close() }
  mounted.window.makeFirstResponder(nil)
  var visited: [String] = []
  var seen = Set<ObjectIdentifier>()
  for _ in 0..<12 {
    mounted.press("\t", keyCode: 48)
    guard let responder = mounted.window.firstResponder, responder !== mounted.window else {
      continue
    }
    if seen.insert(ObjectIdentifier(responder)).inserted {
      visited.append(String(describing: type(of: responder)))
    }
  }
  print("A11Y KEYBOARD tab order: \(visited)")
  #expect(visited.count >= 2, "Tab reached \(visited)")
  #expect(visited.contains { $0.contains("Text") }, "Tab never reached a text field: \(visited)")
  #expect(
    visited.contains { $0.contains("Table") || $0.contains("Outline") || $0.contains("Collection") },
    "Tab never reached a list: \(visited)")
}

/// Keyboard completion on every screen: with Full Keyboard Access on (System Settings >
/// Keyboard > Keyboard navigation, which keyboard-only users turn on), Tab walks through the
/// screen's controls in a cycle, leaves the sidebar for the screen itself, and every control it
/// lands on is on screen and has a name VoiceOver can speak.
@MainActor
@Test(arguments: LedgerDemoTour.destinations)
func tabWalksEveryScreenWithFullKeyboardAccess(_ destination: AppDestination) async throws {
  // Full Keyboard Access is a per-user macOS setting that AppKit reads at launch. CI turns it on
  // for the runner (`defaults write -g AppleKeyboardUIMode -int 2`) before the tests start.
  // Without it, Tab only visits text fields and lists, as on any Mac.
  // The flag says the runner was set up for it (ci.yml sets both); other runs, such as a stress
  // soak, check what they can with Full Keyboard Access as they find it.
  let fullKeyboardAccess = NSApplication.shared.isFullKeyboardAccessEnabled
  if !fullKeyboardAccess, ProcessInfo.processInfo.environment["LEDGER_EXPECT_FULL_KEYBOARD_ACCESS"] == "1" {
    Issue.record("Full Keyboard Access is off although the workflow turned it on")
  }
  let mounted = try await MountedRoot(showing: destination)
  defer { mounted.close() }
  print("A11Y KEYBOARD \(destination.rawValue): Full Keyboard Access \(fullKeyboardAccess)")
  let sidebar = mounted.sidebarList()
  let sidebarFrame = sidebar.flatMap { list in
    list.window?.convertToScreen(list.convert(list.bounds, to: nil))
  }
  mounted.window.makeFirstResponder(nil)
  var visited: [(id: ObjectIdentifier, name: String, isProxy: Bool)] = []
  var cycled = false
  for _ in 0..<60 {
    mounted.press("\t", keyCode: 48)
    guard let responder = mounted.window.firstResponder, responder !== mounted.window else { continue }
    let id = ObjectIdentifier(responder)
    if visited.first?.id == id {
      cycled = true
      break
    }
    if visited.contains(where: { $0.id == id }) { continue }
    // A SwiftUI control drawn by SwiftUI itself (a Button, say) has no view of its own: AppKit's
    // key loop holds a `KeyViewProxy` for it, and SwiftUI moves the Accessibility focus onto the
    // control. So for a proxy, the control is what the system Accessibility API reports as focused.
    let isProxy = String(describing: type(of: responder)).contains("KeyViewProxy")
    var name = isProxy ? "" : focusName(of: responder)
    var frame: NSRect?
    if let view = responder as? NSView, !isProxy {
      frame = view.window?.convertToScreen(view.convert(view.bounds, to: nil))
      #expect(!view.isHiddenOrHasHiddenAncestor, "\(destination.rawValue): Tab landed on hidden \(type(of: responder))")
    }
    if name.isEmpty {
      // A Picker's popup or a Stepper carries its label only in the system tree. The system's
      // name counts only if its focused element is the one Tab reached: the same place on screen
      // as the responder, or, for a proxy, anywhere in this window.
      // A proxy whose Accessibility focus is still on the sidebar reached nothing.
      let focus = mounted.systemFocus()
      if let focused = focus.frame,
        frame.map({ focused.insetBy(dx: -2, dy: -2).intersects($0) }) ?? !(sidebarFrame?.intersects(focused) ?? false)
      {
        name = focus.name
        if frame == nil { frame = focused }
      }
    }
    visited.append((id, name.isEmpty ? "<unnamed \(type(of: responder))>" : name, isProxy))
    let windowFrame = mounted.window.frame
    #expect(
      frame.map { $0.width > 0 && $0.height > 0 && windowFrame.intersects($0) } == true,
      "\(destination.rawValue): Tab landed on \(name.isEmpty ? "\(type(of: responder))" : name), which isn't on screen (\(String(describing: frame)))")
    #expect(!name.isEmpty, "\(destination.rawValue): Tab landed on a control with no name: \(type(of: responder))")
  }
  print("A11Y KEYBOARD \(destination.rawValue) tab order: \(visited.map(\.name))")
  #expect(cycled, "\(destination.rawValue): Tab never came back round to the first control")
  if fullKeyboardAccess {
    let outsideSidebar = visited.filter { !$0.name.hasPrefix("<unnamed") && $0.id != sidebar.map { ObjectIdentifier($0) } }
    #expect(!outsideSidebar.isEmpty, "\(destination.rawValue): Tab never left the sidebar")
  }
}

/// What VoiceOver would say for the control that has keyboard focus.
@MainActor
private func focusName(of responder: NSResponder) -> String {
  // A text field being edited hands focus to the window's shared field editor; VoiceOver
  // reads the text field itself.
  if let editor = responder as? NSTextView, editor.isFieldEditor,
    let field = editor.delegate as? NSResponder
  {
    return focusName(of: field)
  }
  if let name = ownName(of: responder as NSObject) { return name }
  // A form control is often named by the label next to it, as VoiceOver reads it.
  if let titleElement = inProcessProperty(responder, "accessibilityTitleUIElement") as? NSObject,
    let name = ownName(of: titleElement) ?? (inProcessProperty(titleElement, "accessibilityValue") as? String)
  {
    return name
  }
  if let button = responder as? NSButton, !button.title.isEmpty { return button.title }
  if let table = responder as? NSTableView {
    return "list of \(table.numberOfRows) rows"
  }
  // A scroll bar is a standard AppKit control; VoiceOver names it by its role.
  if responder is NSScroller { return "scroll bar" }
  // A hosting view that takes focus for a SwiftUI control: VoiceOver reads the control inside.
  var queue = (inProcessProperty(responder, "accessibilityChildren") as? [NSObject]) ?? []
  var looked = 0
  while !queue.isEmpty, looked < 40 {
    let element = queue.removeFirst()
    looked += 1
    if let name = ownName(of: element) { return name }
    queue += (inProcessProperty(element, "accessibilityChildren") as? [NSObject]) ?? []
  }
  return ""
}

@MainActor
private func ownName(of element: NSObject) -> String? {
  for getter in ["accessibilityLabel", "accessibilityTitle", "accessibilityPlaceholderValue"] {
    if let text = inProcessProperty(element, getter) as? String,
      !text.trimmingCharacters(in: .whitespaces).isEmpty
    {
      return text
    }
  }
  return nil
}

/// Visible focus: the app never turns off the system focus ring, so whatever has keyboard
/// focus is always drawn as focused.
@Test func focusIsAlwaysVisible() throws {
  let hiding = [".focusEffectDisabled(", "focusRingType = .none", ".focusable(false", "focusRingType: .none"]
  var offenders: [String] = []
  for (file, lines) in try appSources() {
    for (index, line) in lines.enumerated() where hiding.contains(where: codePart(of: line).contains) {
      offenders.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
    }
  }
  #expect(offenders.isEmpty, "\(offenders)")
}

/// Row-level VoiceOver on every screen: each row of every list says something when VoiceOver
/// moves onto it, through the macOS Accessibility API.
@MainActor
@Test(arguments: LedgerDemoTour.destinations)
func everyListRowOnEveryScreenIsSpoken(_ destination: AppDestination) async throws {
  let mounted = try await MountedRoot(showing: destination)
  defer { mounted.close() }
  // Search opens on examples; its list is there once something is typed.
  if destination == .search { try await mounted.search(for: "rent") }
  let (rows, lists) = mounted.accessibilityRows()
  // "Says something" means at least one word or a date (a day's section header), not only
  // punctuation or a lone number.
  let silent = rows.filter {
    $0.range(of: #"\p{L}{2,}|\d{4}-\d{2}-\d{2}"#, options: .regularExpression) == nil
  }
  print("A11Y ROWS \(destination.rawValue): \(rows.count) rows in \(lists) lists, \(silent.count) silent")
  #expect(!rows.isEmpty, "\(destination.rawValue): no list rows at all (not even the sidebar)")
  #expect(silent.isEmpty, "\(destination.rawValue): \(silent.count) of \(rows.count) rows say nothing: \(silent)")
  // Screens whose demo data fills a list must expose its rows, not only the sidebar's. Lists
  // are counted, not rows: the sidebar scrolls, so how many of its rows are read varies.
  if screensWithDemoLists.contains(destination) {
    #expect(lists > 1, "\(destination.rawValue): only the sidebar's rows are readable")
  }
}

/// The screens whose list the demo ledger fills (seen in the capture set).
private let screensWithDemoLists: Set<AppDestination> = [
  .ledger, .accounts, .categories, .tags, .transfers, .recurrence, .budgets, .insights, .search,
  .receipts, .backupRestore,
]

/// Keyboard: the sidebar moves between screens with the arrow keys.
@MainActor
@Test func arrowKeysMoveBetweenScreensInTheSidebar() async throws {
  let mounted = try await MountedRoot(showing: .ledger)
  defer { mounted.close() }
  let sidebar = try #require(mounted.sidebarList(), "no sidebar list in the window")
  #expect(mounted.window.makeFirstResponder(sidebar))
  let before = sidebar.selectedRow
  mounted.press(String(UnicodeScalar(NSDownArrowFunctionKey)!), keyCode: 125)
  try await mounted.settle()
  let after = sidebar.selectedRow
  print("A11Y KEYBOARD sidebar row \(before) -> \(after)")
  #expect(after != before, "Down arrow left the sidebar on row \(before)")
}

/// The accounts join the sidebar when the ledger has opened, above the row of the screen the app
/// starts on. That row still ends up in view, however long the ledger took to open.
@MainActor
@Test func theSidebarShowsTheRowOfTheScreenTheAppStartsOn() async throws {
  let mounted = try await MountedRoot(
    showing: .backupRestore, size: NSSize(width: 1000, height: 700), appWindow: true)
  defer { mounted.close() }
  try await Task.sleep(for: .milliseconds(400))
  let sidebar = try #require(mounted.sidebarList(), "no sidebar list in the window")
  let row = sidebar.rect(ofRow: sidebar.selectedRow)
  #expect(!row.isEmpty, "no row is chosen")
  // The list has to be longer than its place, or there is nothing to show here.
  #expect(sidebar.bounds.height > sidebar.visibleRect.height)
  #expect(
    sidebar.visibleRect.insetBy(dx: 0, dy: -1).contains(row),
    "the chosen row is at \(row), the sidebar shows \(sidebar.visibleRect)")
}

/// The window is never shorter than what it shows: in a small window, with and without a
/// ledger (the import card makes the sidebar tallest without one), nothing slides out of the
/// window's top or foot. A CI recording showed the welcome screen's first rows under the toolbar.
@MainActor
@Test(arguments: [false, true])
func theWindowHoldsItsContentWhenSmall(withLedger: Bool) async throws {
  let mounted = try await MountedRoot(
    showing: .overview, withLedger: withLedger, size: NSSize(width: 980, height: 680),
    appWindow: true)
  defer { mounted.close() }
  let report = LedgerDemoTour.layoutReport(withLedger ? "Overview" : "Welcome", in: mounted.window)
  print("A11Y LAYOUT \(report.joined(separator: " | "))")
  let layout = try #require(report.first)
  #expect(layout.contains("toolbar"), "no window was measured: \(layout)")
  #expect(!layout.contains("overflow"), "\(layout)")
  // A window that grew to fit its content would pass the line above.
  let height = mounted.window.contentView?.frame.height ?? 0
  #expect(abs(height - 680) <= 1, "the window became \(height) pt tall")
}

/// Guard for larger text: macOS has no Dynamic Type, so the app must not pin text sizes. Every font
/// is a system text style (`.body`, `.caption`, ...), which follows the macOS text size and
/// display zoom settings; a fixed point size or custom font fails here. `LedgerTheme.swift` is
/// the one exemption: it builds the hero figure's font, larger than any macOS text style, from a
/// size its caller has already scaled with the Large Title style (`heroFigureScalesWithTextSize`).
@Test func everyFontIsASystemTextStyle() throws {
  var offenders: [String] = []
  for (file, lines) in try appSources() where file != "LedgerTheme.swift" {
    for (index, line) in lines.enumerated() where fixedFontPatterns.contains(where: line.contains) {
      offenders.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
    }
  }
  #expect(offenders.isEmpty, "\(offenders)")
}

/// Ways to write a font that does not follow the Mac's text size.
private let fixedFontPatterns = ["system(size:", ".custom(", "NSFont(name:", "systemFont(ofSize:"]

/// The hero figure's point size never reaches a view unscaled: the only caller of
/// `heroFigure(scaledSize:)` is `MoneyText`, which scales it with `@ScaledMetric`, and the
/// theme file has exactly one font that is not a text style, of any kind: the one that function
/// builds from the size it is handed.
@Test func heroFigureScalesWithTextSize() throws {
  var callers: [String] = []
  var fixedInTheme: [String] = []
  for (file, lines) in try appSources() {
    for line in lines {
      if line.contains("heroFigure(scaledSize:") && !line.contains("func heroFigure") { callers.append(file) }
      if file == "LedgerTheme.swift" && fixedFontPatterns.contains(where: line.contains) {
        fixedInTheme.append(line.trimmingCharacters(in: .whitespaces))
      }
    }
  }
  #expect(callers == ["MoneyText.swift"], "\(callers)")
  #expect(fixedInTheme == ["Font.system(size: scaledSize, weight: .semibold)"], "\(fixedInTheme)")
  let money = try #require(try appSources().first { $0.0 == "MoneyText.swift" })
  #expect(money.1.contains { $0.contains("@ScaledMetric(relativeTo: .largeTitle)") && $0.contains("heroPointSize") })
}

/// The hero figure really follows the text size: at a larger size it grows at least as much as
/// a Large Title line does. Where this macOS leaves Large Title alone, the hero may stay too;
/// the log line says which happened.
@MainActor
@Test func heroFigureGrowsWithLargeTitle() throws {
  let amount = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1234567.00"))
  func height(_ view: some View, at size: DynamicTypeSize) -> CGFloat {
    NSHostingView(rootView: view.fixedSize().environment(\.dynamicTypeSize, size)).fittingSize.height
  }
  let hero = MoneyText(amount, size: .hero)
  let title = Text(verbatim: "1,234,567").font(.largeTitle)
  let heroHeight = height(hero, at: .large), titleHeight = height(title, at: .large)
  #expect(titleHeight > 0)
  #expect(heroHeight > titleHeight, "the hero (\(heroHeight) pt) is no taller than Large Title (\(titleHeight) pt)")
  let heroGrowth = height(hero, at: .accessibility3) / heroHeight
  let titleGrowth = height(title, at: .accessibility3) / titleHeight
  print("A11Y TEXT SIZE at accessibility3: hero x\(heroGrowth), Large Title x\(titleGrowth)")
  #expect(heroGrowth >= 1 + (titleGrowth - 1) * 0.8, "hero x\(heroGrowth), Large Title x\(titleGrowth)")
}

/// Guard for not using colour alone: every coloured foreground in the app sits on text, or on a
/// symbol beside its text, so the meaning is in words too (errors are red text, never a red mark on
/// its own). System colours are banned by the design guards, so this checks the theme's signal
/// colours as well.
@Test func colourIsNeverTheOnlySignal() throws {
  let colours = [
    ".red", ".green", ".orange", ".yellow", ".blue", ".pink", ".purple",
    "LedgerTheme.negative", "LedgerTheme.warning", "LedgerTheme.positive",
  ]
  var offenders: [String] = []
  var checked = 0
  for (file, lines) in try appSources() {
    for (index, line) in lines.enumerated()
    where line.contains("foregroundStyle(") || line.contains("foregroundColor(") || line.contains(".tint(") {
      guard colours.contains(where: { line.contains("(\($0)") || line.contains("Color\($0)") }) else {
        continue
      }
      checked += 1
      let context = lines[max(0, index - 5)...min(lines.count - 1, index + 5)].joined(separator: " ")
      if !context.contains("Text(") && !context.contains("Label(")
        && !context.contains("configuration.label")
      {
        offenders.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
      }
    }
  }
  #expect(checked > 0)
  #expect(offenders.isEmpty, "\(offenders)")
}

/// Not color alone: each ledger row says in words whether it is income, expense or transfer.
@MainActor
@Test func ledgerRowsNameTheirKindInWords() async throws {
  let mounted = try await MountedRoot(showing: .ledger)
  defer { mounted.close() }
  let time = #/\b\d{2}:\d{2}\b/#
  // A row is read as its label, or as the text it shows when it has no separate label.
  let spoken = mounted.accessibilityElements().map { "\($0.spokenName) \($0.value)" }
  let rows = spoken.filter { $0.contains(time) }
  print("A11Y ROWS \(rows.count) ledger rows")
  #expect(rows.count > 3)
  let kinds = ["Income", "Expense", "Transfer", "Adjustment"]
  // The kind is its own field in the row: "<title>, <Kind> · …" or the title itself.
  let missing = rows.filter { row in
    let fields = row.split(whereSeparator: { ",·".contains($0) })
      .map { $0.trimmingCharacters(in: .whitespaces) }
    return !fields.contains(where: kinds.contains)
  }
  #expect(missing.isEmpty, "\(missing.count) rows don't say their kind")
}

/// A source line without a trailing `//` comment, or empty for a comment-only line.
private func codePart(of line: String) -> String {
  let trimmed = line.trimmingCharacters(in: .whitespaces)
  if trimmed.hasPrefix("//") { return "" }
  // A " //" outside a string ends the code; good enough for this codebase's style.
  guard let range = line.range(of: " // ") else { return line }
  return String(line[..<range.lowerBound])
}

private func appSources() throws -> [(String, [String])] {
  let sources = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources")
  var result: [(String, [String])] = []
  let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
  while let file = files?.nextObject() as? URL {
    guard file.pathExtension == "swift" else { continue }
    result.append(
      (file.lastPathComponent,
       try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")))
  }
  return result
}

/// One accessibility element as VoiceOver sees it.
struct SpokenElement: Sendable {
  let role: String
  let subrole: String
  let label: String
  let title: String
  let value: String
  let placeholder: String
  let identifier: String
  /// Text of the separate label VoiceOver reads for this control (AXTitleUIElement), as in a
  /// settings form where the label sits in its own column.
  let linkedTitle: String

  static let controlRoles: Set<String> = [
    kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
    kAXTextFieldRole, kAXSliderRole, kAXComboBoxRole, kAXIncrementorRole, kAXDisclosureTriangleRole,
    kAXTextAreaRole, "AXLink",
  ]

  /// Parts of standard AppKit chrome (window buttons, scroll bar and stepper arrows). VoiceOver
  /// names these from their subrole, and the app can't label them.
  static let systemChrome: Set<String> = [
    kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole,
    kAXFullScreenButtonSubrole, kAXIncrementArrowSubrole, kAXDecrementArrowSubrole,
    kAXIncrementPageSubrole, kAXDecrementPageSubrole,
  ]

  var isControl: Bool { Self.controlRoles.contains(role) && !Self.systemChrome.contains(subrole) }

  /// What VoiceOver reads as the element's name.
  var spokenName: String {
    [label, title, linkedTitle, placeholder].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
  }

  var debugDescription: String {
    "\(role)/\(subrole) label=\(label.debugDescription) title=\(title.debugDescription) "
      + "linked=\(linkedTitle.debugDescription) "
      + "value=\(value.prefix(40).debugDescription) id=\(identifier.debugDescription)"
  }
}

/// Reads this process's windows through the Accessibility API. It must run off the main
/// thread: the app answers these requests on its main run loop, so a call made from the main
/// thread can't complete.
func accessibilityTree(of pid: pid_t, windowIdentifier: String) -> [SpokenElement] {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(app, 5)
  func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }
  func text(_ element: AXUIElement, _ name: String) -> String {
    guard let value = attribute(element, name) else { return "" }
    return (value as? String) ?? "\(value)"
  }
  var found: [SpokenElement] = []
  func visit(_ element: AXUIElement, depth: Int) {
    guard depth < 80 else { return }
    found.append(
      SpokenElement(
        role: text(element, kAXRoleAttribute), subrole: text(element, kAXSubroleAttribute),
        label: text(element, kAXDescriptionAttribute), title: text(element, kAXTitleAttribute),
        value: text(element, kAXValueAttribute),
        placeholder: text(element, kAXPlaceholderValueAttribute),
        identifier: text(element, kAXIdentifierAttribute),
        linkedTitle: attribute(element, kAXTitleUIElementAttribute).map {
          CFGetTypeID($0) == AXUIElementGetTypeID()
            ? text(unsafeBitCast($0, to: AXUIElement.self), kAXValueAttribute) : ""
        } ?? ""))
    for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
      visit(child, depth: depth + 1)
    }
  }
  var windows: CFTypeRef?
  let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
  if status != .success { print("A11Y windows attribute failed: \(status.rawValue)") }
  // Only this test's window, so a window left over from another test can't count.
  for window in (windows as? [AXUIElement]) ?? [] where text(window, kAXIdentifierAttribute) == windowIdentifier {
    visit(window, depth: 0)
  }
  return found
}

/// An element's Accessibility property read in-process through its Objective-C getter (such
/// as `accessibilityLabel`), which is how SwiftUI's elements answer.
@MainActor
func inProcessProperty(_ element: NSObject, _ getter: String) -> Any? {
  let selector = Selector(getter)
  guard element.responds(to: selector) else { return nil }
  return element.perform(selector)?.takeUnretainedValue()
}

/// The first element with this label or title, outside lists.
@MainActor
func inProcessElement(in window: NSWindow, named name: String) -> NSObject? {
  func find(_ element: NSObject, depth: Int) -> NSObject? {
    guard depth < 80 else { return nil }
    if ["accessibilityLabel", "accessibilityTitle"].contains(where: {
      inProcessText(element, $0) == name
    }) {
      return element
    }
    let children = inProcessProperty(element, "accessibilityChildren") as? [NSObject] ?? []
    return children.lazy.compactMap { find($0, depth: depth + 1) }.first
  }
  return find(window, depth: 0)
}

/// Presses an element as VoiceOver does.
@MainActor
func pressInProcess(_ element: NSObject) -> Bool {
  let press = Selector(("accessibilityPerformPress"))
  guard element.responds(to: press), let method = element.method(for: press) else { return false }
  typealias Press = @convention(c) (NSObject, Selector) -> Bool
  return unsafeBitCast(method, to: Press.self)(element, press)
}

@MainActor
private func inProcessText(_ element: NSObject, _ getter: String) -> String {
  guard let value = inProcessProperty(element, getter) else { return "" }
  return (value as? String) ?? (value as? NSAttributedString)?.string ?? "\(value)"
}

/// The same reading as `accessibilityTree`, taken in-process on the main thread from the
/// window's own Accessibility objects. Reading this process's UI through the system API runs
/// AppKit and SwiftUI code in the reading thread, which crashes now and then; the screenshot
/// captures read this way instead.
@MainActor
func inProcessAccessibilityTree(of window: NSWindow) -> [SpokenElement] {
  var found: [SpokenElement] = []
  func visit(_ element: NSObject, depth: Int) {
    guard depth < 80 else { return }
    let linked = inProcessProperty(element, "accessibilityTitleUIElement") as? NSObject
    found.append(
      SpokenElement(
        role: inProcessText(element, "accessibilityRole"),
        subrole: inProcessText(element, "accessibilitySubrole"),
        label: inProcessText(element, "accessibilityLabel"),
        title: inProcessText(element, "accessibilityTitle"),
        value: inProcessText(element, "accessibilityValue"),
        placeholder: inProcessText(element, "accessibilityPlaceholderValue"),
        identifier: inProcessText(element, "accessibilityIdentifier"),
        linkedTitle: linked.map { inProcessText($0, "accessibilityValue") } ?? ""))
    // The title bar's close, minimise and zoom button cells have no children worth reading,
    // and on macOS 27 the zoom cell throws when asked for them.
    let className = NSStringFromClass(type(of: element))
    let isTitleBarButtonCell = className.hasPrefix("_NSTheme") && className.hasSuffix("WidgetCell")
    let children = isTitleBarButtonCell ? [] : inProcessProperty(element, "accessibilityChildren") as? [NSObject] ?? []
    for child in children {
      visit(child, depth: depth + 1)
    }
    // A list's rows are made on demand and aren't among its children here; read the rows
    // on screen.
    if let table = element as? NSTableView {
      let rows = table.rows(in: table.visibleRect)
      for row in rows.location..<(rows.location + rows.length) {
        if let rowView = table.rowView(atRow: row, makeIfNecessary: false) {
          visit(rowView, depth: depth + 1)
        }
      }
    }
  }
  visit(window, depth: 0)
  return found
}

/// The root view in a window with the synthetic demo ledger open on one screen.
@MainActor
final class MountedRoot {
  /// The calendar day Upcoming is made for in tests: the demo rent rule (the 3rd of each month
  /// from 3 Nov 2026) is then overdue on 3 Nov and due on 3 Dec.
  nonisolated static let fixedToday = try! SourceLocalDate(year: 2026, month: 11, day: 20)
  let window: NSWindow
  /// The test's own folder: the ledger, its SQLite files and the widget store.
  let directory: URL
  private let suite: String
  let identifier = "a11y-window-\(UUID().uuidString)"
  /// Set when an Accessibility read ran out of time; its reader thread may still be running.
  private(set) var readTimedOut = false
  /// The empty-ledger prompt is showing instead of the screen.
  private(set) var showsNoLedgerPrompt = false
  /// Read the Accessibility tree in-process on the main thread (see
  /// `inProcessAccessibilityTree`) instead of through the system API from another thread.
  /// Only the captures use this, to check what is on screen. It is not evidence of what
  /// VoiceOver hears: the VoiceOver label checks keep the default (false) and go through the
  /// real Accessibility API.
  let readsInProcess: Bool

  /// `withLedger: false` shows the empty state; `appLock` lets a test show the lock screen.
  init(
    showing destination: AppDestination, withLedger: Bool = true, appLock: LedgerAppLock? = nil,
    size: NSSize = NSSize(width: 1100, height: 900), appWindow: Bool = false,
    readsInProcess: Bool = false, prepareLedger: ((URL) throws -> Void)? = nil,
    appearance: LedgerProductSettings.Appearance = .system,
    columns: NavigationSplitViewVisibility = .automatic,
    settings: LedgerProductSettings? = nil
  ) async throws {
    self.readsInProcess = readsInProcess
    Self.launchOnce()
    // The Transactions inspector remembers its state in the standard defaults; every mount
    // starts undecided, so it picks its default by width as on a first launch.
    UserDefaults.standard.removeObject(forKey: LedgerBrowseList.inspectorDefaultsKey)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "a11y-\(UUID().uuidString)")
    self.directory = directory
    var mounted = false
    defer { if !mounted { try? FileManager.default.removeItem(at: directory) } }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let ledger = directory.appendingPathComponent("Demo Household.sqlite")
    if withLedger {
      try LedgerDemoTour.makeDemoLedger(at: ledger)
      try prepareLedger?(ledger)
    }
    suite = "LedgerAtlasMacUITests.a11y.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let bookmarks = SecurityScopedBookmarkStore(
      defaults: defaults, makeBookmark: { Data($0.path.utf8) },
      resolveBookmark: { URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)) })
    if withLedger { try bookmarks.save(ledger, for: .canonicalLedger) }
    let lock =
      appLock ?? LedgerAppLock(reader: { _ in nil }, writer: { _, _ in }, kdfIterations: 1_000)
    let root = LedgerAtlasRootView(
      initialSelection: destination, appLock: lock,
      productSettings: settings ?? .init(appearance: appearance, startScreen: destination),
      bookmarkStore: bookmarks,
      // A widget store in the test folder, as the app has its App Group container. Without
      // one every screen reports "Widget status could not be published".
      widgetProjectionPublisher: RedactedWidgetProjectionPublisher(
        store: .init(containerURL: directory)),
      scopeStarter: { _ in true }, scopeStopper: { _ in },
      // Upcoming (#171) is made for a fixed day, so what the screens say doesn't change daily.
      initialColumnVisibility: columns, today: { MountedRoot.fixedToday })
    // `appWindow` builds the window the way the app's WindowGroup does (full-size content
    // under a hosting controller), so the detail column starts beside the sidebar instead of
    // under it. Captures need that; the Accessibility checks don't.
    window = FullSizeTestWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: appWindow
        ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        : [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.setAccessibilityIdentifier(identifier)
    if appWindow {
      window.contentViewController = NSHostingController(rootView: root)
      window.setContentSize(size)
    } else {
      window.contentView = NSHostingView(rootView: root)
    }
    window.makeKeyAndOrderFront(nil)
    mounted = true
    do { try await settle() } catch { close(); throw error }
  }

  /// Waits for the ledger to open and the screen to settle.
  func settle() async throws {
    var previous = -1
    // Opening the ledger doesn't use up the attempts: a busy Mac can take longer than the screen
    // needs to settle, and the opening screen holds still too.
    var (attempts, openings) = (0, 0)
    while attempts < 30, openings < 150 {
      try await Task.sleep(for: .milliseconds(200))
      window.contentView?.layoutSubtreeIfNeeded()
      // Waiting reads in-process whatever the test reads with: a whole-window system read every
      // 200 ms made AppKit lay out from the reader thread and stop the runner's main run loop,
      // until a run ended early (runs 42196159643 and #177's).
      let elements = inProcessElements()
      if readTimedOut { break }
      if elements.contains(where: {
        $0.spokenName == "Opening ledger" || $0.spokenName.hasPrefix("Opening “")
          || $0.value.hasPrefix("Opening “")
      }) {
        openings += 1
        previous = -1
        continue
      }
      attempts += 1
      // Keep waiting while the saved ledger is still opening.
      // The empty-ledger prompt's title is exactly "Open a ledger".
      showsNoLedgerPrompt = elements.contains {
        $0.spokenName == "Open a ledger" || $0.value == "Open a ledger"
      }
      if elements.count == previous, elements.count > 5, !showsNoLedgerPrompt { break }
      previous = elements.count
    }
  }

  /// Types into the Search screen's field, and waits for what it finds.
  func search(for text: String) async throws {
    func find(_ view: NSView) -> NSTextField? {
      if let field = view as? NSTextField, field.isEditable { return field }
      return view.subviews.lazy.compactMap(find).first
    }
    let field = try #require(window.contentView.flatMap(find), "Search has no field to type in")
    #expect(window.makeFirstResponder(field))
    field.currentEditor()?.insertText(text)
    // The answer to a question waits for a pause in the typing.
    pump(1)
    try await settle()
  }

  /// Sends one key press to the window, as the keyboard would.
  func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      guard
        let event = NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: modifiers,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: characters, charactersIgnoringModifiers: characters,
          isARepeat: false, keyCode: keyCode)
      else { continue }
      window.sendEvent(event)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
  }

  /// The leftmost list in the window: the screen sidebar.
  func sidebarList() -> NSTableView? {
    func lists(in view: NSView) -> [NSTableView] {
      ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(lists)
    }
    guard let content = window.contentView else { return nil }
    return lists(in: content).min {
      $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
    }
  }

  /// The test runner never finishes launching an app, so the Accessibility server that answers
  /// VoiceOver isn't registered yet. Do it once.
  private static var launched = false
  private static func launchOnce() {
    guard !launched else { return }
    launched = true
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.finishLaunching()
    keepTestRunLoopAlive()
  }

  nonisolated(unsafe) private static var loopDepth = 0
  /// How many times the test runner's run of the main loop was stopped and run again.
  nonisolated(unsafe) static var runLoopRestarts = 0

  /// The test process lives inside the test runner's own run of the main run loop, and that
  /// run should never end: when the tests finish, the runner calls exit() itself. macOS ends it
  /// all the same. When the window server sends an event, AppKit's event thread stops the main
  /// run loop, so that an app waiting for its next event wakes up (HIToolbox `SignalMainThread`,
  /// traced for #151). An app runs its loop inside `NSApplication.run`, which waits again; the
  /// test runner calls `CFRunLoopRun` once and then ends the process with status 0.
  /// So this does what an app does: it watches the main run loop, and once the runner's own run
  /// ends it takes over and runs the loop again each time it is stopped. Nested runs are counted
  /// and left alone. The runner's run was entered before this observer existed, so it sits at -1;
  /// that holds because `launchOnce` first runs from a test body, inside the runner's own run.
  private static func keepTestRunLoopAlive() {
    let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) {
      observer, activity in
      if activity == .entry {
        loopDepth += 1
        return
      }
      loopDepth -= 1
      guard loopDepth < 0 else { return }
      CFRunLoopObserverInvalidate(observer)
      print("CAPTURE the test runner's run of the main loop was stopped; running it from here on")
      while true {
        runLoopRestarts += 1
        CFRunLoopRun()
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  func close() {
    // A forced appearance (the `appearance:` parameter) must not leak into later tests.
    NSApplication.shared.appearance = nil
    window.orderOut(nil)
    autoreleasepool {
      window.contentViewController = nil
      window.contentView = nil
      window.close()
    }
    UserDefaults.standard.removePersistentDomain(forName: suite)
    // SwiftUI may release the open ledger a little later; unlinking its file first is fine
    // since #150 keeps the pinned file's name alive until the connection closes.
    try? FileManager.default.removeItem(at: directory)
  }


  /// Every element in this window's tree, read the way VoiceOver reads it.
  /// The test runner doesn't run the main run loop, and the app answers Accessibility requests
  /// there, so pump it until the background read finishes.
  func accessibilityElements() -> [SpokenElement] {
    readsInProcess ? inProcessElements() : systemAccessibilityElements()
  }

  /// The window's tree read in-process on the main thread.
  private func inProcessElements() -> [SpokenElement] {
    // SwiftUI only builds its accessibility elements once an Accessibility client has asked
    // for them. Run alone, nothing else in the process has, and the in-process tree is
    // just the window title; so ask once through the system API first.
    if !Self.systemReadDone {
      Self.systemReadDone = true
      _ = systemAccessibilityElements()
    }
    return inProcessAccessibilityTree(of: window)
  }

  nonisolated(unsafe) private static var systemReadDone = false

  /// What VoiceOver says for each list row in this window: the row's own text plus the text
  /// of everything inside it, read through the system Accessibility API.
  /// `lists` is how many lists have rows to read, the sidebar included.
  func accessibilityRows() -> (texts: [String], lists: Int) {
    let pid = ProcessInfo.processInfo.processIdentifier
    let result = RowsBox()
    let identifier = identifier
    Thread.detachNewThread {
      let read = accessibilityRowTexts(of: pid, windowIdentifier: identifier)
      result.finish(read.texts, lists: read.lists)
    }
    let deadline = Date().addingTimeInterval(20)
    while !result.isDone, Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    if !result.isDone { readTimedOut = true }
    return (result.rows, result.lists)
  }

  /// The element the system Accessibility API reports as focused (what VoiceOver follows): its
  /// name, and its frame in AppKit screen coordinates. Read off the main thread.
  func systemFocus() -> (name: String, frame: NSRect?) {
    let pid = ProcessInfo.processInfo.processIdentifier
    let result = RowsBox()
    Thread.detachNewThread {
      result.finish(accessibilityFocus(of: pid))
    }
    let deadline = Date().addingTimeInterval(10)
    while !result.isDone, Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    if !result.isDone { readTimedOut = true }
    let parts = result.rows
    guard parts.count == 5, let x = Double(parts[1]), let y = Double(parts[2]), let w = Double(parts[3]),
      let h = Double(parts[4])
    else { return (parts.first ?? "", nil) }
    // The system API measures from the top of the main screen; AppKit from the bottom.
    let screenHeight = NSScreen.screens.first?.frame.height ?? 0
    return (parts[0], NSRect(x: x, y: screenHeight - y - h, width: w, height: h))
  }

  private func systemAccessibilityElements() -> [SpokenElement] {
    let pid = ProcessInfo.processInfo.processIdentifier
    let result = TreeBox()
    let identifier = identifier
    Thread.detachNewThread {
      result.finish(accessibilityTree(of: pid, windowIdentifier: identifier))
    }
    let deadline = Date().addingTimeInterval(20)
    while !result.isDone, Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    if !result.isDone { readTimedOut = true }
    return result.elements
  }
}

/// Hands the row texts from the reader thread back to the main thread.
final class RowsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  private var found: [String] = []
  private var listCount = 0
  var isDone: Bool { lock.withLock { done } }
  var rows: [String] { lock.withLock { found } }
  /// How many lists the rows came from.
  var lists: Int { lock.withLock { listCount } }
  func finish(_ rows: [String], lists: Int = 0) {
    lock.withLock {
      found = rows
      listCount = lists
      done = true
    }
  }
}

/// Each AXRow in the window, as the text VoiceOver can read from it and its descendants.
func accessibilityRowTexts(of pid: pid_t, windowIdentifier: String) -> (texts: [String], lists: Int) {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(app, 5)
  func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }
  func text(_ element: AXUIElement, _ name: String) -> String {
    guard let value = attribute(element, name) else { return "" }
    return (value as? String) ?? ""
  }
  func children(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
  }
  func spoken(_ element: AXUIElement, depth: Int) -> String {
    guard depth < 20 else { return "" }
    let own = [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute]
      .map { text(element, $0) }.filter { !$0.isEmpty }
    return (own + children(element).map { spoken($0, depth: depth + 1) })
      .filter { !$0.isEmpty }.joined(separator: " ")
  }
  var rows: [String] = []
  var lists = 0
  func visit(_ element: AXUIElement, depth: Int) {
    guard depth < 80 else { return }
    let role = text(element, kAXRoleAttribute)
    // A row scrolled out of view has empty cells until it comes back into view (VoiceOver
    // scrolls it there first), so a list's rows are read as the list shows them.
    if role == kAXTableRole || role == kAXOutlineRole,
      let visible = attribute(element, kAXVisibleRowsAttribute) as? [AXUIElement], !visible.isEmpty
    {
      rows += visible.map { spoken($0, depth: 0) }
      lists += 1
      return
    }
    if role == kAXRowRole {
      rows.append(spoken(element, depth: 0))
      return
    }
    for child in children(element) { visit(child, depth: depth + 1) }
  }
  var windows: CFTypeRef?
  AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
  for window in (windows as? [AXUIElement]) ?? [] where text(window, kAXIdentifierAttribute) == windowIdentifier {
    visit(window, depth: 0)
  }
  return (rows, lists)
}

/// What VoiceOver names the focused element: its description or title, else the label next to it.
/// The focused element's name (its description or title, else the label next to it) and its
/// frame, as [name, x, y, width, height] in the system's top-left screen coordinates.
func accessibilityFocus(of pid: pid_t) -> [String] {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(app, 5)
  func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }
  func name(_ element: AXUIElement) -> String? {
    [kAXDescriptionAttribute, kAXTitleAttribute]
      .compactMap { attribute(element, $0) as? String }
      .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
  }
  func axElement(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
  }
  func frame(_ element: AXUIElement) -> CGRect? {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let position = attribute(element, kAXPositionAttribute), let extent = attribute(element, kAXSizeAttribute),
      CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
      AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
      AXValueGetValue(unsafeDowncast(extent, to: AXValue.self), .cgSize, &size)
    else { return nil }
    return CGRect(origin: origin, size: size)
  }
  guard let element = axElement(attribute(app, kAXFocusedUIElementAttribute)) else { return [""] }
  var spoken = name(element) ?? ""
  if spoken.isEmpty, let labelElement = axElement(attribute(element, kAXTitleUIElementAttribute)) {
    spoken = name(labelElement) ?? (attribute(labelElement, kAXValueAttribute) as? String) ?? ""
  }
  // A focused wrapper (a SwiftUI button's group, say) is read by what is inside it, as
  // VoiceOver does: the first named descendant, breadth first.
  if spoken.isEmpty {
    var queue = (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    var looked = 0
    while !queue.isEmpty, looked < 40, spoken.isEmpty {
      let child = queue.removeFirst()
      looked += 1
      spoken = name(child) ?? ""
      queue += (attribute(child, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
  }
  guard let box = frame(element) else { return [spoken] }
  return [spoken] + [box.minX, box.minY, box.width, box.height].map { String(Double($0)) }
}

/// Hands the tree from the reader thread back to the main thread.
final class TreeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  private var found: [SpokenElement] = []
  var isDone: Bool { lock.withLock { done } }
  var elements: [SpokenElement] { lock.withLock { found } }
  func finish(_ elements: [SpokenElement]) { lock.withLock { found = elements; done = true } }
}

/// CI runners have a small virtual display; keep the requested window size.
final class FullSizeTestWindow: NSWindow {
  /// The CI runner's test process never becomes the frontmost app, so its windows draw with
  /// the inactive look (grey title, toolbar and selection). The design-review captures set
  /// this so the window draws as the key, main window a person sees in use.
  nonisolated(unsafe) static var drawsAsActive = false

  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }

  // Nonisolated, and reaching NSWindow's own answer without a main-actor hop: from macOS 27
  // AppKit asks these from a background thread while SwiftUI updates a hosted view's
  // appearance, and a main-actor override traps there (Swift 6 checks the thread).
  nonisolated override var isKeyWindow: Bool {
    Self.drawsAsActive || windowAnswer(#selector(getter: NSWindow.isKeyWindow))
  }
  nonisolated override var isMainWindow: Bool {
    Self.drawsAsActive || windowAnswer(#selector(getter: NSWindow.isMainWindow))
  }

  /// What plain `NSWindow` answers for a Bool getter, called the way AppKit itself would.
  private nonisolated func windowAnswer(_ getter: Selector) -> Bool {
    // `ObjCBool`, because Objective-C's BOOL is a signed char on Intel, not a Swift `Bool`.
    typealias Getter = @convention(c) (AnyObject, Selector) -> ObjCBool
    guard let implementation = class_getMethodImplementation(NSWindow.self, getter) else { return false }
    return unsafeBitCast(implementation, to: Getter.self)(self, getter).boolValue
  }
}

/// Reduce Motion: every animation in the app goes through `MotionPolicy`, which drops it when
/// Reduce Motion is on (`MotionPolicyTests`). A new animation added without it fails here.
@Test func everyAnimationInTheAppGoesThroughMotionPolicy() throws {
  let sources = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources")
  let animationAPIs = [
    "withAnimation", ".animation(", ".transition(", "repeatForever", ".symbolEffect(",
    ".contentTransition(", "matchedGeometryEffect", ".phaseAnimator", ".keyframeAnimator",
  ]
  var checked = 0
  var offenders: [String] = []
  let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
  while let file = files?.nextObject() as? URL {
    guard file.pathExtension == "swift", file.lastPathComponent != "MotionPolicy.swift" else {
      continue
    }
    let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
    for (index, line) in lines.enumerated()
    where animationAPIs.contains(where: codePart(of: line).contains) {
      checked += 1
      // The animation value must come from MotionPolicy on the same or the next two lines.
      let window = lines[index..<min(index + 3, lines.count)].joined(separator: " ")
      if !window.contains("MotionPolicy.") {
        offenders.append("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
      }
    }
  }
  #expect(checked > 0, "no animations found; is the Sources path right?")
  #expect(offenders.isEmpty, "\(offenders)")
}
