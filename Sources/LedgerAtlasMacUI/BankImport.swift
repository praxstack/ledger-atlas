import Foundation
import LedgerCore
import LedgerStore

/// A bank file on its way into one account (#174): what the person chose, and what that would add.
/// Foundation only, so every rule here is tested without a window.
struct BankImport: Equatable, Sendable {
  let fileName: String
  let file: LedgerBankFile
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]

  var accountID: String? { didSet { if accountID != oldValue { restart() } } }
  /// How a CSV file's columns are read.
  var mapping: LedgerBankFile.Table.Mapping? { didSet { if mapping != oldValue { restart() } } }
  /// Money out and money in stand in two columns rather than one.
  var usesTwoAmountColumns: Bool {
    didSet {
      guard usesTwoAmountColumns != oldValue, var changed = mapping else { return }
      let suggested = suggestedMapping
      changed.amount = usesTwoAmountColumns ? nil : suggested?.amount
      changed.moneyOut = usesTwoAmountColumns ? suggested?.moneyOut : nil
      changed.moneyIn = usesTwoAmountColumns ? suggested?.moneyIn : nil
      mapping = changed
    }
  }
  /// The order of day and month in a QIF file.
  var dateOrder: LedgerBankFile.DateOrder { didSet { if dateOrder != oldValue { restart() } } }
  /// Rows the person ticked or unticked, and categories they picked, by row.
  private(set) var ticks: [Int: Bool] = [:]
  private(set) var pickedCategories: [Int: String?] = [:]
  /// Changes whenever the rows have to be read again.
  private(set) var reading = 0

  init(
    fileName: String, file: LedgerBankFile, accounts: [LedgerAccount], categories: [LedgerCategory],
    accountID: String? = nil
  ) {
    self.fileName = fileName
    self.file = file
    self.accounts = accounts.filter { $0.lifecycle == .active }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    self.categories = categories
    switch file {
    case .table(let table):
      mapping = table.suggested
      usesTwoAmountColumns = table.suggested.moneyOut != nil || table.suggested.moneyIn != nil
      dateOrder = table.suggested.dateOrder
    case .qif(let records):
      usesTwoAmountColumns = false
      dateOrder = LedgerBankFile.qifDateOrder(records).order
    case .ofx:
      usesTwoAmountColumns = false
      dateOrder = .yearMonthDay
    }
    let known = self.accounts
    self.accountID = known.first { $0.id == accountID }?.id ?? (known.count == 1 ? known[0].id : nil)
  }

  private mutating func restart() {
    ticks = [:]
    pickedCategories = [:]
    reading += 1
  }

  private var suggestedMapping: LedgerBankFile.Table.Mapping? {
    if case .table(let table) = file { table.suggested } else { nil }
  }

  var account: LedgerAccount? { accounts.first { $0.id == accountID } }

  var statement: LedgerBankFile.Statement {
    switch file {
    case .table(let table):
      guard let mapping, mapping.isComplete else { return .init(rows: [], skipped: 0) }
      return table.statement(mapping)
    case .qif(let records): return LedgerBankFile.statement(ofQIF: records, order: dateOrder)
    case .ofx(let statement): return statement
    }
  }

  /// Compares the file with the ledger. Takes a moment on a large ledger, so it runs off the main
  /// thread.
  func plan(transactions: [LedgerTransactionSnapshot]) throws -> (
    plan: LedgerBankImportPlan?, statement: LedgerBankFile.Statement
  ) {
    let statement = statement
    guard let account else { return (nil, statement) }
    return (
      try LedgerBankImportPlan(
        rows: statement.rows, account: account, accounts: accounts, categories: categories,
        transactions: transactions), statement
    )
  }

  /// Whether the days in the file could be read in two ways, so the order is worth a look.
  var dateOrderIsAmbiguous: Bool {
    switch file {
    case .table(let table): table.dateOrderIsAmbiguous
    case .qif(let records): LedgerBankFile.qifDateOrder(records).isAmbiguous
    case .ofx: false
    }
  }

  /// Why nothing can be imported yet, or nil.
  func problem(_ statement: LedgerBankFile.Statement?) -> String? {
    guard !accounts.isEmpty else { return "Add an account first, then import into it." }
    if let mapping {
      guard mapping.date != nil else { return "Choose the column that holds the date." }
      guard mapping.isComplete else { return "Choose the column that holds the amount." }
    }
    guard let account else { return "Choose the account these entries belong to." }
    if let currency = statement?.currency, currency != account.currencyUnit {
      return "This file is in \(currency), but \(account.name) is in \(account.currencyUnit). Choose a \(currency) account."
    }
    guard let statement else { return nil }
    if statement.rows.isEmpty {
      if statement.splitEntries > 0 {
        return "Every entry in this file is divided over several categories, which can't be imported yet."
      }
      return mapping == nil
        ? "This file has no entries to import."
        : "No line has a date and an amount in these columns. Choose other columns."
    }
    return nil
  }

  // MARK: Rows

  func isTicked(_ item: LedgerBankImportPlan.Item) -> Bool {
    item.state != .alreadyImported && (ticks[item.id] ?? item.isImportedByDefault)
  }

  mutating func setTick(_ isOn: Bool, on item: LedgerBankImportPlan.Item) {
    guard item.state != .alreadyImported else { return }
    ticks[item.id] = isOn
  }

  mutating func tickAll(_ isOn: Bool, in plan: LedgerBankImportPlan) {
    for item in plan.items { setTick(isOn, on: item) }
  }

  func chosen(in plan: LedgerBankImportPlan) -> Set<Int> {
    Set(plan.items.filter(isTicked).map(\.id))
  }

  func categoryID(of item: LedgerBankImportPlan.Item) -> String? {
    pickedCategories[item.id] ?? item.categoryID
  }

  /// Sets the category of a row, and of every other row with the same note that has no category
  /// chosen for it: a statement names the same shop many times.
  mutating func setCategory(
    _ categoryID: String?, on item: LedgerBankImportPlan.Item, in plan: LedgerBankImportPlan
  ) {
    pickedCategories[item.id] = .some(categoryID)
    let note = LedgerBankImportPlan.folded(item.row.note)
    guard !note.isEmpty else { return }
    for other in plan.items
    where other.id != item.id && pickedCategories[other.id] == nil && other.categoryID == nil
      && other.row.amount.isPositive == item.row.amount.isPositive
      && LedgerBankImportPlan.folded(other.row.note) == note
    {
      pickedCategories[other.id] = .some(categoryID)
    }
  }

  func entries(
    of plan: LedgerBankImportPlan, timeZone: TimeZone = .current
  ) throws -> LedgerXLSXImportPlan {
    guard let account, account.id == plan.accountID else {
      throw LedgerApplication.Error.invalidCommand
    }
    return LedgerXLSXImportPlan(
      entries: try plan.entries(
        chosen(in: plan), unit: account.currencyUnit,
        timeZone: SourceTimeZone(ianaIdentifier: timeZone.identifier),
        categories: pickedCategories))
  }

  // MARK: Words

  static func entries(_ count: Int) -> String { count == 1 ? "1 entry" : "\(count) entries" }

  /// Shown under "A plain amount is" when a file has both signs.
  static let checkSigns =
    "This file has amounts with and without a minus. Check a line you know in the list below: if money in and money out are swapped, change this."

  /// "42 new · 3 look like entries you already have · 12 imported before · 2 lines left out"
  static func summary(_ plan: LedgerBankImportPlan, skipped: Int, splitEntries: Int = 0) -> String {
    let new = plan.count { $0 == .new }
    let before = plan.count { $0 == .alreadyImported }
    let unclear = plan.count { $0 == .directionUnclear }
    let similar = plan.items.count - new - before - unclear
    return [
      "\(new) new",
      similar > 0
        ? similar == 1
          ? "1 looks like an entry you already have" : "\(similar) look like entries you already have"
        : nil,
      unclear > 0
        ? "\(unclear) \(unclear == 1 ? "doesn't" : "don't") say if money came in or went out" : nil,
      before > 0 ? "\(before) imported before" : nil,
      splitEntries > 0
        ? "\(splitEntries) divided over several categories left out: add \(splitEntries == 1 ? "it" : "them") by hand"
        : nil,
      skipped > 0
        ? "\(skipped) \(skipped == 1 ? "line" : "lines") without an entry left out" : nil,
    ].compactMap { $0 }.joined(separator: " · ")
  }

  static func note(_ state: LedgerBankImportPlan.State) -> String? {
    switch state {
    case .new: nil
    case .alreadyImported: "Imported before"
    case .looksLike: "Looks like an entry you already have"
    case .directionUnclear: "The file doesn't say if this is money in or out. Tick it to add it as money in."
    }
  }

  static func done(_ count: Int, account: String) -> String {
    "\(entries(count)) added to \(account). \(count == 1 ? "It waits" : "They wait") in To Review."
  }

  static func failure(_ error: any Error) -> String {
    switch error {
    case LedgerBankFile.Error.noEntries: "This file has no entries to import."
    case LedgerBankFile.Error.tooManyRows:
      "This file has more than \(LedgerBankFile.maximumRows.formatted(.number.locale(Locale(identifier: "en_US")))) lines. Download a shorter period from your bank."
    case LedgerBankFile.Error.severalAccounts:
      "This file has entries from more than one account. Download each account's statement on its own, then import them one at a time."
    default:
      "This file could not be read. Download your statement as CSV, QIF or OFX. PDF and Excel files don't work."
    }
  }

  static func title(_ order: LedgerBankFile.DateOrder) -> String {
    switch order {
    case .dayMonthYear: "Day, month, year (31/12/2026)"
    case .monthDayYear: "Month, day, year (12/31/2026)"
    case .yearMonthDay: "Year, month, day (2026-12-31)"
    }
  }
}
