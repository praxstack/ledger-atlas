import LedgerCore

/// Which palette slot each category is drawn in. A name's own slot is picked from the name alone, so
/// two names can share one. Where two categories of the same split would, the later one by name
/// moves to the next slot that is free among all it is split with. The slot belongs to the category,
/// not to the split, so it looks the same on every screen (#332).
struct LedgerCategoryColours: Equatable, Sendable {
  /// Only the categories that moved. Every other name keeps its own slot.
  private(set) var moved: [String: Int] = [:]

  init() {}

  /// `splits` are the category names of each split; `slot` gives a name's own slot of `count`.
  init(splits: Set<Set<String>>, count: Int, slot: (String) -> Int) {
    var beside: [String: Set<String>] = [:]
    for names in splits where names.count > 1 {
      for name in names { beside[name, default: []].formUnion(names.subtracting([name])) }
    }
    var given: [String: Int] = [:]
    for name in beside.keys.sorted() {
      let own = slot(name)
      let taken = Set(beside[name, default: []].compactMap { given[$0] })
      // Split with more categories than there are colours: it shares after all.
      let free = (0..<count).map { (own + $0) % count }.first { !taken.contains($0) } ?? own
      given[name] = free
      if free != own { moved[name] = free }
    }
  }

  /// The category names of every open split in the ledger, each set of names once.
  static func splits(
    in transactions: [LedgerTransactionSnapshot], categories: [LedgerCategory]
  ) -> Set<Set<String>> {
    var lines: [String: Set<String>] = [:]
    for transaction in transactions where transaction.currentRevision.lifecycle == .active {
      guard LedgerEntryEdit.isSplitLine(transaction),
        let purchase = transaction.links.first(where: { $0.kind == .split })?.fromTransactionID,
        let category = transaction.currentRevision.draft.categoryID
      else { continue }
      lines[purchase, default: []].insert(category)
    }
    guard !lines.isEmpty else { return [] }
    let names = Dictionary(
      categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    return Set(lines.values.map { Set($0.compactMap { names[$0] }) }.filter { $0.count > 1 })
  }
}
