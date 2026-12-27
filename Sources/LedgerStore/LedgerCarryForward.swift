import CSQLite
import Foundation
import LedgerCore

/// Everything one ledger hands to a fresh import of a newer backup of the same phone: the
/// rows added or changed on the Mac, already matched to the new import's rows.
package struct LedgerCarryForward: Sendable {
  package var accountGroups: [LedgerAccountGroup] = []
  package var accounts: [LedgerAccount] = []
  package var categories: [LedgerCategory] = []
  /// Ordered by entry, then by revision. A chain that starts at revision 2 continues an entry
  /// the import wrote.
  package var revisions: [LedgerTransactionRevision] = []
  package var revisionTags: [String: LedgerTagLinks] = [:]
  package var links: [LedgerTransactionLink] = []
  package var recurrenceRules: [LedgerRecurrenceRule] = []
  package var budgets: [LedgerBudget] = []
  package var installmentPlans: [LedgerInstallmentPlan] = []
  package var tags: [LedgerTag] = []
  package var transactionTemplates: [LedgerTransactionTemplate] = []
  package var memos: [LedgerMemo] = []
  /// Receipts as they stand in the new ledger; their images are copied from the old one.
  package var receipts: [LedgerReceiptAttachment] = []

  package init() {}
}

/// One coherent read of a ledger with what its import kept of the phone's own rows.
package struct LedgerReimportSide: Sendable {
  package let snapshot: LedgerStore.LedgerReadSnapshot
  package let source: LedgerImportedSource
  package let receipts: [LedgerReceiptAttachment]
}

extension LedgerStore {
  package func reimportSide() throws -> LedgerReimportSide {
    try Self.execute("BEGIN", on: database)
    defer { _ = try? Self.execute("COMMIT", on: database) }
    return LedgerReimportSide(
      snapshot: try readSnapshotContents(includingPreservedSource: false),
      source: try Self.importedSource(on: database),
      receipts: try Self.loadReceiptAttachments(on: database))
  }

  /// Writes what `carried` brings from `old` in one database transaction: all of it, or none.
  /// The usual health check runs on the result before it commits.
  package func carryForward(_ carried: LedgerCarryForward, receiptsFrom old: LedgerStore) throws {
    _ = try mutate { _ in
      for group in carried.accountGroups {
        try Self.run(
          """
          INSERT INTO main.ledger_account_group(group_id, name, display_order, lifecycle)
          VALUES (?, ?, ?, ?)
          ON CONFLICT(group_id) DO UPDATE SET name=excluded.name,
            display_order=excluded.display_order, lifecycle=excluded.lifecycle
          """,
          values: [
            .text(group.id), .text(group.name), .int(group.displayOrder),
            .text(group.lifecycle.rawValue),
          ], on: database)
      }
      for account in carried.accounts {
        try Self.ensureOrigin(account.origin, on: database)
        try Self.run(
          """
          INSERT INTO main.ledger_account(account_id, name, currency_unit, origin_id, lifecycle)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(account_id) DO UPDATE SET name=excluded.name, lifecycle=excluded.lifecycle
          """,
          values: [
            .text(account.id), .text(account.name), .text(account.currencyUnit),
            .text(account.origin.id), .text(account.lifecycle.rawValue),
          ], on: database)
        try Self.writeAccountPreferences(account, on: database)
      }
      for category in carried.categories {
        try Self.ensureOrigin(category.origin, on: database)
        try Self.run(
          """
          INSERT INTO main.ledger_category(category_id, name, kind, origin_id, lifecycle)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(category_id) DO UPDATE SET name=excluded.name, kind=excluded.kind,
            lifecycle=excluded.lifecycle
          """,
          values: [
            .text(category.id), .text(category.name), .text(category.kind.rawValue),
            .text(category.origin.id), .text(category.lifecycle.rawValue),
          ], on: database)
      }
      for category in carried.categories { try Self.writeCategoryTree(category, on: database) }
      var current: [String: String] = [:]
      for revision in carried.revisions {
        try Self.ensureOrigin(revision.draft.origin, on: database)
        if revision.revision == 1 {
          try Self.run(
            "INSERT INTO main.ledger_transaction(transaction_id, current_revision_id) VALUES (?, ?)",
            values: [.text(revision.transactionID), .text(revision.id)], on: database)
        }
        try Self.insert(revision, on: database)
        current[revision.transactionID] = revision.id
      }
      for (transactionID, revisionID) in current {
        try Self.run(
          "UPDATE main.ledger_transaction SET current_revision_id=? WHERE transaction_id=?",
          values: [.text(revisionID), .text(transactionID)], on: database)
        guard sqlite3_changes(database) == 1 else { throw Error.incompatibleCanonicalStore }
      }
      for link in carried.links {
        try Self.run(
          "INSERT INTO main.ledger_transaction_link(link_id, from_transaction_id, to_transaction_id, kind) VALUES (?, ?, ?, ?) ON CONFLICT(link_id) DO NOTHING",
          values: [
            .text(link.id), .text(link.fromTransactionID), .text(link.toTransactionID),
            .text(link.kind.rawValue),
          ], on: database)
      }
      for rule in carried.recurrenceRules { try Self.writeRecurrence(rule, on: database) }
      for budget in carried.budgets { try Self.writeBudget(budget, on: database) }
      for plan in carried.installmentPlans { try Self.writeInstallment(plan, on: database) }
      try Self.writeImportedAnnotations(
        tags: carried.tags, revisionTags: carried.revisionTags,
        templates: carried.transactionTemplates, memos: carried.memos, on: database)
      for receipt in carried.receipts {
        try Self.ensureOrigin(receipt.origin, on: database)
        let bytes = try old.receiptBytes(receipt.id)
        try Self.run(
          """
          INSERT INTO main.ledger_receipt_attachment(
            attachment_id, transaction_id, sha256, byte_count, media_type, bytes, origin_id,
            created_at_milliseconds, lifecycle
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
          values: [
            .text(receipt.id), .optionalText(receipt.transactionID), .text(receipt.sha256),
            .int(receipt.byteCount), .text(receipt.mediaType.rawValue), .blob(bytes),
            .text(receipt.origin.id), .int64(receipt.createdAt.epochMilliseconds),
            .text(receipt.lifecycle.rawValue),
          ], on: database)
      }
      return try Self.placeholderResult(origin: .macNative())
    }
  }
}
