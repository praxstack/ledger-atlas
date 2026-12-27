import Foundation
import LedgerWeb
import Testing

@testable import LedgerAtlasMacUI

private let pages: LedgerWebPageSource = { _ in .unavailable(message: "test page") }

private func ledger(_ name: String) -> URL {
  URL(fileURLWithPath: "/tmp/ledger-atlas-portal-tests/\(name).sqlite")
}

/// True when the portal paired and served a page; false when nothing is listening.
private func answers(_ url: URL) async -> Bool {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.timeoutIntervalForRequest = 2
  guard let (_, response) = try? await URLSession(configuration: configuration).data(from: url)
  else { return false }
  return (response as? HTTPURLResponse)?.statusCode == 200
}

@MainActor
@Test func portalStopsWhenTheAppLocksAndCannotStartWhileLocked() async throws {
  let controller = LedgerPortalController(portal: LedgerWebPortal(idleTimeout: 60))
  defer { controller.stop() }
  let url = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)
  #expect(await answers(url))

  controller.lockDidChange(isLocked: true)
  #expect(controller.url == nil)
  #expect(controller.lastStopReason == .locked)
  #expect(!(await answers(url)))
  await #expect(throws: LedgerPortalController.Error.locked) {
    _ = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)
  }

  controller.lockDidChange(isLocked: false)
  let again = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)
  #expect(await answers(again))
}

/// #195: a lock or a stop while the listener is coming up ends the start, instead of leaving
/// "Starting…" on screen or a pairing link nothing answers.
@MainActor
@Test func lockingWhileThePortalStartsEndsTheStart() async throws {
  let controller = LedgerPortalController(portal: LedgerWebPortal(idleTimeout: 60))
  defer { controller.stop() }
  let start = Task { try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages) }
  // A start that failed at once is never seen starting; the check below then shows its own error
  // instead of this waiting forever.
  for _ in 0..<10_000 where !controller.isStarting { await Task.yield() }
  controller.lockDidChange(isLocked: true)
  await #expect(throws: LedgerPortalController.Error.locked) { _ = try await start.value }
  #expect(!controller.isRunning)

  // The next start isn't blocked by the one that was cut off.
  controller.lockDidChange(isLocked: false)
  let url = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)
  #expect(await answers(url))
}

@MainActor
@Test func portalStopsWhenADifferentLedgerOpensOrTheLedgerCloses() async throws {
  let controller = LedgerPortalController(portal: LedgerWebPortal(idleTimeout: 60))
  defer { controller.stop() }
  let url = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)

  controller.ledgerDidChange(to: URL(fileURLWithPath: "/tmp/ledger-atlas-portal-tests/./a.sqlite"))
  #expect(controller.isRunning)  // the same ledger, spelled differently
  controller.ledgerDidChange(to: ledger("b"))
  #expect(controller.url == nil)
  #expect(controller.lastStopReason == .ledgerChanged)
  #expect(!(await answers(url)))

  _ = try await controller.start(scope: .thisMac, ledger: ledger("b"), pages: pages)
  controller.ledgerDidChange(to: nil)
  #expect(controller.lastStopReason == .ledgerChanged)
  #expect(!controller.isRunning)
}

@MainActor
@Test func controllerNoticesWhenThePortalStopsOnItsOwn() async throws {
  let controller = LedgerPortalController(portal: LedgerWebPortal(idleTimeout: 1))
  defer { controller.stop() }
  _ = try await controller.start(scope: .thisMac, ledger: ledger("a"), pages: pages)
  for _ in 0..<50 where controller.isRunning {
    try await Task.sleep(for: .milliseconds(100))
  }
  #expect(!controller.isRunning)
  #expect(controller.lastStopReason == .stoppedByPortal)
}

@Test func stoppedPortalSaysWhyWithoutPrivateDetail() {
  #expect(LocalAccessSurface.stoppedText(.locked) == "View stopped because Ledger Atlas locked.")
  #expect(
    LocalAccessSurface.stoppedText(.ledgerChanged)
      == "View stopped because a different ledger opened.")
  #expect(LocalAccessSurface.stoppedText(nil) == "View is stopped.")
}

@Test func dailyReminderShowsOnlyFixedText() {
  let content = LedgerNotificationScheduler.reminderContent()
  #expect(content.title == "Ledger Atlas")
  #expect(content.body == "Review your Ledger Atlas activity.")
  #expect(content.subtitle.isEmpty)
  #expect(content.userInfo.isEmpty)
}
