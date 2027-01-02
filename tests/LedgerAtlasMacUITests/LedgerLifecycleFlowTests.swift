import CSQLite
import Darwin
import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

@MainActor
@Test func supersededLifecyclePublicationRemainsUserVisible() {
  let created = LedgerLifecycleOutcome(
    kind: .created, recoveryImageExists: false, message: nil, retryOperation: nil)
  let upgraded = LedgerLifecycleOutcome(
    kind: .upgraded, recoveryImageExists: true,
    message: "Ledger upgraded. A validated recovery image is available.", retryOperation: nil)
  let publishedFailure = LedgerLifecycleOutcome(
    kind: .failed, recoveryImageExists: true,
    message: "Ledger upgrade was published, but cleanup did not finish.", retryOperation: .open)
  let cancelled = LedgerLifecycleOutcome(
    kind: .cancelled, recoveryImageExists: false, message: nil, retryOperation: nil)

  #expect(
    LedgerAtlasRootView.supersededPublicationMessage(for: created)?.contains("created") == true)
  #expect(
    LedgerAtlasRootView.supersededPublicationMessage(for: upgraded)?.contains("upgraded") == true)
  #expect(
    LedgerAtlasRootView.supersededPublicationMessage(for: publishedFailure)
      == "An earlier ledger request finished: Ledger upgrade was published, but cleanup did not finish."
  )
  #expect(LedgerAtlasRootView.supersededPublicationMessage(for: cancelled) == nil)
}

@MainActor
@Test func backupFailureCopyDistinguishesCompletedPublication() {
  #expect(
    LedgerAtlasRootView.backupFailureMessage(
      for: LedgerStore.Error.backupPublicationCompleted)
      == "Backup was published, but durability or final validation did not finish. Verify the destination before retrying."
  )
  #expect(
    LedgerAtlasRootView.backupFailureMessage(
      for: LedgerStore.Error.incompatibleCanonicalStore)
      == "Backup could not be saved.")
}

@MainActor
@Test func createLedgerValidatesReopensThenPersistsTheBookmark() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("created.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .created)
    #expect(outcome.recoveryImageExists == false)
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
    #expect(session.screen == .loaded)
    #expect(journey.phase == .imported)
    #expect(states.values == [.ready])
  }
}

@MainActor
@Test func bookmarkFailureNeverPublishesReadyAndRetainsWidgetFailure() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("created.sqlite")
    let suite = "LedgerAtlasMacUITests.lifecycle.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let bookmarks = SecurityScopedBookmarkStore(
      defaults: defaults,
      makeBookmark: { _ in throw FlowTestError.injected },
      resolveBookmark: { URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)) })
    let attemptedStates = WidgetStates()
    let persistedStates = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { projection in
        attemptedStates.append(projection.state)
        guard projection.state == .ready else { throw FlowTestError.injected }
        persistedStates.append(projection.state)
      }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(
      outcome.message
        == "Ledger was created, but access could not be retained. Choose Open Ledger to continue."
    )
    #expect(outcome.retryOperation == .open)
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
    #expect(session.screen == .noLedger)
    #expect(journey.ledgerURL == nil)
    #expect(attemptedStates.values == [.reopenRequired])
    #expect(!persistedStates.values.contains(.ready))
  }
}

@MainActor
@Test func savedBookmarkAutoReopenUsesTheCurrentLedgerLifecyclePath() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("current.sqlite")
    _ = try LedgerStoreLifecycle.create(at: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(destination)
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let operations = OperationLog()

    let outcome = await LedgerAtlasRootView.reopenSavedLedger(
      bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { operation, url in
        operations.append(operation)
        return try LedgerStoreLifecycle.open(at: url)
      })

    #expect(outcome.kind == .opened)
    #expect(operations.values == [.open])
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
    #expect(session.screen == .loaded)
    #expect(journey.phase == .imported)
    #expect(states.values == [.ready])
  }
}

@MainActor
@Test func openLedgerUsesLifecycleForAnExplicitCurrentSelection() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("current.sqlite")
    _ = try LedgerStoreLifecycle.create(at: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let operations = OperationLog()

    let outcome = await LedgerAtlasRootView.performLedgerSelection(
      .open, url: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { operation, url in
        operations.append(operation)
        return try LedgerStoreLifecycle.open(at: url)
      })

    #expect(outcome.kind == .opened)
    #expect(operations.values == [.open])
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
  }
}

@MainActor
@Test func staleBookmarkAutoReopenRenewsOnlyAfterLifecycleSuccess() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("stale.sqlite")
    _ = try LedgerStoreLifecycle.create(at: destination)
    let suite = "LedgerAtlasMacUITests.lifecycle.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var writes = 0
    let bookmarks = SecurityScopedBookmarkStore(
      defaults: defaults,
      makeBookmark: { _ in
        writes += 1
        return Data("bookmark-\(writes)".utf8)
      },
      resolveBookmarkResult: { _ in .init(url: destination, isStale: writes == 1) })
    try bookmarks.save(destination)

    let outcome = await LedgerAtlasRootView.reopenSavedLedger(
      bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }),
      journey: LedgerJourney(), session: LedgerSession(testingScopeStarter: { _ in true }),
      scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .opened)
    #expect(writes == 2)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
  }
}

@MainActor
@Test func openLedgerUpgradesV10AndReportsTheValidatedRecoveryImage() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    let accountID = try writeV10Ledger(to: destination)
    let legacyBytes = try Data(contentsOf: destination)
    // What the person answered about the ledger's entries stays with it.
    let waiting = LedgerReviewQueue(revisionByTransaction: ["an entry": "its revision"])
    try waiting.write(besideLedgerAt: destination)
    let twoPayments = LedgerDistinctEntries(pairs: ["one other"])
    try twoPayments.write(besideLedgerAt: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .upgraded)
    #expect(outcome.recoveryImageExists)
    #expect(outcome.message == "Ledger upgraded. A validated recovery image is available.")
    #expect(journey.snapshot?.accounts.map(\.id) == [accountID])
    #expect(
      try Data(contentsOf: LedgerStoreLifecycle.recoveryImageURL(for: destination)) == legacyBytes)
    #expect(LedgerReviewQueue.read(besideLedgerAt: destination) == waiting)
    #expect(LedgerDistinctEntries.read(besideLedgerAt: destination) == twoPayments)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
    #expect(states.values == [.ready])
  }
}

