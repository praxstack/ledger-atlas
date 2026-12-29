import Foundation
import LedgerAdapterSemantics
import LedgerCore
import LedgerStore

/// Brings everything done on the Mac over to a fresh import of a newer backup of the same phone
/// (#174). The new import is the phone's truth; every change made on the Mac since the first
/// import is laid on top of it, field by field:
///
/// - only the Mac changed it: the Mac's value stays;
/// - only the phone changed it: the phone's value comes in;
/// - both changed it: the Mac's value stays, and the entry waits in To Review.
///
/// Nothing here writes. `LedgerStore.carryForward` applies the plan to the new ledger in one
/// database transaction; the old ledger is only read.
public enum LedgerReimport {
  public enum Refusal: Error, Equatable, Sendable {
    /// The backup shares no entry with the one this ledger came from.
    case notTheSamePhone
    /// The backup holds an older version of an entry this ledger already has.
    case olderBackup
    /// An account changed currency on the phone, so its entries from the Mac no longer fit.
    case currencyChanged(accountName: String)
  }

  /// What the update does, in numbers for the review.
  public struct Summary: Equatable, Sendable {
    /// Phone entries this ledger didn't have.
    public internal(set) var newEntries = 0
    /// Entries edited on the phone since the last backup.
    public internal(set) var changedOnPhone = 0
    /// Entries deleted on the phone that nobody touched on the Mac, so they go here too.
    public internal(set) var removedOnPhone = 0
    /// Entries nobody touched on the Mac that the phone still has, in a state the import leaves
    /// out, such as an amount of 0. They go here too.
    public internal(set) var leftOutNow = 0
    /// Entries still on the phone that only the Mac's edits keep in the ledger.
    public internal(set) var keptDespiteOmission = 0
    /// Phone entries whose edits, deletions or tags from the Mac are kept.
    public internal(set) var editsKept = 0
    /// Accounts closed, hidden or left out of totals now, or no longer, because the phone's are.
    public package(set) var accountMarksChanged = 0
    /// Entries that were added on the Mac.
    public internal(set) var macEntriesKept = 0
    /// Repeating entries that both the Mac and the phone had added, now one entry each.
    public internal(set) var repeatsJoined = 0
    /// Entries changed in both places: the Mac's version is kept.
    public internal(set) var conflicts = 0
    /// Entries typed in on the Mac that look the same as a new one from the phone.
    public internal(set) var possibleDuplicates = 0
    /// The backup holds nothing newer, and the newest entries of this ledger are missing from it.
    public internal(set) var mayBeOlder = false
    /// The backup is from the other kind of phone and lacks entries of this ledger. They were
    /// deleted there, or that phone never had them; the backup doesn't say which.
    public internal(set) var mayMissEntries = false

    public init() {}
  }

  package struct Plan: Sendable {
    package var carried = LedgerCarryForward()
    package var summary = Summary()
    /// Each carried entry's ID in the new ledger, by its ID in the old one.
    package var transactionIDs: [String: String] = [:]
    /// Entries that wait in To Review afterwards, by their ID in the new ledger.
    package var reviewTransactionIDs: Set<String> = []
    package var reviewQueue = LedgerReviewQueue()
  }

  package static func plan(
    old: LedgerReimportSide, new: LedgerReimportSide, waitingForReview: Set<String> = [],
    oldHasPhoneMarks: Bool? = nil
  ) throws -> Plan {
    var builder = try Builder(
      old: old, new: new, waitingForReview: waitingForReview, oldHasPhoneMarks: oldHasPhoneMarks)
    return try builder.build()
  }

  /// A three-way choice: the Mac's value when the Mac changed it, the phone's otherwise.
  static func merged<Value: Equatable>(base: Value, mac: Value, phone: Value) -> Value {
    mac == base ? phone : mac
  }
}

extension LedgerReimport {
  typealias Vocabulary = MoneyManagerV19Vocabulary

  private struct Builder {
    let old: LedgerReimportSide
    let new: LedgerReimportSide
    let waitingForReview: Set<String>
    let oldHasPhoneMarks: Bool?
    let ids: IDMap
    var plan = Plan()

    // The new ledger's rows as they will stand, by ID.
    var accounts: [String: LedgerAccount]
    var groups: [String: LedgerAccountGroup]
    var categories: [String: LedgerCategory]
    var rules: [String: LedgerRecurrenceRule]
    /// Categories merged into another on the Mac, and where each one went (ADR 0018).
    var mergedCategories: [String: String] = [:]

    let oldEntries: [Entry]
    let newEntries: [Entry]
    let linksByTransaction: [String: [LedgerTransactionLink]]
    let transactionsWithReceipts: Set<String>
    /// Expenses an open refund was made from.
    let refundedTransactions: Set<String>
    /// The entry an imported event became, by the event's ID.
    let receiptOwners: [String: String]

    init(old: LedgerReimportSide, new: LedgerReimportSide, waitingForReview: Set<String>,
      oldHasPhoneMarks: Bool?
    ) throws {
      self.old = old
      self.new = new
      self.waitingForReview = waitingForReview
      self.oldHasPhoneMarks = oldHasPhoneMarks
      ids = try IDMap(old: old.source, new: new.source)
      accounts = Dictionary(uniqueKeysWithValues: new.snapshot.accounts.map { ($0.id, $0) })
      groups = Dictionary(uniqueKeysWithValues: new.snapshot.accountGroups.map { ($0.id, $0) })
      categories = Dictionary(uniqueKeysWithValues: new.snapshot.categories.map { ($0.id, $0) })
      rules = Dictionary(uniqueKeysWithValues: new.snapshot.recurrenceRules.map { ($0.id, $0) })
      oldEntries = LedgerReimport.entries(of: old)
      newEntries = LedgerReimport.entries(of: new)
      var links: [String: [LedgerTransactionLink]] = [:]
      for transaction in old.snapshot.transactions { links[transaction.id] = transaction.links }
      linksByTransaction = links
      refundedTransactions = Set(
        oldEntries.filter { $0.current.lifecycle == .active }
          .compactMap(\.current.draft.refundedTransactionID))
      // A receipt can name one side of an imported transfer, which is one entry in the ledger.
      var owners: [String: String] = [:]
      for entry in oldEntries {
        for literal in entry.first.draft.sourceLiterals
        where literal.field.hasPrefix("import.eventID") { owners[literal.literal] = entry.id }
      }
      receiptOwners = owners
      transactionsWithReceipts = Set(
        old.receipts.compactMap(\.transactionID).map { owners[$0] ?? $0 })
    }

    mutating func build() throws -> Plan {
      try checkBackup()
      let pairs = pairEntries()
      try carryAccountGroups()
      try carryAccounts()
      try carryCategories()
      findMergedCategories()
      try carryRules(joined: pairs.joinedRepeats)
      try carryEntries(pairs)
      try carryRest()
      try keepReferencedRowsConsistent()
      plan.summary.mayMissEntries =
        old.source.profileID != new.source.profileID && plan.summary.removedOnPhone > 0
        && !plan.summary.mayBeOlder
      queueReviews()
      return plan
    }

