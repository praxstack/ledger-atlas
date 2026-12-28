import Foundation
import Testing

@testable import LedgerCore

private func file(_ cubes: String, time: String = "2026-12-24") -> Data {
  Data(
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <gesmes:Envelope xmlns:gesmes="http://www.gesmes.org/xml/2002-08-01">
      <gesmes:subject>Reference rates</gesmes:subject>
      <Cube><Cube time='\(time)'>\(cubes)</Cube></Cube>
    </gesmes:Envelope>
    """.utf8)
}

private let usual = "<Cube currency='USD' rate='1.25'/><Cube currency='INR' rate='100'/>"

@Test func theBanksDailyFileIsRead() throws {
  let rates = try LedgerExchangeRates(ecbDailyFile: file(usual))
  #expect(rates.day == (try SourceLocalDate(year: 2026, month: 12, day: 24)))
  #expect(rates.perEuro == ["USD": try ExactDecimal("1.25"), "INR": try ExactDecimal("100")])
  #expect(rates.covers("EUR") && rates.covers("INR") && !rates.covers("AED"))
  let quoted = Data(#"<Cube time="2026-12-24"><Cube currency="USD" rate="1.25"/></Cube>"#.utf8)
  #expect(try LedgerExchangeRates(ecbDailyFile: quoted).covers("USD"))
}

@Test(arguments: [
  file(""), file(usual, time: "2026-13-24"), file(usual, time: "yesterday"),
  file("<Cube currency='USD' rate='0'/>"), file("<Cube currency='USD' rate='-1'/>"),
  file("<Cube currency='USD' rate='abc'/>"), file("<Cube currency='USD'/>"),
  file("<Cube currency='usd' rate='1.2'/>"),
  file(usual + "<Cube currency='USD' rate='1.3'/>"), Data("<html>Sign in</html>".utf8), Data(),
  Data(repeating: 32, count: LedgerExchangeRates.maximumBytes + 1),
  // Broken off, rates outside the day, rates only in a comment, and a document type.
  Data("<Cube time='2026-12-24'><Cube currency='USD' rate='1.25'/>".utf8),
  Data("<Cube><Cube currency='USD' rate='1.25'/><Cube time='2026-12-24'/></Cube>".utf8),
  Data(
    "<Cube><Cube time='2026-12-24'><Cube currency='USD' rate='1.25'/></Cube><Cube currency='INR' rate='100'/></Cube>"
      .utf8),
  file("<!-- \(usual) -->"),
  Data("<!DOCTYPE Cube><Cube time='2026-12-24'><Cube currency='USD' rate='1.25'/></Cube>".utf8),
])
func aFileThatIsNotTheBanksIsRefusedWhole(_ data: Data) {
  #expect(throws: LedgerExchangeRates.Error.unreadable) {
    try LedgerExchangeRates(ecbDailyFile: data)
  }
}

@Test func anEstimateAddsEveryCurrencyOrNone() throws {
  let rates = try LedgerExchangeRates(ecbDailyFile: file(usual))
  func amounts(_ values: [String: String]) throws -> [String: ExactDecimal] {
    try values.mapValues { try ExactDecimal($0) }
  }
  // 10 dollars are 8 euros, and 8 euros are 800 rupees. A debt counts against the rest.
  let all = rates.estimate(
    try amounts(["INR": "1000.40", "USD": "10", "EUR": "-2"]), in: "INR")
  #expect(all == (try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1600"))))
  let euros = rates.estimate(try amounts(["INR": "250", "EUR": "1"]), in: "EUR")
  #expect(euros?.amount == (try ExactDecimal("4")))
  #expect(rates.estimate(try amounts(["INR": "1", "AED": "5"]), in: "INR") == nil)
  #expect(rates.estimate(try amounts(["INR": "1"]), in: "AED") == nil)
}

@Test func anEstimateIsRoundedOnce() throws {
  // 51.20 rupees are 0.50000049 euros: a first rounding to 0.5 would then go down to 100.
  let rates = LedgerExchangeRates(
    day: try SourceLocalDate(year: 2026, month: 12, day: 24),
    perEuro: ["INR": try ExactDecimal("102.3999")])
  let total = rates.estimate(
    ["EUR": try ExactDecimal("100"), "INR": try ExactDecimal("51.20")], in: "EUR")
  #expect(total?.amount == (try ExactDecimal("101")))
}

@Test func savedRatesAreHeldToTheSameRules() throws {
  let day = try SourceLocalDate(year: 2026, month: 12, day: 24)
  let good = LedgerExchangeRates(day: day, perEuro: ["USD": try ExactDecimal("1.25")])
  let read = try JSONDecoder().decode(
    LedgerExchangeRates.self, from: JSONEncoder().encode(good))
  #expect(read == good)
  for (code, rate) in [("USD", "0"), ("USD", "-1.25"), ("dollar", "1.25")] {
    let bad = LedgerExchangeRates(day: day, perEuro: [code: try ExactDecimal(rate)])
    let data = try JSONEncoder().encode(bad)
    #expect(throws: LedgerExchangeRates.Error.unreadable) {
      try JSONDecoder().decode(LedgerExchangeRates.self, from: data)
    }
  }
}