/// An upgrade can't be taken back by an older version, so it is said before anything is written.
@MainActor
@Test func anUpgradeIsAskedForBeforeAnythingChanges() async throws {
  try await withFlowDirectory { directory in
    let old = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: old)
    let before = try Data(contentsOf: old)
    let current = directory.appendingPathComponent("current.sqlite")
    let created = try LedgerStoreLifecycle.create(at: current)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(current)
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let snapshot = try journey.openValidatedLedger(created.store, at: current)
    #expect(session.openValidated(current, snapshot: snapshot))
    var asked: [UInt64] = []
    let copy = LedgerStoreLifecycle.recoveryImageURL(for: old)

    @MainActor func open(_ url: URL, answer: Bool) async -> LedgerLifecycleOutcome {
      await LedgerAtlasRootView.performLedgerLifecycle(
        .open, at: url, bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }),
        journey: journey, session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        confirmUpgrade: { askedURL, size in
          #expect(askedURL == old)
          #expect((try? Data(contentsOf: old)) == before)
          #expect(!FileManager.default.fileExists(atPath: copy.path))
          asked.append(size)
          return answer
        })
    }

    let declined = await open(old, answer: false)
    #expect(declined.kind == .cancelled && declined.upgradeDeclined)
    #expect(declined.message == LedgerUpgradeWording.declined(name: "legacy"))
    #expect(LedgerAtlasRootView.shouldRemoveRefusedCopy(declined))
    #expect(asked == [UInt64(before.count)])
    #expect(try Data(contentsOf: old) == before)
    #expect(!FileManager.default.fileExists(atPath: copy.path))
    // The ledger that was open stays open.
    #expect(journey.ledgerURL == current && session.screen == .loaded)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(current))

    #expect(await open(old, answer: true).kind == .upgraded)
    #expect(asked.count == 2)
    #expect(try Data(contentsOf: copy) == before)
    // A ledger already in this version's format opens without a question.
    #expect(await open(old, answer: false).kind == .opened)
    #expect(asked.count == 2)
    #expect(session.screen == .loaded && !session.isUpgrading)
  }
}

/// An old ledger another request still has is asked about once that request is done with it.
@MainActor
@Test func anUpgradeWaitsForItsTurnBeforeItIsAskedFor() async throws {
  try await withFlowDirectory { directory in
    let old = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: old)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let turn = await session.waitForTurn(toOpen: old)
    var asked = 0
    var answer = false

    @MainActor func open() -> Task<LedgerLifecycleOutcome, Never> {
      Task { @MainActor in
        await LedgerAtlasRootView.performLedgerLifecycle(
          .open, at: old, bookmarkStore: bookmarks, widgetPublisher: nil, journey: journey,
          session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
          confirmUpgrade: { _, _ in
            asked += 1
            return answer
          })
      }
    }

    let waiting = open()
    try? await Task.sleep(for: .milliseconds(50))
    #expect(asked == 0)
    #expect(session.screen == .loading && session.openingLedger == old)
    session.endTurn(turn)
    #expect(await waiting.value.upgradeDeclined)
    #expect(asked == 1)
    // Saying no ends the wait on screen and gives the turn back.
    #expect(session.screen == .noLedger && session.openingLedger == nil)
    #expect(!session.isBeingOpened(old))

    // The app was locked while the question was open: "locked" stays on the widget.
    let states = WidgetStates()
    var isCurrent = true
    let lockedMeanwhile = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: old, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
      confirmUpgrade: { _, _ in
        isCurrent = false
        return false
      }, isCurrent: { isCurrent })
    #expect(lockedMeanwhile.upgradeDeclined && states.values.isEmpty)
    session.close()

    answer = true
    #expect(await open().value.kind == .upgraded)
    #expect(session.screen == .loaded && !session.isUpgrading)
    #expect(!session.isBeingOpened(old))
  }
}

@Test func theUpgradeQuestionNamesTheCopyAndWhatOlderVersionsLose() {
  let words = LedgerUpgradeWording.explanation(size: 1_000_000_000)
  #expect(words.contains("untouched copy"))
  #expect(words.contains("Earlier versions of Ledger Atlas can't open the ledger"))
  #expect(words.contains("4.07 GB"))
  #expect(LedgerUpgradeWording.title(name: "Home") == "“Home” needs an upgrade")
}

@MainActor
@Test func snapshotFailureAfterCreationReportsTheCompletedLedgerAndOpenRetry() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("created.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let states = WidgetStates()

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }), scopeStarter: { _ in true },
      scopeStopper: { _ in }, snapshotReader: { _ in throw FlowTestError.injected })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger was created, but its contents could not be validated. Choose Open Ledger to inspect or retry."
    )
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
    #expect(states.values == [.reopenRequired])
  }
}

@MainActor
@Test func snapshotFailureAfterUpgradePreservesValidatedRecoveryTruth() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: destination)
    let legacyBytes = try Data(contentsOf: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let states = WidgetStates()

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }), scopeStarter: { _ in true },
      scopeStopper: { _ in }, snapshotReader: { _ in throw FlowTestError.injected })

    #expect(outcome.kind == .failed)
    #expect(outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger was upgraded, but its contents could not be validated. A validated recovery image is available. Choose Open Ledger to retry."
    )
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(
      try Data(contentsOf: LedgerStoreLifecycle.recoveryImageURL(for: destination)) == legacyBytes)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
    #expect(states.values == [.reopenRequired])
  }
}

@MainActor
@Test func readyWidgetFailureAfterCreationPreservesTheReadyLedgerAndBookmark() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("created.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in throw FlowTestError.injected }),
      journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .created)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.retryOperation == nil)
    // A widget that can't be updated is only logged: no message, and the ledger stays open.
    #expect(outcome.message == nil)
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
    #expect(session.screen == .loaded)
    #expect(journey.ledgerURL == destination)
  }
}

@MainActor
@Test func readyWidgetFailureAfterUpgradePreservesLedgerBookmarkAndRecoveryTruth() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: destination)
    let legacyBytes = try Data(contentsOf: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in throw FlowTestError.injected }),
      journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .upgraded)
    #expect(outcome.recoveryImageExists)
    #expect(outcome.retryOperation == nil)
    #expect(
      outcome.message
        == "Ledger upgraded. A validated recovery image is available."
    )
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(
      try Data(contentsOf: LedgerStoreLifecycle.recoveryImageURL(for: destination)) == legacyBytes)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
    #expect(session.screen == .loaded)
    #expect(journey.ledgerURL == destination)
  }
}

