import Foundation
import LedgerAdapterSemantics
import LedgerCore

/// What Money Manager itself would show for each account, worked out from the backup's own
/// rows by Money Manager's own rule, before anything is written to the ledger.
///
/// A v19 backup stores no account balance anywhere (checked on the real backup of 2026-11-01:
/// `ASSETS` has no balance column and `INOUTCOME.AMOUNT_ACCOUNT` is a copy of `ZMONEY` on every
/// row). The app's figure is the signed sum of the account's rows: income (0), transfer in (4)
/// and a quiet balance increase (7) add; expense (1), transfer out (3) and a quiet balance
/// decrease (8) subtract; deleted rows do not count. A Debit Card account (its group's `TYPE`
/// is 3) keeps no balance of its own: its rows move the account named in its `cardAssetUid`
/// (docs/compatibility/money-manager-v19-schema-contract.md). That sum is taken here from the staged
/// source records in Money Manager's vocabulary, never from the ledger Ledger Atlas writes, so
/// the receipt that compares the two is an independent check of the import mapping.
public struct MoneyManagerV19SourceBalances: Codable, Equatable, Sendable {
  /// Entries left out because a ledger entry's amount has to be above zero.
  public struct OddAmounts: Codable, Equatable, Sendable {
    /// Their amount is 0. They move no money.
    public var zero = Entries()
    /// Their amount is below zero. Money Manager counts them.
    public var belowZero = Entries()
    /// Named once per transfer. Both rows already count in selfTransferRowCount.
    public var selfTransfers: Entries?

    public init() {}
    public var count: Int { zero.count + belowZero.count }

    public struct Entries: Codable, Equatable, Sendable {
      public private(set) var count = 0
      /// The first of them by title and day, so the person can find them on the phone.
      public private(set) var names: [String] = []

      static let maximumNames = 10
      static let maximumTitleLength = 40

      mutating func add(title: String, day: String?) {
        count += 1
        guard names.count < Self.maximumNames else { return }
        let words = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let short = words.count > Self.maximumTitleLength
          ? words.prefix(Self.maximumTitleLength) + "…" : words[...]
        let name = short.isEmpty ? "an entry without a title" : "“\(short)”"
        names.append(day.map { "\(name) on \(Self.words(forDay: $0))" } ?? name)
      }

      /// "5 Feb 2025" for a padded `YYYY-MM-DD`.
      private static func words(forDay day: String) -> String {
        let months = [
          "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ]
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, months.indices.contains(parts[1] - 1) else { return day }
        return "\(parts[2]) \(months[parts[1] - 1]) \(parts[0])"
      }
    }
  }

  public struct Account: Codable, Equatable, Sendable {
    public enum Figure: Codable, Equatable, Sendable {
      /// The signed balance as an exact decimal literal.
      case amount(String)
      /// Money Manager's figure cannot be worked out from the backup; the reason is shown.
      case unavailable(reason: String)
    }

    public let sourceAccountUID: String
    /// The ledger account this source account becomes on import.
    public let ledgerAccountID: String
    public let name: String
    public let currencyUnit: String?
    public let figure: Figure
    /// `ASSETS.ZDATA`: 0 shown, 1 deleted, 3 unshown (hidden in the app).
    public let deletedInSource: Bool
    public let hiddenInSource: Bool
    /// `ASSETS.ZDATA2` 1: left out of the app's totals.
    public let excludedFromTotalsInSource: Bool
    /// Rows that moved this account in Money Manager.
    public let countedRowCount: Int
    /// Rows Money Manager counts that the import keeps as preserved source instead of mapping
    /// (an orphan transfer leg, an unknown type). They explain a difference.
    public let notImportedRowCount: Int
    /// Those of `notImportedRowCount` that are legs of a transfer from this account to itself.
    /// They move no money.
    public let selfTransferRowCount: Int
    /// Those of `notImportedRowCount` left out because their amount is 0 or below zero.
    public let oddAmounts: OddAmounts
    /// Rows of linked debit cards that Money Manager counts in this account.
    public let debitCardRowCount: Int
    /// For a debit card: the name of the account its rows move.
    public let movesAccountName: String?
    /// Display order from the source, then name.
    public let displayOrder: Int

