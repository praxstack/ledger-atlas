import Foundation
import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

private let list = Data(
  "<Cube time='2026-12-24'><Cube currency='USD' rate='1.25'/><Cube currency='INR' rate='100'/></Cube>"
    .utf8)

/// A clock, a server and settings of the test's own.
@MainActor
private final class Bench {
  var clock = Date(timeIntervalSince1970: 1_798_000_000)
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
  (LedgerProductSettings.ExchangeRates.daily, 86_400.0), (.weekly, 604_800), (.monthly, 2_592_000),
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
  bench.meanwhile = { updater.use(.off) }
  await updater.update()
  #expect(updater.rates == nil && !updater.isUpdating)
  #expect(bench.defaults.data(forKey: ExchangeRateUpdater.key) == nil)
}

@Test func theExchangeRateLinesSayWhatHappened() {
  #expect(ExchangeRateWording.status(day: nil, isUpdating: false, failed: false) == "No rates yet")
  #expect(
    ExchangeRateWording.status(day: "24 Dec 2026", isUpdating: false, failed: true)
      == "Rates of 24 Dec 2026. The last update didn't work.")
  #expect(ExchangeRateWording.promise.hasPrefix("Off: Ledger Atlas never connects to the internet."))
}
