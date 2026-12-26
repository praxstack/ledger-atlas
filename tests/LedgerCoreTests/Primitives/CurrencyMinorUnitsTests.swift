import Foundation
import LedgerCore
import Testing

@Suite("Currency minor units and moved dates")
struct CurrencyMinorUnitsTests {
  @Test("each currency's smallest unit follows ISO 4217, two decimals when unknown")
  func digits() {
    #expect(CurrencyMinorUnits.digits(for: "INR") == 2)
    #expect(CurrencyMinorUnits.digits(for: "USD") == 2)
    #expect(CurrencyMinorUnits.digits(for: "JPY") == 0)
    #expect(CurrencyMinorUnits.digits(for: "KWD") == 3)
    #expect(CurrencyMinorUnits.digits(for: "ZZZ") == 2)
  }

  @Test("how an amount was typed doesn't change the scale it is shared at (#194)")
  func shareScale() throws {
    func scale(_ literal: String, _ unit: String) throws -> Int {
      try CurrencyAmount(unitCode: unit, amount: ExactDecimal(literal)).shareScale
    }
    #expect(try scale("100", "INR") == 2)
    #expect(try scale("100.00", "INR") == 2)
    #expect(try scale("100.000", "INR") == 2)
    #expect(try scale("100", "JPY") == 0)
    #expect(try scale("100.00", "JPY") == 0)
    // An amount finer than its currency keeps its own digits.
    #expect(try scale("1.125", "INR") == 3)
  }

  @Test("moving a date keeps the time, zone and precision (#188)")
  func movedKeepsTheTime() throws {
    let zone = try SourceTimeZone(ianaIdentifier: "Asia/Kolkata")
    let evening = try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: 3, day: 10), hour: 18, minute: 45),
      in: zone, precision: .minute)
    let target = try SourceLocalDate(year: 2026, month: 2, day: 28)
    let moved = try evening.moved(to: target)
    #expect(moved.localDay == target)
    #expect(moved.localDateTime.hour == 18)
    #expect(moved.localDateTime.minute == 45)
    #expect(moved.precision == .minute)
    #expect(moved.timeZone == zone)
    let same = try evening.moved(to: evening.localDay)
    #expect(same == evening)
  }

  @Test("a time the clocks skip that day falls back to the start of the day")
  func movedOntoAClockChange() throws {
    // New York skips 02:00 to 03:00 on 8 March 2026.
    let zone = try SourceTimeZone(ianaIdentifier: "America/New_York")
    let early = try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: 3, day: 7), hour: 2, minute: 30),
      in: zone, precision: .minute)
    let target = try SourceLocalDate(year: 2026, month: 3, day: 8)
    let moved = try early.moved(to: target)
    #expect(moved.localDay == target)
    #expect(moved.localDateTime.hour == 0)
  }
}
