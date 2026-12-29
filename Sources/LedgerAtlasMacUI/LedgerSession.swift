import Foundation
import LedgerCore
import LedgerStore
import Observation

private final class SecurityScopeLease: @unchecked Sendable {
  private let lock = NSLock()
  private let url: URL
  private let stop: (URL) -> Void
  private var owners: Int

  init(url: URL, owners: Int = 2, stop: @escaping (URL) -> Void) {
    self.url = url
    self.owners = owners
    self.stop = stop
  }

  func release() {
    let shouldStop = lock.withLock {
      owners -= 1
      return owners == 0
    }
    if shouldStop { stop(url) }
  }
}

private final class SecurityScopeLeaseRegistry: @unchecked Sendable {
  private let lock = NSLock()
  private var leases: [Int: SecurityScopeLease] = [:]

  func insert(_ lease: SecurityScopeLease, for generation: Int) {
    lock.withLock { leases[generation] = lease }
  }

  func lease(for generation: Int) -> SecurityScopeLease? {
    lock.withLock { leases[generation] }
  }

  func release(for generation: Int) {
    lock.withLock { leases.removeValue(forKey: generation) }?.release()
  }

  func releaseAll() {
    let released = lock.withLock { () -> [SecurityScopeLease] in
      defer { leases.removeAll() }
      return Array(leases.values)
    }
    for lease in released { lease.release() }
  }
}

