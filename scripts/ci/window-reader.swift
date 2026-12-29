// Lists what is in the windows of a running app, or presses one of its buttons, through macOS's
// accessibility interface: the same names VoiceOver reads. For scripts/ci/ledger-upgrade-walk.py.
//
// usage: window-reader PROCESS list | names | press LABEL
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

func walk(_ element: AXUIElement, depth: Int) {
  let role = text(element, kAXRoleAttribute) ?? "?"
  let found = names(element, role: role)
  if arguments[2] == "press" {
    if role == kAXButtonRole, found.contains(where: { plain($0) == wanted }) {
      // An answer may not come before the question this opens is closed.
      let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
      print("pressed \(wanted ?? "") \(result.rawValue)")
      exit(0)
    }
  } else {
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
  guard depth < 60 else { return }
  for child in children(element) { walk(child, depth: depth + 1) }
}

for window in attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? [] { walk(window, depth: 0) }
