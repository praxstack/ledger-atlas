import CSQLite
import Foundation
import LedgerCore

/// Portable packages: what one may hold, and writing one into an empty ledger.
extension LedgerStore {
  public func applyExport(_ package: LedgerCanonicalPackage) throws {
    guard
      (package.formatVersion == LedgerPortablePackageFormat.version
        && package.formatFingerprint == LedgerPortablePackageFormat.fingerprint)
        || (package.formatVersion == LedgerPortablePackageFormat.legacyV1Version
          && package.formatFingerprint == LedgerPortablePackageFormat.legacyV1Fingerprint)
    else { throw Error.incompatibleCanonicalStore }
    if let graph = package.importGraph {
      try applyImportedExport(package, graph: graph)
      return
    }
    try Self.validateProductRows(package, allowingImportProvenance: false)
    _ = try mutate { snapshot in
      try Self.writeProductRows(
        package, snapshot: snapshot, on: database,
        afterCore: { try self.mutationTestHook?(.afterApplyingExportCore) })
      return try Self.placeholderResult(
        origin: package.accounts.first?.origin
          ?? LedgerOrigin(id: String(repeating: "1", count: 64), label: "restore"))
    }
  }

  static func validateProductRows(
    _ package: LedgerCanonicalPackage, allowingImportProvenance: Bool
  ) throws {
    let origins =
      package.accounts.map(\.origin) + package.categories.map(\.origin)
      + package.revisions.map(\.draft.origin) + package.recurrenceRules.map(\.origin)
      + package.budgets.map(\.origin) + package.installmentPlans.map(\.origin)
      + package.tags.map(\.origin) + package.transactionTemplates.map(\.origin)
      + package.memos.map(\.origin)
    let revisionIDs = Set(package.revisions.map(\.id))
    guard package.preservedSource.isEmpty,
      Set(package.tags.map(\.id)).count == package.tags.count,
      Set(package.transactionTemplates.map(\.id)).count == package.transactionTemplates.count,
      Set(package.memos.map(\.id)).count == package.memos.count,
      package.revisionTags.keys.allSatisfy(revisionIDs.contains),
      (try? LedgerTag.validateActiveNamesAreUnique(package.tags)) != nil,
      Set(package.accounts.map(\.id)).count == package.accounts.count,
      Set(package.accountGroups.map(\.id)).count == package.accountGroups.count,
      Set(package.categories.map(\.id)).count == package.categories.count,
      Set(package.revisions.map(\.id)).count == package.revisions.count,
      Set(package.revisions.map { "\($0.transactionID):\($0.revision)" }).count
        == package.revisions.count,
      Set(package.links.map(\.id)).count == package.links.count,
      Set(package.recurrenceRules.map(\.id)).count == package.recurrenceRules.count,
      Set(package.budgets.map(\.id)).count == package.budgets.count,
      Set(package.installmentPlans.map(\.id)).count == package.installmentPlans.count,
      allowingImportProvenance || !origins.contains(where: \.carriesImportProvenance),
      allowingImportProvenance
        || !package.revisions.contains(where: { revision in
          revision.draft.sourceLiterals.contains {
            $0.provenanceID != nil || $0.field.hasPrefix("import.")
          }
        })
    else { throw Error.incompatibleCanonicalStore }
    let currencyByAccount = Dictionary(
      package.accounts.map { ($0.id, $0.currencyUnit) }, uniquingKeysWith: { first, _ in first })
    guard
      package.transactionTemplates.allSatisfy({ template in
        ([template.accountID] + (template.counterAccountID.map { [$0] } ?? [])).allSatisfy {
          currencyByAccount[$0] == template.amount.unitCode
        }
      })
    else { throw Error.incompatibleCanonicalStore }
    let groupsByID = Dictionary(uniqueKeysWithValues: package.accountGroups.map { ($0.id, $0) })
    guard package.accounts.allSatisfy({ account in
      guard let groupID = account.groupID else { return true }
      guard let group = groupsByID[groupID] else { return false }
      return group.lifecycle == .active || account.lifecycle == .tombstoned
    }) else { throw Error.incompatibleCanonicalStore }
    let categoriesByID = Dictionary(uniqueKeysWithValues: package.categories.map { ($0.id, $0) })
    guard package.categories.allSatisfy({ category in
      guard let parentID = category.parentID else { return true }
      guard let parent = categoriesByID[parentID] else { return false }
      return (parent.lifecycle == .active && !parent.hidden) || category.lifecycle == .tombstoned
    }) else { throw Error.incompatibleCanonicalStore }
    var categoryVisitState: [String: Int] = [:]
    func visit(_ category: LedgerCategory) -> Bool {
      switch categoryVisitState[category.id] {
      case 1: return false
      case 2: return true
      default: break
      }
      categoryVisitState[category.id] = 1
      if let parentID = category.parentID, let parent = categoriesByID[parentID], !visit(parent) {
        return false
      }
      categoryVisitState[category.id] = 2
      return true
    }
    guard package.categories.allSatisfy(visit) else { throw Error.incompatibleCanonicalStore }
  }

