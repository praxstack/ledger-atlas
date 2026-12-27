import Foundation
import LedgerWeb
import Observation

/// Owns the phone and iPad view (the read-only web portal) for the whole app, so the app, not a
/// view that may or may not be on screen, decides when it stops. It stops when the app locks,
/// when a different ledger opens or the ledger closes, and when the person stops it. The portal
/// itself also stops on sleep, on a home-network change and after the idle timeout. While locked it cannot start.
@MainActor
@Observable
public final class LedgerPortalController {
  public enum StopReason: Equatable, Sendable {
    case requested
    case locked
    case ledgerChanged
    case stoppedByPortal
  }

  public enum Error: Swift.Error, Equatable, Sendable {
    case locked
    /// A different ledger opened while the view was starting.
    case ledgerChanged
  }

  /// The pairing address while running.
  public private(set) var url: URL?
  public private(set) var scope: LedgerWebPortalScope?
  public private(set) var lastStopReason: StopReason?
  public private(set) var isLocked = false
  /// The Mac's settings the pages follow (locale, period, Hide amounts). The app keeps this
  /// current, so a change on the Mac shows on the next refresh.
  @ObservationIgnored public var pageSettings = LedgerProductSettings()

  @ObservationIgnored private let portal: LedgerWebPortal
  @ObservationIgnored private var servedLedger: URL?
  /// Bumped when a start in progress must not go live (the ledger changed under it).
  @ObservationIgnored private var startGeneration = 0
  @ObservationIgnored package private(set) var isStarting = false

  public init(portal: LedgerWebPortal = LedgerWebPortal()) {
    self.portal = portal
    portal.onStop = { [weak self] in
      Task { @MainActor in self?.portalDidStop() }
    }
    portal.onPairingChange = { [weak self] next in
      Task { @MainActor in self?.pairingDidChange(next) }
    }
  }

  public var isRunning: Bool { url != nil }

  /// Starts the view for `ledger` (nil when none is open). `pages` builds each page from the
  /// ledger as it is when the page is asked for, so edits on the Mac show on the next refresh.
  public func start(
    scope: LedgerWebPortalScope, ledger: URL?, pages: @escaping LedgerWebPageSource
  ) async throws -> URL {
    guard !isLocked else { throw Error.locked }
    // One start at a time, so a second one can't overtake the first.
    guard !isStarting else { throw LedgerWebPortal.Error.alreadyRunning }
    servedLedger = ledger?.standardizedFileURL
    startGeneration += 1
    let generation = startGeneration
    isStarting = true
    defer { isStarting = false }
    let started: URL
    do {
      started = try await portal.start(scope: scope, pages: pages)
    } catch {
      // A lock during the start cancels the listener: say that, not that it failed.
      if isLocked { throw Error.locked }
      throw error
    }
    // The app may have locked, or opened another ledger, while the listener was coming up.
    guard !isLocked else {
      stop(.locked)
      throw Error.locked
    }
    guard generation == startGeneration else {
      stop(.ledgerChanged)
      throw Error.ledgerChanged
    }
    url = started
    self.scope = scope
    lastStopReason = nil
    return started
  }

  public func stop(_ reason: StopReason = .requested) {
    let wasRunning = url != nil || portal.url != nil
    portal.stop()
    url = nil
    scope = nil
    servedLedger = nil
    if wasRunning { lastStopReason = reason }
  }

  public func lockDidChange(isLocked locked: Bool) {
    isLocked = locked
    if locked { stop(.locked) }
  }

  public func ledgerDidChange(to ledger: URL?) {
    guard ledger?.standardizedFileURL != servedLedger else { return }
    if isStarting { startGeneration += 1 }
    guard url != nil else { return }
    stop(.ledgerChanged)
  }

  /// A device paired, so the code on screen moves on to a fresh key for the next device.
  private func pairingDidChange(_ next: URL) {
    guard url != nil, portal.url == next else { return }
    url = next
  }

  private func portalDidStop() {
    // Sleep or the idle timeout stopped the listener underneath us.
    guard url != nil, portal.url == nil else { return }
    url = nil
    scope = nil
    servedLedger = nil
    lastStopReason = .stoppedByPortal
  }
}
