import AppKit
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// For one run, to be removed before the merge (#327). Jumps through the app's list and through
/// two plain lists, and prints ("HEADINGS …") when macOS keeps an old heading and which of
/// several repairs puts the right one back. Needs `--no-parallel`, as CI runs the tests: the
/// keeper's switch is shared by the process.
@MainActor
@Test func pinnedHeadingRepairsMeasured() async throws {
  let all = PinnedHeadingKeeper.repairs
  defer { PinnedHeadingKeeper.repairs = all }

  PinnedHeadingKeeper.repairs = []
  for repair in HeadingRepair.allCases {
    let mounted = try await MountedRoot(
      showing: .ledger, size: NSSize(width: 1_024, height: 680), appWindow: true,
      readsInProcess: true)
    defer { mounted.close() }
    try await Task.sleep(for: .milliseconds(500))
    let list = try #require(mainTable(in: mounted.window))
    print("HEADINGS app: watched \(PinnedHeadingKeeper.isWatching(list)) \(type(of: list))")
    try await jumpThrough(list, "app", repair)
    if repair == .waitOnly { try await scrollAsAPersonDoes(list, in: mounted) }
  }
  for (name, hasBand) in [("plain", false), ("plain with band", true)] {
    let window = plainListWindow(hasBand: hasBand)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(500))
    try await jumpThrough(try #require(mainTable(in: window)), name, .waitOnly)
  }

  // The keeper itself, as the app has it.
  PinnedHeadingKeeper.repairs = all
  let mounted = try await MountedRoot(
    showing: .ledger, size: NSSize(width: 1_024, height: 680), appWindow: true,
    readsInProcess: true)
  defer { mounted.close() }
  try await Task.sleep(for: .milliseconds(500))
  try await jumpThrough(
    try #require(mainTable(in: mounted.window)), "app with keeper", .waitOnly)

  // Always red: the stress workflow keeps only a failed run's log, and this must not be merged.
  Issue.record("Measured. Remove this test before the merge.")
}

private enum HeadingRepair: CaseIterable {
  case waitOnly, floatOffAndOn, floatOffTurnOn, retile, heights, nudge, backSameTurn, backOverTurns
}

@MainActor
private func plainListWindow(hasBand: Bool) -> NSWindow {
  let root = List {
    ForEach(1..<18) { day in
      Section {
        Text("Row \(day)").frame(height: 40)
      } header: {
        if hasBand {
          HStack { Text("Day \(day)") }.ledgerPinnedHeader()
        } else {
          Text("Day \(day)")
        }
      }
    }
  }.scrollContentBackground(.hidden)
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 760, height: 440), styleMask: [.titled, .closable],
    backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentViewController = NSHostingController(rootView: root)
  window.setContentSize(NSSize(width: 760, height: 440))
  window.orderFrontRegardless()
  return window
}

@MainActor
private func move(_ scroll: NSScrollView, to y: CGFloat) {
  scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: y))
  scroll.reflectScrolledClipView(scroll.contentView)
}

@MainActor
private func jumpThrough(_ list: NSTableView, _ name: String, _ repair: HeadingRepair) async throws
{
  let scroll = try #require(list.enclosingScrollView)
  let headings = (1..<list.numberOfRows).filter { isHeading($0, in: list) }
  for heading in headings.dropFirst().prefix(4) {
    // Every distance where only macOS is watched, two of them for each repair.
    for gap in repair == .waitOnly ? [CGFloat(6), 18, 24, 30, 36, 60] : [18, 30] {
      jump(scroll, to: 0)
      try await Task.sleep(for: .milliseconds(200))
      let start = misplacedHeadings(in: list).count
      let target = list.rect(ofRow: heading).minY - gap - scroll.contentInsets.top
      move(scroll, to: target)
      try await Task.sleep(for: .milliseconds(200))
      let wrong = misplacedHeadings(in: list)
      let before = placeAtTop(of: list)
      if !wrong.isEmpty {
        try await apply(repair, to: list, scroll)
        try await Task.sleep(for: .milliseconds(200))
      }
      let left = misplacedHeadings(in: list)
      print(
        "HEADINGS \(name) | \(repair) | row \(heading) gap \(gap) | wrong at the top of the list "
          + "\(start), after the jump \(wrong.count), after the repair \(left.count) | \(before) "
          + "-> \(placeAtTop(of: list)) | \(wrong.last ?? "")")
    }
  }
}

@MainActor
private func apply(
  _ repair: HeadingRepair, to list: NSTableView, _ scroll: NSScrollView
) async throws {
  let place = scroll.contentView.bounds.minY
  let top = place + scroll.contentInsets.top + 1
  let current = (0..<list.numberOfRows).last {
    isHeading($0, in: list) && list.rect(ofRow: $0).minY <= top
  }
  let start = list.rect(ofRow: current ?? 0).minY - scroll.contentInsets.top
  switch repair {
  case .waitOnly: break
  case .floatOffAndOn:
    list.floatsGroupRows = false
    list.layoutSubtreeIfNeeded()
    list.floatsGroupRows = true
  case .floatOffTurnOn:
    list.floatsGroupRows = false
    try await Task.sleep(for: .milliseconds(20))
    list.floatsGroupRows = true
  case .retile: list.tile()
  case .heights:
    list.noteHeightOfRows(withIndexesChanged: IndexSet(0..<list.numberOfRows))
  case .nudge:
    move(scroll, to: place + 1)
    try await Task.sleep(for: .milliseconds(20))
    move(scroll, to: place)
  case .backSameTurn:
    move(scroll, to: start)
    list.layoutSubtreeIfNeeded()
    move(scroll, to: place)
  case .backOverTurns:
    move(scroll, to: start)
    try await Task.sleep(for: .milliseconds(20))
    move(scroll, to: place)
  }
}

/// What a person can do, with real events and nothing repaired.
@MainActor
private func scrollAsAPersonDoes(_ list: NSTableView, in mounted: MountedRoot) async throws {
  let scroll = try #require(list.enclosingScrollView)
  for size in [Int32(40), 90, 150, 215, 300, 420] {
    jump(scroll, to: 0)
    try await Task.sleep(for: .milliseconds(200))
    for turn in 1...8 {
      try turnWheel(scroll, by: size)
      try await Task.sleep(for: .milliseconds(150))
      let wrong = misplacedHeadings(in: list)
      print("HEADINGS person | wheel \(size) turn \(turn) | wrong \(wrong.count) \(wrong)")
    }
  }
  #expect(mounted.window.makeFirstResponder(list))
  let keys: [(String, Int, UInt16)] = [
    ("page down", NSPageDownFunctionKey, 121), ("page down", NSPageDownFunctionKey, 121),
    ("page up", NSPageUpFunctionKey, 116), ("end", NSEndFunctionKey, 119),
    ("home", NSHomeFunctionKey, 115),
  ]
  jump(scroll, to: 0)
  for (key, character, code) in keys {
    mounted.press(String(UnicodeScalar(character)!), keyCode: code)
    try await Task.sleep(for: .milliseconds(1_000))
    let wrong = misplacedHeadings(in: list)
    print("HEADINGS person | \(key) | y \(scroll.contentView.bounds.minY) wrong \(wrong)")
  }
}