    /// What waits in To Review, at the version each entry has after the update. Worked out here
    /// so that nothing is left to fail once the ledger is written.
    private mutating func queueReviews() {
      var current = Dictionary(
        uniqueKeysWithValues: newEntries.map { ($0.id, $0.current) })
      for revision in plan.carried.revisions
      where revision.revision >= current[revision.transactionID]?.revision ?? 0 {
        current[revision.transactionID] = revision
      }
      plan.reviewQueue = LedgerReviewQueue(
        revisionByTransaction: Dictionary(
          uniqueKeysWithValues: plan.reviewTransactionIDs.compactMap { id in
            guard let revision = current[id], revision.lifecycle == .active else { return nil }
            return (id, revision.id)
          }))
    }

    // MARK: Is it the right backup?

    private mutating func checkBackup() throws {
      guard !old.source.events.isEmpty else { return }
      let imported = Set(old.source.events.values.map(\.key))
      let before = LedgerReimport.savedTimes(old.source)
      let after = LedgerReimport.savedTimes(new.source)
      let newest = after.values.compactMap { $0 }.max() ?? .min
      var shared = 0
      var lostLatest = false
      var changed = false
      var savedEarlier = false
      for (key, savedBefore) in before {
        guard let savedAfter = after[key] else {
          // Deleting an entry this ledger never had is no loss to it.
          if imported.contains(key), let savedBefore, savedBefore > newest { lostLatest = true }
          continue
        }
        shared += 1
        if let savedBefore, let savedAfter {
          if savedAfter < savedBefore { savedEarlier = true }
          if savedAfter > savedBefore { changed = true }
        }
      }
      guard shared > 0 else { throw Refusal.notTheSamePhone }
      // Either an older backup, or the newest entries were deleted on the phone and nothing
      // else happened there since. Only the person knows which.
      let lastSeen = before.values.compactMap { $0 }.max() ?? .max
      let addsNothingNewer = after.allSatisfy { key, saved in
        before.keys.contains(key) || (saved ?? .max) <= lastSeen
      }
      // One phone never saves an entry earlier than it did before. After moving to the other
      // kind of phone a few times may differ, which alone doesn't make the backup an old one.
      let movedPhones = old.source.profileID != new.source.profileID
      if savedEarlier, !movedPhones || (!changed && addsNothingNewer) { throw Refusal.olderBackup }
      plan.summary.mayBeOlder = lostLatest && !changed && addsNothingNewer
    }

    // MARK: Which entry is which

    struct Pairs {
      /// New entry for each old entry's ID.
      var phoneEntry: [String: Entry] = [:]
      /// Old Mac-made occurrences of a phone rule, by rule ID, with the day the rule gave them.
      var joinedRepeats: [(oldID: String, ruleID: String, day: SourceLocalDate)] = []
      var unclaimed: [Entry] = []
    }

    private func pairEntries() -> Pairs {
      var pairs = Pairs()
      var available: [String: [Entry]] = [:]
      for entry in newEntries { if let key = entry.key { available[key, default: []].append(entry) } }
      // The same phone row can appear twice in a damaged backup. Give each to the old entry it
      // matches best, and never the same one twice.
      for entry in oldEntries {
        guard let key = entry.key, let candidates = available[key], !candidates.isEmpty else {
          continue
        }
        let index =
          candidates.firstIndex { LedgerReimport.sameContent(entry, $0, ids: ids) }
          ?? candidates.startIndex
        pairs.phoneEntry[entry.id] = candidates[index]
        available[key]!.remove(at: index)
      }
      let claimed = Set(pairs.phoneEntry.values.map(\.id))
      var unclaimed = newEntries.filter { !claimed.contains($0.id) }
      // A repeating entry due on a day both the Mac and the phone added it.
      var repeats: [String: Entry] = [:]
      for entry in unclaimed {
        if let occurrence = entry.key.flatMap(ids.occurrence(ofPhoneKey:)) {
          repeats[occurrence.ruleID + LedgerUpcoming.literal(for: occurrence.day)] = entry
        }
      }
      if !repeats.isEmpty {
        for entry in oldEntries where entry.key == nil {
          guard let (ruleID, day) = LedgerReimport.occurrence(of: entry),
            let match = repeats.removeValue(
              forKey: ids.rule(ruleID) + LedgerUpcoming.literal(for: day))
          else { continue }
          pairs.phoneEntry[entry.id] = match
          pairs.joinedRepeats.append((entry.id, ids.rule(ruleID), day))
        }
        let joined = Set(pairs.phoneEntry.values.map(\.id))
        unclaimed.removeAll { joined.contains($0.id) }
      }
      pairs.unclaimed = unclaimed
      return pairs
    }

    // MARK: Accounts

    /// The groups the old ledger's own import wrote, as the phone had them then. A ledger
    /// imported before groups came along has none, so every group in it is the person's.
    private func baseGroups() -> [String: LedgerAccountGroup] {
      let present = Set(old.snapshot.accountGroups.map(\.id))
      return LedgerReimport.phoneGroups(old.source).filter { present.contains($0.key) }
    }

    private mutating func carryAccountGroups() throws {
      let base = baseGroups()
      for group in old.snapshot.accountGroups {
        let id = ids.group(group.id)
        guard let phone = groups[id] else {
          // Kept for the accounts that still use it, or because it was made on the Mac.
          if base[group.id] == nil || base[group.id] != group {
            groups[id] = try LedgerAccountGroup(
              id: id, name: group.name, displayOrder: group.displayOrder,
              lifecycle: group.lifecycle)
          }
          continue
        }
        guard let base = base[group.id] else { continue }
        groups[id] = try LedgerAccountGroup(
          id: id, name: merged(base: base.name, mac: group.name, phone: phone.name),
          displayOrder: merged(
            base: base.displayOrder, mac: group.displayOrder, phone: phone.displayOrder),
          lifecycle: merged(base: base.lifecycle, mac: group.lifecycle, phone: phone.lifecycle))
      }
    }

    private mutating func carryAccounts() throws {
      let baseGroups = baseGroups()
      let base = try LedgerReimport.phoneAccounts(
        old.source, groups: baseGroups,
        orders: Dictionary(
          uniqueKeysWithValues: old.snapshot.accounts.map { ($0.id, $0.displayOrder) }),
        marks: Dictionary(
          uniqueKeysWithValues: old.snapshot.accounts.map { ($0.id, .init($0)) }),
        marksApplied: oldHasPhoneMarks)
      let referenced = referencedOldAccounts()
      for account in old.snapshot.accounts {
        let id = ids.account(account.id)
        let mappedGroup = account.groupID.map(ids.group)
        guard let phone = accounts[id] else {
          // Gone from the phone: kept when it is the Mac's own, was changed here or something
          // still uses it.
          if let was = base[account.id], !referenced.contains(account.id),
            account.name == was.name, account.groupID == was.groupID,
            account.displayOrder == was.displayOrder, .init(account) == was.marks,
            account.variant == .standard
          { continue }
          try keepGroup(mappedGroup, from: account)
          accounts[id] = try LedgerAccount(
            id: id, name: account.name, currencyUnit: account.currencyUnit,
            origin: account.origin, lifecycle: account.lifecycle, groupID: mappedGroup,
            displayOrder: account.displayOrder, hidden: account.hidden,
            includeInTotals: account.includeInTotals, variant: account.variant)
          continue
        }
        guard phone.currencyUnit == account.currencyUnit || !referenced.contains(account.id)
        else { throw Refusal.currencyChanged(accountName: account.name) }
        let was = base[account.id]
        let marks = was?.marks ?? .none
        let groupID = merged(base: was?.groupID.map(ids.group), mac: mappedGroup, phone: phone.groupID)
        if groupID == mappedGroup { try keepGroup(groupID, from: account) }
        accounts[id] = try LedgerAccount(
          id: id, name: merged(base: was?.name ?? phone.name, mac: account.name, phone: phone.name),
          currencyUnit: phone.currencyUnit, origin: phone.origin,
          lifecycle: merged(base: marks.lifecycle, mac: account.lifecycle, phone: phone.lifecycle),
          groupID: groupID,
          displayOrder: merged(
            base: was?.displayOrder ?? 0, mac: account.displayOrder, phone: phone.displayOrder),
          hidden: merged(base: marks.hidden, mac: account.hidden, phone: phone.hidden),
          includeInTotals: merged(
            base: marks.includeInTotals, mac: account.includeInTotals, phone: phone.includeInTotals),
          variant: merged(base: .standard, mac: account.variant, phone: phone.variant))
      }
    }