@MainActor
@Test func upgradedLifecycleStoreRejectsAPathSwapBeforeBackup() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: destination)
    let replacement = directory.appendingPathComponent("replacement.sqlite")
    let parked = directory.appendingPathComponent("parked.sqlite")
    let backup = directory.appendingPathComponent("backup.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in })
    #expect(outcome.kind == .upgraded)
    _ = try LedgerStoreLifecycle.create(at: replacement)
    try FileManager.default.moveItem(at: destination, to: parked)
    try FileManager.default.moveItem(at: replacement, to: destination)

    #expect(throws: LedgerApplication.Error.invalidCommand) {
      try journey.backupCanonicalLedger(to: backup)
    }
    #expect(!FileManager.default.fileExists(atPath: backup.path))
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(destination))
  }
}

@MainActor
@Test func blockedLifecycleKeepsTheMainActorResponsiveAndScopeActiveUntilApplication() async throws
{
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("current.sqlite")
    _ = try LedgerStoreLifecycle.create(at: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let gate = LifecycleGate()
    let events = EventLog()

    let pending = Task { @MainActor in
      await LedgerAtlasRootView.performLedgerLifecycle(
        .open, at: destination, bookmarkStore: bookmarks,
        widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
        scopeStarter: { _ in
          events.append("start")
          return true
        },
        scopeStopper: { _ in events.append("stop") },
        lifecycle: { _, url in
          await gate.block()
          events.append("lifecycle-sync-start")
          Task { @MainActor in events.append("lifecycle-heartbeat") }
          usleep(100_000)
          let result = try LedgerStoreLifecycle.open(at: url)
          events.append("lifecycle-sync-end")
          return result
        },
        snapshotReader: { store in
          events.append("snapshot-sync-start")
          Task { @MainActor in events.append("snapshot-heartbeat") }
          usleep(100_000)
          let snapshot = try store.readSnapshot()
          events.append("snapshot-sync-end")
          return snapshot
        })
    }

    await gate.waitUntilStarted()
    Task { @MainActor in events.append("heartbeat") }
    await Task.yield()
    #expect(events.values.filter { $0.hasPrefix("stop") }.isEmpty)
    #expect(events.values.contains("heartbeat"))
    // Not `.noLedger`: that is Welcome, which offers to open the ledger being opened (v1.2.2).
    #expect(session.screen == .loading)
    #expect(session.openingLedger == destination)
    #expect(journey.ledgerURL == nil)
    await gate.release()

    let outcome = await pending.value
    await Task.yield()
    #expect(outcome.kind == .opened)
    #expect(
      events.values.firstIndex(of: "lifecycle-heartbeat")! < events.values.firstIndex(
        of: "lifecycle-sync-end")!)
    #expect(
      events.values.firstIndex(of: "snapshot-heartbeat")! < events.values.firstIndex(
        of: "snapshot-sync-end")!)
    #expect(events.values.first == "start")
    #expect(events.values.last == "stop")
    #expect(session.screen == .loaded)
    #expect(journey.ledgerURL == destination)
    session.close()
  }
}

/// The second opening was replaced before its turn came, or the lock stopped it. The third must wait
/// for the first all the same (#318).
@MainActor
@Test func anOpeningWaitsForEveryOpeningOfTheSameLedgerBeforeIt() async {
  let session = LedgerSession(testingScopeStarter: { _ in true })
  let ledger = URL(fileURLWithPath: "/ledgers/Home.sqlite")
  let first = await session.waitForTurn(toOpen: ledger)
  let order = IntBox(0)
  let later = (1...2).map { place in
    Task { @MainActor in
      let turn = await session.waitForTurn(toOpen: ledger)
      #expect(order.value == place - 1)
      order.value = place
      session.endTurn(turn)
    }
  }
  for _ in 0..<20 { await Task.yield() }
  #expect(order.value == 0)
  // Another ledger doesn't wait.
  let other = URL(fileURLWithPath: "/ledgers/Work.sqlite")
  #expect(!session.isBeingOpened(other))
  session.endTurn(await session.waitForTurn(toOpen: other))
  session.endTurn(first)
  for opening in later { await opening.value }
  #expect(order.value == 2)
  #expect(!session.isBeingOpened(ledger))
}

@MainActor
@Test func staleAutomaticReopenSuccessCannotOverwriteANewerSelection() async throws {
  try await withFlowDirectory { directory in
    let saved = directory.appendingPathComponent("saved.sqlite")
    let selected = directory.appendingPathComponent("selected.sqlite")
    _ = try LedgerStoreLifecycle.create(at: saved)
    _ = try LedgerStoreLifecycle.create(at: selected)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(saved)
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let gate = LifecycleGate()
    let current = IntBox(1)

    let stale = Task { @MainActor in
      await LedgerAtlasRootView.reopenSavedLedger(
        bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }), journey: journey,
        session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        lifecycle: { _, url in
          await gate.block()
          return try LedgerStoreLifecycle.open(at: url)
        }, isCurrent: { current.value == 1 })
    }
    await gate.waitUntilStarted()
    current.value = 2

    let latest = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: selected, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in }, isCurrent: { current.value == 2 })
    await gate.release()
    let staleOutcome = await stale.value

    #expect(latest.kind == .opened)
    // The stale result is not applied to the active session, but the caller still receives the
    // completed core truth instead of a false cancellation after publication.
    #expect(staleOutcome.kind == .opened)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(selected))
    #expect(journey.ledgerURL == selected)
    #expect(session.screen == .loaded)
  }
}

