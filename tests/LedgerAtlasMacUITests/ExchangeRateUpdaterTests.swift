import Foundation
import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

private func file(_ day: String) -> Data {
  Data(
    "<Cube time='\(day)'><Cube currency='USD' rate='1.25'/><Cube currency='INR' rate='100'/></Cube>"
      .utf8)
}

private let list = file("2026-12-24")

/// A clock, a server and settings of the test's own.
@MainActor
private final class Bench {
  /// 25 December 2026, 06:13 UTC.
  var clock = Date(timeIntervalSince1970: 1_798_179_200)
  var answer: Data? = list
  var downloads = 0
  /// Runs while a download is under way.
  var meanwhile: () -> Void = {}
  let suite = "LedgerAtlasMacUITests.rates.\(UUID().uuidString)"
  let defaults: UserDefaults

  init() { defaults = UserDefaults(suiteName: suite)! }
  func clean() { defaults.removePersistentDomain(forName: suite) }

  private func serve() throws -> Data {
    downloads += 1
    meanwhile()
    guard let answer else { throw URLError(.notConnectedToInternet) }
    return answer
  }

  func updater(_ frequency: LedgerProductSettings.ExchangeRates) -> ExchangeRateUpdater {
    let updater = ExchangeRateUpdater(
      defaults: defaults, now: { [self] in MainActor.assumeIsolated { clock } },
      download: { [self] in try await serve() })
    updater.use(frequency)
    return updater
  }
}

