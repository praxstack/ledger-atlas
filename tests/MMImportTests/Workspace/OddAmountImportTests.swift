import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import MMImport

/// A ledger entry's amount is above zero. A phone entry with an amount of 0 or below can't become
/// one, and it must not stop the others (#302). Synthetic data only.
@Suite("Phone entries with an amount of 0 or below")
struct OddAmountImportTests {
  enum Phone: String, CaseIterable, Sendable { case android, iPhone }

  @Test("the rest imports and the receipt names the entry", arguments: Phone.allCases)
  func theRestImports(phone: Phone) throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean", phone: phone)
      let odd = try importBackup(
        in: directory, "odd", phone: phone,
        changes: SyntheticV19Backup.expense("tx-zero", amount: "0.00", note: "Free coffee")
          + SyntheticV19Backup.expense("tx-minus", amount: "-5.00", note: "Refund")
          + SyntheticV19Backup.expense("tx-good", amount: "2.00"))
      #expect(odd.entryCount == clean.entryCount + 1)

      // An amount of 0 loses nothing. One below zero moves money the ledger doesn't have.
      let before = try #require(clean.review.unresolvedSemanticCount)
      #expect(odd.review.unresolvedSemanticCount == before + 1)
      #expect(odd.review.blockingCount == 0)
      #expect(odd.review.losslessCertificationBlocked == true)