    /// Brings back the group an account stays in when the phone no longer has it.
    private mutating func keepGroup(_ id: String?, from account: LedgerAccount) throws {
      guard let id, groups[id] == nil,
        let group = old.snapshot.accountGroups.first(where: { $0.id == account.groupID })
      else { return }
      groups[id] = try LedgerAccountGroup(
        id: id, name: group.name, displayOrder: group.displayOrder, lifecycle: group.lifecycle)
    }

    /// Old accounts that something from the Mac will still point at. Untouched phone entries
    /// don't count: the new import brings its own.
    private func referencedOldAccounts() -> Set<String> {
      var used: Set<String> = []
      let baseRules = phoneRules(old)
      for entry in oldEntries where entry.key == nil || entry.history.count > 1 || isLinked(entry) {
        for revision in entry.history { used.formUnion(revision.draft.effects.map(\.accountID)) }
      }
      used.formUnion(old.snapshot.goals.map(\.accountID))
      for statement in old.snapshot.accountStatements {
        used.insert(statement.accountID)
        used.formUnion([statement.paymentAccountID].compactMap { $0 })
      }
      // The same rules `carryRules` keeps when the phone no longer has them.
      let repeated = rulesOfMacEntries
      for rule in old.snapshot.recurrenceRules
      where baseRules[rule.id] != rule || repeated.contains(rule.id) {
        used.insert(rule.accountID)
      }
      used.formUnion(old.snapshot.installmentPlans.map(\.accountID))
      for template in old.snapshot.transactionTemplates {
        used.insert(template.accountID)
        if let counter = template.counterAccountID { used.insert(counter) }
      }
      return used
    }

    /// Rules that entries made on the Mac still name.
    private var rulesOfMacEntries: Set<String> {
      Set(
        oldEntries.filter { $0.key == nil }.compactMap {
          LedgerReimport.occurrence(of: $0)?.ruleID
        })
    }

    private func isLinked(_ entry: Entry) -> Bool {
      !(linksByTransaction[entry.id] ?? []).isEmpty || transactionsWithReceipts.contains(entry.id)
        || refundedTransactions.contains(entry.id)
        || entry.history.contains { old.snapshot.revisionTags[$0.id] != nil }
    }

    // MARK: Categories

    private mutating func carryCategories() throws {
      let base = try LedgerReimport.phoneCategories(old.source)
      let inBackup = categories
      for category in old.snapshot.categories {
        let id = ids.category(category.id)
        let parent = category.parentID.map(ids.category)
        guard let phone = inBackup[id] else {
          categories[id] = try LedgerCategory(
            id: id, name: category.name, kind: category.kind, origin: category.origin,
            lifecycle: category.lifecycle, parentID: parent,
            displayOrder: category.displayOrder, hidden: category.hidden)
          continue
        }
        let was = base[category.id]
        categories[id] = try LedgerCategory(
          id: id, name: merged(base: was?.name ?? phone.name, mac: category.name, phone: phone.name),
          // The phone's own kind, unless that backup can't tell; then what it was.
          kind: phone.kind == .neutral ? category.kind : phone.kind, origin: phone.origin,
          lifecycle: merged(base: .active, mac: category.lifecycle, phone: phone.lifecycle),
          parentID: merged(
            base: was?.parentID.map(ids.category), mac: parent, phone: phone.parentID),
          displayOrder: phone.displayOrder,
          hidden: merged(base: false, mac: category.hidden, phone: phone.hidden))
      }
      try carryCategoryOrder(base: base)
      // Two moves that are each fine can put two categories inside each other.
      for id in categories.keys.sorted() where hasCycle(from: id) {
        categories[id] = try edited(categories[id]!, parentID: inBackup[id]?.parentID)
      }
      for id in categories.keys.sorted() where hasCycle(from: id) {
        categories[id] = try edited(categories[id]!, parentID: nil)
      }
    }

    /// A merged category stays closed inside the one it went into, wherever the phone has it now.
    /// One that was only closed opens again when the phone uses it.
    private mutating func findMergedCategories() {
      let inUse = Set(
        old.snapshot.recurrenceRules.filter { $0.lifecycle == .active }.compactMap(\.categoryID)
          + oldEntries.filter { $0.current.lifecycle == .active }
          .compactMap(\.current.draft.reportCategoryID))
      var into: [String: String] = [:]
      for category in old.snapshot.categories
      where category.isMergedAway && !inUse.contains(category.id) {
        guard let parentID = category.parentID else { continue }
        into[ids.category(category.id)] = ids.category(parentID)
      }
      for (id, first) in into where categories[id]?.lifecycle == .tombstoned {
        var target = first
        var seen: Set<String> = [id]
        while let next = into[target], seen.insert(target).inserted { target = next }
        guard let found = categories[target],
          found.kind == categories[id]?.kind
        else { continue }
        mergedCategories[id] = target
        // The phone may have moved it since; that says nothing about where it went here.
        categories[id] = try? edited(categories[id]!, parentID: first)
      }
    }

    /// Entries and rules the phone filed under a category that was merged on the Mac go where
    /// everything else in it went. The phone's own version stays as the first one.
    private mutating func fileUnderMergedCategories() throws {
      guard !mergedCategories.isEmpty else { return }
      for (id, rule) in rules {
        guard let target = rule.categoryID.flatMap({ mergedCategories[$0] }) else { continue }
        rules[id] = try LedgerRecurrenceRule(
          id: id, origin: rule.origin, accountID: rule.accountID, categoryID: target,
          kind: rule.kind, amount: rule.amount, frequency: rule.frequency,
          interval: rule.interval, dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone,
          start: rule.start, until: rule.until, paused: rule.paused,
          skippedDates: rule.skippedDates, lifecycle: rule.lifecycle)
      }
      var current = Dictionary(uniqueKeysWithValues: newEntries.map { ($0.id, $0.current) })
      for revision in plan.carried.revisions
      where revision.revision >= current[revision.transactionID]?.revision ?? 0 {
        current[revision.transactionID] = revision
      }
      for (id, revision) in current.sorted(by: { $0.key < $1.key })
      where revision.lifecycle == .active {
        let draft = revision.draft
        guard let target = draft.categoryID.flatMap({ mergedCategories[$0] }) else { continue }
        try append(
          transactionID: id, number: revision.revision + 1,
          draft: LedgerBulkEditPlan.correctedDraft(draft, categoryID: target),
          lifecycle: .active, createdAt: revision.createdAt,
          tags: plan.carried.revisionTags[revision.id] ?? new.snapshot.revisionTags[revision.id])
      }
    }