@MainActor
@Test func exchangeRatesAreOffAndDownloadNothingUntilTurnedOn() async throws {
  #expect(LedgerProductSettings().exchangeRates == .off)
  let older = Data(#"{"appearance":"dark"}"#.utf8)
  #expect(try JSONDecoder().decode(LedgerProductSettings.self, from: older).exchangeRates == .off)
  let damaged = Data(#"{"exchangeRates":"hourly"}"#.utf8)
  #expect(try JSONDecoder().decode(LedgerProductSettings.self, from: damaged).exchangeRates == .off)

  let bench = Bench()
  defer { bench.clean() }
  let updater = bench.updater(.off)
  await updater.updateIfDue()
  await updater.update()
  #expect(bench.downloads == 0 && updater.rates == nil)

  // "Only when I ask" waits for Update Now.
  updater.use(.whenAsked)
  await updater.updateIfDue()
  #expect(bench.downloads == 0)
  await updater.update()
  #expect(bench.downloads == 1 && updater.rates?.covers("INR") == true && !updater.failed)
}

@MainActor
@Test(arguments: [
  // December has 31 days.
  (LedgerProductSettings.ExchangeRates.daily, 86_400.0), (.weekly, 604_800), (.monthly, 2_678_400),
])
func exchangeRatesUpdateAsOftenAsChosen(
  _ frequency: LedgerProductSettings.ExchangeRates, _ interval: Double
) async {
  let bench = Bench()
  defer { bench.clean() }
  await bench.updater(frequency).updateIfDue()
  #expect(bench.downloads == 1)
  bench.clock += interval - 1
  // The app was opened again: what it knew is still there, and nothing is due.
  let reopened = bench.updater(frequency)
  #expect(reopened.rates?.covers("USD") == true)
  await reopened.updateIfDue()
  #expect(bench.downloads == 1)
  bench.clock += 1
  await reopened.updateIfDue()
  #expect(bench.downloads == 2)
  // The Mac's clock was wrong and is set back a year: the saved time says nothing.
  bench.clock -= 31_536_000
  await reopened.updateIfDue()
  #expect(bench.downloads == 3)
}

@MainActor
@Test func aFailedUpdateKeepsTheOldRatesAndWaitsBeforeTheNext() async {
  let bench = Bench()
  defer { bench.clean() }
  let updater = bench.updater(.daily)
  await updater.updateIfDue()
  bench.clock += 86_400
  for answer in [nil, Data("<html>Sign in to the Wi-Fi</html>".utf8)] {
    bench.answer = answer
    await updater.updateIfDue()
    #expect(updater.failed && updater.rates?.covers("USD") == true)
    let tries = bench.downloads
    bench.clock += ExchangeRateUpdater.retryAfter - 1
    await updater.updateIfDue()
    #expect(bench.downloads == tries)
    bench.clock += 1
  }
  bench.answer = list
  await updater.updateIfDue()
  #expect(!updater.failed)
}

@Test func everyMonthNeverSkipsFebruary() throws {
  let january = Date(timeIntervalSince1970: 1_801_396_800)  // 31 January 2027, 12:00 UTC.
  let next = try #require(LedgerProductSettings.ExchangeRates.monthly.next(after: january))
  #expect(next.timeIntervalSince(january) == 28 * 86_400)
}

@MainActor
@Test func aListFromTheWrongDayIsRefused() async {
  let bench = Bench()
  defer { bench.clean() }
  let updater = bench.updater(.whenAsked)
  // The future is refused even with no rates yet.
  bench.answer = file("2026-12-26")
  await updater.update()
  #expect(updater.failed && updater.rates == nil)
  // At 11:00 UTC the 26th has begun on the date line.
  bench.clock = Date(timeIntervalSince1970: 1_798_196_400)
  await updater.update()
  #expect(!updater.failed && updater.rates?.day.day == 26)
  for (day, isRefused) in [("2099-01-01", true), ("2026-12-24", true), ("2026-12-26", false)] {
    bench.answer = file(day)
    await updater.update()
    #expect(updater.failed == isRefused, "\(day)")
    #expect(updater.rates?.day.day == 26 && updater.rates?.day.year == 2026)
  }
  // The Mac's clock is set back, so the rates here are from the future: a right file replaces them.
  bench.clock -= 2 * 86_400
  bench.answer = file("2026-12-24")
  await updater.update()
  #expect(!updater.failed && updater.rates?.day.day == 24)
}

@MainActor
@Test func noDownloadStartsByItselfWhilePaused() async {
  let bench = Bench()
  defer { bench.clean() }
  let updater = bench.updater(.off)
  await updater.follow(.daily, paused: true)
  #expect(bench.downloads == 0)
  // Unlocked: what fell due runs at once.
  let schedule = Task { await updater.follow(.daily, paused: false) }
  bench.meanwhile = { schedule.cancel() }
  await schedule.value
  #expect(bench.downloads == 1 && updater.rates?.covers("INR") == true)
}

@MainActor
@Test func aDamagedSavedListIsDropped() async throws {
  let bench = Bench()
  defer { bench.clean() }
  await bench.updater(.daily).updateIfDue()
  let saved = try #require(bench.defaults.data(forKey: ExchangeRateUpdater.key))
  let damaged = String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "1.25", with: "-1.25")
  bench.defaults.set(Data(damaged.utf8), forKey: ExchangeRateUpdater.key)
  let reopened = bench.updater(.daily)
  #expect(reopened.rates == nil)
  await reopened.updateIfDue()
  #expect(bench.downloads == 2 && reopened.rates?.covers("USD") == true)
}

@MainActor
@Test func turningExchangeRatesOffForgetsThem() async {
  let bench = Bench()
  defer { bench.clean() }
  let updater = bench.updater(.daily)
  await updater.updateIfDue()
  updater.use(.off)
  #expect(updater.rates == nil && bench.defaults.data(forKey: ExchangeRateUpdater.key) == nil)

  // Turned off while the list is still arriving.
  updater.use(.whenAsked)
  var brokenOff = false
  bench.meanwhile = {
    updater.use(.off)
    brokenOff = Task.isCancelled
  }
  await updater.update()
  #expect(brokenOff, "the download went on although rates are off")
  #expect(updater.rates == nil && !updater.isUpdating)
  #expect(bench.defaults.data(forKey: ExchangeRateUpdater.key) == nil)

  // Turned off and on again meanwhile: the broken-off download counts for nothing, not even as a
  // failure, and a new one starts at once.
  updater.use(.daily)
  bench.meanwhile = {
    updater.use(.off)
    updater.use(.daily)
  }
  await updater.updateIfDue()
  #expect(updater.rates == nil && !updater.failed && !updater.isUpdating)
  bench.meanwhile = {}
  let downloads = bench.downloads
  await updater.updateIfDue()
  #expect(bench.downloads == downloads + 1 && updater.rates?.covers("INR") == true)
}

@Test func theExchangeRateLinesSayWhatHappened() {
  #expect(ExchangeRateWording.status(day: nil, isUpdating: false, failed: false) == "No rates yet")
  #expect(
    ExchangeRateWording.status(day: "24 Dec 2026", isUpdating: false, failed: true)
      == "Rates of 24 Dec 2026. The last update didn't work.")
  #expect(ExchangeRateWording.promise.hasPrefix("Off: Ledger Atlas never connects to the internet."))
}