    public init(
      sourceAccountUID: String, ledgerAccountID: String, name: String, currencyUnit: String?,
      figure: Figure, deletedInSource: Bool, hiddenInSource: Bool,
      excludedFromTotalsInSource: Bool, countedRowCount: Int, notImportedRowCount: Int,
      displayOrder: Int, debitCardRowCount: Int = 0, movesAccountName: String? = nil,
      selfTransferRowCount: Int = 0, oddAmounts: OddAmounts = .init()
    ) {
      self.sourceAccountUID = sourceAccountUID
      self.ledgerAccountID = ledgerAccountID
      self.name = name
      self.currencyUnit = currencyUnit
      self.figure = figure
      self.deletedInSource = deletedInSource
      self.hiddenInSource = hiddenInSource
      self.excludedFromTotalsInSource = excludedFromTotalsInSource
      self.countedRowCount = countedRowCount
      self.notImportedRowCount = notImportedRowCount
      self.displayOrder = displayOrder
      self.debitCardRowCount = debitCardRowCount
      self.movesAccountName = movesAccountName
      self.selfTransferRowCount = selfTransferRowCount
      self.oddAmounts = oddAmounts
    }
  }

  public let accounts: [Account]
  /// The newest civil day (`WDATE`) among the rows that count, as `YYYY-MM-DD`.
  public let throughDay: String?
  public let countedRowCount: Int
  /// The titles of the backup's live repeats, by the ID each has once it is set up in a ledger.
  public let repeatTitles: [String: String]

  public init(
    accounts: [Account], throughDay: String?, countedRowCount: Int,
    repeatTitles: [String: String] = [:]
  ) {
    self.repeatTitles = repeatTitles
    self.accounts = accounts
    self.throughDay = throughDay
    self.countedRowCount = countedRowCount
  }
}

enum MoneyManagerV19BalanceOracle {
  /// The sign each `DO_TYPE` gives an account's balance in Money Manager. Nil for a type the
  /// app has never been observed to use; an account with such a row gets no figure.
  static func sign(forType type: String) -> Int? {
    switch type {
    case "0", MoneyManagerV19Vocabulary.transferCreditType,
      MoneyManagerV19Vocabulary.balanceIncreaseType:
      1
    case "1", MoneyManagerV19Vocabulary.transferDebitType,
      MoneyManagerV19Vocabulary.balanceDecreaseType:
      -1
    default: nil
    }
  }