    /// A list the person reordered on the Mac keeps its order, with new phone categories after
    /// it. A list nobody reordered follows the phone.
    private mutating func carryCategoryOrder(base: [String: PhoneCategory]) throws {
      let lists = Dictionary(grouping: old.snapshot.categories, by: \.parentID)
      for (_, siblings) in lists {
        let current = siblings.sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }
          .map(\.id)
        let imported = siblings.compactMap { base[$0.id] }
        // Imports before this one listed categories by record, not in the phone's order.
        let byRecord = imported.sorted { $0.recordID < $1.recordID }.map(\.id)
        let byPhone = imported.sorted { ($0.position, $0.uid) < ($1.position, $1.uid) }.map(\.id)
        // Categories moved into this list on the Mac can be in the phone's order by chance (#323).
        if imported.count == siblings.count,
          imported.allSatisfy({ $0.parentID == siblings[0].parentID }),
          current == byRecord || current == byPhone
        { continue }
        let mine = current.map(ids.category)
        guard let parent = categories[mine[0]].map(\.parentID) else { continue }
        let others = categories.values.filter {
          $0.parentID == parent && !mine.contains($0.id)
        }.sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }.map(\.id)
        for (position, id) in (mine.filter { categories[$0]?.parentID == parent } + others)
          .enumerated()
        {
          categories[id] = try edited(categories[id]!, displayOrder: position)
        }
      }
    }

    private func hasCycle(from id: String) -> Bool {
      var seen: Set<String> = []
      var cursor: String? = id
      while let current = cursor {
        guard seen.insert(current).inserted else { return true }
        cursor = categories[current]?.parentID
      }
      return false
    }

    private func edited(
      _ category: LedgerCategory, parentID: String?? = nil, displayOrder: Int? = nil,
      lifecycle: LedgerLifecycleState? = nil
    ) throws -> LedgerCategory {
      try LedgerCategory(
        id: category.id, name: category.name, kind: category.kind, origin: category.origin,
        lifecycle: lifecycle ?? category.lifecycle, parentID: parentID ?? category.parentID,
        displayOrder: displayOrder ?? category.displayOrder, hidden: category.hidden)
    }

    // MARK: Repeating rules

    /// The rules exactly as this side's import wrote them.
    private func phoneRules(_ side: LedgerReimportSide) -> [String: LedgerRecurrenceRule] {
      guard let profileID = side.source.profileID, let origin = try? LedgerOrigin.imported(),
        let zone = LedgerReimport.sourceTimeZone(of: side.snapshot)
          ?? side.snapshot.revisionHistory.first(where: {
            $0.revision == 1 && $0.draft.sourceLiterals.contains { $0.field.hasPrefix("import.") }
          })?.draft.occurredAt.timeZone
      else { return [:] }
      var accountsByUID: [String: (id: String, currency: String)] = [:]
      let currencies = Dictionary(
        uniqueKeysWithValues: side.snapshot.accounts.map { ($0.id, $0.currencyUnit) })
      for record in side.source.records(in: Vocabulary.accountTables) {
        guard let uid = record.text(Vocabulary.uidAliases),
          let id = try? StableCanonicalID.account(profileID: profileID, sourceAccountID: uid),
          let currency = currencies[id]
        else { continue }
        accountsByUID[uid] = (id, currency)
      }
      var categoriesByUID: [String: (id: String, kind: LedgerCategoryKind)] = [:]
      let kinds = Dictionary(
        uniqueKeysWithValues: side.snapshot.categories.map { ($0.id, $0.kind) })
      for record in side.source.records(in: Vocabulary.categoryTables) {
        guard let uid = record.text(Vocabulary.uidAliases),
          let id = try? StableCanonicalID.category(profileID: profileID, sourceCategoryID: uid),
          let kind = kinds[id]
        else { continue }
        categoriesByUID[uid] = (id, kind)
      }
      var currenciesByUID: [String: String] = [:]
      for record in side.source.records(in: Vocabulary.currencyTables) {
        guard let uid = record.text(Vocabulary.uidAliases),
          let iso = record.text(Vocabulary.isoAliases)
        else { continue }
        currenciesByUID[uid] = iso
      }
      return Dictionary(
        SQLiteCanonicalCommitter.importedRecurrences(
          records: side.source.records, profileID: profileID, zone: zone, origin: origin,
          accountsByUID: accountsByUID, categoriesByUID: categoriesByUID,
          currenciesByUID: currenciesByUID
        ).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private mutating func carryRules(
      joined: [(oldID: String, ruleID: String, day: SourceLocalDate)]
    ) throws {
      let base = phoneRules(old)
      // The days the phone has already added an entry for, by rule.
      var addedByPhone: [String: Set<SourceLocalDate>] = [:]
      for entry in newEntries {
        guard let occurrence = entry.key.flatMap(ids.occurrence(ofPhoneKey:)) else { continue }
        addedByPhone[occurrence.ruleID, default: []].insert(occurrence.day)
      }
      for item in joined { addedByPhone[item.ruleID, default: []].insert(item.day) }
      let referenced = rulesOfMacEntries
      for rule in old.snapshot.recurrenceRules {
        let id = ids.rule(rule.id)
        let mine = try mapped(rule, id: id)
        let was = try base[rule.id].map { try mapped($0, id: id) }
        guard let phone = rules[id] else {
          guard let was else {
            rules[id] = mine
            continue
          }
          // The phone deleted the rule. Its entries made here stay; it stops repeating unless
          // the person had changed it on the Mac.
          if mine != was || referenced.contains(rule.id) {
            rules[id] = try LedgerReimport.rule(
              mine, lifecycle: mine == was ? .tombstoned : mine.lifecycle)
          }
          continue
        }
        guard let was else {
          // The old import couldn't express the rule, so it can only be the person's own.
          rules[id] = mine
          continue
        }
        let schedule = LedgerReimport.Schedule(mine) == LedgerReimport.Schedule(was) ? phone : mine
        let money = mine.kind == was.kind && mine.amount == was.amount ? phone : mine
        var (kind, amount) = (money.kind, money.amount)
        var accountID = merged(base: was.accountID, mac: mine.accountID, phone: phone.accountID)
        if accounts[accountID]?.currencyUnit != amount.unitCode {
          // One side changed the amount, the other moved it to another currency. The Mac's
          // amount and account belong together.
          (kind, amount, accountID) = (mine.kind, mine.amount, mine.accountID)
        }
        rules[id] = try LedgerRecurrenceRule(
          id: id, origin: phone.origin, accountID: accountID,
          categoryID: merged(base: was.categoryID, mac: mine.categoryID, phone: phone.categoryID),
          kind: kind, amount: amount, frequency: schedule.frequency,
          interval: schedule.interval, dayOfMonth: schedule.dayOfMonth,
          timeZone: schedule.timeZone, start: schedule.start,
          until: merged(base: was.until, mac: mine.until, phone: phone.until),
          paused: merged(base: was.paused, mac: mine.paused, phone: phone.paused),
          skippedDates: mine.skippedDates,
          lifecycle: merged(base: was.lifecycle, mac: mine.lifecycle, phone: phone.lifecycle))
      }
      // Never add an entry for a day the phone already has.
      for (id, days) in addedByPhone {
        guard let rule = rules[id] else { continue }
        let due = days.filter { $0 >= rule.start && !rule.skippedDates.contains($0) }
        guard !due.isEmpty else { continue }
        rules[id] = try LedgerReimport.rule(
          rule, skippedDates: (rule.skippedDates + due).sorted())
      }
    }

    private func mapped(_ rule: LedgerRecurrenceRule, id: String) throws -> LedgerRecurrenceRule {
      try LedgerRecurrenceRule(
        id: id, origin: rule.origin, accountID: ids.account(rule.accountID),
        categoryID: rule.categoryID.map(ids.category), kind: rule.kind, amount: rule.amount,
        frequency: rule.frequency, interval: rule.interval, dayOfMonth: rule.dayOfMonth,
        timeZone: rule.timeZone, start: rule.start, until: rule.until, paused: rule.paused,
        skippedDates: rule.skippedDates, lifecycle: rule.lifecycle)
    }

    // MARK: Entries

    private mutating func carryEntries(_ pairs: Pairs) throws {
      let joined = Set(pairs.joinedRepeats.map(\.oldID))
      plan.summary.repeatsJoined = joined.count
      // First decide where every entry goes, so links and split purchases can follow.
      var kept: [(entry: Entry, phone: Entry?)] = []
      let leftOut = LedgerReimport.leftOut(new.source)
      for entry in oldEntries {
        if let phone = pairs.phoneEntry[entry.id] {
          plan.transactionIDs[entry.id] = phone.id
          kept.append((entry, phone))
        } else if entry.key == nil || entry.isGoneFromPhone {
          plan.transactionIDs[entry.id] = entry.id
          kept.append((entry, nil))
        } else {
          let active = entry.current.lifecycle == .active
          guard (active && wasEdited(entry)) || isLinked(entry) else {
            if active, let key = entry.key, leftOut.keys.contains(key) {
              plan.summary.leftOutNow += 1
            } else if active {
              plan.summary.removedOnPhone += 1
            }
            continue
          }
          plan.transactionIDs[entry.id] = entry.id
          if active {
            plan.summary.conflicts += 1
            plan.reviewTransactionIDs.insert(entry.id)
          }
          kept.append((entry, nil))
        }
      }
      let replacements = ids.literals(transactions: plan.transactionIDs)
      let importedRules = joined.isEmpty ? [:] : phoneRules(old)
      for (entry, phone) in kept {
        if let phone {
          if !joined.contains(entry.id), entry.phoneChanged(to: phone, ids: ids) {
            plan.summary.changedOnPhone += 1
            // Someone who changed phones and kept using the old one: which is right is theirs
            // to say.
            if let before = entry.source?.changedAt, let after = phone.source?.changedAt,
              after < before, plan.reviewTransactionIDs.insert(phone.id).inserted
            {
              plan.summary.conflicts += 1
            }
          }
          try carry(
            entry, onto: phone,
            repeatStart: joined.contains(entry.id)
              ? RepeatStart(entry, importedRules: importedRules) : nil,
            replacements: replacements)
        } else {
          if entry.current.lifecycle == .active, let key = entry.key, leftOut.keys.contains(key) {
            plan.summary.keptDespiteOmission += 1
            plan.summary.editsKept += 1
          } else if entry.key == nil || entry.isGoneFromPhone {
            plan.summary.macEntriesKept += 1
          }
          try carryWhole(entry, replacements: replacements)
        }
      }
      try fileUnderMergedCategories()
      try settleRefunds(kept.map(\.entry))
      if !old.source.events.isEmpty { plan.summary.newEntries = pairs.unclaimed.count }
      else { plan.summary.newEntries = newEntries.count - joined.count }
      try findPossibleDuplicates(pairs, leftOut: leftOut)
      for id in waitingForReview {
        if let moved = plan.transactionIDs[id] { plan.reviewTransactionIDs.insert(moved) }
      }
    }

    /// Check the path itself. Two categories can share a destination after a merge was reversed.
    private func followedMerge(from: String?, to draft: LedgerTransactionDraft) -> Bool {
      guard let from, let to = draft.categoryID,
        draft.sourceLiterals.contains(where: {
          $0.field == LedgerTransactionDraft.mergeDestinationField && $0.literal == to
        })
      else { return false }
      var id = ids.category(from)
      var seen: Set<String> = []
      while mergedCategories[id] != nil, seen.insert(id).inserted,
        let parent = categories[id]?.parentID
      {
        if parent == ids.category(to) { return true }
        id = parent
      }
      return false
    }

    /// Whether the person changed the entry on the Mac. Moving along with a merged category
    /// isn't about the entry itself, so the phone may still delete it.
    private func wasEdited(_ entry: Entry) -> Bool {
      zip(entry.history, entry.history.dropFirst()).contains { previous, revision in
        let (mine, base) = (revision.draft, entry.first.draft)
        // Without a mark an older revision could be a manual move. Ask in that case.
        if mine.categoryID != previous.draft.categoryID,
          !followedMerge(from: previous.draft.categoryID, to: mine)
        { return true }
        return revision.lifecycle != .active
          || old.snapshot.revisionTags[revision.id] ?? .empty
            != old.snapshot.revisionTags[entry.first.id] ?? .empty
          || Movement(mine, effects: mine.effects) != Movement(base, effects: base.effects)
          || mine.occurredAt != base.occurredAt || mine.note != base.note
      }
    }

    /// A refund made here follows its expense into the category the phone gave it, unless it was
    /// filed somewhere else on purpose. An expense the phone lowered below what was refunded here,
    /// or turned into something else, asks for a look: the app can't know which is right.
    private mutating func settleRefunds(_ entries: [Entry]) throws {
      let before = Dictionary(uniqueKeysWithValues: oldEntries.map { ($0.id, $0.current.draft) })
      let brought = Dictionary(uniqueKeysWithValues: newEntries.map { ($0.id, $0.current) })
      let carried = Dictionary(
        plan.carried.revisions.map { ($0.transactionID, $0) },
        uniquingKeysWith: { $0.revision > $1.revision ? $0 : $1 })
      var refunded: [String: ExactDecimal] = [:]
      for entry in entries where entry.current.lifecycle == .active {
        guard let expenseID = entry.current.draft.refundedTransactionID,
          let expense = before[expenseID], let paid = expense.effects.first?.amount
        else { continue }
        for effect in entry.current.draft.effects where effect.amount.unitCode == paid.unitCode {
          refunded[expenseID] = try (refunded[expenseID] ?? ExactDecimal("0"))
            .adding(effect.amount.amount)
        }
        guard entry.current.draft.reportCategoryID == expense.categoryID,
          let movedID = plan.transactionIDs[expenseID],
          let moved = carried[movedID] ?? brought[movedID], moved.draft.kind == .expense,
          let refund = plan.transactionIDs[entry.id].flatMap({ carried[$0] }),
          refund.draft.reportCategoryID != moved.draft.categoryID
        else { continue }
        let draft = refund.draft
        try append(
          transactionID: refund.transactionID, number: refund.revision + 1,
          draft: LedgerTransactionDraft(
            effects: draft.effects, categoryID: nil, kind: draft.kind,
            occurredAt: draft.occurredAt, note: draft.note, roundingPolicy: draft.roundingPolicy,
            sourceLiterals: LedgerTransactionDraft.refundLiterals(
              draft.sourceLiterals, categoryID: moved.draft.categoryID),
            origin: draft.origin),
          lifecycle: .active, createdAt: max(refund.createdAt, moved.createdAt),
          tags: old.snapshot.revisionTags[entry.current.id])
      }
      for (expenseID, back) in refunded {
        guard let expense = before[expenseID], let was = expense.effects.first?.amount,
          let movedID = plan.transactionIDs[expenseID],
          let moved = carried[movedID] ?? brought[movedID],
          let now = moved.draft.effects.first?.amount
        else { continue }
        let isNoExpenseNow = expense.kind == .expense && moved.draft.kind != .expense
        let isTooSmallNow =
          now.unitCode != was.unitCode || (now.amount < back && now.amount < was.amount)
        guard isNoExpenseNow || isTooSmallNow else { continue }
        if plan.reviewTransactionIDs.insert(movedID).inserted { plan.summary.conflicts += 1 }
      }
    }

    /// An entry only this ledger has: every version of it, as it was.
    private mutating func carryWhole(_ entry: Entry, replacements: [String: String]) throws {
      // An entry of the phone keeps the phone's name for it, in case it comes back there.
      let phoneName = try entry.key.map {
        [
          try LedgerSourceLiteral(
            field: LedgerReimport.keptPhoneKeyField,
            literal: $0.replacingOccurrences(of: "\u{0}", with: "\u{1F}"))
        ]
      } ?? []
      for revision in entry.history {
        let draft = revision.draft
        let kind = draft.kind
        try append(
          transactionID: entry.id, number: revision.revision,
          draft: LedgerTransactionDraft(
            effects: draft.effects.map(mapped), categoryID: usable(
              draft.categoryID.map(ids.category), kind: kind, otherwise: nil),
            kind: kind, occurredAt: draft.occurredAt, note: draft.note,
            roundingPolicy: draft.roundingPolicy,
            sourceLiterals: literals(of: draft, replacements: replacements)
              + (revision.id == entry.first.id ? phoneName : []),
            origin: draft.origin),
          lifecycle: revision.lifecycle, createdAt: revision.createdAt,
          tags: old.snapshot.revisionTags[revision.id])
      }
    }

    /// Replays what the Mac did to a phone entry on top of the phone's newer version of it.
    ///
    /// A repeating entry both sides added has no earlier phone version to compare with. Where the
    /// Mac's first version is just what the imported rule said, nobody chose it on the Mac and
    /// the phone's stands. Where it isn't, the rule was changed on the Mac: the first version is
    /// measured against the phone's, so the changed amount survives as the Mac's own.
    private mutating func carry(
      _ entry: Entry, onto phone: Entry, repeatStart: RepeatStart?,
      replacements: [String: String]
    ) throws {
      let joined = repeatStart != nil
      let base = entry.first.draft
      let theirs = phone.first.draft
      let baseMovement = repeatStart?.moneyIsMacs == true
        ? Movement(theirs, effects: theirs.effects)
        : try Movement(base, effects: base.effects.map(mapped))
      let baseCategory = repeatStart?.categoryIsMacs == true
        ? theirs.categoryID : base.categoryID.map(ids.category)
      // An import that left notes out never showed the phone's note, so a note typed on the Mac
      // was not a replacement for it.
      let addsToPhoneNote = base.note == nil && entry.source?.note != nil
      var previous = phone.first
      var previousTags = LedgerTagLinks.empty
      if let tags = old.snapshot.revisionTags[entry.first.id] {
        plan.carried.revisionTags[phone.first.id] = tags
        previousTags = tags
      }
      // fileUnderMergedCategories will follow any merges of the phone's new category.
      let onlyMerged =
        !joined && base.categoryID != entry.current.draft.categoryID && !wasEdited(entry)
      if onlyMerged && baseCategory != theirs.categoryID { return }
      var kept = !previousTags.isEmpty
      for revision in joined ? entry.history[...] : entry.history.dropFirst() {
        let mine = revision.draft
        let effects = try mine.effects.map(mapped)
        // What a split's line costs is the Mac's: the phone knows only the whole payment.
        let movedHere =
          mine.isSplitLineDraft || Movement(mine, effects: effects) != baseMovement
        let kind = movedHere ? mine.kind : theirs.kind
        let category = mine.categoryID.map(ids.category)
        let note: String?
        if mine.note == base.note {
          note = theirs.note
        } else if addsToPhoneNote, let typed = mine.note, let phoneNote = theirs.note,
          !typed.contains(phoneNote)
        {
          note = LedgerImportedSource.bounded(typed + "\n" + phoneNote)
        } else {
          note = mine.note
        }
        let literals = try literals(of: mine, replacements: replacements).filter {
          movedHere || !$0.field.hasPrefix("conversion.")
        }
        let draft = try LedgerTransactionDraft(
          effects: movedHere ? effects : theirs.effects,
          // Each line of a split was filed here, also one that kept the phone's category. "No
          // Category" is a choice too.
          categoryID: baseCategory != nil && category == nil ? nil : usable(
            mine.isSplitLineDraft
              ? category : merged(base: baseCategory, mac: category, phone: theirs.categoryID),
            kind: kind,
            // A split of something the phone calls income now is still an expense here.
            otherwise: movedHere ? category : theirs.categoryID),
          kind: kind,
          // A split's lines share one date, and the phone only knows the first of them.
          occurredAt: mine.isSplitLineDraft
            ? mine.occurredAt
            : merged(base: base.occurredAt, mac: mine.occurredAt, phone: theirs.occurredAt),
          note: note, roundingPolicy: movedHere ? mine.roundingPolicy : theirs.roundingPolicy,
          sourceLiterals: literals, origin: theirs.origin)
        let tags = old.snapshot.revisionTags[revision.id] ?? .empty
        // A version that now says the same as the one before it adds nothing.
        if LedgerReimport.sameShown(
          draft, previous.draft, ignoringLiterals: joined && revision.revision == 1),
          revision.lifecycle == previous.lifecycle, tags == previousTags
        { continue }
        previous = try append(
          transactionID: phone.id, number: previous.revision + 1, draft: draft,
          lifecycle: revision.lifecycle, createdAt: max(revision.createdAt, previous.createdAt),
          tags: tags)
        previousTags = tags
        kept = true
      }
      guard kept, !onlyMerged else { return }
      plan.summary.editsKept += 1
      if try conflicts(entry, phone, repeatStart: repeatStart) {
        plan.summary.conflicts += 1
        if entry.current.lifecycle == .active { plan.reviewTransactionIDs.insert(phone.id) }
      }
    }

    /// What the Mac chose in the first version of a repeating entry the phone added too.
    private struct RepeatStart {
      var moneyIsMacs = true
      var categoryIsMacs = true

      init(_ entry: Entry, importedRules: [String: LedgerRecurrenceRule]) {
        guard let ruleID = LedgerReimport.occurrence(of: entry)?.ruleID,
          let rule = importedRules[ruleID]
        else { return }
        let first = entry.first.draft
        moneyIsMacs =
          first.kind != rule.kind || first.effects.count != 1
          || first.effects[0].accountID != rule.accountID || first.effects[0].amount != rule.amount
        categoryIsMacs = first.categoryID != rule.categoryID
      }
    }

    /// Whether the Mac and the phone changed the same thing about an entry in different ways.
    /// For a repeating entry both added, what the Mac chose from the start counts as its change.
    private func conflicts(
      _ entry: Entry, _ phone: Entry, repeatStart: RepeatStart?
    ) throws -> Bool {
      let base = entry.first.draft
      let mine = entry.current.draft
      let theirs = phone.first.draft
      func differ<Value: Equatable>(_ base: Value, _ mac: Value, _ phone: Value) -> Bool {
        mac != base && phone != base && mac != phone
      }
      if entry.current.lifecycle == .tombstoned {
        return repeatStart == nil && entry.phoneChanged(to: phone, ids: ids)
      }
      let baseMovement = try Movement(base, effects: base.effects.map(mapped))
      let movement = try Movement(mine, effects: wholePayment(mine).map(mapped))
      let phoneMovement = Movement(theirs, effects: theirs.effects)
      let baseCategory = base.categoryID.map(ids.category)
      let category = mine.categoryID.map(ids.category)
      let phoneCategory = theirs.categoryID.map { mergedCategories[$0] ?? $0 }
      let firstCategory = baseCategory.map { mergedCategories[$0] ?? $0 }
      if mine.isSplitLineDraft {
        // Generated occurrences have day precision. Imported entries have a phone timestamp.
        let dateChanged = repeatStart == nil
          ? !LedgerReimport.sameSecond(base.occurredAt, theirs.occurredAt)
            && !LedgerReimport.sameSecond(mine.occurredAt, theirs.occurredAt)
          : mine.occurredAt.localDay != theirs.occurredAt.localDay
        let categoryChanged = repeatStart == nil
          ? baseCategory != theirs.categoryID && entry.categoryUID != phone.categoryUID
          : firstCategory != phoneCategory
        if dateChanged || categoryChanged
          || (phoneMovement != baseMovement && movement != phoneMovement)
        { return true }
      }
      if let repeatStart {
        let money = repeatStart.moneyIsMacs
          ? baseMovement != phoneMovement && movement != phoneMovement
          : differ(baseMovement, movement, phoneMovement)
        return money
          || (repeatStart.categoryIsMacs
            ? firstCategory != phoneCategory && category != phoneCategory
            : differ(firstCategory, category, phoneCategory))
          || differ(base.note, mine.note, theirs.note)
      }
      return differ(baseMovement, movement, phoneMovement)
        || (!LedgerReimport.sameSecond(base.occurredAt, theirs.occurredAt)
          && differ(base.occurredAt, mine.occurredAt, theirs.occurredAt))
        || (entry.categoryUID != phone.categoryUID
          && differ(baseCategory, category, theirs.categoryID))
        || (entry.source?.note != phone.source?.note && mine.note != base.note
          && mine.note != theirs.note)
    }

    /// What the entry moved, or what all lines of its split did together: that is what the phone's
    /// one entry says.
    private func wholePayment(_ draft: LedgerTransactionDraft) throws -> [LedgerTransactionEffect] {
      guard let purchaseID = draft.splitPurchaseID, let own = draft.effects.first else {
        return draft.effects
      }
      var total = try ExactDecimal("0")
      for entry in oldEntries
      where entry.current.lifecycle == .active && entry.current.draft.splitPurchaseID == purchaseID {
        for effect in entry.current.draft.effects { total = try total.adding(effect.amount.amount) }
      }
      return [
        try LedgerTransactionEffect(
          accountID: own.accountID, direction: own.direction,
          amount: CurrencyAmount(unitCode: own.amount.unitCode, amount: total))
      ]
    }

    @discardableResult
    private mutating func append(
      transactionID: String, number: Int, draft: LedgerTransactionDraft,
      lifecycle: LedgerLifecycleState, createdAt: UTCInstant, tags: LedgerTagLinks?
    ) throws -> LedgerTransactionRevision {
      let revision = try LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: transactionID, revision: number),
        transactionID: transactionID, revision: number,
        predecessorID: number == 1
          ? nil : StableLedgerID.revision(transactionID: transactionID, revision: number - 1),
        draft: draft, lifecycle: lifecycle, createdAt: createdAt)
      plan.carried.revisions.append(revision)
      if let tags, !tags.isEmpty { plan.carried.revisionTags[revision.id] = tags }
      return revision
    }

    private func mapped(_ effect: LedgerTransactionEffect) throws -> LedgerTransactionEffect {
      try LedgerTransactionEffect(
        accountID: ids.account(effect.accountID), direction: effect.direction,
        amount: effect.amount)
    }

    private func usable(
      _ category: String?, kind: LedgerTransactionKind, otherwise fallback: String?
    ) -> String? {
      for candidate in [category, fallback] {
        if let candidate, categories[candidate]?.kind.accepts(kind) == true { return candidate }
      }
      return nil
    }

    private func literals(
      of draft: LedgerTransactionDraft, replacements: [String: String]
    ) throws -> [LedgerSourceLiteral] {
      try draft.sourceLiterals.filter {
        !$0.field.hasPrefix("import.") && $0.field != LedgerReimport.keptPhoneKeyField
      }.map {
        guard let replacement = replacements[$0.literal] else { return $0 }
        return try LedgerSourceLiteral(
          field: $0.field, literal: replacement, provenanceID: $0.provenanceID)
      }
    }

    /// Someone who logged a purchase on both devices has it twice after the update. The app
    /// can't know, so it points at both. The same goes for an entry kept here after the phone
    /// deleted it, when the phone has a new one just like it.
    private mutating func findPossibleDuplicates(_ pairs: Pairs, leftOut: [String: Int64?]) throws {
      func fingerprint(
        _ draft: LedgerTransactionDraft, _ effects: [LedgerTransactionEffect],
        _ account: (String) -> String
      ) -> [String] {
        [LedgerUpcoming.literal(for: draft.occurredAt.localDay)]
          + effects.map {
            "\(account($0.accountID)) \($0.direction.rawValue) \($0.amount.amount.hashValue) \($0.amount.unitCode)"
          }.sorted()
      }
      var onlyHere: [[String]: [String]] = [:]
      func onPhone(_ entry: Entry) -> Bool {
        pairs.phoneEntry[entry.id] != nil || entry.key.map { leftOut.keys.contains($0) } == true
      }
      // A split can only match as a whole payment, once.
      var purchases = Set(oldEntries.filter(onPhone).compactMap(\.current.draft.splitPurchaseID))
      for entry in oldEntries
      where !onPhone(entry) && plan.transactionIDs[entry.id] != nil
        && entry.current.lifecycle == .active
      {
        let draft = entry.current.draft
        if let purchase = draft.splitPurchaseID, !purchases.insert(purchase).inserted { continue }
        onlyHere[fingerprint(draft, try wholePayment(draft), ids.account), default: []]
          .append(entry.id)
      }
      for entry in pairs.unclaimed {
        let draft = entry.current.draft
        guard let match = onlyHere[fingerprint(draft, draft.effects, { $0 })]?.popLast() else {
          continue
        }
        plan.summary.possibleDuplicates += 1
        plan.reviewTransactionIDs.formUnion([match, entry.id])
      }
    }

    // MARK: Everything that points at an entry, an account or a category

    private mutating func carryRest() throws {
      var seen: Set<String> = []
      for link in linksByTransaction.values.flatMap({ $0 }).sorted(by: { $0.id < $1.id })
      where seen.insert(link.id).inserted {
        guard let from = plan.transactionIDs[link.fromTransactionID],
          let to = plan.transactionIDs[link.toTransactionID], from != to
        else { continue }
        plan.carried.links.append(
          try LedgerTransactionLink(
            id: StableLedgerID.link(fromTransactionID: from, toTransactionID: to, kind: link.kind),
            fromTransactionID: from, toTransactionID: to, kind: link.kind))
      }
      plan.carried.budgets = try old.snapshot.budgets.map {
        try LedgerBudget(
          id: $0.id, origin: $0.origin, name: $0.name, categoryID: ids.category($0.categoryID),
          amount: $0.amount, period: $0.period, cycleDays: $0.cycleDays, rollover: $0.rollover, start: $0.start,
          lifecycle: $0.lifecycle)
      }
      plan.carried.accountStatements = try old.snapshot.accountStatements.map {
        try LedgerAccountStatement(
          accountID: ids.account($0.accountID), closingDay: $0.closingDay, dueDay: $0.dueDay,
          paymentAccountID: $0.paymentAccountID.map(ids.account))
      }
      plan.carried.goals = try old.snapshot.goals.map {
        try LedgerGoal(
          id: $0.id, origin: $0.origin, name: $0.name, accountID: ids.account($0.accountID),
          amount: $0.amount, target: $0.target, displayOrder: $0.displayOrder,
          lifecycle: $0.lifecycle)
      }
      plan.carried.installmentPlans = try old.snapshot.installmentPlans.map {
        try LedgerInstallmentPlan(
          id: $0.id, origin: $0.origin, accountID: ids.account($0.accountID),
          categoryID: $0.categoryID.map(ids.category), principal: $0.principal,
          occurrenceCount: $0.occurrenceCount, completedCount: $0.completedCount,
          lifecycle: $0.lifecycle)
      }
      plan.carried.tags = old.snapshot.tags
      plan.carried.transactionTemplates = try old.snapshot.transactionTemplates.map {
        try LedgerTransactionTemplate(
          id: $0.id, name: $0.name, kind: $0.kind, categoryID: $0.categoryID.map(ids.category),
          amount: $0.amount, note: $0.note, accountID: ids.account($0.accountID),
          counterAccountID: $0.counterAccountID.map(ids.account), tags: $0.tags,
          origin: $0.origin, lifecycle: $0.lifecycle)
      }
      plan.carried.memos = old.snapshot.memos
      let present = Set(new.receipts.map(\.id))
      plan.carried.receipts = try old.receipts.filter { !present.contains($0.id) }.map {
        try LedgerReceiptAttachment(
          id: $0.id,
          transactionID: $0.transactionID.flatMap {
            plan.transactionIDs[receiptOwners[$0] ?? $0]
          },
          sha256: $0.sha256, byteCount: $0.byteCount, mediaType: $0.mediaType, origin: $0.origin,
          createdAt: $0.createdAt, lifecycle: $0.lifecycle)
      }
    }

    /// An account or category closed on the Mac opens again when the phone went on using it, no
    /// active one sits under a closed one, and only rows that changed are written.
    private mutating func keepReferencedRowsConsistent() throws {
      let claimed = Set(plan.transactionIDs.values)
      let mergeTargets = Set(mergedCategories.values)
      for entry in newEntries where !claimed.contains(entry.id) {
        for effect in entry.current.draft.effects {
          // One the phone itself deleted stays closed, with its entries.
          if let account = accounts[effect.accountID], account.lifecycle == .tombstoned,
            new.snapshot.accounts.first(where: { $0.id == account.id })?.lifecycle == .active
          {
            accounts[account.id] = try LedgerReimport.account(account, lifecycle: .active)
          }
        }
        if let id = entry.current.draft.categoryID, let category = categories[id],
          category.lifecycle == .tombstoned, !category.isMergedAway, !mergeTargets.contains(id)
        {
          categories[id] = try edited(category, lifecycle: .active)
        }
      }
      // Compare final marks once, including accounts reopened by new phone entries.
      plan.summary.accountMarksChanged = old.snapshot.accounts.count { before in
        guard let after = accounts[ids.account(before.id)] else { return false }
        return LedgerImportedSource.AccountMarks(after) != .init(before)
      }
      dropUnusedCategories()
      for category in categories.values.sorted(by: { $0.id < $1.id }) {
        guard category.lifecycle == .active, let parentID = category.parentID else { continue }
        guard let parent = categories[parentID], parent.lifecycle == .active, !parent.hidden else {
          categories[category.id] = try edited(category, parentID: .some(nil))
          continue
        }
      }
      for account in accounts.values {
        guard let groupID = account.groupID else { continue }
        if groups[groupID] == nil || groups[groupID]?.lifecycle != .active {
          accounts[account.id] = try LedgerReimport.account(account, groupID: .some(nil))
        }
      }
      let snapshot = new.snapshot
      plan.carried.accountGroups = changed(groups, from: snapshot.accountGroups, id: \.id)
      plan.carried.accounts = changed(accounts, from: snapshot.accounts, id: \.id)
      plan.carried.categories = parentsFirst(
        changed(categories, from: snapshot.categories, id: \.id))
      plan.carried.recurrenceRules = changed(rules, from: snapshot.recurrenceRules, id: \.id)
    }

    /// A category the phone deleted goes too, unless it was changed here or something still
    /// uses it.
    private mutating func dropUnusedCategories() {
      guard let base = try? LedgerReimport.phoneCategories(old.source) else { return }
      let present = Set(new.snapshot.categories.map(\.id))
      var used = Set(plan.carried.revisions.compactMap(\.draft.categoryID))
      used.formUnion(rules.values.compactMap(\.categoryID))
      used.formUnion(plan.carried.budgets.map(\.categoryID))
      used.formUnion(plan.carried.installmentPlans.compactMap(\.categoryID))
      used.formUnion(plan.carried.transactionTemplates.compactMap(\.categoryID))
      used.formUnion(plan.carried.revisions.flatMap { $0.draft.sourceLiterals.map(\.literal) })
      let untouched = old.snapshot.categories.filter { category in
        guard let was = base[category.id] else { return false }
        // The import put a category at the top when the backup didn't hold its parent.
        let parent = was.parentID.flatMap { base[$0]?.id }
        return category.name == was.name && category.parentID == parent && !category.hidden
          && category.lifecycle == .active
      }
      let droppable = Set(untouched.map { ids.category($0.id) }).subtracting(present)
      var changed = true
      while changed {
        changed = false
        let parents = Set(categories.values.compactMap(\.parentID))
        for id in droppable
        where categories[id] != nil && !used.contains(id) && !parents.contains(id) {
          categories[id] = nil
          changed = true
        }
      }
    }

    private func changed<Row: Equatable>(
      _ rows: [String: Row], from before: [Row], id: KeyPath<Row, String>
    ) -> [Row] {
      let before = Dictionary(uniqueKeysWithValues: before.map { ($0[keyPath: id], $0) })
      return rows.filter { before[$0.key] != $0.value }.sorted { $0.key < $1.key }.map(\.value)
    }

    private func parentsFirst(_ rows: [LedgerCategory]) -> [LedgerCategory] {
      func depth(_ category: LedgerCategory) -> Int {
        var depth = 0
        var cursor = category.parentID
        while let id = cursor, depth < categories.count {
          depth += 1
          cursor = categories[id]?.parentID
        }
        return depth
      }
      return rows.map { (depth($0), $0) }.sorted { ($0.0, $0.1.id) < ($1.0, $1.1.id) }.map(\.1)
    }
  }
}
