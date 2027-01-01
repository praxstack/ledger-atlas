import LedgerCore

/// What each category is drawn in, the same on every screen. Spending has a colour per main
/// category, income is always green and everything else is slate, so green only ever says money in
/// and slate that nothing was filed.
///
/// Names stand for categories here because a tile, a key and a bar all know the name they show.
/// Where two categories of the same split would share a colour, the later one by name moves to the
/// next place that is free among all it is split with. The place belongs to the category, not to
/// the split, so it looks the same on every screen (#332).
struct LedgerCategoryColours: Equatable, Sendable {
  /// Only the categories a split moved. Every other name keeps its own slot.
  private(set) var moved: [String: Int] = [:]

  /// Every spending category's place among the colours, by its name and by its full label
  /// ("Food › Groceries").
  private var slots: [String: Int] = [:]
  private var incomeNames: Set<String> = []

  /// What a name's colour says.
  enum Role: Equatable {
    /// Spending, in the colour at this place.
    case spending(Int)
    /// Income, in the green of its amounts.
    case moneyIn
    /// Money moved or not filed yet.
    case neutral
  }

  init() {}

  /// The colours of a ledger's categories. Each main category starts at its own place and takes
  /// the next one that the fewest others have, so none is shared while there are free ones. The
  /// order is the person's, where a new category comes last, so adding one recolours no other.
  /// Subcategories wear the colour of their main category, unless a split needs them apart.
  init(
    categories: [LedgerCategory], splits: Set<Set<String>>, count: Int, start: (String) -> Int
  ) {
    let tree = CategoryTree(categories)
    var slots: [String: Int] = [:]
    var labels: [String: String] = [:]
    var income: Set<String> = []
    var uses = Array(repeating: 0, count: count)
    var rootSlots: [String: Int] = [:]
    for root in tree.children(of: nil) where root.kind == .expense {
      // A merged or closed category has no new entries: it takes no colour from an open one.
      let places = (0..<count).map { (start(root.name) + $0) % count }
      let fewest = uses.min() ?? 0
      let slot = places.first { uses[$0] == fewest } ?? 0
      if root.lifecycle == .active { uses[slot] += 1 }
      rootSlots[root.id] = slot
      // Two categories can have one name. A main one decides what the name looks like.
      if slots[root.name] == nil { slots[root.name] = slot }
    }
    for category in categories.sorted(by: CategoryTree.order) {
      let label = tree.label(for: category.id) ?? category.name
      guard category.kind == .expense else {
        if category.kind == .income { income.formUnion([category.name, label]) }
        continue
      }
      guard let slot = tree.path(to: category.id).first.flatMap({ rootSlots[$0.id] }) else { continue }
      if slots[category.name] == nil { slots[category.name] = slot }
      if label != category.name {
        slots[label] = slot
        labels[label] = category.name
      }
    }
    self.init(
      splits: Set(splits.map { $0.filter { slots[$0] != nil } }), count: count,
      slot: { slots[$0] ?? start($0) })
    for (name, slot) in moved { slots[name] = slot }
    for (label, name) in labels { slots[label] = moved[name] ?? slots[label] }
    self.slots = slots
    incomeNames = income
  }

  /// A spending category wins over an income one of the same name, so green is never spending.
  func role(of name: String) -> Role {
    if let slot = slots[name] { return .spending(slot) }
    return incomeNames.contains(name) || Self.moneyInKinds.contains(name) ? .moneyIn : .neutral
  }

  /// What an entry of money in without a category shows in the category's place.
  private static let moneyInKinds: Set<String> = ["Income", "Refund"]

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
