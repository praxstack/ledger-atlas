import Foundation
import LedgerCore
import Observation

/// Keeps the exchange rates as fresh as the person asked for (#295). While the setting is off it
/// downloads nothing and holds no rates.
@MainActor
@Observable
final class ExchangeRateUpdater {
  typealias Frequency = LedgerProductSettings.ExchangeRates

  private struct Saved: Codable {
    var rates: LedgerExchangeRates?
    var updatedAt: Date?
    var triedAt: Date?
  }

  private(set) var rates: LedgerExchangeRates?
  private(set) var isUpdating = false
  /// The last try failed. The rates from before stay, with their day.
  private(set) var failed = false

  @ObservationIgnored private var saved: Saved
  @ObservationIgnored private var frequency = Frequency.off
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let now: () -> Date
  @ObservationIgnored private let download: @Sendable () async throws -> Data

  static let key = "ledger-atlas.exchange-rates.v1"
  /// After a failed try, such as without internet, the next one waits this long.
  static let retryAfter: TimeInterval = 3_600

  init(
    defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
    download: @escaping @Sendable () async throws -> Data
  ) {
    self.defaults = defaults
    self.now = now
    self.download = download
    saved =
      defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
      ?? Saved()
  }

  /// Follows the setting. Off also forgets the rates, so no total is worked out with them.
  func use(_ frequency: Frequency) {
    self.frequency = frequency
    guard frequency != .off else {
      saved = Saved()
      defaults.removeObject(forKey: Self.key)
      (rates, failed) = (nil, false)
      return
    }
    rates = saved.rates
  }

  func updateIfDue() async {
    guard isDue else { return }
    await update()
  }

  private var isDue: Bool {
    guard let interval = frequency.interval else { return false }
    // A time that is ahead was written before the Mac's clock was set back; it says nothing.
    func isOver(_ time: Date?, _ wait: TimeInterval) -> Bool {
      guard let time, time <= now() else { return true }
      return now().timeIntervalSince(time) >= wait
    }
    return isOver(saved.updatedAt, interval) && isOver(saved.triedAt, Self.retryAfter)
  }

  /// "Update Now", and what a due update runs.
  func update() async {
    guard frequency != .off, !isUpdating else { return }
    isUpdating = true
    defer { isUpdating = false }
    saved.triedAt = now()
    // In a task of its own, so choosing another frequency meanwhile doesn't break it off.
    let read = await Task { [download] in
      try? LedgerExchangeRates(ecbDailyFile: await download())
    }.value
    // Turned off while it ran: keep nothing.
    guard frequency != .off else { return }
    failed = read == nil
    if let read {
      saved.rates = read
      saved.updatedAt = now()
      rates = read
    }
    if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.key) }
  }
}

enum ExchangeRateWording {
  static let promise =
    "Off: Ledger Atlas never connects to the internet. When this is on, it downloads the European Central Bank's public list of daily rates from ecb.europa.eu. The bank sees your internet address, as any website does. Nothing about you or your ledger is sent, and the list is the same for everyone."

  static let use =
    "Overview then also shows about how much everything is worth in one currency. Your entries and balances never change."

  static func title(_ frequency: LedgerProductSettings.ExchangeRates) -> String {
    switch frequency {
    case .off: "Off"
    case .whenAsked: "Only when I ask"
    case .daily: "Every day"
    case .weekly: "Every week"
    case .monthly: "Every month"
    }
  }

  static func status(day: String?, isUpdating: Bool, failed: Bool) -> String {
    if isUpdating { return "Updating…" }
    let rates = day.map { "Rates of \($0)" }
    if failed {
      return [rates, "The last update didn't work."].compactMap { $0 }.joined(separator: ". ")
    }
    return rates ?? "No rates yet"
  }

  /// "About ₹1,25,000 with other currencies, at the European Central Bank's rates of 24 Dec."
  static func estimate(_ amount: String, day: String) -> String {
    "About \(amount) with other currencies, at the European Central Bank's rates of \(day)."
  }

  static func missing(_ units: [String]) -> String {
    "No exchange rate for \(units.joined(separator: ", ")), so there is no total with other currencies."
  }
}
