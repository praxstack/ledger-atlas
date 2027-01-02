// Lists what is in the windows of a running app, or uses one of its controls, through macOS's
// accessibility interface: the same names VoiceOver reads. For scripts/ci/ledger-upgrade-walk.py.
//
// usage: window-reader PROCESS list | names
//        window-reader PROCESS press LABEL          a button
//        window-reader PROCESS focus LABEL          a text field, for typing into
//        window-reader PROCESS choose LABEL ITEM    an item of a pop-up button or menu button
//        window-reader PROCESS click TEXT           the middle of the first element with that text
//        window-reader PROCESS prompt               the password field of macOS's keychain question
import AppKit
import ApplicationServices

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func text(_ element: AXUIElement, _ name: String) -> String? {
  let value = attribute(element, name)
  let text = (value as? NSAttributedString)?.string ?? value as? String
  return text?.isEmpty == false ? text : nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
  attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

/// Every name an element goes by. A button without one is called what is written in it.
func names(_ element: AXUIElement, role: String) -> [String] {
  let own = [
    kAXTitleAttribute, kAXDescriptionAttribute, "AXAttributedDescription", kAXValueAttribute,
  ].compactMap { text(element, $0) }
  guard own.isEmpty, role == kAXButtonRole else { return own }
  return children(element).flatMap {
    names($0, role: text($0, kAXRoleAttribute) ?? "")
  }
}

func plain(_ name: String) -> String {
  name.replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { exit(64) }
guard AXIsProcessTrusted() else {
  print("window-reader: macOS does not let this process read other apps' windows")
  exit(77)
}
let bundled = NSWorkspace.shared.runningApplications.filter {
  $0.executableURL?.lastPathComponent == arguments[1]
}
guard let app = bundled.first else { exit(0) }
let root = AXUIElementCreateApplication(app.processIdentifier)
AXUIElementSetMessagingTimeout(root, 5)
let wanted = arguments.count > 3 ? plain(arguments[3]) : nil

/// Everything in the app's windows, each element with its names, in the order VoiceOver meets it.
func everything(under root: AXUIElement) -> [(element: AXUIElement, role: String, names: [String])] {
  var found: [(element: AXUIElement, role: String, names: [String])] = []
  func walk(_ element: AXUIElement, depth: Int) {
    let role = text(element, kAXRoleAttribute) ?? "?"
    found.append((element, role, names(element, role: role)))
    guard depth < 60 else { return }
    for child in children(element) { walk(child, depth: depth + 1) }
  }
  walk(root, depth: 0)
  return found
}

/// What a person can use now: only the sheet, in a window that has one.
func inReach() -> [(element: AXUIElement, role: String, names: [String])] {
  windows.flatMap { window in
    let all = everything(under: window)
    guard let sheet = all.last(where: { $0.role == kAXSheetRole }) else { return all }
    return everything(under: sheet.element)
  }
}

func frame(_ element: AXUIElement) -> CGRect? {
  var place = CGPoint.zero
  var size = CGSize.zero
  guard let first = attribute(element, kAXPositionAttribute),
    let second = attribute(element, kAXSizeAttribute),
    AXValueGetValue(first as! AXValue, .cgPoint, &place),
    AXValueGetValue(second as! AXValue, .cgSize, &size)
  else { return nil }
  return CGRect(origin: place, size: size)
}

/// A control by its name. A form may keep the name beside the control, so a text on the same line
/// to its left counts too.
func control(_ roles: Set<String>, called wanted: String) -> AXUIElement? {
  let all = inReach()
  let controls = all.filter { roles.contains($0.role) }
  func title(_ element: AXUIElement) -> String? {
    guard let label = attribute(element, kAXTitleUIElementAttribute) else { return nil }
    return names(label as! AXUIElement, role: kAXStaticTextRole).first
  }
  if let found = controls.first(where: {
    let own = [title($0.element), text($0.element, kAXPlaceholderValueAttribute)].compactMap { $0 }
    // A field with a label of its own inside a labelled row goes by both, with a comma between.
    return ($0.names + own).contains { plain($0) == wanted || plain($0).hasSuffix(", " + wanted) }
  }) {
    return found.element
  }
  for label in all where label.role == kAXStaticTextRole && label.names.contains(where: { plain($0) == wanted }) {
    guard let line = frame(label.element) else { continue }
    let beside = controls.compactMap { item in frame(item.element).map { (item.element, $0) } }
      .filter { abs($0.1.midY - line.midY) < 14 && $0.1.minX > line.minX }
      .min { $0.1.minX < $1.1.minX }
    if let beside { return beside.0 }
  }
  return nil
}

/// Presses a button, or nothing. The name as it is written wins over the same without its dots.
func press(_ wanted: String, as written: String) {
  let buttons = inReach().filter { $0.role == kAXButtonRole }
  guard
    let button = buttons.first(where: { $0.names.contains(written) })
      ?? buttons.first(where: { $0.names.contains { plain($0) == wanted } })
  else { return }
  // An answer may not come before the question this opens is closed.
  let result = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
  print("pressed \(wanted) \(result.rawValue)")
}

func choose(_ item: String, from name: String) {
  guard let menu = control([kAXPopUpButtonRole, kAXMenuButtonRole], called: name) else { return }
  // No answer comes while the menu is open, so this may end at the time limit.
  AXUIElementPerformAction(menu, kAXPressAction as CFString)
  for _ in 0..<20 {
    let items = (everything(under: menu) + children(root).flatMap { everything(under: $0) })
      .filter { $0.role == kAXMenuItemRole }
    if let found = items.first(where: { $0.names.contains { plain($0) == item } }) {
      let result = AXUIElementPerformAction(found.element, kAXPressAction as CFString)
      print("chose \(item) \(result.rawValue)")
      return
    }
    usleep(200_000)
  }
  let offered = everything(under: menu).filter { $0.role == kAXMenuItemRole }.flatMap(\.names)
  print("\(name) offers \(offered.joined(separator: ", "))")
}

func click(at place: CGPoint) {
  for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: place, mouseButton: .left)?
      .post(tap: .cghidEventTap)
    usleep(80_000)
  }
}

