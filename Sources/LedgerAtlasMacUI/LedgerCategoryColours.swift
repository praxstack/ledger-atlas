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
    // Open ones first: a closed category takes no colour from an open one, nor its name.
    let roots = tree.children(of: nil).filter { $0.kind == .expense }
    for root in roots.filter({ $0.lifecycle == .active }) + roots.filter({ $0.lifecycle != .active }) {
      let places = (0..<count).map { (start(root.name) + $0) % count }
      let fewest = uses.min() ?? 0
      let slot = places.first { uses[$0] == fewest } ?? 0
      if root.lifecycle == .active { uses[slot] += 1 }
      rootSlots[root.id] = slot
    }
    // Two categories can have one name. An open one decides what it looks like, a main one first.
    func rank(_ category: LedgerCategory) -> Int {
      (category.lifecycle == .active ? 0 : 2) + (rootSlots[category.id] == nil ? 1 : 0)
    }
    var mains: [String: String] = [:]
    let named = categories.sorted(by: CategoryTree.order)
    for category in (0..<4).flatMap({ place in named.filter { rank($0) == place } }) {
      let label = tree.label(for: category.id) ?? category.name
      guard category.kind == .expense else {
        if category.kind == .income { income.formUnion([category.name, label]) }
        continue
      }
      guard let main = tree.path(to: category.id).first, let slot = rootSlots[main.id] else {
        continue
      }
      if slots[category.name] == nil {
        slots[category.name] = slot
        if main.id != category.id, slots[main.name] == slot { mains[category.name] = main.name }
      }
      // The label looks like the name, also when another category decided the name's colour.
      if label != category.name { labels[label] = category.name }
    }
    let splits = Set(splits.map { $0.filter { slots[$0] != nil } }.filter { $0.count > 1 })
    self.init(
      splits: splits, count: count, mains: mains,
      slot: { slots[$0] ?? start($0) })
    for (name, slot) in moved { slots[name] = slot }
    // A subcategory follows its main category, unless a split has already settled its place.
    let settled = splits.reduce(into: Set<String>()) { $0.formUnion($1) }
    for (name, main) in mains where !settled.contains(name) { slots[name] = moved[main] ?? slots[name] }
    for (label, name) in labels { slots[label] = slots[name] }
    self.slots = slots
    incomeNames = income
  }

  /// A spending category wins over an income one of the same name, so green is never spending.
  /// Nil is an entry without a category. Its kind decides, and never its kind's name: a spending
  /// category can be called Transfer.
  func role(of category: String?, isMoneyIn: Bool = false) -> Role {
    guard let category else { return isMoneyIn ? .moneyIn : .neutral }
    if let slot = slots[category] { return .spending(slot) }
    return incomeNames.contains(category) ? .moneyIn : .neutral
  }

  /// `splits` are the category names of each split; `slot` gives a name's own slot of `count`.
  /// `mains` names the main category of each subcategory, which starts at the place that one got.
  init(
    splits: Set<Set<String>>, count: Int, mains: [String: String] = [:], slot: (String) -> Int
  ) {
    var beside: [String: Set<String>] = [:]
    for names in splits where names.count > 1 {
      for name in names { beside[name, default: []].formUnion(names.subtracting([name])) }
    }
    var given: [String: Int] = [:]
    let names = beside.keys.sorted()
    for name in names.filter({ mains[$0] == nil }) + names.filter({ mains[$0] != nil }) {
      let own = mains[name].flatMap { given[$0] } ?? slot(name)
      let taken = Set(beside[name, default: []].compactMap { given[$0] })
      // Split with more categories than there are colours: it shares after all.
      let free = (0..<count).map { (own + $0) % count }.first { !taken.contains($0) } ?? own
      given[name] = free
      if free != slot(name) { moved[name] = free }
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
