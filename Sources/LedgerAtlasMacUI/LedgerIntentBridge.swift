import Foundation

public struct LedgerIntentRequest: Equatable, Sendable {
  public enum Kind: Sendable {
    case addExpense
    case addIncome
    case addTransfer
    case createBackup
    case openBudgets
  }

  public let id: String
  public let kind: Kind
  public let amountLiteral: String?
  public let note: String?
  /// When the request was queued.
  public let createdAtMilliseconds: Int64
  /// The entry form opens with Upcoming beside it (#171): the daily reminder asks for this.
  public let showsUpcoming: Bool

  public init(
    id: String = UUID().uuidString, kind: Kind, amountLiteral: String? = nil, note: String? = nil,
    createdAtMilliseconds: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
    showsUpcoming: Bool = false
  ) {
    self.id = id
    self.kind = kind
    self.amountLiteral = amountLiteral
    self.note = note
    self.createdAtMilliseconds = createdAtMilliseconds
    self.showsUpcoming = showsUpcoming
  }

  /// A request older than this is dropped instead of acted on, so a request the app never got
  /// to (locked, quit, no ledger) can't jam the queue or surprise the person later.
  public static let lifetimeMilliseconds: Int64 = 10 * 60 * 1000

  public func isExpired(atMilliseconds now: Int64) -> Bool {
    now - createdAtMilliseconds > Self.lifetimeMilliseconds || createdAtMilliseconds > now + 60_000
  }
}

/// Hands a Shortcuts request to the window. The intents run in the app's own process
/// (`openAppWhenRun`), so the request stays in memory: nothing has to be shared through the App
/// Group, which the ad-hoc build can't use (#201), and a note is never written to disk outside
/// the ledger.
@MainActor
public enum LedgerIntentBridge {
  nonisolated public static let didEnqueueNotification = Notification.Name(
    "LedgerAtlas.intentBridge.didEnqueue")
  private static var queued: LedgerIntentRequest?

  nonisolated package static func nowMilliseconds() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }

  /// Queues one request. A queued request that is still fresh is never overwritten; an expired
  /// one is replaced.
  public static func enqueue(_ request: LedgerIntentRequest) throws {
    try enqueue(request, now: nowMilliseconds())
  }

  package static func enqueue(_ request: LedgerIntentRequest, now: Int64) throws {
    if let queued, !queued.isExpired(atMilliseconds: now) {
      throw LedgerIntentError.alreadyPending
    }
    queued = request
    NotificationCenter.default.post(name: didEnqueueNotification, object: nil)
  }

  /// Earlier versions kept the request, with its amount and note, in the App Group's settings.
  /// One they never got to is removed, not acted on.
  package static func removeRequestSavedByEarlierVersions(
    in defaults: UserDefaults? = UserDefaults(
      suiteName: RedactedWidgetProjectionStore.appGroupIdentifier)
  ) {
    guard defaults?.object(forKey: earlierKey) != nil else { return }
    defaults?.removeObject(forKey: earlierKey)
  }
  package static let earlierKey = "ledger-atlas.pending-intent.v1"

  /// Takes the queued request. An expired one is cleared and never returned.
  public static func consume() -> LedgerIntentRequest? {
    removeRequestSavedByEarlierVersions()
    return consume(now: nowMilliseconds())
  }

  package static func consume(now: Int64) -> LedgerIntentRequest? {
    guard let request = queued else { return nil }
    queued = nil
    return request.isExpired(atMilliseconds: now) ? nil : request
  }
}

public enum LedgerIntentError: Error, Equatable, Sendable {
  case alreadyPending
}
