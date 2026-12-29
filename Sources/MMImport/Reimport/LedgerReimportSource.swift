import Foundation
import LedgerAdapterSemantics
import LedgerCore
import LedgerStore

/// How the re-import reads one ledger: its entries, and the phone's own rows behind them.
extension LedgerReimport {
  /// One ledger entry with every version of it, and the phone row it came from.
  struct Entry {
    let id: String
    let history: [LedgerTransactionRevision]
    let source: LedgerImportedSource.Event?
    /// The phone had it once, an update without it kept it, and the person has been asked.
    var isGoneFromPhone = false

    var first: LedgerTransactionRevision { history[0] }
    var current: LedgerTransactionRevision { history[history.count - 1] }
    /// The phone's own name for the entry; nil for one made on the Mac.
    var key: String? { source?.key }
    var categoryUID: String? { source?.categoryUID }

    /// Whether the phone's row says something else than it did.
    func phoneChanged(to newer: Entry, ids: IDMap) -> Bool {
      source?.note != newer.source?.note || categoryUID != newer.categoryUID
        || !LedgerReimport.sameContent(self, newer, ids: ids)
    }
  }

  /// The phone's name for an entry this ledger kept after the phone no longer had it, so it is the
  /// same entry when the phone has it again: an amount set to 0 there and back, or an undone
  /// deletion.
  static let keptPhoneKeyField = "phone.entryKey"

  /// Only the separators before the ID replaced NUL. The ID itself can contain U+001F.
  private static func restoredKey(_ literal: String) -> String {
    literal.split(separator: "\u{1F}", maxSplits: literal.hasPrefix("row\u{1F}") ? 2 : 1,
      omittingEmptySubsequences: false).joined(separator: "\u{0}")
  }

  static func entries(of side: LedgerReimportSide) -> [Entry] {
    let histories = Dictionary(grouping: side.snapshot.revisionHistory, by: \.transactionID)
    return side.snapshot.transactions.sorted { $0.id < $1.id }.compactMap { transaction in
      let history = (histories[transaction.id] ?? []).sorted { $0.revision < $1.revision }
      guard let first = history.first else { return nil }
      let literals = first.draft.sourceLiterals
      // A transfer is known by the row that took the money out.
      let event =
        literals.first { $0.field == "import.eventID" }
        ?? literals.first { $0.field == "import.eventID.debit" }
      let kept = literals.first { $0.field == keptPhoneKeyField }?.literal
      return Entry(
        id: transaction.id, history: history,
        source: event.map {
          side.source.events[$0.literal]
            ?? .init(key: "event\u{0}" + $0.literal, note: nil, categoryUID: nil, changedAt: nil)
        }
          ?? kept.map {
            .init(
              key: restoredKey($0), note: first.draft.note,
              categoryUID: nil, changedAt: nil)
          }, isGoneFromPhone: event == nil && kept != nil)
    }
  }

  /// The phone's entries the import kept only as source records: `Entry.key` and when the phone
  /// last saved each. One the phone itself calls deleted is not among them.
  static func leftOut(_ source: LedgerImportedSource) -> [String: Int64?] {
    var times: [String: Int64?] = [:]
    for record in source.records(in: Vocabulary.transactionTables) {
      guard (record.text(Vocabulary.deletedAliases) ?? "0") == "0",
        let uid = record.text(Vocabulary.uidAliases)
      else { continue }
      times.updateValue(
        record.text(MoneyManagerV19Semantics.changedAtAliases).flatMap(Int64.init),
        forKey: "uid\u{0}" + uid)
    }
    return times
  }

  /// When the phone last saved each entry it has, whether or not the import could use it.
  static func savedTimes(_ source: LedgerImportedSource) -> [String: Int64?] {
    var times = leftOut(source)
    for event in source.events.values { times.updateValue(event.changedAt, forKey: event.key) }
    return times
  }