/// v1.2.2: the first open after an update takes a minute, a press on Open in that time started a
/// second open of the same file, the store refused it as busy, and the first result was dropped.
@MainActor
@Test func openingALedgerThatIsAlreadyOpeningWaitsAndOpensIt() async throws {
  try await withFlowDirectory { directory in
    let saved = directory.appendingPathComponent("saved.sqlite")
    _ = try LedgerStoreLifecycle.create(at: saved)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(saved)
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let gate = BlockingLifecycleGate()
    let current = IntBox(1)

    let atLaunch = Task { @MainActor in
      await LedgerAtlasRootView.reopenSavedLedger(
        bookmarkStore: bookmarks, widgetPublisher: nil, journey: journey,
        session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        lifecycle: { _, url in
          // Holds the store's own lease on the file, as the long check does. On a thread of its own,
          // so waiting here doesn't take one from the tests running beside this one.
          let opened: OpenedLedger = try await withCheckedThrowingContinuation { done in
            Thread.detachNewThread {
              done.resume(
                with: Result {
                  OpenedLedger(
                    result: try LedgerStoreLifecycle.open(at: url) { phase in
                      if phase == .afterLeaseAcquired { gate.block() }
                    })
                })
            }
          }
          return opened.result
        }, isCurrent: { current.value == 1 })
    }
    for _ in 0..<5_000 where !gate.hasStarted { try? await Task.sleep(for: .milliseconds(1)) }
    try #require(gate.hasStarted)
    #expect(throws: LedgerStoreLifecycle.Error.busy) { try LedgerStoreLifecycle.open(at: saved) }

    current.value = 2
    atLaunch.cancel()
    let pressed = Task { @MainActor in
      await LedgerAtlasRootView.performLedgerLifecycle(
        .open, at: saved, bookmarkStore: bookmarks, widgetPublisher: nil, journey: journey,
        session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        isCurrent: { current.value == 2 })
    }
    try? await Task.sleep(for: .milliseconds(100))
    #expect(session.screen == .loading)
    gate.release()
    _ = await atLaunch.value
    let outcome = await pressed.value

    #expect(outcome.kind == .opened, "\(outcome.message ?? "")")
    #expect(session.screen == .loaded)
    #expect(session.openingLedger == nil)
    #expect(journey.ledgerURL == saved)
  }
}

@MainActor
@Test func theLoggedReasonNamesTheFailureAndNothingPrivate() {
  #expect(LedgerAtlasRootView.lifecycleFailureReason(LedgerStoreLifecycle.Error.busy) == "busy")
  #expect(
    LedgerAtlasRootView.lifecycleFailureReason(LedgerStoreLifecycle.Error.ioFailure(code: 10))
      == "ioFailure(code: 10)")
  let other = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Home budget.sqlite"])
  #expect(!LedgerAtlasRootView.lifecycleFailureReason(other).contains("Home"))
}

@MainActor
@Test func staleAutomaticReopenFailureCannotTearDownANewerSelection() async throws {
  try await withFlowDirectory { directory in
    let saved = directory.appendingPathComponent("saved.sqlite")
    let selected = directory.appendingPathComponent("selected.sqlite")
    _ = try LedgerStoreLifecycle.create(at: saved)
    _ = try LedgerStoreLifecycle.create(at: selected)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(saved)
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let gate = LifecycleGate()
    let current = IntBox(1)

    let stale = Task { @MainActor in
      await LedgerAtlasRootView.reopenSavedLedger(
        bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }), journey: journey,
        session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        lifecycle: { _, _ in
          await gate.block()
          throw FlowTestError.injected
        }, isCurrent: { current.value == 1 })
    }
    await gate.waitUntilStarted()
    current.value = 2

    let latest = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: selected, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in }, isCurrent: { current.value == 2 })
    await gate.release()
    let staleOutcome = await stale.value

    #expect(latest.kind == .opened)
    #expect(staleOutcome.kind == .cancelled)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(selected))
    #expect(journey.ledgerURL == selected)
    #expect(session.screen == .loaded)
  }
}

@MainActor
@Test func cancellingASupersededUpgradeLeavesTheOldLedgerByteIdentical() async throws {
  try await withFlowDirectory { directory in
    let saved = directory.appendingPathComponent("saved-v10.sqlite")
    _ = try writeV10Ledger(to: saved)
    let savedBytes = try Data(contentsOf: saved)
    let selected = directory.appendingPathComponent("selected.sqlite")
    _ = try LedgerStoreLifecycle.create(at: selected)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(saved)
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let gate = BlockingLifecycleGate()
    let current = IntBox(1)

    let stale = Task { @MainActor in
      await LedgerAtlasRootView.reopenSavedLedger(
        bookmarkStore: bookmarks, widgetPublisher: .init(write: { _ in }), journey: journey,
        session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
        lifecycle: { _, url in
          try LedgerStoreLifecycle.open(at: url) { phase in
            if phase == .afterSourceAuthenticated { gate.block() }
          }
        }, isCurrent: { current.value == 1 })
    }
    for _ in 0..<1_000 where !gate.hasStarted {
      try? await Task.sleep(for: .milliseconds(1))
    }
    #expect(gate.hasStarted)
    current.value = 2
    stale.cancel()

    let latest = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: selected, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: journey, session: session,
      scopeStarter: { _ in true }, scopeStopper: { _ in }, isCurrent: { current.value == 2 })
    gate.release()
    let staleOutcome = await stale.value

    #expect(latest.kind == .opened)
    #expect(staleOutcome.kind == .cancelled)
    #expect(try Data(contentsOf: saved) == savedBytes)
    #expect(
      !FileManager.default.fileExists(
        atPath: LedgerStoreLifecycle.recoveryImageURL(for: saved).path))
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(selected))
    #expect(journey.ledgerURL == selected)
    #expect(session.screen == .loaded)
  }
}

@MainActor
@Test func failedUpgradeClosesTheOldSessionPreservesBookmarkAndUsesNeutralRetryCopy() async throws {
  try await withFlowDirectory { directory in
    let prior = directory.appendingPathComponent("prior.sqlite")
    let priorResult = try LedgerStoreLifecycle.create(at: prior)
    let priorBytes = try Data(contentsOf: prior)
    let selected = directory.appendingPathComponent("selected.sqlite")
    _ = try writeV10Ledger(to: selected)
    let selectedBytes = try Data(contentsOf: selected)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(prior)
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let priorSnapshot = try journey.openValidatedLedger(priorResult.store, at: prior)
    #expect(session.openValidated(prior, snapshot: priorSnapshot))

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: selected, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, url in
        try LedgerStoreLifecycle.open(at: url) { phase in
          if phase == .afterRecoveryPublished { throw FlowTestError.injected }
        }
      })

    #expect(outcome.kind == .failed)
    #expect(outcome.recoveryImageExists)
    #expect(
      outcome.message
        == "Ledger upgrade did not finish. A validated recovery image is available. Choose Open Ledger to retry."
    )
    #expect(outcome.retryOperation == .open)
    #expect(!outcome.message!.contains(prior.path))
    #expect(!outcome.message!.contains(selected.path))
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(prior))
    #expect(try Data(contentsOf: prior) == priorBytes)
    #expect(try Data(contentsOf: selected) == selectedBytes)
    #expect(
      try Data(contentsOf: LedgerStoreLifecycle.recoveryImageURL(for: selected)) == selectedBytes)
    #expect(session.screen == .noLedger)
    #expect(journey.ledgerURL == nil)
    #expect(states.values == [.reopenRequired])
  }
}

