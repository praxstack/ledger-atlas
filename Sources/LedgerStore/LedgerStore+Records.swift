import CSQLite
import Foundation
import LedgerCore

/// Accounts, categories, budgets, goals and the other records around the entries.
extension LedgerStore {
  public func createAccount(_ account: LedgerAccount) throws {
    _ = try mutate { snapshot in
      try Self.placeholderResult(
        origin: account.origin,
        status: try Self.insertNew(account, in: snapshot, on: database) ? .committed : .unchanged)
    }
  }

  /// Creates an account together with the entry that gives it its opening balance: both are
  /// written, or neither.
  public func createAccount(
    _ account: LedgerAccount, opening: CreateTransactionRequest
  ) throws -> MutationResult {
    let revision = try preparedRevision(for: opening)
    return try mutate { snapshot in
      let added = try Self.insertNew(account, in: snapshot, on: database)
      return try Self.insertNew(
        revision, tags: opening.tags, newAccount: added ? account : nil, in: snapshot,
        on: database)
    }
  }

  /// Answers false when the ledger already holds this exact account.
  static func insertNew(
    _ account: LedgerAccount, in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws -> Bool {
    if let existing = snapshot.accounts.first(where: { $0.id == account.id }) {
      guard existing == account else { throw Error.incompatibleCanonicalStore }
      return false
    }
    try ensureAccountGroup(account.groupID, in: snapshot)
    try ensureOrigin(account.origin, on: database)
    try run(
      "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
      values: [
        .text(account.id), .text(account.name), .text(account.currencyUnit),
        .text(account.origin.id), .text(account.lifecycle.rawValue),
      ], on: database)
    try writeAccountPreferences(account, on: database)
    return true
  }

  public func createAccountGroup(_ group: LedgerAccountGroup) throws {
    _ = try mutate { snapshot in
      if let existing = snapshot.accountGroups.first(where: { $0.id == group.id }) {
        guard existing == group else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: try LedgerOrigin.macNative(), status: .unchanged)
      }
      try Self.run(
        "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(group.id), .text(group.name), .int(group.displayOrder),
          .text(group.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: try LedgerOrigin.macNative())
    }
  }

  public func updateAccount(_ account: LedgerAccount) throws {
    _ = try mutate { snapshot in
      guard let existing = snapshot.accounts.first(where: { $0.id == account.id }),
        existing.origin == account.origin,
        existing.currencyUnit == account.currencyUnit
      else { throw Error.incompatibleCanonicalStore }
      try Self.ensureAccountGroup(account.groupID, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_account SET name=?, lifecycle=? WHERE account_id=?",
        values: [.text(account.name), .text(account.lifecycle.rawValue), .text(account.id)],
        on: database)
      try Self.writeAccountPreferences(account, on: database)
      return try Self.placeholderResult(origin: account.origin)
    }
  }

  public func updateAccountGroup(_ group: LedgerAccountGroup) throws {
    _ = try mutate { snapshot in
      guard snapshot.accountGroups.contains(where: { $0.id == group.id }) else {
        throw Error.incompatibleCanonicalStore
      }
      if group.lifecycle == .tombstoned,
        snapshot.accounts.contains(where: { $0.groupID == group.id && $0.lifecycle == .active })
      {
        throw Error.accountGroupHasActiveAccounts
      }
      try Self.run(
        "UPDATE main.ledger_account_group SET name=?, display_order=?, lifecycle=? WHERE group_id=?",
        values: [
          .text(group.name), .int(group.displayOrder), .text(group.lifecycle.rawValue),
          .text(group.id),
        ], on: database)
      return try Self.placeholderResult(origin: try LedgerOrigin.macNative())
    }
  }

  public func tombstoneAccount(_ accountID: String) throws {
    _ = try mutate { snapshot in
      guard let account = snapshot.accounts.first(where: { $0.id == accountID }) else {
        throw Error.incompatibleCanonicalStore
      }
      try Self.run(
        "UPDATE main.ledger_account SET lifecycle=? WHERE account_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(account.id)],
        on: database)
      return try Self.placeholderResult(origin: account.origin)
    }
  }

  public func createCategory(_ category: LedgerCategory) throws {
    _ = try mutate { snapshot in
      if let existing = snapshot.categories.first(where: { $0.id == category.id }) {
        guard existing == category else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: category.origin, status: .unchanged)
      }
      try Self.ensureCategoryParent(category, in: snapshot)
      try Self.ensureOrigin(category.origin, on: database)
      try Self.run(
        "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
        values: [
            .text(category.id), .text(category.name), .text(category.kind.rawValue),
            .text(category.origin.id), .text(category.lifecycle.rawValue),
          ], on: database)
      try Self.writeCategoryTree(category, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  public func updateCategory(_ category: LedgerCategory) throws {
    _ = try mutate { snapshot in
      guard let existing = snapshot.categories.first(where: { $0.id == category.id }),
        existing.origin == category.origin, existing.kind == category.kind
      else { throw Error.incompatibleCanonicalStore }
      let category = try Self.keepingMergeMark(category, replacing: existing)
      try Self.ensureCategoryParent(category, in: snapshot)
      try Self.ensureCategoryMutation(category, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_category SET name=?, lifecycle=? WHERE category_id=?",
        values: [.text(category.name), .text(category.lifecycle.rawValue), .text(category.id)],
        on: database)
      try Self.writeCategoryTree(category, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  public func tombstoneCategory(_ categoryID: String) throws {
    _ = try mutate { snapshot in
      guard let category = snapshot.categories.first(where: { $0.id == categoryID }) else {
        throw Error.incompatibleCanonicalStore
      }
      let replacement = try LedgerCategory(
        id: category.id, name: category.name, kind: category.kind, origin: category.origin,
        lifecycle: .tombstoned, parentID: category.parentID,
        displayOrder: category.displayOrder, hidden: category.isMergedAway)
      try Self.ensureCategoryMutation(replacement, in: snapshot)
      try Self.run(
        "UPDATE main.ledger_category SET lifecycle=? WHERE category_id=?",
        values: [.text(LedgerLifecycleState.tombstoned.rawValue), .text(category.id)],
        on: database)
      try Self.writeCategoryTree(replacement, on: database)
      return try Self.placeholderResult(origin: category.origin)
    }
  }

  /// Closed and hidden together say that a category was merged (`LedgerCategory.isMergedAway`), so
  /// only a merge writes both. One closed by hand is not hidden, and a merged one that is opened
  /// again shows again.
  private static func keepingMergeMark(
    _ category: LedgerCategory, replacing existing: LedgerCategory
  ) throws -> LedgerCategory {
    if existing.isMergedAway, category.lifecycle == .tombstoned, category.parentID != existing.parentID {
      throw Error.incompatibleCanonicalStore
    }
    let hidden =
      category.lifecycle == .tombstoned
      ? existing.isMergedAway
      : category.hidden && !existing.isMergedAway
    guard hidden != category.hidden else { return category }
    return try LedgerCategory(
      id: category.id, name: category.name, kind: category.kind, origin: category.origin,
      lifecycle: category.lifecycle, parentID: category.parentID,
      displayOrder: category.displayOrder, hidden: hidden)
  }

  public func persistLink(_ link: LedgerTransactionLink) throws {
    _ = try mutate { _ in
      try Self.run(
        "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
        values: [
          .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
          .text(link.kind.rawValue),
        ], on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "link"))
    }
  }

  public func persistBudget(_ budget: LedgerBudget) throws {
    _ = try mutate { _ in
      try Self.writeBudget(budget, on: database)
      return try Self.placeholderResult(origin: budget.origin)
    }
  }

  public func persistAccountStatement(_ statement: LedgerAccountStatement) throws {
    _ = try mutate { _ in
      try Self.writeAccountStatement(statement, on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "statement"))
    }
  }

  public func removeAccountStatement(accountID: String) throws {
    _ = try mutate { _ in
      try Self.run(
        "DELETE FROM main.ledger_account_statement WHERE account_id=?",
        values: [.text(accountID)], on: database)
      return try Self.placeholderResult(
        origin: LedgerOrigin(id: String(repeating: "1", count: 64), label: "statement"))
    }
  }

  /// Writes the goals together, so a new order is saved whole.
  public func persistGoals(_ goals: [LedgerGoal]) throws {
    guard let first = goals.first else { return }
    _ = try mutate { _ in
      for goal in goals { try Self.writeGoal(goal, on: database) }
      return try Self.placeholderResult(origin: first.origin)
    }
  }

  public func persistRecurrence(_ rule: LedgerRecurrenceRule) throws {
    _ = try mutate { _ in
      try Self.writeRecurrence(rule, on: database)
      return try Self.placeholderResult(origin: rule.origin)
    }
  }

  public func persistInstallment(_ plan: LedgerInstallmentPlan) throws {
    _ = try mutate { _ in
      try Self.writeInstallment(plan, on: database)
      return try Self.placeholderResult(origin: plan.origin)
    }
  }

  /// Saves a plan and closes or reopens its payments, in one database transaction: the plan
  /// never reads as cancelled while its payments still count, or the other way round (#266).
  ///
  /// `payments` is asked under the write lock, so an entry another program moved meanwhile is
  /// seen where it is now. Answers how many it changed.
  public func persistInstallment(
    _ plan: LedgerInstallmentPlan,
    setting lifecycle: LedgerLifecycleState,
    of payments: (LedgerReadSnapshot) -> [LedgerTransactionSnapshot], createdAt: UTCInstant
  ) throws -> Int {
    var changed = 0
    _ = try mutate { snapshot in
      let lookup = try revisionLookup(in: snapshot)
      let payments = payments(snapshot)
      guard Set(payments.map(\.id)).count == payments.count else {
        throw Error.incompatibleCanonicalStore
      }
      let results = try payments.map { payment in
        try applyLifecycle(
          lifecycle,
          to: .init(
            transactionID: payment.id, expectedCurrentRevisionID: payment.currentRevision.id,
            createdAt: createdAt),
          in: snapshot, lookup: lookup)
      }
      try settleRefunds(after: results, in: snapshot)
      changed = payments.count
      try Self.writeInstallment(plan, on: database)
      return try Self.placeholderResult(origin: plan.origin)
    }
    return changed
  }

  public func createInstallment(
    _ requests: [CreateTransactionRequest], plan: LedgerInstallmentPlan
  ) throws -> [MutationResult] {
    let revisions = try requests.map { try preparedRevision(for: $0) }
    var results: [MutationResult] = []
    _ = try mutate { snapshot in
      results = []
      for (revision, request) in zip(revisions, requests) {
        results.append(
          try Self.insertNew(revision, tags: request.tags, in: snapshot, on: database))
        try mutationTestHook?(.afterInsertingTransaction)
      }
      if let parent = revisions.first, revisions.count > 1 {
        for child in revisions.dropFirst() {
          let link = try LedgerTransactionLink(
            id: StableLedgerID.link(
              fromTransactionID: parent.transactionID, toTransactionID: child.transactionID,
              kind: .installment),
            fromTransactionID: parent.transactionID, toTransactionID: child.transactionID,
            kind: .installment)
          try Self.run(
            "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
            values: [
              .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
              .text(link.kind.rawValue),
            ], on: database)
        }
      }
      try Self.writeInstallment(plan, on: database)
      guard let first = results.first else { throw Error.incompatibleCanonicalStore }
      return first
    }
    return results
  }

  private static func ensureAccountGroup(
    _ groupID: String?, in snapshot: LedgerReadSnapshot
  ) throws {
    guard let groupID else { return }
    guard snapshot.accountGroups.contains(where: { $0.id == groupID && $0.lifecycle == .active })
    else { throw Error.incompatibleCanonicalStore }
  }

  static func writeAccountPreferences(_ account: LedgerAccount, on database: OpaquePointer)
    throws
  {
    let isDefault = account.groupID == nil && account.displayOrder == 0 && !account.hidden
      && account.includeInTotals && account.variant == .standard
    if isDefault {
      try run(
        "DELETE FROM main.ledger_account_preferences WHERE account_id=?",
        values: [.text(account.id)], on: database)
      return
    }
    try run(
      """
      INSERT INTO main.ledger_account_preferences(
        account_id, group_id, display_order, hidden, include_in_totals, variant
      ) VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(account_id) DO UPDATE SET
        group_id=excluded.group_id, display_order=excluded.display_order,
        hidden=excluded.hidden, include_in_totals=excluded.include_in_totals,
        variant=excluded.variant
      """,
      values: [
        .text(account.id), .optionalText(account.groupID), .int(account.displayOrder),
        .int(account.hidden ? 1 : 0), .int(account.includeInTotals ? 1 : 0),
        .text(account.variant.rawValue),
      ], on: database)
  }

  private static func ensureCategoryParent(
    _ category: LedgerCategory, in snapshot: LedgerReadSnapshot
  ) throws {
    guard let parentID = category.parentID else { return }
    if parentID == category.id { throw Error.categoryCycleDetected }
    guard snapshot.categories.contains(where: {
      $0.id == parentID && $0.lifecycle == .active && !$0.hidden
    })
    else { throw Error.incompatibleCanonicalStore }
    var categories = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0) })
    categories[category.id] = category
    var visited: Set<String> = []
    var cursor: String? = category.id
    while let id = cursor {
      guard visited.insert(id).inserted else { throw Error.categoryCycleDetected }
      cursor = categories[id]?.parentID
    }
  }

  private static func ensureCategoryMutation(
    _ category: LedgerCategory, in snapshot: LedgerReadSnapshot
  ) throws {
    guard category.lifecycle == .tombstoned || category.hidden else { return }
    let children = Dictionary(grouping: snapshot.categories.compactMap { value in
      value.parentID.map { ($0, value) }
    }, by: { $0.0 }).mapValues { $0.map(\.1) }
    var pending = children[category.id] ?? []
    while let descendant = pending.popLast() {
      if descendant.lifecycle == .active { throw Error.categoryHasActiveChildren }
      pending.append(contentsOf: children[descendant.id] ?? [])
    }
  }

  static func writeCategoryTree(_ category: LedgerCategory, on database: OpaquePointer)
    throws
  {
    let isDefault = category.parentID == nil && category.displayOrder == 0 && !category.hidden
    if isDefault {
      try run(
        "DELETE FROM main.ledger_category_tree WHERE category_id=?",
        values: [.text(category.id)], on: database)
      return
    }
    try run(
      """
      INSERT INTO main.ledger_category_tree(category_id, parent_category_id, display_order, hidden)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(category_id) DO UPDATE SET
        parent_category_id=excluded.parent_category_id,
        display_order=excluded.display_order, hidden=excluded.hidden
      """,
      values: [
        .text(category.id), .optionalText(category.parentID), .int(category.displayOrder),
        .int(category.hidden ? 1 : 0),
      ], on: database)
  }

  /// - Parameter isNew: the ledger has no budgets yet. An older schema, which a package is rebuilt
  ///   in before it is upgraded, has nowhere to clear a cycle from.
  static func writeBudget(
    _ budget: LedgerBudget, isNew: Bool = false, on database: OpaquePointer
  ) throws {
    try ensureOrigin(budget.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_budget(
        budget_id, origin_id, name, category_id, currency_unit, amount_literal, period, rollover,
        start_year, start_month, start_day, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(budget_id) DO UPDATE SET
        name=excluded.name, category_id=excluded.category_id,
        currency_unit=excluded.currency_unit, amount_literal=excluded.amount_literal,
        period=excluded.period, rollover=excluded.rollover, start_year=excluded.start_year,
        start_month=excluded.start_month, start_day=excluded.start_day,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(budget.id), .text(budget.origin.id), .text(budget.name), .text(budget.categoryID),
        .text(budget.amount.unitCode), .text(budget.amount.amount.rawLiteral),
        .text(budget.period.rawValue), .int(budget.rollover ? 1 : 0),
        .int(budget.start.year), .int(budget.start.month), .int(budget.start.day),
        .text(budget.lifecycle.rawValue),
      ], on: database)
    if let days = budget.cycleDays {
      try run(
        """
        INSERT INTO main.ledger_budget_cycle(budget_id, day_count) VALUES (?, ?)
        ON CONFLICT(budget_id) DO UPDATE SET day_count=excluded.day_count
        """, values: [.text(budget.id), .int(days)], on: database)
    } else if !isNew {
      try run(
        "DELETE FROM main.ledger_budget_cycle WHERE budget_id=?", values: [.text(budget.id)],
        on: database)
    }
  }

  static func writeAccountStatement(
    _ statement: LedgerAccountStatement, on database: OpaquePointer
  ) throws {
    try run(
      """
      INSERT INTO main.ledger_account_statement(account_id, closing_day, due_day, payment_account_id)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(account_id) DO UPDATE SET closing_day=excluded.closing_day,
        due_day=excluded.due_day, payment_account_id=excluded.payment_account_id
      """,
      values: [
        .text(statement.accountID), .int(statement.closingDay), .int(statement.dueDay),
        .optionalText(statement.paymentAccountID),
      ], on: database)
  }

  static func writeGoal(_ goal: LedgerGoal, on database: OpaquePointer) throws {
    try ensureOrigin(goal.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_goal(
        goal_id, name, account_id, amount_literal, currency_unit, target_year, target_month,
        target_day, display_order, origin_id, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(goal_id) DO UPDATE SET
        name=excluded.name, account_id=excluded.account_id,
        amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
        target_year=excluded.target_year, target_month=excluded.target_month,
        target_day=excluded.target_day, display_order=excluded.display_order,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(goal.id), .text(goal.name), .text(goal.accountID),
        .text(goal.amount.amount.rawLiteral), .text(goal.amount.unitCode),
        .optionalInt(goal.target?.year), .optionalInt(goal.target?.month),
        .optionalInt(goal.target?.day), .int(goal.displayOrder), .text(goal.origin.id),
        .text(goal.lifecycle.rawValue),
      ], on: database)
  }

  static func writeRecurrence(_ rule: LedgerRecurrenceRule, on database: OpaquePointer)
    throws
  {
    try ensureOrigin(rule.origin, on: database)
    let zone: (String, String)
    if let identifier = rule.timeZone.ianaIdentifier {
      zone = ("iana", identifier)
    } else if let offset = rule.timeZone.fixedOffsetSeconds {
      zone = ("fixed", String(offset))
    } else {
      throw Error.incompatibleCanonicalStore
    }
    let skipped = rule.skippedDates.map {
      String(format: "%04d-%02d-%02d", $0.year, $0.month, $0.day)
    }.joined(separator: ",")
    try run(
      """
      INSERT INTO main.ledger_recurrence_rule(
        rule_id, origin_id, account_id, category_id, kind, amount_literal, currency_unit,
        frequency, interval, day_of_month, timezone_kind, timezone_value, start_year, start_month,
        start_day, until_year, until_month, until_day, paused, skipped, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(rule_id) DO UPDATE SET
        account_id=excluded.account_id, category_id=excluded.category_id, kind=excluded.kind,
        amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
        frequency=excluded.frequency, interval=excluded.interval,
        day_of_month=excluded.day_of_month, timezone_kind=excluded.timezone_kind,
        timezone_value=excluded.timezone_value, start_year=excluded.start_year,
        start_month=excluded.start_month, start_day=excluded.start_day,
        until_year=excluded.until_year, until_month=excluded.until_month,
        until_day=excluded.until_day, paused=excluded.paused, skipped=excluded.skipped,
        lifecycle=excluded.lifecycle
      """,
      values: [
        .text(rule.id), .text(rule.origin.id), .text(rule.accountID),
        .optionalText(rule.categoryID), .text(rule.kind.rawValue),
        .text(rule.amount.amount.rawLiteral), .text(rule.amount.unitCode),
        .text(rule.frequency.rawValue), .int(rule.interval),
        .optionalInt(rule.dayOfMonth), .text(zone.0), .text(zone.1),
        .int(rule.start.year), .int(rule.start.month), .int(rule.start.day),
        .optionalInt(rule.until?.year), .optionalInt(rule.until?.month),
        .optionalInt(rule.until?.day), .int(rule.paused ? 1 : 0), .text(skipped),
        .text(rule.lifecycle.rawValue),
      ], on: database)
  }

  static func writeInstallment(_ plan: LedgerInstallmentPlan, on database: OpaquePointer)
    throws
  {
    try ensureOrigin(plan.origin, on: database)
    try run(
      """
      INSERT INTO main.ledger_installment_plan(
        plan_id, origin_id, account_id, category_id, principal_literal, currency_unit,
        occurrence_count, completed_count, lifecycle
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(plan_id) DO UPDATE SET
        completed_count=excluded.completed_count, lifecycle=excluded.lifecycle
      """,
      values: [
        .text(plan.id), .text(plan.origin.id), .text(plan.accountID),
        .optionalText(plan.categoryID), .text(plan.principal.amount.rawLiteral),
        .text(plan.principal.unitCode), .int(plan.occurrenceCount),
        .int(plan.completedCount), .text(plan.lifecycle.rawValue),
      ], on: database)
  }
}
