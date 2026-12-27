import CSQLite
import Foundation
import LedgerAdapterSemantics
import LedgerCore
import LedgerStore
import Testing

@testable import MMImport

/// A backup from an iPhone is a Core Data store with other names, binary amounts and dates
/// counted from 2001. It must give the ledger an Android backup of the same entries gives.
/// Synthetic data only.
@Suite("iPhone Money Manager backup")
struct IPhoneBackupImportTests {
  // MARK: Which file is it

  @Test("an iPhone backup is recognised by its tables and columns")
  func classification() throws {
    try withDirectory { directory in
      let backup = directory.appendingPathComponent("iphone.mmbak")
      try SyntheticIPhoneBackup.write(to: backup)
      let result = SourceClassifier().classify(backup)
      #expect(result.status == .familyMatch)
      #expect(result.profile == .moneyManagerIPhoneFamily)
      #expect(result.diagnostics == [.familyProfileMatch])
      #expect(result.metadata?.userVersion == 0)
    }
  }

  @Test("an iPhone backup without a column the import reads is refused as a changed layout")
  func missingColumn() throws {
    try withDirectory { directory in
      let backup = directory.appendingPathComponent("iphone.mmbak")
      try SyntheticIPhoneBackup.write(
        to: backup, changes: "ALTER TABLE ZINOUTCOME RENAME COLUMN ZAMOUNT TO ZAMOUNT2;")
      let result = SourceClassifier().classify(backup)
      #expect(result.status == .unsupported)
      #expect(result.diagnostics == [.schemaDrift])
      #expect(result.profile == nil)
    }
  }

  @Test("another app's database, which also leaves its version at 0, stays an unknown file")
  func anotherDatabase() throws {
    try withDirectory { directory in
      let other = directory.appendingPathComponent("other.sqlite")
      try SyntheticIPhoneBackup.execute(
        other,
        """
        CREATE TABLE Z_METADATA (Z_VERSION INTEGER);
        CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER);
        CREATE TABLE ZCATEGORY (ZUID VARCHAR);
        """)
      let result = SourceClassifier().classify(other)
      #expect(result.status == .unsupported)
      #expect(result.diagnostics == [.unknownProfile])
    }
  }

  // MARK: The same ledger as from an Android phone