      let was = try wallet(clean)
      let now = try wallet(odd)
      let expected = try ExactDecimal(#require(was.ledgerBalance)).subtracting(ExactDecimal("2"))
      let balance = try ExactDecimal(#require(now.ledgerBalance))
      #expect(balance == expected)
      let onPhone = try ExactDecimal(#require(now.sourceBalance))
      let phoneBefore = try ExactDecimal(#require(was.sourceBalance))
      let phoneExpected = try phoneBefore.adding(ExactDecimal("3"))
      #expect(onPhone == phoneExpected)
      #expect(
        now.oddAmountNotes == [
          "1 entry with an amount of 0 was left out: “Free coffee” on 5 Feb 2025. It moves no money.",
          "1 entry with an amount below zero was left out: “Refund” on 5 Feb 2025. Amounts here are always above zero, and the import doesn't guess which way the money went. Check it in Money Manager and add it here yourself.",
        ])
      // The entries left out for other reasons are counted as before.
      #expect(now.leftOutNotes.filter { !now.oddAmountNotes.contains($0) } == was.leftOutNotes)
      #expect(odd.receipt.statementLines().contains("  " + now.oddAmountNotes[0]))
    }
  }

  @Test(
    "an amount of 0 however it is written loses nothing", arguments: ["0", "0.00", "-0.00"])
  func zero(amount: String) throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean", phone: .android)
      let odd = try importBackup(
        in: directory, "odd", phone: .android,
        changes: SyntheticV19Backup.expense("tx-zero", amount: amount))
      #expect(odd.entryCount == clean.entryCount)
      #expect(odd.review.unresolvedSemanticCount == clean.review.unresolvedSemanticCount)
      let was = try wallet(clean)
      let now = try wallet(odd)
      #expect(now.ledgerBalance == was.ledgerBalance)
      #expect(now.sourceBalance == was.sourceBalance)
      #expect(
        now.oddAmountNotes.first?.contains("an entry without a title on 5 Feb 2025") == true)
    }
  }

  @Test("transfers and balance edits of 0 or below are left out too", arguments: Phone.allCases)
  func transfersAndBalanceEdits(phone: Phone) throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean", phone: phone)
      let odd = try importBackup(
        in: directory, "odd", phone: phone,
        changes: """
          UPDATE INOUTCOME SET ZMONEY='0', IN_ZMONEY='0', AMOUNT_ACCOUNT=0
            WHERE uid IN ('tx-transfer-out', 'tx-transfer-in');
          UPDATE INOUTCOME SET ZMONEY='-1.00', IN_ZMONEY='-1.00', AMOUNT_ACCOUNT=-1.0
            WHERE uid='tx-balance-down-quiet';
          """)
      #expect(odd.entryCount == clean.entryCount - 2)
      let row = try wallet(odd)
      #expect(row.oddAmounts?.zero.count == 1)
      #expect(row.oddAmounts?.belowZero.names == ["“Difference” on 3 Feb 2025"])
      let bank = try #require(odd.receipt.rows.first { $0.name == "Bank" })
      #expect(bank.oddAmounts?.zero.count == 1)
      #expect(bank.oddAmounts?.belowZero.count == 0)
    }
  }

  @Test("a self transfer of zero or below is named once", arguments: ["0", "-3"])
  func namedSelfTransfer(_ amount: String) throws {
    try withDirectory { directory in
      var old = try importBackup(in: directory, "old", phone: .android)
      for name in ["new", "again"] {
        let new = try importBackup(
          in: directory, name, phone: .android,
          changes: """
            UPDATE INOUTCOME SET ZMONEY='\(amount)', IN_ZMONEY='\(amount)',
              AMOUNT_ACCOUNT=\(amount), ZCONTENT='Moving cash'
              WHERE uid IN ('tx-self-out', 'tx-self-in');
            """)
        _ = try LedgerReimport.carryForward(from: old.store, to: new.store)
        let row = try wallet(new)
        let notes = row.leftOutNotes.joined(separator: " ")
        #expect(notes.components(separatedBy: "“Moving cash” on 3 Feb 2025").count == 2)
        #expect(notes.contains("1 transfer from this account to itself"))
        #expect(!notes.contains("yourself"))
        #expect(row.notImportedEntryCount == (try wallet(old).notImportedEntryCount))
        old = new
      }
    }
  }

  @Test("half a transfer never moves money alone")
  func oneOddHalf() throws {
    try withDirectory { directory in
      let clean = try importBackup(in: directory, "clean", phone: .android)
      let odd = try importBackup(
        in: directory, "odd", phone: .android,
        changes: "UPDATE INOUTCOME SET ZMONEY='0' WHERE uid='tx-transfer-in';")
      #expect(odd.entryCount == clean.entryCount - 1)
      let cleanCount = try #require(clean.review.unresolvedSemanticCount)
      #expect(odd.review.unresolvedSemanticCount == cleanCount + 1)
      #expect(try wallet(odd).isDifferent)
    }
  }

  @Test("many odd entries are counted, and only the first are named")
  func manyEntries() throws {
    try withDirectory { directory in
      let long = String(repeating: "x", count: 60)
      let odd = try importBackup(
        in: directory, "odd", phone: .android,
        changes: (0..<12).map {
          SyntheticV19Backup.expense("tx-\($0)", amount: "0", note: $0 == 0 ? long : "n\($0)")
        }.joined())
      let note = try #require(try wallet(odd).oddAmountNotes.first)
      #expect(note.hasPrefix("12 entries with an amount of 0 were left out: “"))
      #expect(note.contains("x…” on"))
      #expect(note.hasSuffix(" and 2 more. They move no money."))
    }
  }

  @Test("a receipt saved before odd amounts were told apart still opens")
  func olderReceipt() throws {
    try withDirectory { directory in
      let odd = try importBackup(
        in: directory, "odd", phone: .android,
        changes: SyntheticV19Backup.expense("tx-zero", amount: "0"))
      let data = try JSONEncoder().encode(odd.receipt)
      #expect(try JSONDecoder().decode(ImportBalanceReceipt.self, from: data) == odd.receipt)
      var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
      let rows = try #require(json["rows"] as? [[String: Any]])
      json["rows"] = rows.map { $0.filter { $0.key != "oddAmounts" } }
      let old = try JSONDecoder().decode(
        ImportBalanceReceipt.self, from: JSONSerialization.data(withJSONObject: json))
      #expect(old.rows.allSatisfy { $0.oddAmountNotes.isEmpty })
    }
  }

  @Test("an entry whose amount became 0 or below on the phone isn't called deleted there")
  func updateFromANewerBackup() throws {
    try withDirectory { directory in
      let entries =
        SyntheticV19Backup.expense("tx-zero", amount: "9.00")
        + SyntheticV19Backup.expense("tx-minus", amount: "8.00")
        + SyntheticV19Backup.expense("tx-gone", amount: "7.00")
      let old = try importBackup(in: directory, "old", phone: .android, changes: entries)
      let new = try importBackup(
        in: directory, "new", phone: .android,
        changes: entries + """
          UPDATE INOUTCOME SET ZMONEY='0', UTIME=UTIME+1 WHERE uid='tx-zero';
          UPDATE INOUTCOME SET ZMONEY='-8.00', UTIME=UTIME+1 WHERE uid='tx-minus';
          DELETE FROM INOUTCOME WHERE uid='tx-gone';
          """ + SyntheticV19Backup.expense("tx-new", amount: "1.00", day: "2025-02-07", at: 1_738_900_000_000))
      let outcome = try LedgerReimport.carryForward(from: old.store, to: new.store)
      #expect(outcome.summary.leftOutNow == 2)
      #expect(outcome.summary.removedOnPhone == 1)
      #expect(outcome.summary.newEntries == 1)
      #expect(try new.store.readSnapshot().transactions.count == old.entryCount - 2)
    }
  }

  @Test("a newest entry that became 0 or below doesn't make the backup look older")
  func newestEntryBecameOdd() throws {
    try withDirectory { directory in
      let newest = SyntheticV19Backup.expense(
        "tx-newest", amount: "9.00", day: "2025-02-07", at: 1_738_900_000_000)
      let old = try importBackup(in: directory, "old", phone: .android, changes: newest)
      let new = try importBackup(
        in: directory, "new", phone: .android,
        changes: newest
          + "UPDATE INOUTCOME SET ZMONEY='0', UTIME=UTIME+1 WHERE uid='tx-newest';")
      let outcome = try LedgerReimport.carryForward(from: old.store, to: new.store)
      #expect(outcome.summary.leftOutNow == 1)
      #expect(!outcome.summary.mayBeOlder)
    }
  }

  @Test("an older file is refused, whichever side has the entry left out", arguments: [true, false])
  func olderFile(oddInTheOlderFile: Bool) throws {
    try withDirectory { directory in
      let entry = SyntheticV19Backup.expense(
        "tx-newest", amount: "9.00", day: "2025-02-07", at: 1_738_900_000_000)
      let odd = "UPDATE INOUTCOME SET ZMONEY='0' WHERE uid='tx-newest';"
      let later = "UPDATE INOUTCOME SET UTIME=UTIME+1 WHERE uid='tx-newest';"
      let ledger = try importBackup(
        in: directory, "ledger", phone: .android,
        changes: entry + later + (oddInTheOlderFile ? "" : odd))
      let older = try importBackup(
        in: directory, "older", phone: .android, changes: entry + (oddInTheOlderFile ? odd : ""))
      #expect(throws: LedgerReimport.Refusal.olderBackup) {
        try LedgerReimport.carryForward(from: ledger.store, to: older.store)
      }
    }
  }

  @Test("deleting a left-out entry on the phone doesn't make the backup look older")
  func deletedAfterwards() throws {
    try withDirectory { directory in
      let odd = SyntheticV19Backup.expense(
        "tx-zero", amount: "0", day: "2025-02-07", at: 1_738_900_000_000)
      let old = try importBackup(in: directory, "old", phone: .android, changes: odd)
      let new = try importBackup(in: directory, "new", phone: .android)
      let outcome = try LedgerReimport.carryForward(from: old.store, to: new.store)
      #expect(!outcome.summary.mayBeOlder)
      #expect(outcome.summary.leftOutNow == 0)
    }
  }

  // MARK: Helpers

  private struct Imported {
    let store: LedgerStore
    let review: ImportWorkspace.Review
    let receipt: ImportBalanceReceipt
    let entryCount: Int
  }

  private func wallet(_ imported: Imported) throws -> ImportBalanceReceipt.Row {
    try #require(imported.receipt.rows.first { $0.name == "Wallet" })
  }

  /// `changes` are made on the Android backup, before it moves to the iPhone.
  private func importBackup(
    in directory: URL, _ name: String, phone: Phone, changes: String? = nil
  ) throws -> Imported {
    let backup = directory.appendingPathComponent("\(name).mmbak")
    switch phone {
    case .android: try SyntheticV19Backup.write(to: backup, changes: changes)
    case .iPhone: try SyntheticIPhoneBackup.write(to: backup, androidChanges: changes)
    }
    let ledger = directory.appendingPathComponent("\(name).sqlite")
    let workspace = ImportWorkspace()
    let preparation = try workspace.prepare(
      .init(
        sourceURL: backup,
        stagingDatabaseURL: directory.appendingPathComponent("\(name)-stage.sqlite"),
        canonicalDatabaseURL: ledger, sourceTimeZone: SourceTimeZone(fixedOffsetSeconds: 19_800)))
    let handle = try #require(preparation.preparedHandle)
    _ = try workspace.commit(handle, approval: workspace.approve(handle))
    // Opening checks the import's proof again.
    let store = try LedgerStore.openForMutation(at: ledger)
    let snapshot = try store.readSnapshot()
    return Imported(
      store: store, review: preparation.review,
      receipt: try ImportBalanceReceipt.build(
        source: workspace.sourceBalances(handle), accounts: snapshot.accounts,
        transactions: snapshot.transactions, importedAt: UTCInstant(epochMilliseconds: 1)),
      entryCount: snapshot.transactions.count)
  }

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
  }
}
