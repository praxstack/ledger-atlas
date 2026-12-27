import Foundation
import Testing

@testable import LedgerAtlasMacUI

@MainActor
@Test func intentBridgeQueuesOneTypedRequestAndNeverOverwritesIt() throws {
  _ = LedgerIntentBridge.consume()
  let request = LedgerIntentRequest(
    kind: .addExpense, amountLiteral: "12.34", note: "synthetic")
  try LedgerIntentBridge.enqueue(request)
  #expect(throws: LedgerIntentError.alreadyPending) {
    try LedgerIntentBridge.enqueue(.init(kind: .openBudgets))
  }
  #expect(LedgerIntentBridge.consume() == request)
  #expect(LedgerIntentBridge.consume() == nil)
}

@MainActor
@Test func expiredRequestsNeverJamTheQueue() throws {
  _ = LedgerIntentBridge.consume()
  let start: Int64 = 1_800_000_000_000
  let old = LedgerIntentRequest(kind: .addExpense, createdAtMilliseconds: start)
  try LedgerIntentBridge.enqueue(old, now: start)

  // Still fresh: a second request is refused.
  #expect(throws: LedgerIntentError.alreadyPending) {
    try LedgerIntentBridge.enqueue(
      .init(kind: .openBudgets, createdAtMilliseconds: start + 1), now: start + 1)
  }
  // Once expired, the old one is replaced instead of blocking.
  let later = start + LedgerIntentRequest.lifetimeMilliseconds + 1
  let fresh = LedgerIntentRequest(kind: .openBudgets, createdAtMilliseconds: later)
  try LedgerIntentBridge.enqueue(fresh, now: later)
  #expect(LedgerIntentBridge.consume(now: later) == fresh)

  // An expired request is cleared, not returned.
  try LedgerIntentBridge.enqueue(fresh, now: later)
  #expect(LedgerIntentBridge.consume(now: later * 2) == nil)
  #expect(LedgerIntentBridge.consume(now: later) == nil)
}

/// A request an earlier version left in the settings, note and all, goes when this one starts.
@MainActor
@Test func aRequestSavedByAnEarlierVersionIsRemoved() throws {
  let suite = "ledger-atlas-tests-\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  defaults.set(Data("synthetic".utf8), forKey: LedgerIntentBridge.earlierKey)
  LedgerIntentBridge.removeRequestSavedByEarlierVersions(in: defaults)
  #expect(defaults.object(forKey: LedgerIntentBridge.earlierKey) == nil)
}

/// #201: the ad-hoc build has no App Group, and a Shortcut's note must not land in a prefs file.
@MainActor
@Test func aQueuedRequestIsNeverWrittenToPreferences() throws {
  _ = LedgerIntentBridge.consume()
  try LedgerIntentBridge.enqueue(.init(kind: .addExpense, note: "synthetic-note-201"))
  defer { _ = LedgerIntentBridge.consume() }
  let appGroup = UserDefaults(suiteName: RedactedWidgetProjectionStore.appGroupIdentifier)
  for defaults in [UserDefaults.standard, appGroup] {
    #expect(defaults?.object(forKey: "ledger-atlas.pending-intent.v1") == nil)
  }
}
