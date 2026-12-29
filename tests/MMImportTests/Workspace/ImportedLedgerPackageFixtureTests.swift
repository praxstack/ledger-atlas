import CSQLite
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore
import MMImport
import Testing

// Installing a fixture's known key is a test-only hook that release builds leave out, so these
// tests exist only in debug builds. CI also builds the tests in release mode (see ci.yml).
#if DEBUG

/// Committed packages of an imported ledger, one per canonical schema from v12 on. Each must
/// still restore on today's schema, so a later schema can't break old backups unnoticed (for
/// example by adding a column the product writers fill). All data is synthetic.
///
/// A new schema version adds its own fixture. Run the generator on that schema (the Linux harness
/// works): `LEDGER_ATLAS_WRITE_PACKAGE_FIXTURE=1`, filtered to `writeCurrentFixture`.
@Suite("Imported ledger package fixtures")
struct ImportedLedgerPackageFixtureTests {
  /// v12 is the first schema an imported ledger could be exported at (package v4).
  static let firstVersion = 12

  @Test("every schema since v12 has a committed package fixture")
  func everySchemaHasAFixture() {
    for version in Self.firstVersion...CanonicalLedgerSchema.version {
      #expect(
        FileManager.default.fileExists(atPath: fixtureURL(version).path),
        "Add tests/MMImportTests/Fixtures/imported-ledger-v\(version).json with the generator.")
    }
  }

  @Test(
    "every committed package fixture restores on today's schema",
    arguments: Array(firstVersion...CanonicalLedgerSchema.version))
  func fixtureRestores(version: Int) throws {
    let url = fixtureURL(version)
    try #require(FileManager.default.fileExists(atPath: url.path))
    let payload = try Data(contentsOf: url)
    let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    let graph = try #require(object["importGraph"] as? [String: Any])
    #expect(graph["schemaVersion"] as? Int == version)
    let identity = try #require(receiptIdentity(graph))
    try #require(
      try LedgerReceiptTrust.installKeyForTesting(fixtureKey, identity: identity),
      "Another key is already stored for this fixture's receipt on this machine.")

    try withFixtureDirectory { directory in
      let restoredURL = directory.appendingPathComponent("restored.sqlite")
      let restored = try LedgerStoreLifecycle.create(at: restoredURL).store
      try LedgerApplication(store: restored).importPackage(
        manifest: manifest(for: payload), payload: payload)
      let snapshot = try restored.readSnapshot()
      #expect(snapshot.transactions.count == transactionCount(object))
      #expect(snapshot.tags.count == (object["tags"] as? [Any])?.count)
      #expect(snapshot.transactionTemplates.count == (object["transactionTemplates"] as? [Any])?.count)
      #expect(snapshot.memos.count == (object["memos"] as? [Any])?.count)
      #expect(snapshot.goals.count == (object["goals"] as? [Any])?.count ?? 0)
      #expect(snapshot.accountStatements.count == (object["accountStatements"] as? [Any])?.count ?? 0)
      #expect(try restored.receiptAttachments().count == (object["receipts"] as? [Any])?.count ?? 0)
      let reexported = try LedgerApplication(store: restored).exportPackage()
      if version == CanonicalLedgerSchema.version {
        #expect(try restored.semanticChecksum() == graph["canonicalChecksum"] as? String)
        #expect(reexported.payload == payload)
      } else {
        // Upgraded: the re-export is a current package and must itself restore unchanged.
        let again = try LedgerStoreLifecycle.create(
          at: directory.appendingPathComponent("again.sqlite")
        ).store
        try LedgerApplication(store: again).importPackage(
          manifest: reexported.manifest, payload: reexported.payload)
        #expect(try again.semanticChecksum() == restored.semanticChecksum())
      }
    }
  }

  /// A package from another Mac restores once its recovery key is added (#225). The key is
  /// checked against the package's receipts first, and a different one is never replaced.
  @Test("a package's recovery key is checked against its receipts before it is stored")
  func recoveryKeyForAPackage() throws {
    let original = try Data(contentsOf: fixtureURL(CanonicalLedgerSchema.version))
    // Its own identity, so this can't meet the key the other tests store for the fixture.
    let identity = SHA256.hash(data: Data(UUID().uuidString.utf8))
      .map { String(format: "%02x", $0) }.joined()
    let payload = try resigned(original, identity: identity, key: fixtureKey)
    let account = keyAccount(identity)
    defer { try? LedgerReceiptTrust.removeKeyForTesting(account: account) }
    let wrongKey = Data(SHA256.hash(data: Data("another synthetic key".utf8)))
    func stored() throws -> Data? {
      try LedgerReceiptTrust.key(
        for: URL(fileURLWithPath: "/dev/null"), create: false, stableIdentity: identity)
    }

    #expect(throws: LedgerReceiptTrustError.invalidKey) {
      try LedgerReceiptTrust.installRecoveryKey(
        keyFile(account: account, wrongKey), forPackage: payload)
    }
    #expect(throws: LedgerReceiptTrustError.invalidKey) {
      try LedgerReceiptTrust.installRecoveryKey(
        keyFile(account: keyAccount("other"), fixtureKey), forPackage: payload)
    }
    #expect(throws: LedgerReceiptTrustError.invalidKey) {
      try LedgerReceiptTrust.installRecoveryKey(
        keyFile(account: account, fixtureKey), forPackage: Data("{}".utf8))
    }
    let before = try stored()
    #expect(before == nil)

    try LedgerReceiptTrust.installRecoveryKey(
      keyFile(account: account, fixtureKey), forPackage: payload)
    let after = try stored()
    #expect(after == fixtureKey)

    // With another key already here, a package that really is signed with this one is refused.
    try LedgerReceiptTrust.removeKeyForTesting(account: account)
    let installed = try LedgerReceiptTrust.installKeyForTesting(wrongKey, identity: identity)
    #expect(installed)
    #expect(throws: LedgerReceiptTrustError.conflictingKeys) {
      try LedgerReceiptTrust.installRecoveryKey(
        keyFile(account: account, fixtureKey), forPackage: payload)
    }
    let kept = try stored()
    #expect(kept == wrongKey)
  }

  @Test(
    "write the package fixture for today's schema",
    .enabled(if: ProcessInfo.processInfo.environment["LEDGER_ATLAS_WRITE_PACKAGE_FIXTURE"] == "1"))
  func writeCurrentFixture() throws {
    try withFixtureDirectory { directory in
      let backup = directory.appendingPathComponent("MM(fixture).mmbak")
      try SyntheticV19Backup.write(
        to: backup, marker: "package-fixture-v\(CanonicalLedgerSchema.version)")
      let canonical = directory.appendingPathComponent("fixture.sqlite")
      let staging = directory.appendingPathComponent("stage.sqlite")
      let workspace = ImportWorkspace()
      let preparation = try workspace.prepare(
        .init(
          sourceURL: backup, stagingDatabaseURL: staging, canonicalDatabaseURL: canonical,
          sourceTimeZone: SourceTimeZone(fixedOffsetSeconds: 19_800)))
      let handle = try #require(preparation.preparedHandle)
      // Sign the receipt with the fixture key: install it for the staging ID before commit.
      let identity = try #require(stagingID(at: staging))
      try #require(try LedgerReceiptTrust.installKeyForTesting(fixtureKey, identity: identity))
      #expect(try workspace.commit(handle, approval: workspace.approve(handle)).status == .committed)

      // Product rows every schema's writers must keep restoring: a tag, a template, a memo, and
      // since v14 a card statement, a goal, a weekly budget, a receipt and a removed one.
      let store = try LedgerStore.openForMutation(at: canonical)
      let application = LedgerApplication(store: store)
      let origin = try LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
      let account = try #require(try store.readSnapshot().accounts.first)
      let tag = try LedgerTag(
        id: StableLedgerID.tag(origin: origin, localKey: String(repeating: "a", count: 64)),
        name: "Fixture", origin: origin)
      try application.createTag(tag)
      try application.saveTransactionTemplate(
        try LedgerTransactionTemplate(
          id: StableLedgerID.transactionTemplate(
            origin: origin, localKey: String(repeating: "b", count: 64)),
          name: "Fixture template", kind: .expense, categoryID: nil,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("3.25")),
          accountID: account.id, tags: try LedgerTagLinks([tag.id]), origin: origin))
      try application.saveMemo(
        try LedgerMemo(
          id: StableLedgerID.memo(origin: origin, localKey: String(repeating: "c", count: 64)),
          body: "Fixture memo", date: SourceLocalDate(year: 2025, month: 2, day: 3),
          origin: origin))
      try application.saveAccountStatement(
        LedgerAccountStatement(accountID: account.id, closingDay: 5, dueDay: 25))
      try application.createGoal(
        try LedgerGoal(
          id: StableLedgerID.goal(origin: origin, localKey: String(repeating: "d", count: 64)),
          origin: origin, name: "Fixture goal", accountID: account.id,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("500")),
          target: SourceLocalDate(year: 2026, month: 6, day: 1)))
      let category = try #require(
        try store.readSnapshot().categories.first { $0.kind == .expense })
      try application.createBudget(
        try LedgerBudget(
          id: StableLedgerID.budget(origin: origin, localKey: String(repeating: "e", count: 64)),
          origin: origin, name: "Fixture budget", categoryID: category.id,
          amount: CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("70")),
          period: .monthly, cycleDays: 7, rollover: false,
          start: SourceLocalDate(year: 2025, month: 2, day: 3)))
      let photo = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      let at = UTCInstant(epochMilliseconds: 1_738_540_800_000)
      _ = try store.addReceipt(photo + Data("kept".utf8), origin: origin, createdAt: at)
      let removed = try store.addReceipt(photo + Data("removed".utf8), origin: origin, createdAt: at)
      try store.tombstoneReceipt(removed.id)
      let exported = try application.exportPackage()
      try FileManager.default.createDirectory(
        at: fixtureURL(CanonicalLedgerSchema.version).deletingLastPathComponent(),
        withIntermediateDirectories: true)
      try exported.payload.write(to: fixtureURL(CanonicalLedgerSchema.version))
    }
  }
}