  static func writeProductRows(
    _ package: LedgerCanonicalPackage, snapshot: LedgerReadSnapshot, on database: OpaquePointer,
    afterImportGraph: Bool = false, afterCore: (() throws -> Void)? = nil,
    schemaObjects: [CanonicalSchemaObject] = CanonicalLedgerSchema.expectedObjects
  ) throws {
      // After an import graph write, only its own tables may already hold rows.
      let tables = schemaObjects
        .filter {
          $0.type == "table" && $0.name != "ledger_meta"
            && !(afterImportGraph && LedgerImportGraph.tableNames.contains($0.name))
        }.map(\.name)
      guard snapshot.transactions.isEmpty, snapshot.accounts.isEmpty,
        try !Self.hasRows(in: tables, on: database)
      else {
        throw Error.incompatibleCanonicalStore
      }
      for group in package.accountGroups {
        try Self.run(
          "INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle) VALUES (?, ?, ?, ?)",
          values: [
            .text(group.id), .text(group.name), .int(group.displayOrder),
            .text(group.lifecycle.rawValue),
          ], on: database)
      }
      for account in package.accounts { try Self.ensureOrigin(account.origin, on: database) }
      for account in package.accounts {
        try Self.run(
          "INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
          values: [
            .text(account.id), .text(account.name), .text(account.currencyUnit),
            .text(account.origin.id), .text(account.lifecycle.rawValue),
          ], on: database)
        if !afterImportGraph { try Self.writeAccountPreferences(account, on: database) }
      }
      var pendingCategories = package.categories
      var insertedCategoryIDs: Set<String> = []
      while !pendingCategories.isEmpty {
        let ready = pendingCategories.filter {
          $0.parentID == nil || insertedCategoryIDs.contains($0.parentID!)
        }
        guard !ready.isEmpty else { throw Error.incompatibleCanonicalStore }
        for category in ready {
          try Self.ensureOrigin(category.origin, on: database)
          try Self.run(
            "INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle) VALUES (?, ?, ?, ?, ?)",
            values: [
              .text(category.id), .text(category.name), .text(category.kind.rawValue),
              .text(category.origin.id), .text(category.lifecycle.rawValue),
            ], on: database)
          if !afterImportGraph { try Self.writeCategoryTree(category, on: database) }
          insertedCategoryIDs.insert(category.id)
        }
        pendingCategories.removeAll { insertedCategoryIDs.contains($0.id) }
      }
      let grouped = Dictionary(grouping: package.revisions, by: \.transactionID)
      for (transactionID, revisions) in grouped {
        let ordered = revisions.sorted { $0.revision < $1.revision }
        guard let first = ordered.first else { continue }
        try Self.ensureOrigin(first.draft.origin, on: database)
        try Self.run(
          "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
          values: [.text(transactionID), .text(first.id)], on: database)
        for revision in ordered {
          // An import graph carries the literal rows verbatim, ordinals included.
          try Self.insert(revision, on: database, includingSourceLiterals: !afterImportGraph)
        }
        if let current = ordered.last {
          try Self.run(
            "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=?",
            values: [.text(current.id), .text(transactionID)], on: database)
        }
      }
      for link in package.links {
        try Self.run(
          "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
          values: [
            .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
            .text(link.kind.rawValue),
          ], on: database)
      }
      try afterCore?()
      for rule in package.recurrenceRules { try Self.writeRecurrence(rule, on: database) }
      for budget in package.budgets { try Self.writeBudget(budget, isNew: true, on: database) }
      for statement in package.accountStatements {
        try Self.writeAccountStatement(statement, on: database)
      }
      for goal in package.goals { try Self.writeGoal(goal, on: database) }
      for plan in package.installmentPlans { try Self.writeInstallment(plan, on: database) }
      try Self.writeImportedAnnotations(
        tags: package.tags, revisionTags: package.revisionTags,
        templates: package.transactionTemplates, memos: package.memos, on: database)
      for receipt in package.receipts {
        try Self.insertReceipt(receipt.attachment, bytes: receipt.bytes, on: database)
      }
  }

  package func containsImportHistory() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      guard let count = Self.scalarInt("SELECT count(*) FROM main.import_receipt", on: database)
      else { throw Error.incompatibleCanonicalStore }
      try Self.execute("COMMIT", on: database)
      return count > 0
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  package func portablePackageExportIsRepresentable() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      let result = try Self.portablePackageExportIsRepresentable(on: database)
      try Self.execute("COMMIT", on: database)
      return result
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  static func portablePackageExportIsRepresentable(on database: OpaquePointer) throws
    -> Bool
  {
    guard
      let standaloneOriginCount = scalarInt(
        """
        SELECT EXISTS(
          SELECT 1 FROM main.ledger_origin o
          WHERE NOT EXISTS (SELECT 1 FROM main.ledger_account a WHERE a.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_category c WHERE c.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_transaction_revision r WHERE r.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_recurrence_rule r WHERE r.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_budget b WHERE b.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_goal g WHERE g.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_installment_plan p WHERE p.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_tag t WHERE t.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_transaction_template t WHERE t.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_memo m WHERE m.origin_id=o.origin_id)
            AND NOT EXISTS (SELECT 1 FROM main.ledger_receipt_attachment r WHERE r.origin_id=o.origin_id)
        )
        """, on: database)
    else { throw Error.incompatibleCanonicalStore }
    return standaloneOriginCount != 1
  }

  package func isEmptyForPortablePackageImport() throws -> Bool {
    try Self.execute("BEGIN", on: database)
    do {
      let tables = CanonicalLedgerSchema.expectedObjects
        .filter { $0.type == "table" && $0.name != "ledger_meta" }.map(\.name)
      let empty = try !Self.hasRows(in: tables, on: database)
      try Self.execute("COMMIT", on: database)
      return empty
    } catch {
      let failure = Self.reported(error, on: database)
      _ = try? Self.execute("ROLLBACK", on: database)
      throw failure
    }
  }

  static func hasRows(in tables: [String], on database: OpaquePointer) throws -> Bool {
    for table in tables {
      guard let count = scalarInt("SELECT EXISTS(SELECT 1 FROM main.\(table))", on: database)
      else { throw Error.incompatibleCanonicalStore }
      if count == 1 { return true }
    }
    return false
  }
}
