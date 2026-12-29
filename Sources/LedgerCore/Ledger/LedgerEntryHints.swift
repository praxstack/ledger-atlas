import Foundation

/// What the person's own entries say about an entry that may need them: the category that others
/// with its name are filed under, and an entry that looks like the same payment written twice.
///
/// Everything comes from the open ledger, on this device. A hint changes nothing by itself.
public struct LedgerEntryHints: Equatable, Sendable {
  public struct Category: Equatable, Sendable {
    public let categoryID: String
    /// How many earlier entries with this name are filed there, for "as 12 others".
    public let count: Int
  }

  /// Entry ID → a category for an entry that has none.
  public let categories: [String: Category]
  /// Entry ID → the earlier-written entry it looks like.
  public let repeats: [String: String]

  public static let none = LedgerEntryHints(categories: [:], repeats: [:])

  init(categories: [String: Category], repeats: [String: String]) {
    self.categories = categories
    self.repeats = repeats
  }

  /// One entry in a category could be a slip, so a name needs this many.
  static let leastUses = 2
  /// Two entries with a time of day are the same payment only when written this close together: a
  /// second coffee in the afternoon is a second coffee.
  static let closeSeconds: Int64 = 10 * 60

  /// - Parameters:
  ///   - history: Every revision of the entries, for when each was first written.
  ///   - categories: Only categories that can still be chosen are suggested.
  ///   - dismissed: `pairKey`s the person said are two payments.
  public init(
    transactions: [LedgerTransactionSnapshot], history: [LedgerTransactionRevision],
    categories: [LedgerCategory], dismissed: Set<String> = []
  ) {
    let open = transactions.filter { transaction in
      let draft = transaction.currentRevision.draft
      // The lines of a split belong together, and a refund is filed with what it pays back.
      return transaction.currentRevision.lifecycle == .active && draft.effects.count == 1
        && (draft.kind == .expense || draft.kind == .income) && !draft.isRefund
        && draft.splitPurchaseID == nil && !transaction.links.contains { $0.kind == .split }
    }
    let names = Dictionary(
      open.map { ($0.id, Self.name(of: $0.currentRevision.draft)) },
      uniquingKeysWith: { first, _ in first })
    self.init(
      categories: Self.categories(for: open, names: names, among: categories),
      repeats: Self.repeats(in: open, history: history, names: names, dismissed: dismissed))
  }

  /// The same for a pair in either order.
  public static func pairKey(_ one: String, _ other: String) -> String {
    [one, other].sorted().joined(separator: " ")
  }

  /// The name a row shows, without case, accents and extra spaces. Empty without one.
  static func name(of draft: LedgerTransactionDraft) -> String {
    LedgerTextSearch.folded(LedgerEntryHeadline(note: draft.note).name ?? "")
  }

  private struct NamedKind: Hashable {
    let name: String
    let kind: LedgerTransactionKind
  }

  private static func categories(
    for open: [LedgerTransactionSnapshot], names: [String: String],
    among categories: [LedgerCategory]
  ) -> [String: Category] {
    let unfiled = open.filter { $0.currentRevision.draft.reportCategoryID == nil }
    guard !unfiled.isEmpty else { return [:] }
    let choices = Dictionary(
      categories.lazy.filter { $0.lifecycle == .active && !$0.hidden }.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first })
    func key(_ transaction: LedgerTransactionSnapshot) -> NamedKind? {
      let name = names[transaction.id] ?? ""
      return name.isEmpty
        ? nil : NamedKind(name: name, kind: transaction.currentRevision.draft.kind)
    }
    let wanted = Set(unfiled.compactMap(key))
    var uses: [NamedKind: [String: Int]] = [:]
    for transaction in open {
      guard let id = transaction.currentRevision.draft.reportCategoryID, let key = key(transaction),
        wanted.contains(key)
      else { continue }
      uses[key, default: [:]][id, default: 0] += 1
    }
    var result: [String: Category] = [:]
    for transaction in unfiled {
      guard let key = key(transaction), let counts = uses[key],
        let (id, count) = counts.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }),
        // Four in five agree, or the name says too little ("UPI") to go by.
        count >= leastUses, count * 5 >= counts.values.reduce(0, +) * 4,
        choices[id]?.kind.accepts(key.kind) == true
      else { continue }
      result[transaction.id] = Category(categoryID: id, count: count)
    }
    return result
  }

  private struct Payment: Hashable {
    let kind: LedgerTransactionKind
    let accountID: String
    let amount: ExactDecimal
    let unitCode: String
    let day: SourceLocalDate
  }

  private static func repeats(
    in open: [LedgerTransactionSnapshot], history: [LedgerTransactionRevision],
    names: [String: String], dismissed: Set<String>
  ) -> [String: String] {
    let groups = Dictionary(grouping: open) { transaction in
      let draft = transaction.currentRevision.draft
      let effect = draft.effects[0]
      return Payment(
        kind: draft.kind, accountID: effect.accountID, amount: effect.amount.amount,
        unitCode: effect.amount.unitCode, day: draft.occurredAt.localDateTime.date)
    }
    // Correcting an entry writes a new revision, which must not make it the later of the two.
    let firstWritten = Dictionary(
      history.lazy.filter { $0.revision == 1 }.map { ($0.transactionID, $0.createdAt) },
      uniquingKeysWith: { first, _ in first })
    func written(_ transaction: LedgerTransactionSnapshot) -> UTCInstant {
      firstWritten[transaction.id] ?? transaction.currentRevision.createdAt
    }
    var result: [String: String] = [:]
    for group in groups.values where group.count > 1 {
      let inOrder = group.sorted {
        let (one, other) = (written($0), written($1))
        return one != other ? one < other : $0.id < $1.id
      }
      // An entry stands for one other only, and one answer about it is enough: three real
      // payments make two questions, not three.
      for (index, later) in inOrder.enumerated().dropFirst() {
        let earlier = inOrder[..<index].filter { isAlike($0, later, names) }
        guard let last = earlier.last,
          !earlier.contains(where: { dismissed.contains(pairKey($0.id, later.id)) })
        else { continue }
        result[later.id] = last.id
      }
    }
    return result
  }

  private static func isAlike(
    _ one: LedgerTransactionSnapshot, _ other: LedgerTransactionSnapshot, _ names: [String: String]
  ) -> Bool {
    let (name, otherName) = (names[one.id] ?? "", names[other.id] ?? "")
    if name.isEmpty || otherName.isEmpty {
      // Without two names to compare, two categories say what each payment was for.
      let (category, otherCategory) = (
        one.currentRevision.draft.reportCategoryID, other.currentRevision.draft.reportCategoryID
      )
      if let category, let otherCategory, category != otherCategory { return false }
    } else if name != otherName {
      return false
    }
    let (when, otherWhen) = (
      one.currentRevision.draft.occurredAt, other.currentRevision.draft.occurredAt
    )
    // Written with only a day, it could be any time of it.
    guard when.precision != .day, otherWhen.precision != .day else { return true }
    let apart = when.instant.epochMilliseconds - otherWhen.instant.epochMilliseconds
    return abs(apart) <= closeSeconds * 1_000
  }
}