  /// Whether two backups say the same about an entry's money and day.
  static func sameContent(_ old: Entry, _ new: Entry, ids: IDMap) -> Bool {
    let before = old.first.draft
    let after = new.first.draft
    guard before.occurredAt.localDay == after.occurredAt.localDay,
      let effects = try? before.effects.map({
        try LedgerTransactionEffect(
          accountID: ids.account($0.accountID), direction: $0.direction, amount: $0.amount)
      })
    else { return false }
    return Movement(before, effects: effects) == Movement(after, effects: after.effects)
  }

  /// An entry's time loses its part of a second when it moves from an Android phone to an iPhone.
  static func sameSecond(_ one: SourceTemporal, _ other: SourceTemporal) -> Bool {
    func second(_ time: SourceTemporal) -> Int64 {
      Int64((Double(time.instant.epochMilliseconds) / 1_000).rounded(.down))
    }
    return one.timeZone == other.timeZone && second(one) == second(other)
  }

  /// Whether two drafts read the same to the person.
  static func sameShown(
    _ one: LedgerTransactionDraft, _ other: LedgerTransactionDraft, ignoringLiterals: Bool = false
  ) -> Bool {
    func literals(_ draft: LedgerTransactionDraft) -> [LedgerSourceLiteral] {
      draft.sourceLiterals.filter { !$0.field.hasPrefix("import.") }
    }
    return Movement(one, effects: one.effects) == Movement(other, effects: other.effects)
      && one.categoryID == other.categoryID && one.occurredAt == other.occurredAt
      && one.note == other.note && (ignoringLiterals || literals(one) == literals(other))
  }

  /// What an entry does to the accounts.
  struct Movement: Equatable {
    let kind: LedgerTransactionKind
    let effects: [LedgerTransactionEffect]
    let rounding: RoundingPolicy?

    init(_ draft: LedgerTransactionDraft, effects: [LedgerTransactionEffect]) {
      kind = draft.kind
      self.effects = effects.sorted { $0.accountID < $1.accountID }
      rounding = draft.roundingPolicy
    }
  }

  struct Schedule: Equatable {
    let frequency: LedgerRecurrenceFrequency
    let interval: Int
    let dayOfMonth: Int?
    let timeZone: SourceTimeZone
    let start: SourceLocalDate

    init(_ rule: LedgerRecurrenceRule) {
      frequency = rule.frequency
      interval = rule.interval
      dayOfMonth = rule.dayOfMonth
      timeZone = rule.timeZone
      start = rule.start
    }
  }

  /// The rule an entry was added for, and the day the rule gave it.
  static func occurrence(of entry: Entry) -> (ruleID: String, day: SourceLocalDate)? {
    guard
      let ruleID = entry.first.draft.sourceLiterals.first(where: {
        $0.field == "recurrence.ruleID"
      })?.literal
    else { return nil }
    // The first version always holds the rule's own day.
    return (ruleID, entry.first.draft.occurredAt.localDay)
  }

  // MARK: IDs

  /// Where an ID of the old ledger lives in the new one. Both sides hash the phone's own
  /// identifiers, so the IDs only differ when the two backups come from different kinds of
  /// phone; a row made on the Mac keeps its ID.
  struct IDMap {
    private var accounts: [String: String] = [:]
    private var groups: [String: String] = [:]
    private var categories: [String: String] = [:]
    private var rules: [String: String] = [:]
    /// The new ledger's rule ID for each phone rule.
    private var ruleIDsByUID: [String: String] = [:]

