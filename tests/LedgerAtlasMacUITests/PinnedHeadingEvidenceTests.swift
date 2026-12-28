import AppKit
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// For one run, to be removed before the merge (#327): prints what each repair of a pinned
/// heading does alone, and what macOS does with none. The switch is shared by the process, so
/// this needs `--no-parallel`, as CI runs the tests.
@MainActor
@Test func pinnedHeadingRepairsMeasured() async throws {
  let all = PinnedHeadingKeeper.repairs
  defer { PinnedHeadingKeeper.repairs = all }
  let modes: [(String, [PinnedHeadingKeeper.Repair])] = [
    ("none", []), ("chooseAnew", [.chooseAnew]), ("comeBackInSteps", [.comeBackInSteps]),
    ("both", all),
  ]
  for (name, repairs) in modes {
    PinnedHeadingKeeper.repairs = repairs
    // A window of its own, so that row heights are still estimates and no old heading is left.
    let mounted = try await MountedRoot(
      showing: .ledger, size: NSSize(width: 1_024, height: 680), appWindow: true,
      readsInProcess: true)
    defer { mounted.close() }
    let list = try #require(mainTable(in: mounted.window))
    try await Task.sleep(for: .milliseconds(500))
    try await measureHeadings(name, list, in: mounted)
  }
}

@MainActor
private func measureHeadings(
  _ name: String, _ list: NSTableView, in mounted: MountedRoot
) async throws {
  let scroll = try #require(list.enclosingScrollView)
  let clip = scroll.contentView
  func toTheTop() async throws {
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(300))
  }
  func press(_ key: String, _ character: Int, _ code: UInt16) async throws {
    mounted.press(String(UnicodeScalar(character)!), keyCode: code)
    for wait in [50, 150, 800] {
      try await Task.sleep(for: .milliseconds(wait))
      print(
        "HEADINGS \(name) \(key) +\(wait): y \(clip.bounds.minY) \(placeAtTop(of: list)) "
          + "wrong \(misplacedHeadings(in: list))")
    }
  }

  let headings = (1..<list.numberOfRows).filter { isHeading($0, in: list) }
  var jumps: [CGFloat] = []
  for heading in headings.dropFirst().prefix(4) {
    for gap in [CGFloat(18), 24, 30, 36] {
      try await toTheTop()
      let target = list.rect(ofRow: heading).minY - gap - scroll.contentInsets.top
      clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
      scroll.reflectScrolledClipView(clip)
      let before = placeAtTop(of: list)
      jumps.append(target)
      try await Task.sleep(for: .milliseconds(300))
      print(
        "HEADINGS \(name) row \(heading) gap \(gap) y \(target): \(before) -> "
          + "\(placeAtTop(of: list)) wrong \(misplacedHeadings(in: list))")
    }
  }

  // Which headings float while one day follows another.
  try await toTheTop()
  for step in 1...40 {
    try turnWheel(scroll, by: 12)
    try await Task.sleep(for: .milliseconds(40))
    let floating = drawnHeadings(in: list).filter(\.isFloating)
    let wrong = misplacedHeadings(in: list).count
    print("HEADINGS \(name) wheel \(step): \(floating) wrong \(wrong)")
  }

  // Where the keys leave the list, to see whether a repair cuts an animation short.
  try await toTheTop()
  #expect(mounted.window.makeFirstResponder(list))
  try await press("page down", NSPageDownFunctionKey, 121)
  try await press("page down again", NSPageDownFunctionKey, 121)
  try await press("end", NSEndFunctionKey, 119)

  // And with a repair waiting: Page Down in the same turn as each of those jumps. Read beside
  // the "none" lines above, which say which jumps go wrong.
  for target in jumps {
    try await toTheTop()
    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
    scroll.reflectScrolledClipView(clip)
    try await press("jump to \(target), page down", NSPageDownFunctionKey, 121)
  }
}