/// Test-only receipt key the fixtures are signed with. It protects nothing.
private let fixtureKey = Data(SHA256.hash(data: Data("ledger-atlas/package-fixture-key/v1".utf8)))

private func fixtureURL(_ version: Int) -> URL {
  URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/imported-ledger-v\(version).json")
}

/// Each fixture keeps the package format it was written in.
private func manifest(for payload: Data) -> LedgerExportManifest {
  let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
  return LedgerExportManifest(
    formatVersion: object?["formatVersion"] as? Int ?? 0,
    formatFingerprint: object?["formatFingerprint"] as? String ?? "",
    payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
    createdAtMilliseconds: 0)
}

private func receiptIdentity(_ graph: [String: Any]) -> String? {
  guard let tables = graph["tables"] as? [[String: Any]],
    let receipts = tables.first(where: { $0["name"] as? String == "import_receipt" }),
    let columns = receipts["columns"] as? [String],
    let index = columns.firstIndex(of: "idempotency_key"),
    let rows = receipts["rows"] as? [[[String]]], let first = rows.first,
    first[index].count == 2
  else { return nil }
  return first[index][1]
}

/// The fixture as if its import had `identity`, signed again. Good for checking keys only.
private func resigned(_ payload: Data, identity: String, key: Data) throws -> Data {
  var object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
  var graph = try #require(object["importGraph"] as? [String: Any])
  var tables = try #require(graph["tables"] as? [[String: Any]])
  func edit(_ name: String, _ change: ([String], inout [[String]]) throws -> Void) throws {
    let index = try #require(tables.firstIndex { $0["name"] as? String == name })
    let columns = try #require(tables[index]["columns"] as? [String])
    var rows = try #require(tables[index]["rows"] as? [[[String]]])
    try change(columns, &rows[0])
    tables[index]["rows"] = rows
  }
  var hash = ""
  try edit("import_receipt") { columns, row in
    row[try #require(columns.firstIndex(of: "idempotency_key"))] = ["t", identity]
    hash = row[try #require(columns.firstIndex(of: "reconciliation_hash"))][1]
  }
  try edit("ledger_receipt_trust_anchor") { columns, row in
    row[try #require(columns.firstIndex(of: "idempotency_key"))] = ["t", identity]
    row[try #require(columns.firstIndex(of: "signature"))] = [
      "t", LedgerReceiptTrust.signature(key: key, receiptID: identity, integrityHash: hash),
    ]
  }
  graph["tables"] = tables
  object["importGraph"] = graph
  return try JSONSerialization.data(withJSONObject: object)
}

private func keyAccount(_ identity: String) -> String {
  SHA256.hash(data: Data("ledger-atlas/receipt-key/v3\n\(identity)".utf8))
    .map { String(format: "%02x", $0) }.joined()
}

private func keyFile(account: String, _ key: Data) -> Data {
  let digits = key.map { String(format: "%02x", $0) }.joined()
  return Data([LedgerReceiptTrust.recoveryKeyHeader, account, digits, ""].joined(separator: "\n").utf8)
}

private func transactionCount(_ object: [String: Any]) -> Int {
  let revisions = object["revisions"] as? [[String: Any]] ?? []
  return Set(revisions.compactMap { $0["transactionID"] as? String }).count
}

private func stagingID(at url: URL) -> String? {
  var database: OpaquePointer?
  guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
    let database
  else { return nil }
  defer { sqlite3_close(database) }
  var statement: OpaquePointer?
  guard
    sqlite3_prepare_v2(
      database, "SELECT value FROM staging_meta WHERE key='staging_id'", -1, &statement, nil)
      == SQLITE_OK, let statement
  else { return nil }
  defer { sqlite3_finalize(statement) }
  guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0)
  else { return nil }
  return String(cString: text)
}

private func withFixtureDirectory(_ body: (URL) throws -> Void) throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
    "package-fixture-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  try body(directory)
}
#endif