    init(old: LedgerImportedSource, new: LedgerImportedSource) throws {
      guard let newProfile = new.profileID else { return }
      for record in new.records(in: Vocabulary.recurrenceTables) {
        guard let uid = record.text(Vocabulary.uidAliases) else { continue }
        ruleIDsByUID[uid] = Vocabulary.recurrenceRuleID(profileID: newProfile, sourceRuleUID: uid)
      }
      guard let oldProfile = old.profileID else { return }
      func each(_ tables: Set<String>, _ body: (String) throws -> Void) rethrows {
        for record in old.records(in: tables) {
          if let uid = record.text(Vocabulary.uidAliases) { try body(uid) }
        }
      }
      each(Vocabulary.recurrenceTables) { uid in
        let id = Vocabulary.recurrenceRuleID(profileID: newProfile, sourceRuleUID: uid)
        ruleIDsByUID[uid] = id
        rules[Vocabulary.recurrenceRuleID(profileID: oldProfile, sourceRuleUID: uid)] = id
      }
      guard oldProfile != newProfile else { return }
      try each(Vocabulary.accountTables) {
        accounts[try StableCanonicalID.account(profileID: oldProfile, sourceAccountID: $0)] =
          try StableCanonicalID.account(profileID: newProfile, sourceAccountID: $0)
      }
      each(Vocabulary.assetGroupTables) {
        groups[LedgerImportedSource.accountGroupID(profileID: oldProfile, sourceGroupUID: $0)] =
          LedgerImportedSource.accountGroupID(profileID: newProfile, sourceGroupUID: $0)
      }
      try each(Vocabulary.categoryTables) {
        categories[try StableCanonicalID.category(profileID: oldProfile, sourceCategoryID: $0)] =
          try StableCanonicalID.category(profileID: newProfile, sourceCategoryID: $0)
      }
    }

    func account(_ id: String) -> String { accounts[id] ?? id }
    func group(_ id: String) -> String { groups[id] ?? id }
    func category(_ id: String) -> String { categories[id] ?? id }
    func rule(_ id: String) -> String { rules[id] ?? id }

    /// Every ID an entry's source literals may hold that changes, old to new.
    func literals(transactions: [String: String]) -> [String: String] {
      var all = accounts
      for map in [categories, rules, transactions] {
        all.merge(map) { first, _ in first }
      }
      return all.filter { $0.key != $0.value }
    }

    /// The rule and day of an entry the phone added for a repeating rule. The phone names such
    /// an entry `<rule uid>_<YYYY-MM-DD>_<type>`.
    func occurrence(ofPhoneKey key: String) -> (ruleID: String, day: SourceLocalDate)? {
      let prefix = "uid\u{0}"
      guard key.hasPrefix(prefix) else { return nil }
      let parts = key.dropFirst(prefix.count).split(
        separator: "_", omittingEmptySubsequences: false)
      guard parts.count >= 3,
        let ruleID = ruleIDsByUID[parts.dropLast(2).joined(separator: "_")]
      else { return nil }
      let date = parts[parts.count - 2].split(separator: "-").compactMap { Int($0) }
      guard date.count == 3,
        let day = try? SourceLocalDate(year: date[0], month: date[1], day: date[2])
      else { return nil }
      return (ruleID, day)
    }
  }

  // MARK: The phone's rows as the import wrote them

  static func phoneGroups(_ source: LedgerImportedSource) -> [String: LedgerAccountGroup] {
    guard let profileID = source.profileID else { return [:] }
    var groups: [String: LedgerAccountGroup] = [:]
    for record in source.records(in: Vocabulary.assetGroupTables) {
      guard let uid = record.text(Vocabulary.uidAliases),
        let name = record.text(MoneyManagerV19Semantics.assetGroupNameAliases),
        let group = try? LedgerAccountGroup(
          id: LedgerImportedSource.accountGroupID(profileID: profileID, sourceGroupUID: uid),
          name: name, displayOrder: LedgerImportedSource.displayOrder(record))
      else { continue }
      groups[group.id] = groups[group.id] ?? group
    }
    return groups
  }

  struct PhoneAccount {
    let name: String
    let groupID: String?
    var displayOrder: Int
    /// What that import made of the phone's marks.
    var marks: LedgerImportedSource.AccountMarks
  }

