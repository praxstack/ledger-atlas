import Foundation

/// What a bank file would add to one account, worked out before anything is written (#174).
///
/// Import only adds. A row that came in before is recognised by its own key, also after the entry
/// was edited or deleted here, so downloading overlapping statements never doubles anything. A row
/// that only looks like an entry typed in by hand is shown and left out until the person says so.
public struct LedgerBankImportPlan: Equatable, Sendable {
  public enum State: Equatable, Sendable {
    case new
    /// This row was imported earlier.
    case alreadyImported
    /// An entry of the same amount, within three days, is already in the account.
    case looksLike(transactionID: String)
    /// The file doesn't say whether this is money in or money out.
    case directionUnclear
  }

  public struct Item: Equatable, Sendable, Identifiable {
    public let id: Int
    public let row: LedgerBankFile.Row
    public let idempotencyKey: String
    public let state: State
    /// From the file, or else from the last entry with the same note.
    public let categoryID: String?
    /// The other account, when the file calls the row a transfer to one this ledger has.
    public let transferAccountID: String?

    public var isImportedByDefault: Bool { state == .new }
  }

  public let accountID: String
  public let items: [Item]

  /// How far apart the day of a purchase and the day the bank booked it can be.
  static let days = 3

  public init(
    rows: [LedgerBankFile.Row], account: LedgerAccount, accounts: [LedgerAccount],
    categories: [LedgerCategory], transactions: [LedgerTransactionSnapshot]
  ) throws {
    accountID = account.id
    let origin = try Self.origin()
    let known = Set(transactions.map(\.id))
    let choices = CategoryChoices(categories, transactions: transactions)
    let otherAccounts = Dictionary(
      accounts.filter {
        $0.id != account.id && $0.lifecycle == .active && $0.currencyUnit == account.currencyUnit
      }.map { (Self.folded($0.name), $0.id) }, uniquingKeysWith: { first, _ in first })

    var repeats: [[String]: Int] = [:]
    var keyed: [(row: LedgerBankFile.Row, key: String, transactionID: String)] = []
    for row in rows {
      let content = Self.content(of: row)
      let nth = repeats[content, default: 0]
      repeats[content] = nth + 1
      let key = Self.key(accountID: account.id, content: content, nth: nth)
      keyed.append((row, key, try StableLedgerID.transaction(origin: origin, localKey: key)))
    }
    let imported = Set(keyed.map(\.transactionID)).intersection(known)

    // Each entry can explain one row, the nearest in time first.
    var open: [Movement: [(day: Int, id: String)]] = [:]
    for transaction in transactions
    where transaction.currentRevision.lifecycle == .active && !imported.contains(transaction.id) {
      let draft = transaction.currentRevision.draft
      for effect in draft.effects where effect.accountID == account.id {
        open[Movement(amount: effect.amount.amount, isIncrease: effect.direction == .increase), default: []]
          .append((Self.dayNumber(draft.occurredAt.localDateTime.date), transaction.id))
      }
    }
    var lookalikes: [Int: String] = [:]
    let unexplained = keyed.indices.filter { !imported.contains(keyed[$0].transactionID) }
    for distance in 0...Self.days {
      for index in unexplained where lookalikes[index] == nil {
        let row = keyed[index].row
        let movement = Movement(row.amount)
        let day = Self.dayNumber(row.day)
        guard
          let found = open[movement]?.firstIndex(where: { abs($0.day - day) == distance })
        else { continue }
        lookalikes[index] = open[movement]?.remove(at: found).id
      }
    }

    items = keyed.enumerated().map { index, entry in
      let state: State =
        if imported.contains(entry.transactionID) { .alreadyImported }
        else if entry.row.isDirectionUnclear { .directionUnclear }
        else if let match = lookalikes[index] { .looksLike(transactionID: match) }
        else { .new }
      let transfer = entry.row.transferAccount.flatMap { otherAccounts[Self.folded($0)] }
      return Item(
        id: index, row: entry.row, idempotencyKey: entry.key, state: state,
        categoryID: transfer == nil ? choices.category(for: entry.row) : nil,
        transferAccountID: transfer)
    }
  }

  public func count(where test: (State) -> Bool) -> Int { items.count { test($0.state) } }

  /// The chosen rows as new entries, each on its day in `timeZone`.
  public func entries(
    _ chosen: Set<Int>, unit: String, timeZone: SourceTimeZone,
    categories overrides: [Int: String?] = [:]
  ) throws -> [LedgerXLSXImportPlan.NewTransaction] {
    try items.filter { chosen.contains($0.id) && $0.state != .alreadyImported }.map { item in
      let isIncome = item.row.amount.isPositive
      let amount = try CurrencyAmount(
        unitCode: unit, amount: isIncome ? item.row.amount : item.row.amount.opposite)
      var effects = [
        try LedgerTransactionEffect(
          accountID: accountID, direction: isIncome ? .increase : .decrease, amount: amount)
      ]
      if let other = item.transferAccountID {
        effects.append(
          try LedgerTransactionEffect(
            accountID: other, direction: isIncome ? .decrease : .increase, amount: amount))
      }
      let note = item.row.note
      let draft = try LedgerTransactionDraft(
        effects: effects,
        categoryID: item.transferAccountID == nil ? overrides[item.id] ?? item.categoryID : nil,
        kind: item.transferAccountID != nil ? .transfer : isIncome ? .income : .expense,
        occurredAt: SourceTemporal(startOf: item.row.day, in: timeZone),
        note: note.isEmpty ? nil : note, origin: Self.origin())
      return LedgerXLSXImportPlan.NewTransaction(
        exportedID: item.idempotencyKey, idempotencyKey: item.idempotencyKey, draft: draft,
        tags: .empty)
    }
  }

