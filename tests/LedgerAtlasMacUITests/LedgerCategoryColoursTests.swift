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