func click(_ wanted: String) {
  let all = inReach()
  guard let found = all.first(where: { $0.names.contains { $0.contains(wanted) } }),
    let place = frame(found.element)
  else { return }
  let middle = CGPoint(x: place.midX, y: place.midY)
  click(at: middle)
  print("clicked \(wanted) at \(Int(middle.x)), \(Int(middle.y))")
}

/// macOS draws its question in a process whose controls no other may read, so the field is found by
/// its place in the window: 75 points above the lower edge, right of the middle.
func prompt() {
  let shown =
    CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
  for window in shown where window[kCGWindowOwnerName as String] as? String == "SecurityAgent" {
    guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
      let place = CGRect(dictionaryRepresentation: bounds), place.width > 300, place.height > 100
    else { continue }
    click(at: CGPoint(x: place.minX + place.width * 2 / 3, y: place.maxY - 75))
    print("asked in \(Int(place.minX)), \(Int(place.minY)), \(Int(place.width)) by \(Int(place.height))")
    return
  }
}

let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
switch (arguments[2], wanted) {
case ("prompt", _): prompt()
case ("press", let wanted?): press(wanted, as: arguments[3])
case ("click", let wanted?): click(wanted)
case ("choose", let wanted?) where arguments.count > 4: choose(plain(arguments[4]), from: wanted)
case ("focus", let wanted?):
  guard let field = control([kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole], called: wanted)
  else { break }
  let result = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
  print("focused \(wanted) \(result.rawValue)")
case ("list", _), ("names", _):
  for (element, role, found) in windows.flatMap({ everything(under: $0) }) {
    if arguments[2] == "names", role == kAXButtonRole || role == "AXHeading" {
      var all: CFArray?
      AXUIElementCopyAttributeNames(element, &all)
      print("\(role) has \((all as? [String] ?? []).joined(separator: " "))")
    }
    if !found.isEmpty || role == kAXWindowRole {
      let line = found.joined(separator: " | ").replacingOccurrences(of: "\n", with: " ")
      print("\(role)\t\(line)")
    }
  }
default: exit(64)
}