@MainActor
@Test func recoveryPublicationFailureWithoutValidatedImageUsesTruthfulCopy() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, _ in
        throw LedgerStoreLifecycle.Error.publicationCompleted(
          phase: .recoveryPublished, recoveryImageExists: false)
      })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger upgrade did not finish. No recovery image passed validation. Choose Open Ledger to retry."
    )
    #expect(!outcome.message!.contains("validated recovery image is available"))
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
    #expect(session.screen == .noLedger)
    #expect(journey.ledgerURL == nil)
    #expect(states.values == [.reopenRequired])
  }
}

@MainActor
@Test func createPublicationFailureReportsThatTheLedgerAlreadyExists() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("created.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }),
      scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, url in
        try LedgerStoreLifecycle.create(at: url) { phase in
          if phase == .afterPublication { throw FlowTestError.injected }
        }
      })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger was created, but it could not be reopened. Choose Open Ledger to continue.")
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
  }
}

@MainActor
@Test func upgradePublicationFailureReportsCurrentLedgerAndValidatedRecovery() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: destination)
    let legacyBytes = try Data(contentsOf: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }),
      scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, url in
        try LedgerStoreLifecycle.open(at: url) { phase in
          if phase == .afterPublication { throw FlowTestError.injected }
        }
      })

    #expect(outcome.kind == .failed)
    #expect(outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger upgrade was published, but opening or cleanup did not finish. A validated recovery image is available. Choose Open Ledger to retry."
    )
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(
      try Data(contentsOf: LedgerStoreLifecycle.recoveryImageURL(for: destination)) == legacyBytes)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
  }
}

@MainActor
@Test func publishedUpgradeNeverCallsAnUnsafeRecoveryValidated() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("legacy.sqlite")
    _ = try writeV10Ledger(to: destination)
    let recovery = LedgerStoreLifecycle.recoveryImageURL(for: destination)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer {
      _ = chmod(recovery.path, mode_t(S_IRUSR | S_IWUSR))
      defaults.removePersistentDomain(forName: suite)
    }

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }),
      scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, url in
        try LedgerStoreLifecycle.open(at: url) { phase in
          guard phase == .afterPublication,
            chmod(recovery.path, mode_t(S_IRUSR | S_IWUSR | S_IRGRP)) == 0
          else { return }
        }
      })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.retryOperation == .open)
    #expect(
      outcome.message
        == "Ledger upgrade was published, but the recovery image failed validation. The current ledger was not rolled back. Repair or replace the recovery image, then choose Open Ledger to retry."
    )
    #expect(try LedgerStoreLifecycle.inspect(at: destination) == .current)
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
  }
}

@MainActor
@Test func corruptOrSymlinkRecoveryNeverClaimsValidationOrReplacesTheBookmark() async throws {
  try await withFlowDirectory { directory in
    let prior = directory.appendingPathComponent("prior.sqlite")
    _ = try LedgerStoreLifecycle.create(at: prior)
    let priorBytes = try Data(contentsOf: prior)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(prior)

    for name in ["corrupt", "symlink"] {
      let selected = directory.appendingPathComponent("\(name).sqlite")
      _ = try writeV10Ledger(to: selected)
      let selectedBytes = try Data(contentsOf: selected)
      let recovery = LedgerStoreLifecycle.recoveryImageURL(for: selected)
      if name == "corrupt" {
        try Data("not a ledger".utf8).write(to: recovery)
        #expect(chmod(recovery.path, mode_t(S_IRUSR | S_IWUSR)) == 0)
      } else {
        let sibling = directory.appendingPathComponent("unrelated.sqlite")
        _ = try LedgerStoreLifecycle.create(at: sibling)
        try FileManager.default.createSymbolicLink(at: recovery, withDestinationURL: sibling)
      }
      let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
        .open, at: selected, bookmarkStore: bookmarks,
        widgetPublisher: .init(write: { _ in }), journey: LedgerJourney(),
        session: LedgerSession(testingScopeStarter: { _ in true }), scopeStarter: { _ in true },
        scopeStopper: { _ in })

      #expect(outcome.kind == .failed)
      #expect(!outcome.recoveryImageExists)
      #expect(outcome.failure == .recoveryImageExists)
      #expect(
        outcome.message
          == "A recovery copy from an earlier upgrade is in the way of this one. Nothing was changed. Choose Open Ledger and pick this ledger to clear the old copy."
      )
      #expect(bookmarks.reopen(.canonicalLedger) == .resolved(prior))
      #expect(try Data(contentsOf: prior) == priorBytes)
      #expect(try Data(contentsOf: selected) == selectedBytes)
    }
  }
}

@MainActor
@Test func injectedCreateFailureKeepsThePriorBookmarkAndSourceUntouched() async throws {
  try await withFlowDirectory { directory in
    let prior = directory.appendingPathComponent("prior.sqlite")
    _ = try LedgerStoreLifecycle.create(at: prior)
    let priorBytes = try Data(contentsOf: prior)
    let destination = directory.appendingPathComponent("new.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(prior)

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in }), journey: LedgerJourney(),
      session: LedgerSession(testingScopeStarter: { _ in true }), scopeStarter: { _ in true },
      scopeStopper: { _ in }, lifecycle: { _, _ in throw FlowTestError.injected })

    #expect(outcome.kind == .failed)
    #expect(!outcome.recoveryImageExists)
    #expect(outcome.message == "Ledger could not be created. Choose Create Ledger to retry.")
    #expect(outcome.retryOperation == .create)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(prior))
    #expect(try Data(contentsOf: prior) == priorBytes)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }
}

@MainActor
@Test func failedLifecycleReportsOnlyItsOwnFailureWhenTheWidgetAlsoFails() async throws {
  try await withFlowDirectory { directory in
    let destination = directory.appendingPathComponent("missing.sqlite")
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: destination, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in throw FlowTestError.injected }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in },
      lifecycle: { _, _ in throw FlowTestError.injected })

    let expected = "Ledger could not be opened. Choose Open Ledger to retry."
    #expect(outcome.kind == .failed)
    #expect(outcome.message == expected)
    #expect(journey.lastFailure == expected)
    #expect(session.screen == .noLedger)
    #expect(journey.ledgerURL == nil)
  }
}

