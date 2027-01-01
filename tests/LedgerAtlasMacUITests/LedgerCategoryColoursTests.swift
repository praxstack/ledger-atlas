import LedgerCore
import Testing

@testable import LedgerAtlasMacUI

/// A made-up palette of four, where a name's own slot is its length.
private func colours(_ splits: Set<Set<String>>) -> LedgerCategoryColours {
  LedgerCategoryColours(splits: splits, count: 4) { $0.count % 4 }
}

@Test func onlyCategoriesThatShareASplitAndAColourMove() {
  #expect(colours([]).moved.isEmpty)
  #expect(colours([["a", "bb", "ccc"]]).moved.isEmpty)
  // "a" and "b" are never split together, so they may share.
  #expect(colours([["a", "cc"], ["b", "cc"]]).moved.isEmpty)
  #expect(colours([["a", "b"]]).moved == ["b": 2])
  // The next slot is taken by a category of the same split, so the one after it is used.
  #expect(colours([["a", "aa", "b"]]).moved == ["b": 3])
}

@Test func aCategoryKeepsOneColourAcrossItsSplits() {
  // "b" is split with "a" in one payment and with "cc" in another: it avoids both.
  let both = colours([["a", "b"], ["b", "cc"]])
  let slots = ["a", "b", "cc"].map { both.moved[$0] ?? $0.count % 4 }
  #expect(slots[0] != slots[1] && slots[1] != slots[2])
}

@Test func aSplitOfMoreCategoriesThanColoursSharesAgain() {
  let names: Set<String> = ["a", "b", "c", "d", "e"]
  let crowded = colours([names])
  let slots = names.sorted().map { crowded.moved[$0] ?? 1 }
  #expect(Set(slots.prefix(4)).count == 4)
  #expect(slots[4] == 1)
}

// MARK: - Main categories

/// Every category starts at the first place, so what moves it is only what came before.
private func colours(
  _ categories: [LedgerCategory], splits: Set<Set<String>> = [], count: Int = 4
) -> LedgerCategoryColours {
  LedgerCategoryColours(categories: categories, splits: splits, count: count) { _ in 0 }
}

private func category(
  _ name: String, _ kind: LedgerCategoryKind = .expense, parent: LedgerCategory? = nil,
  order: Int = 0, lifecycle: LedgerLifecycleState = .active
) throws -> LedgerCategory {
  let origin = try LedgerOrigin(id: String(repeating: "0", count: 64), label: "local")
  let key = name.utf8.map { String($0, radix: 16) }.joined()
  return try LedgerCategory(
    id: String((key + String(repeating: "0", count: 64)).prefix(64)), name: name, kind: kind,
    origin: origin, lifecycle: lifecycle, parentID: parent?.id, displayOrder: order)
}

@Test func mainCategoriesShareNoColourWhileThereAreFreeOnes() throws {
  let names = ["Food", "Rent", "Transport", "Fun", "Health"]
  let roles = try names.enumerated().map { try category($0.element, order: $0.offset) }
  let all = colours(roles)
  #expect(names.map { all.role(of: $0) } == [0, 1, 2, 3, 0].map { .spending($0) })
}

@Test func aNewCategoryRecoloursNoOther() throws {
  let before = try [category("Food", order: 0), category("Rent", order: 1)]
  let after = try before + [category("Art", order: 2)]
  for name in ["Food", "Rent"] {
    #expect(colours(before).role(of: name) == colours(after).role(of: name))
  }
  #expect(colours(after).role(of: "Art") == .spending(2))
}

@Test func aClosedCategoryTakesNoColourFromAnOpenOne() throws {
  let all = try colours([
    category("Old", order: 0, lifecycle: .tombstoned), category("Food", order: 1),
    category("Rent", order: 2),
  ], count: 2)
  #expect(all.role(of: "Food") == .spending(0))
  #expect(all.role(of: "Rent") == .spending(1))
}

