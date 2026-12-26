import LedgerCore
import Testing

@Test func amountsAreReadTheWayPeopleWriteThem() {
  let read = [
    "1250": "1250", "1250.50": "1250.50", " 40 ": "40", "1,250": "1250", "1,250.50": "1250.50",
    "12,34,567": "1234567", "1,234,567.8": "1234567.8", "123,456": "123456", "1,23,456": "123456",
    "-1,250": "-1250", "0.5": "0.5", ".5": ".5",
  ]
  for (typed, literal) in read {
    #expect(AmountInput.literal(typed) == literal, "\(typed)")
  }
}

@Test func anAmountThatCouldMeanTwoThingsIsRefused() {
  // "1,25" is 1.25 to some people and a slip of 125 to others; neither is guessed.
  let refused = [
    "", " ", "abc", "1,25", "4,00", "12,5,0", ",250", "1,250,", "1,,250", "1234,567", "123,45,678",
    "1,234,56,789", "1.250,50", "1,250.", "1,250.5.0", "1 250", "$4.00", "4.00 USD", "1e3",
    "\u{0664}", "1,\u{0662}50",
  ]
  for typed in refused {
    #expect(AmountInput.literal(typed) == nil, "\(typed)")
  }
}