  // MARK: Identity

  public static let originLabel = "bank-file"
  public static func origin() throws -> LedgerOrigin {
    try LedgerOrigin(
      id: LedgerXLSXImportPlan.hex(Data("ledger-atlas-bank-file-origin".utf8)), label: originLabel)
  }

  /// What makes a row the same row in the next download. The bank's own ID where it gives one, with
  /// the day and amount, because some banks use an ID twice.
  private static func content(of row: LedgerBankFile.Row) -> [String] {
    let day = "\(row.day.year)-\(row.day.month)-\(row.day.day)"
    // 12.5 in one file is 12.50 in the next.
    var amount = row.amount.rawLiteral
    if amount.contains(".") {
      while amount.hasSuffix("0") { amount.removeLast() }
      if amount.hasSuffix(".") { amount.removeLast() }
    }
    if let reference = row.reference { return [day, amount, "id", reference] }
    return [day, amount, "text", folded(row.payee), folded(row.memo)]
  }

  private static func key(accountID: String, content: [String], nth: Int) -> String {
    let fields = ["ledger-atlas-bank-file/1", accountID] + content + [String(nth)]
    return LedgerXLSXImportPlan.hex(
      Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }

  /// One spelling for the same words, whatever their case and spacing.
  package static func folded(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

  private struct Movement: Hashable {
    let amount: ExactDecimal
    let isIncrease: Bool

    init(amount: ExactDecimal, isIncrease: Bool) {
      self.amount = amount
      self.isIncrease = isIncrease
    }

    init(_ signed: ExactDecimal) {
      self.init(amount: signed.isNegative ? signed.opposite : signed, isIncrease: signed.isPositive)
    }
  }

  /// Days since a fixed day, so distances across months are right.
  private static func dayNumber(_ date: SourceLocalDate) -> Int {
    let year = date.month <= 2 ? date.year - 1 : date.year
    let month = date.month <= 2 ? date.month + 9 : date.month - 3
    return 365 * year + year / 4 - year / 100 + year / 400 + (153 * month + 2) / 5 + date.day
  }

  /// The categories a row can be put in: the one the file names, or the one the same note had last.
  private struct CategoryChoices {
    private var byName: [String: [LedgerCategory]] = [:]
    private var byPath: [String: [LedgerCategory]] = [:]
    private var byNote: [String: (instant: UTCInstant, categoryID: String)] = [:]

    init(_ categories: [LedgerCategory], transactions: [LedgerTransactionSnapshot]) {
      let open = Dictionary(
        categories.filter { $0.lifecycle == .active && !$0.hidden }.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first })
      for category in open.values.sorted(by: { $0.id < $1.id }) {
        byName[folded(category.name), default: []].append(category)
        if let parent = category.parentID.flatMap({ open[$0] }) {
          byPath["\(folded(parent.name)):\(folded(category.name))", default: []].append(category)
        }
      }
      for transaction in transactions where transaction.currentRevision.lifecycle == .active {
        let draft = transaction.currentRevision.draft
        guard let id = draft.categoryID, let category = open[id], let note = draft.note,
          category.kind.accepts(draft.kind)
        else { continue }
        let key = "\(draft.kind.rawValue):\(folded(note))"
        if let known = byNote[key], known.instant > draft.occurredAt.instant { continue }
        byNote[key] = (draft.occurredAt.instant, id)
      }
    }

    func category(for row: LedgerBankFile.Row) -> String? {
      let kind: LedgerTransactionKind = row.amount.isPositive ? .income : .expense
      if let written = row.category {
        let path = written.split { $0 == ":" || $0 == ">" }.map { folded(String($0)) }
        let named =
          path.count >= 2 ? byPath[path.suffix(2).joined(separator: ":")] : byName[path.last ?? ""]
        // Two categories of one name are a guess the person should make.
        let fitting = (named ?? path.last.flatMap { byName[$0] } ?? []).filter { $0.kind.accepts(kind) }
        if fitting.count == 1 { return fitting[0].id }
      }
      return byNote["\(kind.rawValue):\(folded(row.note))"]?.categoryID
    }
  }
}

extension LedgerXLSXImportPlan {
  /// A plan of entries only, for rows that don't come from a workbook.
  public init(entries: [NewTransaction]) {
    accountGroups = []
    accounts = []
    categories = []
    tags = []
    transactions = entries
    conflicts = []
    skippedDeletedTransactions = 0
    summary = [:]
  }
}