  @Test("the same entries give the same ledger from an iPhone and from an Android phone")
  func sameLedgerFromBothPhones() throws {
    try withDirectory { directory in
      let cards = MoneyManagerV19DebitCardTests.cardsSQL
      let android = try importBackup(in: directory, "android") {
        try SyntheticV19Backup.write(to: $0, changes: cards)
      }
      let iPhone = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(to: $0, androidChanges: cards)
      }
      #expect(try shown(iPhone.store) == shown(android.store))
      #expect(try shown(iPhone.store).count > 20)
      // Money Manager's own figure for every account, the entries left out and the reasons.
      #expect(iPhone.receipt.rows.map(figures) == android.receipt.rows.map(figures))
      #expect(iPhone.review.unresolvedSemanticCount == android.review.unresolvedSemanticCount)
      #expect(iPhone.review.blockingCount == 0)
      // The ledger opens and passes its checks again, debit card entries included.
      _ = try LedgerStore.openForMutation(at: directory.appendingPathComponent("iphone.sqlite"))
    }
  }

  @Test("every iPhone field is kept under its own name and byte for byte")
  func keepsEveryField() throws {
    try withDirectory { directory in
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(to: $0)
      }
      let ledger = directory.appendingPathComponent("iphone.sqlite")
      let stage = directory.appendingPathComponent("iphone-stage.sqlite")
      _ = imported
      #expect(
        try scalar(
          ledger, attaching: stage,
          """
          SELECT count(*) FROM s.staged_field f WHERE f.field_id NOT IN (
            SELECT provenance_id FROM sidecar_reference
            UNION SELECT source_subject_id FROM receipt_preservation_payload)
          """) == 0)
      #expect(
        try scalar(
          ledger, attaching: stage,
          """
          SELECT count(*) FROM sidecar_reference x JOIN s.staged_field f ON f.field_id=x.sidecar_id
          WHERE x.payload<>f.payload OR x.storage_class<>f.storage_class
          """) == 0)
      // An entry's amount is proven by the iPhone's own ZAMOUNT.
      #expect(
        try scalar(
          ledger, attaching: stage,
          """
          SELECT count(*) FROM event_source_binding b
          JOIN provenance_reference p ON p.provenance_id=b.provenance_id
          WHERE b.semantic='amount'
            AND (p.source_table<>'ZINOUTCOME' OR p.source_column_name<>'ZAMOUNT'
              OR b.storage_class<>'real')
          """) == 0)
    }
  }

  @Test("the same iPhone backup imported again adds nothing")
  func importedTwice() throws {
    try withDirectory { directory in
      let backup = directory.appendingPathComponent("iphone.mmbak")
      try SyntheticIPhoneBackup.write(to: backup)
      let ledger = directory.appendingPathComponent("ledger.sqlite")
      #expect(try commit(backup, to: ledger, stage: "one").status == .committed)
      let count = try SQLiteCanonicalCommitter().eventCount(at: ledger)
      #expect(try commit(backup, to: ledger, stage: "two").status == .unchanged)
      #expect(try SQLiteCanonicalCommitter().eventCount(at: ledger) == count)
    }
  }

  @Test("a backup from the other kind of phone never lands on top of the same entries")
  func otherPhoneOnTheSameLedger() throws {
    try withDirectory { directory in
      let android = directory.appendingPathComponent("android.mmbak")
      try SyntheticV19Backup.write(to: android)
      let iPhone = directory.appendingPathComponent("iphone.mmbak")
      try SyntheticIPhoneBackup.write(to: iPhone)
      for (name, first, second) in [("a", android, iPhone), ("b", iPhone, android)] {
        let ledger = directory.appendingPathComponent("\(name).sqlite")
        _ = try commit(first, to: ledger, stage: "\(name)1")
        let count = try SQLiteCanonicalCommitter().eventCount(at: ledger)
        #expect(throws: (any Error).self) { try commit(second, to: ledger, stage: "\(name)2") }
        #expect(try SQLiteCanonicalCommitter().eventCount(at: ledger) == count)
      }
    }
  }

  // MARK: What only an iPhone does

  @Test("binary amounts are read as the exact decimals Money Manager holds")
  func amounts() throws {
    try withDirectory { directory in
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0, includingTransfers: false,
          changes: SyntheticIPhoneBackup.expense("tx-dimes", amount: "0.1")
            + SyntheticIPhoneBackup.expense("tx-sum", amount: "0.1 + 0.2")
            + SyntheticIPhoneBackup.expense("tx-big", amount: "123456789.01"))
      }
      let amounts = Set(try events(imported.store).values.map(\.amount.description))
      #expect(amounts.isSuperset(of: ["0.1", "0.30000000000000004", "123456789.01", "12.5"]))
      let wallet = try #require(imported.receipt.rows.first { $0.name == "Wallet" })
      #expect(wallet.outcome == .equal)
    }
  }

  @Test("an amount's shortest decimal is the one number it stands for")
  func shortestDecimal() {
    let cases: [(Double, String?)] = [
      (0, "0"), (-0.0, "0"), (250, "250"), (12.5, "12.5"), (0.07, "0.07"), (-3.2, "-3.2"),
      (99_999_999.99, "99999999.99"), (33.333333333333336, "33.333333333333336"),
      (0.00001, "0.00001"), (.nan, nil), (.infinity, nil), (1e15, nil),
    ]
    for (value, literal) in cases {
      #expect(MoneyManagerIPhoneLayout.decimalLiteral(value) == literal)
    }
    for cents in stride(from: 1, through: 5_000_000, by: 977) {
      let literal = "\(cents / 100).\(String(format: "%02d", cents % 100))"
      let read = MoneyManagerIPhoneLayout.decimalLiteral(Double(literal)!)
      #expect((try? ExactDecimal(read ?? "")) == (try? ExactDecimal(literal)))
    }
  }

  @Test("an entry saved just before midnight stays on its day")
  func fractionsOfASecond() throws {
    try withDirectory { directory in
      // 2025-02-05 23:59:59.9999 in the phone's zone, counted from 2001.
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0,
          changes: SyntheticIPhoneBackup.expense("tx-late", amount: "1", date: "760472999.9999"))
      }
      let late = try #require(try events(imported.store)["tx-late"])
      let expected = try SourceLocalDate(year: 2025, month: 2, day: 5)
      #expect(late.occurredAt.localDay == expected)
      #expect(late.occurredAt.instant.epochMilliseconds == 1_738_780_199_999)
    }
  }

  @Test("an entry deleted on the iPhone is kept as source, not counted and not a problem")
  func deletedEntries() throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean") {
        try SyntheticIPhoneBackup.write(to: $0)
      }
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0,
          changes: SyntheticIPhoneBackup.expense("tx-gone", amount: "500", deleted: "1")
            + SyntheticIPhoneBackup.expense("tx-kept", amount: "2", deleted: "0"))
      }
      let events = try events(imported.store)
      #expect(events["tx-gone"] == nil)
      #expect(events["tx-kept"] != nil)
      #expect(
        imported.review.unresolvedSemanticCount == clean.review.unresolvedSemanticCount)
      func wallet(_ imported: Imported) throws -> ExactDecimal {
        try ExactDecimal(
          #require(imported.receipt.rows.first { $0.name == "Wallet" }?.sourceBalance))
      }
      #expect(try wallet(imported) == wallet(clean).subtracting(ExactDecimal("2")))
    }
  }

  @Test("an entry that names different amounts is left out and said to be unresolved")
  func severalAmounts() throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean") {
        try SyntheticIPhoneBackup.write(to: $0)
      }
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0,
          changes: SyntheticIPhoneBackup.expense("tx-foreign", amount: "10")
            + "UPDATE ZINOUTCOME SET ZAMOUNTSUB=900 WHERE ZUID='tx-foreign';")
      }
      #expect(try events(imported.store)["tx-foreign"] == nil)
      let before = try #require(clean.review.unresolvedSemanticCount)
      #expect(imported.review.unresolvedSemanticCount == before + 1)
      #expect(imported.review.losslessCertificationBlocked == true)
      let wallet = try #require(imported.receipt.rows.first { $0.name == "Wallet" })
      #expect(wallet.sourceUnavailableReason == "an entry names more than one amount")
    }
  }

  @Test("a value of iPhone's empty ZMONEY is never taken for the amount")
  func emptyMoneyColumn() throws {
    try withDirectory { directory in
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0, changes: "UPDATE ZINOUTCOME SET ZMONEY='1' WHERE ZUID='tx-expense';")
      }
      let expense = try #require(try events(imported.store)["tx-expense"])
      let expected = try ExactDecimal("12.5")
      #expect(expense.amount == expected)
    }
  }

  @Test("an iPhone ledger whose kept amount was tampered with doesn't open")
  func tamperedAmount() throws {
    try withDirectory { directory in
      _ = try importBackup(in: directory, "iphone") { try SyntheticIPhoneBackup.write(to: $0) }
      let ledger = directory.appendingPathComponent("iphone.sqlite")
      try SyntheticIPhoneBackup.execute(
        ledger,
        """
        DROP TRIGGER IF EXISTS sidecar_reference_no_update;
        UPDATE sidecar_reference SET payload=x'4059000000000000' WHERE sidecar_id IN (
          SELECT s.sidecar_id FROM sidecar_reference s
          JOIN provenance_reference p ON p.provenance_id=s.provenance_id
          WHERE p.source_column_name='ZAMOUNT' LIMIT 1);
        """)
      #expect(throws: (any Error).self) { try LedgerStore.openForMutation(at: ledger) }
    }
  }

  // MARK: Helpers

  struct Imported {
    let store: LedgerStore
    let review: ImportWorkspace.Review
    let receipt: ImportBalanceReceipt
  }

  struct Shown: Equatable {
    let amount: ExactDecimal
    let occurredAt: SourceTemporal
  }

  @Test("the iPhone's own account marks count, not the ones left over from an Android phone")
  func accountMarks() throws {
    try withDirectory { directory in
      let imported = try importBackup(in: directory, "iphone") {
        try SyntheticIPhoneBackup.write(
          to: $0,
          changes: """
            UPDATE ZASSET SET ZZDATA='0', ZZDATA2='1', ZISDEL=0, ZISREFLECT=0 WHERE ZUID='acct-a';
            UPDATE ZASSET SET ZZDATA='0', ZZDATA2='0', ZISDEL=1, ZISREFLECT=1 WHERE ZUID='acct-b';
            INSERT INTO ZASSET (Z_ENT, Z_OPT, ZUID, ZNICNAME, ZGROUPUID, ZCURRENCYUID, ZORDER)
              VALUES (1, 1, 'acct-new', 'New on the iPhone', '1', 'cur-main', 9);
            """)
      }
      let accounts = try imported.store.readSnapshot().accounts
      let wallet = try #require(accounts.first { $0.name == "Wallet" })
      let other = try #require(
        accounts.first { $0.name != "Wallet" && $0.name != "New on the iPhone" })
      #expect(wallet.countsInTotals)
      #expect(other.lifecycle == .tombstoned && !other.includeInTotals)
      #expect(imported.receipt.rows.first { $0.name == "Wallet" }?.excludedFromTotalsInSource == false)
      #expect(imported.receipt.rows.first { $0.name == other.name }?.deletedInSource == true)
      // An account without entries may stay a source record; one that is there counts.
      #expect(accounts.first { $0.name == "New on the iPhone" }?.countsInTotals != false)
    }
  }

  @Test("a description deleted on the phone is gone from the updated ledger, and only the old copy has it")
  func deletedDescription() throws {
    try withDirectory { directory in
      let secret = "made-up-description-4242"
      let old = try importBackup(in: directory, "old") {
        try SyntheticIPhoneBackup.write(
          to: $0, changes: "UPDATE ZASSET SET ZMEMO='\(secret)' WHERE ZUID='acct-a';")
      }
      let new = try importBackup(in: directory, "new") {
        try SyntheticIPhoneBackup.write(to: $0, marker: "new")
      }
      _ = try LedgerReimport.carryForward(from: old.store, to: new.store)
      // As text, and as the hex and base64 forms text could be kept in.
      let forms =
        [Data(secret.utf8), Data(Data(secret.utf8).base64EncodedString().utf8)]
        + [secret.utf8.map { String(format: "%02x", $0) }.joined()].flatMap {
          [Data($0.utf8), Data($0.uppercased().utf8)]
        }
      func keeps(_ name: String) throws -> Bool {
        let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
        return forms.contains { bytes.range(of: $0) != nil }
      }
      #expect(try keeps("old.sqlite"))
      #expect(try !keeps("new.sqlite"))
    }
  }

  private func importBackup(
    in directory: URL, _ name: String, _ write: (URL) throws -> Void
  ) throws -> Imported {
    let backup = directory.appendingPathComponent("\(name).mmbak")
    try write(backup)
    let ledger = directory.appendingPathComponent("\(name).sqlite")
    let workspace = ImportWorkspace()
    let before = try Data(contentsOf: backup)
    let preparation = try workspace.prepare(
      .init(
        sourceURL: backup,
        stagingDatabaseURL: directory.appendingPathComponent("\(name)-stage.sqlite"),
        canonicalDatabaseURL: ledger, sourceTimeZone: SourceTimeZone(fixedOffsetSeconds: 19_800)))
    let handle = try #require(preparation.preparedHandle)
    _ = try workspace.commit(handle, approval: workspace.approve(handle))
    #expect(try Data(contentsOf: backup) == before)
    let store = try LedgerStore.openForMutation(at: ledger)
    let snapshot = try store.readSnapshot()
    return Imported(
      store: store, review: preparation.review,
      receipt: try ImportBalanceReceipt.build(
        source: workspace.sourceBalances(handle), accounts: snapshot.accounts,
        transactions: snapshot.transactions, importedAt: UTCInstant(epochMilliseconds: 1),
        recurrenceRules: snapshot.recurrenceRules))
  }

  private func commit(_ backup: URL, to ledger: URL, stage: String) throws
    -> ImportWorkspace.CommitResult
  {
    let workspace = ImportWorkspace()
    let preparation = try workspace.prepare(
      .init(
        sourceURL: backup,
        stagingDatabaseURL: ledger.deletingLastPathComponent().appendingPathComponent(
          "\(stage)-stage.sqlite"),
        canonicalDatabaseURL: ledger, sourceTimeZone: SourceTimeZone(fixedOffsetSeconds: 19_800)))
    let handle = try #require(preparation.preparedHandle)
    return try workspace.commit(handle, approval: workspace.approve(handle))
  }

  /// Each imported entry by the phone's own identifier.
  private func events(_ store: LedgerStore) throws -> [String: Shown] {
    let source = try store.importedSource().events
    var result: [String: Shown] = [:]
    for transaction in try store.readSnapshot().transactions {
      let draft = transaction.currentRevision.draft
      guard let event = draft.sourceLiterals.first(where: { $0.field == "import.eventID" }),
        let key = source[event.literal]?.key.split(separator: "\u{0}").last
      else { continue }
      result[String(key)] = Shown(
        amount: draft.effects[0].amount.amount, occurredAt: draft.occurredAt)
    }
    return result
  }

  /// Everything a person sees of a ledger, without IDs, which differ between phones. Times are
  /// compared to the second: an Android phone keeps milliseconds.
  private func shown(_ store: LedgerStore) throws -> [String] {
    let snapshot = try store.readSnapshot()
    let accounts = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0.name) })
    let categories = Dictionary(uniqueKeysWithValues: snapshot.categories.map { ($0.id, $0.name) })
    let groups = Dictionary(uniqueKeysWithValues: snapshot.accountGroups.map { ($0.id, $0.name) })
    var lines = snapshot.accounts.map {
      "account \($0.name) \($0.currencyUnit) \(groups[$0.groupID ?? ""] ?? "-") \($0.displayOrder)"
        + " \($0.lifecycle)"
    }
    lines += snapshot.categories.map {
      "category \($0.name) \($0.kind) \(categories[$0.parentID ?? ""] ?? "-") \($0.displayOrder)"
    }
    lines += snapshot.accountGroups.map { "group \($0.name) \($0.displayOrder)" }
    lines += snapshot.recurrenceRules.map {
      "rule \($0.kind) \($0.amount.amount.description) \(accounts[$0.accountID] ?? "?")"
        + " \(categories[$0.categoryID ?? ""] ?? "-") \($0.frequency) \($0.start)"
    }
    lines += snapshot.transactions.map {
      let draft = $0.currentRevision.draft
      let effects = draft.effects.map {
        "\(accounts[$0.accountID] ?? "?") \($0.direction) \($0.amount.unitCode)"
          + " \($0.amount.amount.description)"
      }.sorted()
      return "entry \(draft.kind) \(effects) \(categories[draft.categoryID ?? ""] ?? "-")"
        + " \(draft.occurredAt.instant.epochMilliseconds / 1_000) \(draft.occurredAt.localDay)"
        + " \(draft.note ?? "-")"
    }
    return lines.sorted()
  }

  private func figures(_ row: ImportBalanceReceipt.Row) -> String {
    "\(row.name) \(row.ledgerBalance ?? "-") \(row.sourceBalance ?? "-") \(row.outcome)"
      + " \(row.notImportedEntryCount) \(row.sourceUnavailableReason ?? "-")"
  }

  private func scalar(_ url: URL, attaching stage: URL, _ sql: String) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
      let database
    else { throw SyntheticV19BackupError.sqlite }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_exec(database, "ATTACH '\(stage.path)' AS s", nil, nil, nil) == SQLITE_OK,
      sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK
    else { throw SyntheticV19BackupError.sqlite }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { throw SyntheticV19BackupError.sqlite }
    return Int(sqlite3_column_int64(statement, 0))
  }

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
  }
}