@MainActor
@Observable
package final class LedgerSession {
  package enum Screen: Equatable { case noLedger, loading, loaded, unavailable }

  package struct Presentation: Sendable {
    struct Account: Identifiable, Sendable {
      let id: String
      let name: String
      let detail: String
    }

    struct Transaction: Identifiable, Sendable {
      let id: String
      let title: String
      let day: String
      let amount: CurrencyAmount
      var detail: String { detail(hidingAmounts: false) }

      /// "2026-03-01 · 12.30 USD", with the amount as bullets when amounts are hidden (#173).
      func detail(hidingAmounts: Bool) -> String {
        let money = LedgerDisplayFormatter(
          locale: Locale(identifier: "en_US_POSIX"), hidesAmounts: hidingAmounts)
        return "\(day) · \(money.plain(amount))"
      }
    }

    let accounts: [Account]
    let transactions: [Transaction]
    let undisplayedImportedEventCount: Int

    package init(snapshot: LedgerStore.LedgerReadSnapshot) {
      accounts = snapshot.accounts.map {
        .init(
          id: $0.id, name: $0.name,
          detail: "\($0.currencyUnit) · \($0.lifecycle.rawValue.capitalized)")
      }
      transactions = snapshot.transactions.map {
        let date = $0.currentRevision.draft.occurredAt.localDateTime.date
        let effect = $0.currentRevision.draft.movement[0]
        let tombstone = $0.currentRevision.lifecycle == .tombstoned
        return Transaction(
          id: $0.id,
          title: tombstone
            ? "Deleted \($0.currentRevision.draft.kindName.capitalized)"
            : $0.currentRevision.draft.kindName.capitalized,
          day: String(format: "%04d-%02d-%02d", date.year, date.month, date.day),
          amount: effect.amount
        )
      }
      undisplayedImportedEventCount = snapshot.undisplayedImportedEventCount
    }
  }

  package enum State {
    case noLedger
    case loading
    case loaded(Presentation)
    case unavailable
  }

  package private(set) var state: State = .noLedger
  /// The ledger being opened is being upgraded to this version's format.
  package private(set) var isUpgrading = false
  /// The ledger the store is checking now, before anything of it can be shown.
  package private(set) var openingLedger: URL?
  /// Who waits for each file being opened. A file with no entry isn't being opened.
  @ObservationIgnored private var openingQueue: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var openGeneration = 0
  private let load: @Sendable (URL) -> Presentation?
  private let startScope: (URL) -> Bool
  private let stopScope: (URL) -> Void
  private let scopedLeases = SecurityScopeLeaseRegistry()
  private var loadingGenerations: Set<Int> = []
  private var loads: [Int: Task<Void, Never>] = [:]

  package init(
    testingLoader: (@Sendable (URL) -> Presentation?)? = nil,
    testingScopeStarter: ((URL) -> Bool)? = nil,
    testingScopeStopper: ((URL) -> Void)? = nil
  ) {
    load =
      testingLoader ?? { url in
        guard let store = try? LedgerStore.openReadOnly(at: url) else { return nil }
        return try? Presentation(snapshot: store.readSnapshot())
      }
    startScope = testingScopeStarter ?? { $0.startAccessingSecurityScopedResource() }
    stopScope = testingScopeStopper ?? { $0.stopAccessingSecurityScopedResource() }
  }

  package var screen: Screen {
    switch state {
    case .noLedger: .noLedger
    case .loading: .loading
    case .loaded: .loaded
    case .unavailable: .unavailable
    }
  }

  @discardableResult
  package func open(_ url: URL, requiresSecurityScope: Bool = false) -> Bool {
    close()
    openGeneration &+= 1
    let generation = openGeneration
    state = .loading
    if requiresSecurityScope {
      guard startScope(url) else {
        state = .unavailable
        return false
      }
      scopedLeases.insert(SecurityScopeLease(url: url, stop: stopScope), for: generation)
    }
    let load = load
    let lease = scopedLeases.lease(for: generation)
    loadingGenerations.insert(generation)
    loads[generation] = Task.detached { [weak self, lease] in
      let presentation = load(url)
      lease?.release()
      await MainActor.run {
        self?.finishLoad(generation: generation, presentation: presentation)
      }
    }
    return true
  }

  @discardableResult
  package func openValidated(
    _ url: URL, snapshot: LedgerStore.LedgerReadSnapshot,
    requiresSecurityScope: Bool = false
  ) -> Bool {
    close()
    openGeneration &+= 1
    if requiresSecurityScope {
      guard startScope(url) else {
        state = .unavailable
        return false
      }
      scopedLeases.insert(
        SecurityScopeLease(url: url, owners: 1, stop: stopScope), for: openGeneration)
    }
    state = .loaded(Presentation(snapshot: snapshot))
    return true
  }

  /// Shows that `url` is being opened while the store checks or upgrades it, which takes a minute
  /// or more for a large ledger. Without a `url`, an upgrade the app lock left running is shown.
  /// What follows is `openValidated` or `close`.
  package func beginOpening(_ url: URL?, upgrading: Bool = false) {
    close()
    openingLedger = url
    isUpgrading = upgrading
    state = .loading
  }

  /// Whether an earlier request still has `url`, so that `waitForTurn` would wait.
  package func isBeingOpened(_ url: URL) -> Bool { openingQueue[Self.turn(for: url)] != nil }

  /// The folder's links are resolved, as in `LedgerLocations.isSameFile`. The file may not exist.
  private static func turn(for url: URL) -> String {
    url.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
      .appendingPathComponent(url.lastPathComponent).path
  }

  /// Waits until no earlier request is still opening `url`, then takes its place. The store refuses
  /// a second opening of the same file as busy, and an opening that was replaced or stopped by
  /// the app lock goes on until its checks end. Returns the turn, to give back with `endTurn`.
  package func waitForTurn(toOpen url: URL) async -> String {
    let key = Self.turn(for: url)
    while openingQueue[key] != nil {
      await withCheckedContinuation { openingQueue[key]?.append($0) }
    }
    openingQueue[key] = []
    return key
  }

  package func endTurn(_ turn: String) {
    let waiting = openingQueue.removeValue(forKey: turn) ?? []
    for next in waiting { next.resume() }
  }

  package func close() {
    openGeneration &+= 1
    isUpgrading = false
    openingLedger = nil
    for load in loads.values { load.cancel() }
    releaseAllScopes()
    state = .noLedger
  }

  private func finishLoad(generation: Int, presentation: Presentation?) {
    loadingGenerations.remove(generation)
    loads[generation] = nil
    guard generation == openGeneration else {
      releaseScope(for: generation)
      return
    }
    state = presentation.map(State.loaded) ?? .unavailable
    if presentation == nil { releaseScope(for: generation) }
  }

  deinit {
    scopedLeases.releaseAll()
  }

  private func releaseAllScopes() {
    scopedLeases.releaseAll()
  }

  private func releaseScope(for generation: Int) {
    scopedLeases.release(for: generation)
  }
}