  /// `groups` are the phone groups that import wrote. Imports before groups came along wrote no
  /// list order either. Money Manager always has groups, so a ledger with none of them is such an
  /// import; for a phone without any, `orders`, what the ledger has now, tells the two apart.
  ///
  /// Imports up to v1.1.0 dropped the phone's marks. `marksApplied` is what the receipt of that
  /// import says. Without a receipt `marks`, what the ledger has now, has to tell: if most
  /// accounts the phone marked don't have their mark, that import never wrote them.
  static func phoneAccounts(
    _ source: LedgerImportedSource, groups: [String: LedgerAccountGroup], orders: [String: Int],
    marks: [String: LedgerImportedSource.AccountMarks], marksApplied: Bool?
  ) throws -> [String: PhoneAccount] {
    guard let profileID = source.profileID else { return [:] }
    var accounts: [String: PhoneAccount] = [:]
    for record in source.records(in: Vocabulary.accountTables) {
      guard let uid = record.text(Vocabulary.uidAliases) else { continue }
      let groupID = record.text(MoneyManagerV19Semantics.groupUIDAliases).map {
        LedgerImportedSource.accountGroupID(profileID: profileID, sourceGroupUID: $0)
      }.flatMap { groups[$0] == nil ? nil : $0 }
      accounts[try StableCanonicalID.account(profileID: profileID, sourceAccountID: uid)] =
        PhoneAccount(
          name: record.text(Vocabulary.nameAliases) ?? uid, groupID: groupID,
          displayOrder: LedgerImportedSource.displayOrder(record), marks: .init(record))
    }
    let ordered = accounts.filter { $0.value.displayOrder != 0 && orders[$0.key] != nil }
    let followed = ordered.filter { orders[$0.key] == $0.value.displayOrder }.count
    let wroteNoOrder = phoneGroups(source).isEmpty ? followed == 0 : groups.isEmpty
    if wroteNoOrder {
      for id in accounts.keys { accounts[id]?.displayOrder = 0 }
    }
    let marked = accounts.filter { $0.value.marks != .none && marks[$0.key] != nil }
    let applied =
      marksApplied
      ?? (marked.count(where: { marks[$0.key] == $0.value.marks }) * 2 > marked.count)
    if !applied {
      for id in accounts.keys { accounts[id]?.marks = .none }
    }
    return accounts
  }

  struct PhoneCategory {
    let id: String
    let uid: String
    let recordID: String
    let name: String
    let parentID: String?
    let position: Int
  }

  static func phoneCategories(_ source: LedgerImportedSource) throws -> [String: PhoneCategory] {
    guard let profileID = source.profileID else { return [:] }
    var categories: [String: PhoneCategory] = [:]
    for record in source.records(in: Vocabulary.categoryTables) {
      guard let uid = record.text(Vocabulary.uidAliases) else { continue }
      let parent = SQLiteCanonicalCommitter.normalizedParentUID(
        record.text(Vocabulary.parentCategoryAliases))
      let id = try StableCanonicalID.category(profileID: profileID, sourceCategoryID: uid)
      categories[id] = PhoneCategory(
        id: id, uid: uid, recordID: record.id, name: record.text(Vocabulary.nameAliases) ?? uid,
        parentID: try parent.map {
          try StableCanonicalID.category(profileID: profileID, sourceCategoryID: $0)
        }, position: record.text(Vocabulary.displayOrderAliases).flatMap(Int.init) ?? 0)
    }
    return categories
  }

  // MARK: Copies

  static func rule(
    _ rule: LedgerRecurrenceRule, skippedDates: [SourceLocalDate]? = nil,
    lifecycle: LedgerLifecycleState? = nil
  ) throws -> LedgerRecurrenceRule {
    try LedgerRecurrenceRule(
      id: rule.id, origin: rule.origin, accountID: rule.accountID, categoryID: rule.categoryID,
      kind: rule.kind, amount: rule.amount, frequency: rule.frequency, interval: rule.interval,
      dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone, start: rule.start, until: rule.until,
      paused: rule.paused, skippedDates: skippedDates ?? rule.skippedDates,
      lifecycle: lifecycle ?? rule.lifecycle)
  }

  static func account(
    _ account: LedgerAccount, lifecycle: LedgerLifecycleState? = nil, groupID: String?? = nil
  ) throws -> LedgerAccount {
    try LedgerAccount(
      id: account.id, name: account.name, currencyUnit: account.currencyUnit,
      origin: account.origin, lifecycle: lifecycle ?? account.lifecycle,
      groupID: groupID ?? account.groupID, displayOrder: account.displayOrder,
      hidden: account.hidden, includeInTotals: account.includeInTotals, variant: account.variant)
  }
}