  /// `mappedRecordIDs` are the transaction records the import maps to ledger events; every
  /// other counted row is reported as not imported, so a difference explains itself.
  /// `preservedReasons` say why, by record.
  static func balances(
    _ input: MoneyManagerV19AdapterInput, mappedRecordIDs: Set<String>,
    preservedReasons: [String: MoneyManagerV19BlockReason] = [:]
  ) throws -> MoneyManagerV19SourceBalances {
    var isoByCurrencyUID: [String: String] = [:]
    for currency in input.currencies {
      guard let uid = literal(currency, MoneyManagerV19Vocabulary.uidAliases),
        let iso = literal(currency, MoneyManagerV19Vocabulary.isoAliases)
      else { continue }
      isoByCurrencyUID[uid] = iso
    }

    // Debit cards: their rows count in the account that pays them.
    let cardRule = MoneyManagerV19Vocabulary.debitCards(in: input)
    let debitCards = cardRule.cards
    let payingAccountByCard = cardRule.payingAccountByCard
    var assetsByUID: [String: MoneyManagerV19SourceRecord] = [:]
    for asset in input.assets {
      if let uid = literal(asset, MoneyManagerV19Vocabulary.uidAliases), !uid.isEmpty {
        assetsByUID[uid] = assetsByUID[uid] ?? asset
      }
    }

    struct Running {
      var sum: ExactDecimal
      var unavailable: String?
      var counted = 0
      var notImported = 0
      var selfTransfers = 0
      var oddAmounts = MoneyManagerV19SourceBalances.OddAmounts()
      var fromDebitCards = 0
      var rowCurrencies: Set<String> = []
    }
    let zero = try ExactDecimal("0")
    var running: [String: Running] = [:]
    var throughDay: String?
    var countedRows = 0
    var namedSelfTransfers: Set<String> = []
    for row in input.transactions {
      guard MoneyManagerV19Vocabulary.isTransactionTable(row.tableName) else { continue }
      if let deleted = literal(row, MoneyManagerV19Vocabulary.deletedAliases), !deleted.isEmpty,
        deleted != "0"
      {
        continue
      }
      guard let rowAccountUID = literal(row, MoneyManagerV19Vocabulary.assetAliases),
        !rowAccountUID.isEmpty
      else { continue }
      let accountUID = payingAccountByCard[rowAccountUID] ?? rowAccountUID
      var state = running[accountUID] ?? Running(sum: zero)
      defer { running[accountUID] = state }
      if accountUID != rowAccountUID { state.fromDebitCards += 1 }
      state.counted += 1
      countedRows += 1
      if !mappedRecordIDs.contains(row.sourceRecordID) {
        state.notImported += 1
        let type = literal(row, MoneyManagerV19Vocabulary.doTypeAliases)
        if type == MoneyManagerV19Vocabulary.transferDebitType
          || type == MoneyManagerV19Vocabulary.transferCreditType,
          let other = literal(row, MoneyManagerV19Vocabulary.toAssetAliases),
          payingAccountByCard[other] ?? other == accountUID
        {
          state.selfTransfers += 1
          let reason = preservedReasons[row.sourceRecordID]
          if reason == .zeroAmount || reason == .negativeAmount {
            let group = literal(row, MoneyManagerV19Vocabulary.transferGroupAliases)
            if namedSelfTransfers.insert(group ?? row.sourceRecordID).inserted {
              var names = state.oddAmounts.selfTransfers ?? .init()
              names.add(
                title: literal(row, MoneyManagerV19Semantics.noteAliases) ?? "",
                day: literal(row, MoneyManagerV19Vocabulary.wdateAliases).flatMap(civilDay))
              state.oddAmounts.selfTransfers = names
            }
          }
        } else {
          let title = literal(row, MoneyManagerV19Semantics.noteAliases) ?? ""
          let day = literal(row, MoneyManagerV19Vocabulary.wdateAliases).flatMap(civilDay)
          switch preservedReasons[row.sourceRecordID] {
          case .zeroAmount: state.oddAmounts.zero.add(title: title, day: day)
          case .negativeAmount: state.oddAmounts.belowZero.add(title: title, day: day)
          default: break
          }
        }
      }
      // Compared as a padded YYYY-MM-DD, so "2025-2-03" cannot sort after "2025-11-01".
      if let literal = literal(row, MoneyManagerV19Vocabulary.wdateAliases),
        let day = civilDay(literal), throughDay.map({ day > $0 }) ?? true
      {
        throughDay = day
      }
      if let currencyUID = literal(row, MoneyManagerV19Vocabulary.currencyUIDAliases) {
        state.rowCurrencies.insert(currencyUID)
      }
      guard state.unavailable == nil else { continue }
      guard let type = literal(row, MoneyManagerV19Vocabulary.doTypeAliases),
        let sign = sign(forType: type)
      else {
        state.unavailable = "an entry has a type Money Manager has not been seen to use"
        continue
      }
      guard let amountLiteral = literal(row, MoneyManagerV19Vocabulary.amountAliases),
        let amount = try? ExactDecimal(amountLiteral)
      else {
        state.unavailable = "an entry's amount is not an exact decimal"
        continue
      }
      guard !MoneyManagerV19Vocabulary.namesSeveralAmounts(row) else {
        state.unavailable = "an entry names more than one amount"
        continue
      }
      do {
        state.sum = sign > 0 ? try state.sum.adding(amount) : try state.sum.subtracting(amount)
      } catch {
        // A figure too large to hold exactly leaves this account without one; it must never
        // stop the import itself from being prepared.
        state.unavailable = "the entries add up to more than can be held exactly"
      }
    }

    var accounts: [MoneyManagerV19SourceBalances.Account] = []
    for (index, asset) in input.assets.enumerated() {
      guard let uid = literal(asset, MoneyManagerV19Vocabulary.uidAliases), !uid.isEmpty else {
        continue
      }
      let ledgerAccountID = try StableCanonicalID.account(
        profileID: input.manifest.profileID, sourceAccountID: uid)
      let name = literal(asset, MoneyManagerV19Vocabulary.nameAliases).flatMap {
        $0.isEmpty ? nil : $0
      } ?? uid
      let state = running[uid] ?? Running(sum: zero)
      let accountCurrencyUID = literal(asset, MoneyManagerV19Vocabulary.currencyUIDAliases)
        .flatMap { $0.isEmpty ? nil : $0 }
      var currencyUnit = accountCurrencyUID.flatMap { isoByCurrencyUID[$0] }
      var figure: MoneyManagerV19SourceBalances.Account.Figure
      let paying = payingAccountByCard[uid]
      let payingName = paying.map { payingUID in
        assetsByUID[payingUID].flatMap { literal($0, MoneyManagerV19Vocabulary.nameAliases) }
          .flatMap { $0.isEmpty ? nil : $0 } ?? payingUID
      }
      if let payingName {
        figure = .unavailable(
          reason: "Money Manager keeps no balance for a debit card; its entries count in \(payingName)")
      } else if debitCards.contains(uid) {
        figure = .unavailable(reason: "this debit card names no account that pays it")
      } else if let reason = state.unavailable {
        figure = .unavailable(reason: reason)
      } else if let accountCurrencyUID,
        state.rowCurrencies.contains(where: { $0 != accountCurrencyUID })
      {
        figure = .unavailable(reason: "entries in another currency are not converted")
      } else if accountCurrencyUID == nil, state.rowCurrencies.count > 1 {
        figure = .unavailable(reason: "entries in more than one currency")
      } else {
        figure = .amount(state.sum.description)
      }
      if currencyUnit == nil, let only = state.rowCurrencies.first, state.rowCurrencies.count == 1 {
        currencyUnit = isoByCurrencyUID[only]
      }
      // The backup's only currency stands in only when nothing names another: a row whose
      // currency is unknown must not be labelled with it.
      if currencyUnit == nil, accountCurrencyUID == nil, state.rowCurrencies.isEmpty,
        isoByCurrencyUID.count == 1
      {
        currencyUnit = isoByCurrencyUID.values.first
      }
      if currencyUnit == nil, case .amount = figure {
        figure = .unavailable(reason: "the account's currency is not in the backup")
      }
      let shownState = literal(asset, MoneyManagerV19Semantics.accountStateAliases) ?? ""
      let order = literal(asset, MoneyManagerV19Vocabulary.displayOrderAliases).flatMap(Int.init) ?? index
      accounts.append(
        .init(
          sourceAccountUID: uid, ledgerAccountID: ledgerAccountID, name: name,
          currencyUnit: currencyUnit, figure: figure,
          deletedInSource: shownState == MoneyManagerV19Semantics.deletedAccountState,
          hiddenInSource: shownState == MoneyManagerV19Semantics.hiddenAccountState,
          excludedFromTotalsInSource: literal(
            asset, MoneyManagerV19Semantics.leftOutOfTotalsAliases)
            == MoneyManagerV19Semantics.leftOutOfTotalsFlag,
          countedRowCount: state.counted, notImportedRowCount: state.notImported,
          displayOrder: order, debitCardRowCount: state.fromDebitCards,
          movesAccountName: payingName, selfTransferRowCount: state.selfTransfers,
          oddAmounts: state.oddAmounts))
    }
    accounts.sort {
      ($0.displayOrder, $0.name, $0.sourceAccountUID) < ($1.displayOrder, $1.name, $1.sourceAccountUID)
    }
    var repeatTitles: [String: String] = [:]
    for rule in input.allRecords
    where MoneyManagerV19Vocabulary.recurrenceTables.contains(rule.tableName) {
      guard let uid = literal(rule, MoneyManagerV19Vocabulary.uidAliases),
        ["", "0"].contains(literal(rule, MoneyManagerV19Vocabulary.deletedAliases) ?? "")
      else { continue }
      let id = MoneyManagerV19Vocabulary.recurrenceRuleID(
        profileID: input.manifest.profileID, sourceRuleUID: uid)
      repeatTitles[id] = literal(rule, ["PAYEE"]) ?? ""
    }
    return .init(
      accounts: accounts, throughDay: throughDay, countedRowCount: countedRows,
      repeatTitles: repeatTitles)
  }

  private static func literal(_ record: MoneyManagerV19SourceRecord, _ aliases: [String]) -> String? {
    for alias in aliases {
      guard let field = record.fields.first(where: { $0.androidName == alias }) else { continue }
      return field.literal
    }
    return nil
  }

  /// A real calendar day as a padded `YYYY-MM-DD`, or nil.
  static func civilDay(_ literal: String) -> String? {
    let parts = literal.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
      let day = Int(parts[2]), (try? SourceLocalDate(year: year, month: month, day: day)) != nil
    else { return nil }
    return String(format: "%04d-%02d-%02d", year, month, day)
  }
}
