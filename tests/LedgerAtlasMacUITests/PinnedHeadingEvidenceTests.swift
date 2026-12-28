import AppKit
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// For one run, to be removed before the merge (#327): prints what each repair of a pinned
/// heading does alone, and what macOS does with none.
@MainActor
@Test func pinnedHeadingRepairsMeasured() async throws {
  let mounted = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 1_024, height: 680), appWindow: true,
    readsInProcess: true)
  let all = PinnedHeadingKeeper.repairs
  defer {
    PinnedHeadingKeeper.repairs = all
    mounted.close()
  }
  let list = try #require(mainTable(in: mounted.window))
  let scroll = try #require(list.enclosingScrollView)
  let clip = scroll.contentView
  try await Task.sleep(for: .milliseconds(500))
  let modes: [(String, [PinnedHeadingKeeper.Repair])] = [
    ("none", []), ("chooseAnew", [.chooseAnew]), ("comeBackInSteps", [.comeBackInSteps]),
    ("both", all),
  ]
  for (name, repairs) in modes {
    PinnedHeadingKeeper.repairs = repairs
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(300))
    // Which headings float while one day follows another.
    for step in 1...40 {
      try turnWheel(scroll, by: 12)
      try await Task.sleep(for: .milliseconds(40))
      let floating = drawnHeadings(in: list).filter(\.isFloating)
      print(
        "HEADINGS \(name) wheel \(step): \(floating) wrong \(misplacedHeadings(in: list).count)")
    }
    let headings = (1..<list.numberOfRows).filter { isHeading($0, in: list) }
    for heading in headings.dropFirst().prefix(4) {
      for gap in [CGFloat(18), 24, 30, 36] {
        jump(scroll, to: 0)
        try await Task.sleep(for: .milliseconds(200))
        let target = list.rect(ofRow: heading).minY - gap - scroll.contentInsets.top
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
        scroll.reflectScrolledClipView(clip)
        let before = placeAtTop(of: list)
        try await Task.sleep(for: .milliseconds(300))
        print(
          "HEADINGS \(name) row \(heading) gap \(gap): \(before) -> \(placeAtTop(of: list)) "
            + "wrong \(misplacedHeadings(in: list))")
      }
    }
    // Where the keys leave the list, to see whether a repair cuts an animation short.
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(300))
    #expect(mounted.window.makeFirstResponder(list))
    let keys: [(String, Int, UInt16)] = [
      ("page down", NSPageDownFunctionKey, 121), ("page down", NSPageDownFunctionKey, 121),
      ("end", NSEndFunctionKey, 119),
    ]
    for (key, character, code) in keys {
      mounted.press(String(UnicodeScalar(character)!), keyCode: code)
      for wait in [50, 150, 800] {
        try await Task.sleep(for: .milliseconds(wait))
        print(
          "HEADINGS \(name) \(key) +\(wait): y \(clip.bounds.minY) "
            + "wrong \(misplacedHeadings(in: list))")
      }
    }
  }
}
