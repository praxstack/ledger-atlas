import CSQLite
import Foundation
import LedgerCore

// MARK: - Tags, transaction templates and memos (schema v12)

extension LedgerStore {
  /// Adds a tag. Retrying with the same tag is a no-op; a different tag under the same ID fails.
  public func createTag(_ tag: LedgerTag) throws {
    _ = try mutate { _ in
      let tags = try Self.loadTags(on: database)
      if let existing = tags.first(where: { $0.id == tag.id }) {
        guard existing == tag else { throw Error.incompatibleCanonicalStore }
        return try Self.placeholderResult(origin: tag.origin, status: .unchanged)
      }
      guard tag.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      try Self.ensureUniqueActiveTagNames(tags + [tag])
      try Self.ensureOrigin(tag.origin, on: database)
      try Self.run(
        "INSERT INTO main.ledger_tag(tag_id, name, origin_id, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(tag.id), .text(tag.name), .text(tag.origin.id), .text(tag.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: tag.origin)
    }
  }

  /// Renames or tombstones a tag. Its ID, origin and every stored link stay as they are, so
  /// history shows the new name and a tombstoned tag still labels the revisions it was on.
  public func updateTag(_ tag: LedgerTag) throws {
    _ = try mutate { _ in
      let tags = try Self.loadTags(on: database)
      guard let existing = tags.first(where: { $0.id == tag.id }), existing.origin == tag.origin
      else { throw Error.incompatibleCanonicalStore }
      if existing == tag {
        return try Self.placeholderResult(origin: tag.origin, status: .unchanged)
      }
      // A retired tag can only come back, as it was.
      guard existing.lifecycle == .active || (tag.lifecycle == .active && tag.name == existing.name)
      else { throw Error.incompatibleCanonicalStore }
      try Self.ensureUniqueActiveTagNames(tags.map { $0.id == tag.id ? tag : $0 })
      try Self.run(
        "UPDATE main.ledger_tag SET name=?, lifecycle=? WHERE tag_id=?",
        values: [.text(tag.name), .text(tag.lifecycle.rawValue), .text(tag.id)], on: database)
      return try Self.placeholderResult(origin: tag.origin)
    }
  }

  /// Creates or edits a template. Editing changes future drafts only; a tombstoned template
  /// cannot change again.
  public func saveTransactionTemplate(_ template: LedgerTransactionTemplate) throws {
    _ = try mutate { snapshot in
      let existing = try Self.loadTransactionTemplates(on: database)
        .first(where: { $0.id == template.id })
      if let existing {
        if existing == template {
          return try Self.placeholderResult(origin: template.origin, status: .unchanged)
        }
        guard existing.origin == template.origin, existing.lifecycle == .active else {
          throw Error.incompatibleCanonicalStore
        }
      } else {
        guard template.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      }
      try Self.validateTemplateReferences(template, previous: existing, in: snapshot, on: database)
      try Self.ensureOrigin(template.origin, on: database)
      try Self.run(
        """
        INSERT INTO main.ledger_transaction_template(
          template_id, name, kind, category_id, amount_literal, currency_unit, note, account_id,
          counter_account_id, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(template_id) DO UPDATE SET
          name=excluded.name, kind=excluded.kind, category_id=excluded.category_id,
          amount_literal=excluded.amount_literal, currency_unit=excluded.currency_unit,
          note=excluded.note, account_id=excluded.account_id,
          counter_account_id=excluded.counter_account_id, lifecycle=excluded.lifecycle
        """,
        values: [
          .text(template.id), .text(template.name), .text(template.kind.rawValue),
          .optionalText(template.categoryID), .text(template.amount.amount.rawLiteral),
          .text(template.amount.unitCode), .optionalText(template.note),
          .text(template.accountID), .optionalText(template.counterAccountID),
          .text(template.origin.id), .text(template.lifecycle.rawValue),
        ], on: database)
      try Self.run(
        "DELETE FROM main.ledger_template_tag WHERE template_id=?",
        values: [.text(template.id)], on: database)
      for tagID in template.tags.tagIDs {
        try Self.run(
          "INSERT INTO main.ledger_template_tag(template_id, tag_id) VALUES (?, ?)",
          values: [.text(template.id), .text(tagID)], on: database)
      }
      return try Self.placeholderResult(origin: template.origin)
    }
  }

  /// Creates, edits or tombstones a dated memo. Memos never touch balances.
  public func saveMemo(_ memo: LedgerMemo) throws {
    _ = try mutate { _ in
      if let existing = try Self.loadMemos(on: database).first(where: { $0.id == memo.id }) {
        if existing == memo {
          return try Self.placeholderResult(origin: memo.origin, status: .unchanged)
        }
        guard existing.origin == memo.origin, existing.lifecycle == .active else {
          throw Error.incompatibleCanonicalStore
        }
      } else {
        guard memo.lifecycle == .active else { throw Error.incompatibleCanonicalStore }
      }
      try Self.ensureOrigin(memo.origin, on: database)
      try Self.run(
        """
        INSERT INTO main.ledger_memo(
          memo_id, body, local_year, local_month, local_day, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(memo_id) DO UPDATE SET
          body=excluded.body, local_year=excluded.local_year,
          local_month=excluded.local_month, local_day=excluded.local_day,
          lifecycle=excluded.lifecycle
        """,
        values: [
          .text(memo.id), .text(memo.body), .int(memo.date.year), .int(memo.date.month),
          .int(memo.date.day), .text(memo.origin.id), .text(memo.lifecycle.rawValue),
        ], on: database)
      return try Self.placeholderResult(origin: memo.origin)
    }
  }

  /// Restores annotations from a portable package into an empty ledger. Rows are written as
  /// stored, including tombstoned tags that history still points at; foreign keys and the
  /// post-write health check reject dangling links.
  static func writeImportedAnnotations(
    tags: [LedgerTag], revisionTags: [String: LedgerTagLinks],
    templates: [LedgerTransactionTemplate], memos: [LedgerMemo], on database: OpaquePointer
  ) throws {
    for tag in tags {
      try ensureOrigin(tag.origin, on: database)
      try run(
        "INSERT INTO main.ledger_tag(tag_id, name, origin_id, lifecycle) VALUES (?, ?, ?, ?)",
        values: [
          .text(tag.id), .text(tag.name), .text(tag.origin.id), .text(tag.lifecycle.rawValue),
        ], on: database)
    }
    for (revisionID, links) in revisionTags {
      for tagID in links.tagIDs {
        try run(
          "INSERT INTO main.ledger_revision_tag(revision_id, tag_id) VALUES (?, ?)",
          values: [.text(revisionID), .text(tagID)], on: database)
      }
    }
    for template in templates {
      try ensureOrigin(template.origin, on: database)
      try run(
        """
        INSERT INTO main.ledger_transaction_template(
          template_id, name, kind, category_id, amount_literal, currency_unit, note, account_id,
          counter_account_id, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        values: [
          .text(template.id), .text(template.name), .text(template.kind.rawValue),
          .optionalText(template.categoryID), .text(template.amount.amount.rawLiteral),
          .text(template.amount.unitCode), .optionalText(template.note),
          .text(template.accountID), .optionalText(template.counterAccountID),
          .text(template.origin.id), .text(template.lifecycle.rawValue),
        ], on: database)
      for tagID in template.tags.tagIDs {
        try run(
          "INSERT INTO main.ledger_template_tag(template_id, tag_id) VALUES (?, ?)",
          values: [.text(template.id), .text(tagID)], on: database)
      }
    }
    for memo in memos {
      try ensureOrigin(memo.origin, on: database)
      try run(
        """
        INSERT INTO main.ledger_memo(
          memo_id, body, local_year, local_month, local_day, origin_id, lifecycle
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        values: [
          .text(memo.id), .text(memo.body), .int(memo.date.year), .int(memo.date.month),
          .int(memo.date.day), .text(memo.origin.id), .text(memo.lifecycle.rawValue),
        ], on: database)
    }
  }

  static func ensureUniqueActiveTagNames(_ tags: [LedgerTag]) throws {
    do {
      try LedgerTag.validateActiveNamesAreUnique(tags)
    } catch {
      throw Error.duplicateTagName
    }
  }

  private static func tagsByID(on database: OpaquePointer) throws -> [String: LedgerTag] {
    Dictionary(uniqueKeysWithValues: try loadTags(on: database).map { ($0.id, $0) })
  }

  /// Writes a new revision's links. Links it shares with `previous` may point at tombstoned
  /// tags; any other link must point at an active tag.
  static func writeRevisionTags(
    _ tags: LedgerTagLinks, revisionID: String, previous: LedgerTagLinks,
    on database: OpaquePointer
  ) throws {
    guard !tags.isEmpty else { return }
    try tags.validateNewLinks(previous: previous, tags: tagsByID(on: database))
    for tagID in tags.tagIDs {
      try run(
        "INSERT INTO main.ledger_revision_tag(revision_id, tag_id) VALUES (?, ?)",
        values: [.text(revisionID), .text(tagID)], on: database)
    }
  }

  private static func validateTemplateReferences(
    _ template: LedgerTransactionTemplate, previous: LedgerTransactionTemplate?,
    in snapshot: LedgerReadSnapshot, on database: OpaquePointer
  ) throws {
    let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0) })
    for accountID in [template.accountID] + (template.counterAccountID.map { [$0] } ?? []) {
      guard let account = accounts[accountID], account.lifecycle == .active,
        account.currencyUnit == template.amount.unitCode
      else { throw Error.incompatibleCanonicalStore }
    }
    guard categoryIsActive(template.categoryID, for: template.kind, on: database) else {
      throw Error.incompatibleCanonicalStore
    }
    try template.tags.validateNewLinks(
      previous: previous?.tags ?? .empty, tags: tagsByID(on: database))
  }

  static func loadTags(on database: OpaquePointer) throws -> [LedgerTag] {
    let tags = try load(
      sql:
        "SELECT t.tag_id, t.name, t.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_tag t JOIN main.ledger_origin o ON o.origin_id=t.origin_id ORDER BY t.tag_id",
      on: database
    ) { row in
      try LedgerTag(
        id: row[0], name: row[1],
        origin: LedgerOrigin(
          id: row[3], label: row[4], provenanceID: row[5].isEmpty ? nil : row[5]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[2]))
    }
    try LedgerTag.validateActiveNamesAreUnique(tags)
    return tags
  }

  static func loadRevisionTags(on database: OpaquePointer) throws
    -> [String: LedgerTagLinks]
  {
    let pairs = try load(
      sql: "SELECT revision_id, tag_id FROM main.ledger_revision_tag ORDER BY revision_id, tag_id",
      on: database
    ) { row in (row[0], row[1]) }
    return try Dictionary(grouping: pairs, by: { $0.0 }).mapValues {
      try LedgerTagLinks($0.map { $0.1 })
    }
  }

  static func loadTransactionTemplates(on database: OpaquePointer) throws
    -> [LedgerTransactionTemplate]
  {
    let pairs = try load(
      sql: "SELECT template_id, tag_id FROM main.ledger_template_tag ORDER BY template_id, tag_id",
      on: database
    ) { row in (row[0], row[1]) }
    let links = try Dictionary(grouping: pairs, by: { $0.0 }).mapValues {
      try LedgerTagLinks($0.map { $0.1 })
    }
    return try load(
      sql:
        "SELECT t.template_id, t.name, t.kind, t.category_id, t.amount_literal, t.currency_unit, t.note, t.account_id, t.counter_account_id, t.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_transaction_template t JOIN main.ledger_origin o ON o.origin_id=t.origin_id ORDER BY t.template_id",
      on: database
    ) { row in
      try LedgerTransactionTemplate(
        id: row[0], name: row[1], kind: try requireRaw(LedgerTransactionKind.self, row[2]),
        categoryID: row[3].isEmpty ? nil : row[3],
        amount: CurrencyAmount(unitCode: row[5], amount: ExactDecimal(row[4])),
        note: row[6].isEmpty ? nil : row[6], accountID: row[7],
        counterAccountID: row[8].isEmpty ? nil : row[8], tags: links[row[0]] ?? .empty,
        origin: LedgerOrigin(
          id: row[10], label: row[11], provenanceID: row[12].isEmpty ? nil : row[12]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[9]))
    }
  }

  static func loadMemos(on database: OpaquePointer) throws -> [LedgerMemo] {
    try load(
      sql:
        "SELECT m.memo_id, m.body, m.local_year, m.local_month, m.local_day, m.lifecycle, o.origin_id, o.label, o.provenance_id FROM main.ledger_memo m JOIN main.ledger_origin o ON o.origin_id=m.origin_id ORDER BY m.memo_id",
      on: database
    ) { row in
      try LedgerMemo(
        id: row[0], body: row[1],
        date: SourceLocalDate(
          year: try requireInt(row[2]), month: try requireInt(row[3]),
          day: try requireInt(row[4])),
        origin: LedgerOrigin(
          id: row[6], label: row[7], provenanceID: row[8].isEmpty ? nil : row[8]),
        lifecycle: try requireRaw(LedgerLifecycleState.self, row[5]))
    }
  }
}