@MainActor
@Test func deniedScopeReportsOnlyItsOwnFailureWhenTheWidgetAlsoFails() async throws {
  try await withFlowDirectory { directory in
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .create, at: directory.appendingPathComponent("denied.sqlite"), bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in throw FlowTestError.injected }),
      journey: LedgerJourney(), session: LedgerSession(testingScopeStarter: { _ in true }),
      scopeStarter: { _ in false }, scopeStopper: { _ in })

    #expect(
      outcome.message
        == "Ledger access was not granted to create the ledger. Choose Create Ledger to retry."
    )
  }
}

@MainActor
@Test func corruptBookmarkReportsOnlyItsOwnFailureWhenTheWidgetAlsoFails() async throws {
  let suite = "LedgerAtlasMacUITests.lifecycle.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  defaults.set(
    Data("corrupt".utf8),
    forKey: "\(SecurityScopedBookmarkStore.defaultKey).canonicalLedger")
  let bookmarks = SecurityScopedBookmarkStore(
    defaults: defaults, makeBookmark: { Data($0.path.utf8) },
    resolveBookmark: { _ in throw FlowTestError.injected })

  let outcome = await LedgerAtlasRootView.reopenSavedLedger(
    bookmarkStore: bookmarks,
    widgetPublisher: .init(write: { _ in throw FlowTestError.injected }),
    journey: LedgerJourney(), session: LedgerSession(testingScopeStarter: { _ in true }),
    scopeStarter: { _ in true }, scopeStopper: { _ in })

  #expect(
    outcome.message
      == "Ledger access needs to be selected again. Choose Open Ledger to retry."
  )
}

@MainActor
@Test func deniedScopeClosesTheOldSessionAndUsesTheOperationSpecificRetry() async throws {
  try await withFlowDirectory { directory in
    let prior = directory.appendingPathComponent("prior.sqlite")
    let priorResult = try LedgerStoreLifecycle.create(at: prior)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(prior)
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let priorSnapshot = try journey.openValidatedLedger(priorResult.store, at: prior)
    #expect(session.openValidated(prior, snapshot: priorSnapshot))
    for (operation, expectedMessage) in [
      (
        .create,
        "Ledger access was not granted to create the ledger. Choose Create Ledger to retry."
      ),
      (.open, "Ledger access was not granted to open the ledger. Choose Open Ledger to retry."),
    ] as [(LedgerLifecycleOperation, String)] {
      let lifecycleCalled = BoolBox()
      let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
        operation, at: directory.appendingPathComponent("denied-\(operation).sqlite"),
        bookmarkStore: bookmarks, widgetPublisher: .init(write: { states.append($0.state) }),
        journey: journey, session: session, scopeStarter: { _ in false }, scopeStopper: { _ in },
        lifecycle: { _, _ in
          lifecycleCalled.value = true
          throw FlowTestError.injected
        })

      #expect(outcome.kind == .failed)
      #expect(outcome.message == expectedMessage)
      #expect(outcome.retryOperation == operation)
      #expect(!lifecycleCalled.value)
      #expect(bookmarks.reopen(.canonicalLedger) == .resolved(prior))
      #expect(session.screen == .noLedger)
      #expect(journey.ledgerURL == nil)
    }
    #expect(states.values == [.permissionDenied, .permissionDenied])
  }
}

@MainActor
@Test func cancelledSelectionLeavesThePriorSessionBookmarkAndWidgetUntouched() async throws {
  try await withFlowDirectory { directory in
    let prior = directory.appendingPathComponent("prior.sqlite")
    let priorResult = try LedgerStoreLifecycle.create(at: prior)
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    try bookmarks.save(prior)
    let states = WidgetStates()
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })
    let priorSnapshot = try journey.openValidatedLedger(priorResult.store, at: prior)
    #expect(session.openValidated(prior, snapshot: priorSnapshot))

    let outcome = await LedgerAtlasRootView.performLedgerSelection(
      .open, url: nil, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { states.append($0.state) }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in })

    #expect(outcome.kind == .cancelled)
    #expect(bookmarks.reopen(.canonicalLedger) == .resolved(prior))
    #expect(session.screen == .loaded)
    #expect(journey.ledgerURL == prior)
    #expect(states.values.isEmpty)
  }
}

@MainActor
@Test func nativeLedgerActionsHaveFixedAccessibleLabelsAndPanelCopy() {
  #expect(LedgerAtlasRootView.createLedgerActionLabel == "Create Ledger")
  #expect(LedgerAtlasRootView.openLedgerActionLabel == "Open Ledger")
  #expect(
    LedgerAtlasRootView.createLedgerPanelMessage
      == "Name the new ledger. Ledger Atlas keeps it in its own storage; use Backup to save copies anywhere.")
  #expect(
    LedgerAtlasRootView.openLedgerPanelMessage
      == "Choose a Ledger Atlas ledger. A ledger from elsewhere is copied into Ledger Atlas; the original is not changed.")
  #expect(LedgerLifecycleOperation.create.retryButtonTitle == "Create Ledger…")
  #expect(LedgerLifecycleOperation.create.retryAccessibilityLabel == "Create Ledger")
  #expect(LedgerLifecycleOperation.open.retryButtonTitle == "Open Ledger…")
  #expect(
    LedgerLifecycleGuidance.noLedger.text(retrying: .create)
      == "Choose Create Ledger to try again.")
  #expect(
    LedgerLifecycleGuidance.unavailable.text(retrying: .open)
      == "Choose Open Ledger to try again.")
}

@MainActor
private func withFlowDirectory(_ body: (URL) async throws -> Void) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try await body(directory)
}

private func makeBookmarkStore() throws
  -> (SecurityScopedBookmarkStore, UserDefaults, String)
{
  let suite = "LedgerAtlasMacUITests.lifecycle.\(UUID().uuidString)"
  let defaults = try #require(UserDefaults(suiteName: suite))
  return (
    SecurityScopedBookmarkStore(
      defaults: defaults, makeBookmark: { Data($0.path.utf8) },
      resolveBookmark: { URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)) }),
    defaults, suite
  )
}