@Test func subcategoriesWearTheirMainCategorysColour() throws {
  let rent = try category("Rent", order: 0)
  let food = try category("Food", order: 1)
  let groceries = try category("Groceries", parent: food)
  let all = colours([rent, food, groceries])
  #expect(all.role(of: "Food") == .spending(1))
  #expect(all.role(of: "Groceries") == .spending(1))
  #expect(all.role(of: "Food › Groceries") == .spending(1))
  // Split together, they have to differ, under either name.
  let split = colours([rent, food, groceries], splits: [["Food", "Groceries"]])
  #expect(split.role(of: "Food") == .spending(1))
  #expect(split.role(of: "Groceries") == .spending(2))
  #expect(split.role(of: "Food › Groceries") == .spending(2))
}

@Test func subcategoriesFollowAMainCategoryThatASplitMoved() throws {
  // Two places for three main categories, so Food and Transport share one until a split.
  let food = try category("Food", order: 0)
  let rent = try category("Rent", order: 1)
  let transport = try category("Transport", order: 2)
  let fuel = try category("Fuel", parent: transport)
  let tolls = try category("Tolls", parent: transport)
  let all = [food, rent, transport, fuel, tolls]
  #expect(colours(all, count: 2).role(of: "Fuel") == .spending(0))
  let split = colours(all, splits: [["Food", "Transport"]], count: 2)
  for name in ["Transport", "Fuel", "Transport › Fuel", "Tolls"] {
    #expect(split.role(of: name) == .spending(1))
  }
  // One that is split with its main category still differs from it.
  let both = colours(all, splits: [["Food", "Transport"], ["Transport", "Tolls"]], count: 2)
  #expect(both.role(of: "Fuel") == .spending(1))
  #expect(both.role(of: "Tolls") == .spending(0))
}

@Test func twoSubcategoriesOfOneNameLookAlikeOnEveryScreen() throws {
  // Some screens show the name and some the full label. Each must be the same colour on all.
  let origin = try LedgerOrigin(id: String(repeating: "0", count: 64), label: "local")
  let food = try category("Food", order: 0)
  let rent = try category("Rent", order: 1)
  let others = try [food, rent].enumerated().map {
    try LedgerCategory(
      id: String(repeating: "\($0.offset + 1)", count: 64), name: "Other", kind: .expense,
      origin: origin, parentID: $0.element.id)
  }
  let all = colours([food, rent] + others)
  #expect(all.role(of: "Food › Other") == all.role(of: "Other"))
  #expect(all.role(of: "Rent › Other") == all.role(of: "Other"))
}

@Test func anOpenCategoryDecidesANamesColour() throws {
  let origin = try LedgerOrigin(id: String(repeating: "0", count: 64), label: "local")
  func gifts(_ digit: String, _ lifecycle: LedgerLifecycleState, order: Int) throws
    -> LedgerCategory
  {
    try LedgerCategory(
      id: String(repeating: digit, count: 64), name: "Gifts", kind: .expense, origin: origin,
      lifecycle: lifecycle, displayOrder: order)
  }
  let all = try colours([
    gifts("1", .tombstoned, order: 0), category("Food", order: 1), gifts("2", .active, order: 2),
  ])
  #expect(all.role(of: "Food") == .spending(0))
  #expect(all.role(of: "Gifts") == .spending(1))
}

@Test func greenSaysMoneyInAndSlateSaysNotFiled() throws {
  let all = try colours([
    category("Salary", .income), category("Other", .income), category("Other expenses"),
  ])
  #expect(all.role(of: "Salary") == .moneyIn)
  #expect(all.role(of: nil, isMoneyIn: true) == .moneyIn)
  #expect(all.role(of: nil) == .neutral)
  #expect(all.role(of: "Uncategorized") == .neutral)
  // A category named like a kind of entry says nothing about entries without one.
  let named = try colours([category("Income"), category("Transfer")])
  #expect(named.role(of: "Transfer") == .spending(1))
  #expect(named.role(of: nil, isMoneyIn: true) == .moneyIn)
  #expect(named.role(of: nil) == .neutral)
  // Spending and income categories of one name: green is never spending.
  let origin = try LedgerOrigin(id: String(repeating: "0", count: 64), label: "local")
  let both = try [LedgerCategoryKind.income, .expense].enumerated().map {
    try LedgerCategory(
      id: String(repeating: "\($0.offset + 1)", count: 64), name: "Gifts", kind: $0.element,
      origin: origin)
  }
  #expect(colours(both).role(of: "Gifts") == .spending(0))
}
