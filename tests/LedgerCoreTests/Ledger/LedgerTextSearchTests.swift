import Foundation
import Testing

@testable import LedgerCore

/// #282: what people type to find an entry, against one entry's words.
@Test func everyTypedWordIsSomewhereInTheEntry() throws {
  let origin = try LedgerOrigin(id: String(repeating: "9", count: 64), label: "local")
  let account = try StableLedgerID.account(
    origin: origin, localKey: String(repeating: "1", count: 64))
  let category = try StableLedgerID.category(
    origin: origin, localKey: String(repeating: "2", count: 64))
  let draft = try LedgerTransactionDraft(
    effects: [
      try LedgerTransactionEffect(
        accountID: account, direction: .decrease,
        amount: try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1250")))
    ], categoryID: category, kind: .expense,
    occurredAt: SourceTemporal(
      startOf: SourceLocalDate(year: 2026, month: 3, day: 10),
      in: SourceTimeZone(fixedOffsetSeconds: 0)), note: "Chai at the office", origin: origin)
  func finds(_ typed: String, lifecycle: LedgerLifecycleState = .active) -> Bool {
    LedgerTextSearch(typed).matches(
      LedgerTextSearch.text(
        of: draft, lifecycle: lifecycle, accountNames: [account: "HDFC Bank"],
        categoryNames: [category: "Café"], tagNames: ["Goa trip"]),
      amounts: draft.effects.map(\.amount.amount))
  }
  for typed in [
    "", "  ", "chai", "OFFICE chai", "hdfc", "cafe", "CAFÉ", "goa", "#goa", "expense", "inr",
    "1250", "1,250", "1,250.00", "₹1,250", "1250.0 hdfc",
  ] {
    #expect(finds(typed), "\(typed)")
  }
  for typed in ["rent", "chai rent", "1,25", "1251", "1,251", "closed", "₹", "#"] {
    #expect(!finds(typed), "\(typed)")
  }
  #expect(finds("closed", lifecycle: .tombstoned))
}

/// #326: some backups store 33.30 with a binary tail. The screen shows 33.30, so typing it works.
@Test func anAmountIsFoundAsItIsShown() throws {
  let stored = try ExactDecimal("33.299999999999997")
  func finds(_ typed: String) -> Bool {
    LedgerTextSearch(typed).matches("expense", amounts: [stored])
  }
  #expect(finds("33.30") && finds("33.3") && finds("33.299999999999997"))
  #expect(!finds("33.29") && !finds("33"))
}