private final class WidgetStates: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [RedactedWidgetProjection.State] = []

  var values: [RedactedWidgetProjection.State] { lock.withLock { storage } }
  func append(_ state: RedactedWidgetProjection.State) { lock.withLock { storage.append(state) } }
}

private final class OperationLog: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [LedgerLifecycleOperation] = []

  var values: [LedgerLifecycleOperation] { lock.withLock { storage } }
  func append(_ operation: LedgerLifecycleOperation) { lock.withLock { storage.append(operation) } }
}

private final class BoolBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = false

  var value: Bool {
    get { lock.withLock { storage } }
    set { lock.withLock { storage = newValue } }
  }
}

/// Hands an opened ledger from the thread that opened it to the test, its only user from then on.
private struct OpenedLedger: @unchecked Sendable {
  let result: LedgerStoreLifecycle.Result
}

private actor LifecycleGate {
  private var started = false
  private var released = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func block() async {
    started = true
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    guard !released else { return }
    await withCheckedContinuation { releaseWaiters.append($0) }
  }

  func waitUntilStarted() async {
    guard !started else { return }
    await withCheckedContinuation { startWaiters.append($0) }
  }

  func release() {
    released = true
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
  }
}

private final class BlockingLifecycleGate: @unchecked Sendable {
  private let condition = NSCondition()
  private var started = false
  private var released = false

  var hasStarted: Bool { condition.withLock { started } }

  func block() {
    condition.lock()
    started = true
    condition.broadcast()
    while !released { condition.wait() }
    condition.unlock()
  }

  func release() {
    condition.withLock {
      released = true
      condition.broadcast()
    }
  }
}

private final class EventLog: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String] = []

  var values: [String] { lock.withLock { storage } }
  func append(_ event: String) { lock.withLock { storage.append(event) } }
}

private final class IntBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Int

  init(_ value: Int) { storage = value }
  var value: Int {
    get { lock.withLock { storage } }
    set { lock.withLock { storage = newValue } }
  }
}

private func writeV10Ledger(to url: URL) throws -> String {
  var database: OpaquePointer?
  guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
    throw FlowTestError.sqlite
  }
  defer { sqlite3_close(database) }
  for object in CanonicalLedgerSchema.legacyV10Objects {
    guard sqlite3_exec(database, object.ddl, nil, nil, nil) == SQLITE_OK else {
      throw FlowTestError.sqlite
    }
  }
  let originID = String(repeating: "1", count: 64)
  let accountID = String(repeating: "2", count: 64)
  let sql = """
    PRAGMA application_id=\(CanonicalLedgerSchema.applicationID);
    INSERT INTO ledger_meta(key, value) VALUES
      ('schema_version', '10'),
      ('ledger_identity', 'ledger-atlas-canonical'),
      ('schema_fingerprint', '\(CanonicalLedgerSchema.legacyV10Fingerprint)');
    INSERT INTO ledger_origin(origin_id, label, provenance_id)
      VALUES ('\(originID)', 'synthetic', NULL);
    INSERT INTO ledger_account(account_id, name, currency_unit, origin_id, lifecycle)
      VALUES ('\(accountID)', 'Synthetic', 'USD', '\(originID)', 'active');
    """
  guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK,
    chmod(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0
  else { throw FlowTestError.sqlite }
  return accountID
}

private enum FlowTestError: Error { case sqlite, injected }

/// What Prax hit on the first test DMG (2026-11-03): a Money Manager backup chosen with Open
/// Ledger was copied in and then refused with a general message, behind a widget error.
@MainActor
@Test func openingAMoneyManagerBackupSaysToImportItAndMarksTheCopyForRemoval() async throws {
  try await withFlowDirectory { directory in
    let backup = directory.appendingPathComponent("MM(04-11-26-022456).mmbak")
    try writeFlowMoneyManagerBackup(to: backup)
    #expect(LedgerJourney.isMoneyManagerBackup(backup))
    let (bookmarks, defaults, suite) = try makeBookmarkStore()
    defer { defaults.removePersistentDomain(forName: suite) }
    let journey = LedgerJourney()
    let session = LedgerSession(testingScopeStarter: { _ in true })

    let outcome = await LedgerAtlasRootView.performLedgerLifecycle(
      .open, at: backup, bookmarkStore: bookmarks,
      widgetPublisher: .init(write: { _ in throw FlowTestError.injected }), journey: journey,
      session: session, scopeStarter: { _ in true }, scopeStopper: { _ in })

    let expected =
      "This file is not a Ledger Atlas ledger, or it is damaged. To bring in a Money Manager backup, choose Import Money Manager Backup instead."
    #expect(outcome.kind == .failed)
    #expect(outcome.failure == .invalidStore)
    #expect(outcome.message == expected)
    #expect(journey.lastFailure == expected)
    #expect(LedgerAtlasRootView.shouldRemoveRefusedCopy(outcome))
    #expect(bookmarks.reopen(.canonicalLedger) == .missing)
  }
}

@MainActor
@Test func aRealLedgerIsNotTakenForAMoneyManagerBackup() async throws {
  try await withFlowDirectory { directory in
    let ledger = directory.appendingPathComponent("ledger.sqlite")
    _ = try LedgerStoreLifecycle.create(at: ledger)
    #expect(!LedgerJourney.isMoneyManagerBackup(ledger))
  }
}

@MainActor
@Test func lifecycleFailuresNameTheirCause() {
  #expect(
    LedgerAtlasRootView.lifecycleFailureMessage(.open, LedgerStoreLifecycle.Error.unsupportedStore)
      == "This version of Ledger Atlas can't open this ledger. If it was saved by a newer version, update the app, then open it again.")
  #expect(
    LedgerAtlasRootView.lifecycleFailureMessage(.create, LedgerStoreLifecycle.Error.invalidStore)
      == "Ledger could not be created. Choose Create Ledger to retry.")
  #expect(
    LedgerAtlasRootView.lifecycleFailureMessage(.open, LedgerStoreLifecycle.Error.pathChanged)
      .hasPrefix("This ledger was not opened, because its file, or a file beside it,"))
  #expect(
    LedgerAtlasRootView.lifecycleFailureMessage(.open, FlowTestError.injected)
      == "Ledger could not be opened. Choose Open Ledger to retry.")
  #expect(
    !LedgerAtlasRootView.shouldRemoveRefusedCopy(
      .init(kind: .failed, recoveryImageExists: false, message: nil, failure: .busy)))
}

/// A restore, merge, import or reset says what it did once its ledger is open, and a ledger that
/// didn't open says why instead.
@MainActor
@Test func aRestoredLedgerSaysThatItWasRestored() {
  func said(_ kind: LedgerLifecycleOutcome.Kind, _ done: String?) -> String? {
    LedgerAtlasRootView.messageAfterOpening(
      .init(kind: kind, recoveryImageExists: false, message: "how it opened"), saying: done)
  }
  let done = LedgerAtlasRootView.backupRestoredMessage
  #expect(said(.opened, done) == done && said(.upgraded, done) == done)
  #expect(said(.failed, done) == "how it opened" && said(.cancelled, done) == "how it opened")
  #expect(said(.opened, nil) == "how it opened")
}

/// A ledger whose receipt key is on another Mac is not called damaged, and its copy in app
/// storage stays so the key can be added and the ledger opened (#182).
@MainActor
@Test func aMissingReceiptKeyIsNotCalledDamage() {
  let message = LedgerAtlasRootView.lifecycleFailureMessage(
    .open, LedgerStoreLifecycle.Error.receiptKeyMissing)
  #expect(message == LedgerAtlasRootView.receiptKeyMissingExplanation)
  #expect(message.hasPrefix("Nothing is damaged."))
  #expect(
    !LedgerAtlasRootView.shouldRemoveRefusedCopy(
      .init(
        kind: .failed, recoveryImageExists: false, message: nil, failure: .receiptKeyMissing)))
  let mismatch = LedgerAtlasRootView.lifecycleFailureMessage(
    .open, LedgerStoreLifecycle.Error.receiptKeyMismatch)
  #expect(mismatch == LedgerAtlasRootView.receiptKeyMismatchExplanation)
  #expect(
    LedgerLifecycleOutcome(
      kind: .failed, recoveryImageExists: false, message: nil, failure: .receiptKeyMismatch
    ).needsRecoveryKey)
  #expect(
    LedgerAtlasRootView.recoveryKeyFailureMessage(for: LedgerReceiptTrustError.invalidKey)
      .hasPrefix("This file isn't the recovery key for this ledger."))
  #expect(
    LedgerAtlasRootView.recoveryKeyFailureMessage(for: LedgerReceiptTrustError.conflictingKeys)
      .contains("nothing was changed"))
  // The person has to be able to find the key that is in the way (#226).
  let conflict = LedgerAtlasRootView.recoveryKeyFailureMessage(
    for: LedgerReceiptTrustError.conflictingKeys)
  #expect(conflict.contains("Keys folder") && conflict.contains("Keychain"))
  #expect(
    LedgerAtlasRootView.recoveryKeyFailureMessage(for: LedgerStore.Error.incompatibleCanonicalStore)
      .hasPrefix("This recovery key doesn't open this ledger"))
  #expect(
    LedgerAtlasRootView.backupSavedMessage(sha256: "ab", needsRecoveryKey: true)
      .contains("Save recovery key…"))
  #expect(!LedgerAtlasRootView.backupSavedMessage(sha256: "ab").contains("recovery key"))
}

/// #190: a busy ledger, a full disk and a failing disk each say what to do, and none of them is
/// called damage or loses the copy in app storage.
@MainActor
@Test func storageFailuresSayWhatToDoNext() {
  let save = "Amount could not be saved."
  func edit(_ error: LedgerStore.Error) -> String {
    LedgerJourney.editFailureMessage(for: error, otherwise: save)
  }
  #expect(edit(.busy).contains("Wait a moment, then try again."))
  #expect(edit(.storageFull).contains("Free some space, then try again."))
  #expect(edit(.ioFailure(code: 778)).contains("Check that it is still connected"))
  #expect(!edit(.ioFailure(code: 778)).contains("778"))
  #expect(
    LedgerAtlasRootView.backupFailureMessage(for: LedgerStore.Error.storageFull)
      == "Backup could not be saved. The disk is full. Free some space, then try again.")
  #expect(
    LedgerAtlasRootView.backupPreviewFailureMessage(for: LedgerStore.Error.schemaMismatch)
      .contains("If it was a newer version, update the app"))
  let failures: [LedgerStoreLifecycle.Error] = [.busy, .storageFull, .ioFailure(code: 778)]
  for failure in failures {
    let message = LedgerAtlasRootView.lifecycleFailureMessage(.open, failure)
    #expect(!message.contains("damaged"))
    #expect(
      !LedgerAtlasRootView.shouldRemoveRefusedCopy(
        .init(kind: .failed, recoveryImageExists: false, message: nil, failure: failure)))
  }
}

/// An old recovery copy stops an upgrade; the words say how to clear it (#196).
@MainActor
@Test func anOldRecoveryCopyInTheWayIsNamed() {
  let message = LedgerAtlasRootView.lifecycleFailureMessage(
    .open, LedgerStoreLifecycle.Error.recoveryImageExists)
  #expect(message.hasPrefix("A recovery copy from an earlier upgrade is in the way"))
}

@MainActor
@Test func anUpgradeWithoutRoomSaysSo() {
  let message = LedgerAtlasRootView.lifecycleFailureMessage(
    .open, LedgerStoreLifecycle.Error.insufficientSpace)
  #expect(message.hasPrefix("There isn't enough free space on this Mac to upgrade this ledger."))
  #expect(message.hasSuffix("Nothing was changed."))
  // A write can also be refused for another reason while the disk is nearly full.
  let unwritten = LedgerAtlasRootView.lifecycleFailureMessage(
    .open, LedgerStoreLifecycle.Error.publicationFailed)
  #expect(unwritten.contains("a file could not be written"))
  #expect(unwritten.contains("enough free space"))
  // Making a new ledger has nothing to upgrade.
  #expect(
    LedgerAtlasRootView.lifecycleFailureMessage(
      .create, LedgerStoreLifecycle.Error.insufficientSpace).hasPrefix("The disk is full."))
  #expect(
    !LedgerAtlasRootView.shouldRemoveRefusedCopy(
      .init(
        kind: .failed, recoveryImageExists: false, message: nil, failure: .insufficientSpace)))
}

/// Owner-only, as Open Ledger's copy into app storage is (`LedgerLocations.importCopy`); the
/// store refuses a group- or world-readable file as an unsafe path before reading it.
private func writeFlowMoneyManagerBackup(to url: URL) throws {
  try LedgerDemoTour.writeMoneyManagerBackup(to: url)
  #expect(chmod(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0)
}
