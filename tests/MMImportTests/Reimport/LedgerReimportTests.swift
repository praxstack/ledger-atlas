import CryptoKit
import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import MMImport

/// Updating a ledger from a newer backup of the same phone (#174): nothing is lost and nothing
/// is there twice, whatever happened on the Mac and on the phone in between.
@Suite("Updating from a newer phone backup")
struct LedgerReimportTests {
  @Test("a fresh import brings the phone's notes, account groups and category kinds")
  func importBringsNotesAndGroups() throws {
    try withPhone { phone in
      let snapshot = try phone.importBackup("old").readSnapshot()
      #expect(try phone.entry("tx-expense", in: snapshot).draft.note == "synthetic")
      #expect(snapshot.accountGroups.map(\.name) == ["Accounts"])
      let wallet = try #require(snapshot.accounts.first { $0.name == "Wallet" })
      #expect(wallet.groupID == snapshot.accountGroups.first?.id)
      #expect(wallet.displayOrder == 1)
      // No phone entry uses Food itself, only its subcategory; it can still be picked here.
      #expect(snapshot.categories.first { $0.name == "Food" }?.kind == .expense)
      #expect(snapshot.recurrenceRules.first?.categoryID != nil)
    }
  }

  @Test("a backup with new entries adds just those, and entries made on the Mac stay")
  func newPhoneEntriesAndMacEntries() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let added = try phone.addExpense(to: old, amount: "7.25", day: 6, note: "typed here", key: "a")
      let new = try phone.importBackup(
        "new", changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "lunch"))
      let imported = try new.readSnapshot()
      let phoneEntry = try phone.entry("tx-expense", in: old.readSnapshot()).transactionID
      let outcome = try LedgerReimport.carryForward(
        from: old, to: new,
        distinctEntries: LedgerDistinctEntries(
          pairs: [LedgerEntryHints.pairKey(phoneEntry, added.transactionID)]))
      let result = try new.readSnapshot()
      // Two payments stay two: the answer follows both entries.
      let movedEntry = try phone.entry("tx-expense", in: result).transactionID
      #expect(
        outcome.distinctEntries.pairs == [LedgerEntryHints.pairKey(movedEntry, added.transactionID)])

      #expect(outcome.summary.newEntries == 1)
      #expect(outcome.summary.macEntriesKept == 1)
      #expect(outcome.summary.changedOnPhone == 0)
      #expect(outcome.summary.removedOnPhone == 0)
      #expect(outcome.summary.conflicts == 0)
      #expect(outcome.reviewQueue.isEmpty)
      #expect(result.transactions.count == (try old.readSnapshot().transactions.count) + 1)
      #expect(result.transactions.count == imported.transactions.count + 1)
      let kept = try #require(result.transactions.first { $0.id == added.transactionID })
      // The other kind of phone gives an account another id, so the entry moves to that one.
      let account = try #require(added.draft.effects.first).accountID
      let name = try old.readSnapshot().accounts.first { $0.id == account }?.name
      let moved = try #require(result.accounts.first { $0.name == name })
      #expect(kept.currentRevision.id == added.id && kept.currentRevision.revision == 1)
      #expect(kept.currentRevision.draft.effects.map(\.accountID) == [moved.id])
      #expect(kept.currentRevision.draft.effects.map(\.amount) == added.draft.effects.map(\.amount))
      #expect(kept.currentRevision.draft.occurredAt == added.draft.occurredAt)
      #expect(kept.currentRevision.draft.note == added.draft.note)
      #expect(try phone.entry("tx-new", in: result).draft.note == "lunch")
      // The updated ledger opens and passes its checks again.
      _ = try LedgerStore.openForMutation(at: phone.url("new"))
    }
  }

  /// Two entries made on trips: at 03:00 UTC it was still the day before in New York, and at
  /// 20:00 UTC already the day after in Tokyo, but not in India (#296).
  private static let travelled =
    SyntheticV19Backup.expense("tx-west", amount: "3.10", note: "bagel")
    + "UPDATE INOUTCOME SET ZDATE='1770087600000', WDATE='2026-02-02' WHERE uid='tx-west';"
    + SyntheticV19Backup.expense("tx-east", amount: "4.20", note: "ramen")
    + "UPDATE INOUTCOME SET ZDATE='1770140400000', WDATE='2026-02-04' WHERE uid='tx-east';"

  @Test("a phone used in several time zones: every entry keeps its day, and an update changes none")
  func aPhoneThatTravelled() throws {
    try withPhone { phone in
      let old = try phone.importBackup(
        "old", changes: Self.travelled, zone: "Asia/Kolkata", settled: true)
      let snapshot = try old.readSnapshot()
      let west = try phone.entry("tx-west", in: snapshot).draft.occurredAt
      let east = try phone.entry("tx-east", in: snapshot).draft.occurredAt
      #expect(west.localDay == (try SourceLocalDate(year: 2026, month: 2, day: 2)))
      #expect(east.localDay == (try SourceLocalDate(year: 2026, month: 2, day: 4)))
      #expect(west.instant.epochMilliseconds == 1_770_087_600_000)
      #expect(east.instant.epochMilliseconds == 1_770_140_400_000)
      let kolkata = try SourceTimeZone(ianaIdentifier: "Asia/Kolkata")
      #expect(LedgerReimport.sourceTimeZone(of: snapshot) == kolkata)
      #expect(
        snapshot.transactions.count { $0.currentRevision.draft.occurredAt.timeZone != kolkata } == 2)
      // A full check of the file, as after an update of the app.
      #expect(try LedgerStoreLifecycle.open(at: phone.url("old")).disposition == .opened)

      let again = try phone.importBackup(
        "again", changes: Self.travelled, zone: "Asia/Kolkata", settled: true)
      let outcome = try LedgerReimport.carryForward(from: old, to: again)
      #expect(outcome.summary.newEntries == 0)
      #expect(outcome.summary.changedOnPhone == 0)
      #expect(outcome.summary.conflicts == 0)
      let after = try again.readSnapshot()
      #expect(phone.shown(after) == phone.shown(snapshot))
      #expect(after.recurrenceRules.count == snapshot.recurrenceRules.count)
    }
  }

  /// Every entry early in the Indian morning, when it is the day before in Europe.
  private static let mornings =
    "UPDATE INOUTCOME SET ZDATE='1767295800000', WDATE='2026-01-02';"

  @Test("a zone that fits fewer entries than another is asked about, and can be kept")
  func aZoneThatFitsFewer() throws {
    try withPhone([Move(from: .android, to: .android)]) { phone in
      #expect {
        try phone.importBackup("old", changes: Self.mornings, zone: "Europe/Lisbon")
      } throws: { error in
        guard case MoneyManagerV19AdapterError.otherTimeZonesFitMore(let better) = error else {
          return false
        }
        return better.fitting < better.fittingThose && better.fittingThose == better.entries
          && !better.zones.isEmpty && !better.zones.contains("Europe/Lisbon")
      }
      let kept = try phone.importBackup(
        "kept", changes: Self.mornings, zone: "Europe/Lisbon", settled: true
      ).readSnapshot()
      let lisbon = try SourceTimeZone(ianaIdentifier: "Europe/Lisbon")
      let day = try SourceLocalDate(year: 2026, month: 1, day: 2)
      let times = kept.transactions.map(\.currentRevision.draft.occurredAt)
      #expect(times.allSatisfy { $0.localDay == day && $0.timeZone != lisbon })
    }
  }

  @Test("a day no zone has stops the import, also when the zone is settled")
  func aDayNoZoneHas() throws {
    try withPhone([Move(from: .android, to: .android)]) { phone in
      let nowhere =
        Self.travelled + "UPDATE INOUTCOME SET WDATE='2026-02-09' WHERE uid='tx-west';"
      for settled in [false, true] {
        #expect(throws: MoneyManagerV19AdapterError.daysInNoTimeZone(1, of: 10)) {
          try phone.importBackup(
            "nowhere-\(settled)", changes: nowhere, zone: "Asia/Kolkata", settled: settled)
        }
      }
    }
  }

  @Test("an update after a trip keeps the ledger's zone, although another one fits every entry")
  func anUpdateAfterATrip() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old", zone: "Asia/Kolkata")
      // 23:00 in Dubai on 3 February is 00:30 the next day in India.
      let trip =
        SyntheticV19Backup.expense("tx-trip", amount: "5.10", note: "taxi")
        + "UPDATE INOUTCOME SET ZDATE='1770145200000', WDATE='2026-02-03' WHERE uid='tx-trip';"
      #expect {
        try phone.importBackup("first", changes: trip, zone: "Asia/Kolkata")
      } throws: { error in
        guard case MoneyManagerV19AdapterError.otherTimeZonesFitMore(let better) = error else {
          return false
        }
        return better.fittingThose == better.entries
      }
      let new = try phone.importBackup("new", changes: trip, zone: "Asia/Kolkata", settled: true)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.newEntries == 1)
      #expect(outcome.summary.changedOnPhone == 0)
      let result = try new.readSnapshot()
      let time = try phone.entry("tx-trip", in: result).draft.occurredAt
      #expect(time.localDay == (try SourceLocalDate(year: 2026, month: 2, day: 3)))
      #expect(time.instant.epochMilliseconds == 1_770_145_200_000)
      let kolkata = try SourceTimeZone(ianaIdentifier: "Asia/Kolkata")
      #expect(LedgerReimport.sourceTimeZone(of: result) == kolkata)
    }
  }

  @Test("the same backup again changes nothing and copies nothing twice")
  func sameBackupAgain() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.addExpense(to: old, amount: "7.25", day: 6, note: nil, key: "a")
      try phone.edit(old, "tx-expense") { try $0.changing(note: .some("groceries")) }
      let again = try phone.importBackup("again")
      let outcome = try LedgerReimport.carryForward(from: old, to: again)
      #expect(outcome.summary.newEntries == 0)
      #expect(outcome.summary.editsKept == 1)
      #expect(outcome.summary.conflicts == 0)
      #expect(!outcome.summary.mayBeOlder)
      let before = try old.readSnapshot()
      let after = try again.readSnapshot()
      #expect(after.transactions.count == before.transactions.count)
      #expect(phone.shown(after) == phone.shown(before))
      // And once more, from the updated ledger.
      let third = try phone.importBackup("third")
      _ = try LedgerReimport.carryForward(from: again, to: third)
      #expect(try phone.shown(third.readSnapshot()) == phone.shown(before))
    }
  }

  @Test("each side's edit to a different field of one entry is kept")
  func bothSidesEditDifferentFields() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.edit(old, "tx-expense") { try $0.changing(note: .some("for the party")) }
      let new = try phone.importBackup(
        "new",
        changes: """
          UPDATE INOUTCOME SET ZMONEY='15.00', IN_ZMONEY='15.00', AMOUNT_ACCOUNT=15.0,
            UTIME=1738900000000 WHERE uid='tx-expense';
          """)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let entry = try phone.entry("tx-expense", in: new.readSnapshot())
      #expect(entry.draft.note == "for the party")
      #expect(entry.draft.effects[0].amount.amount == (try ExactDecimal("15")))
      #expect(outcome.summary.changedOnPhone == 1)
      #expect(outcome.summary.editsKept == 1)
      #expect(outcome.summary.conflicts == 0)
    }
  }

  @Test("the same field edited on both sides keeps the Mac's value and asks for a look")
  func bothSidesEditTheSameField() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.edit(old, "tx-expense") { try $0.changing(amount: "20.00") }
      let new = try phone.importBackup(
        "new",
        changes: """
          UPDATE INOUTCOME SET ZMONEY='15.00', IN_ZMONEY='15.00', AMOUNT_ACCOUNT=15.0,
            ZCONTENT='phone note', UTIME=1738900000000 WHERE uid='tx-expense';
          """)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let snapshot = try new.readSnapshot()
      let entry = try phone.entry("tx-expense", in: snapshot)
      #expect(entry.draft.effects[0].amount.amount == (try ExactDecimal("20")))
      #expect(entry.draft.note == "phone note")
      #expect(outcome.summary.conflicts == 1)
      #expect(outcome.reviewQueue.waitingIDs(in: snapshot.transactions) == [entry.transactionID])
      // The phone's own version is still there as the first one.
      let first = try #require(
        snapshot.revisionHistory.first {
          $0.transactionID == entry.transactionID && $0.revision == 1
        })
      #expect(first.draft.effects[0].amount.amount == (try ExactDecimal("15")))
    }
  }

  @Test("an entry deleted on the Mac stays deleted")
  func deletedOnTheMac() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.delete(old, "tx-expense")
      let new = try phone.importBackup("new", changes: SyntheticV19Backup.expense("tx-2", amount: "1.00"))
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(try phone.entry("tx-expense", in: new.readSnapshot()).lifecycle == .tombstoned)
      #expect(outcome.summary.editsKept == 1)
      #expect(outcome.summary.conflicts == 0)
    }
  }

  @Test("an imported entry dated in the future can be edited and deleted today")
  func futureDatedEntry() throws {
    try withPhone { phone in
      let store = try phone.importBackup(
        "old",
        changes: SyntheticV19Backup.expense(
          "tx-next", amount: "9.00", day: "2035-02-05", at: 2_054_300_000_000)
          + SyntheticV19Backup.expense(
            "tx-after", amount: "8.00", day: "2035-02-06", at: 2_054_340_000_000))
      try phone.edit(store, "tx-next") { try $0.changing(amount: "11.00") }
      try phone.delete(store, "tx-next")
      try phone.delete(store, "tx-after")
      let snapshot = try store.readSnapshot()
      #expect(try phone.entry("tx-next", in: snapshot).lifecycle == .tombstoned)
      #expect(try phone.entry("tx-after", in: snapshot).lifecycle == .tombstoned)
    }
  }

  @Test("an entry deleted on the phone goes, unless it was edited on the Mac")
  func deletedOnThePhone() throws {
    try withPhone { phone in
      let old = try phone.importBackup(
        "old", changes: SyntheticV19Backup.expense("tx-extra", amount: "9.00", note: "extra"))
      try phone.edit(old, "tx-extra") { try $0.changing(note: .some("keep me")) }
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense("tx-later", amount: "2.00", day: "2025-02-07", at: 1_738_900_000_000)
          + "DELETE FROM INOUTCOME WHERE uid='tx-income';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let snapshot = try new.readSnapshot()
      #expect(outcome.summary.removedOnPhone == 1)
      #expect(outcome.summary.conflicts == 1)
      #expect(!snapshot.transactions.contains { $0.currentRevision.draft.kind == .income
          && $0.currentRevision.draft.effects[0].amount.amount.rawLiteral == "100.00" })
      let kept = try #require(
        snapshot.transactions.first { $0.currentRevision.draft.note == "keep me" })
      #expect(outcome.reviewQueue.waitingIDs(in: snapshot.transactions) == [kept.id])
      #expect(!outcome.summary.mayBeOlder)
      // It is the ledger's own entry now, and a later update still brings it along. This backup
      // holds nothing newer, which the review says.
      let third = try phone.importBackup("third")
      #expect(try LedgerReimport.carryForward(from: new, to: third).summary.mayBeOlder)
      #expect(
        try third.readSnapshot().transactions.contains {
          $0.id == kept.id && $0.currentRevision.draft.note == "keep me"
        })
    }
  }

  @Test("tags, links, receipts, budgets, templates and memos come along")
  func everythingAroundEntries() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let origin = phone.origin
      let tag = try LedgerTag(
        id: StableLedgerID.tag(origin: origin, localKey: phone.key("tag")), name: "Trip",
        origin: origin)
      try app.createTag(tag)
      try phone.edit(old, "tx-expense", tags: LedgerTagLinks([tag.id])) { $0 }
      let snapshot = try old.readSnapshot()
      let expense = try phone.entry("tx-expense", in: snapshot)
      let food = try #require(snapshot.categories.first { $0.name == "Food" })
      let wallet = try #require(snapshot.accounts.first { $0.name == "Wallet" })
      try app.createBudget(
        LedgerBudget(
          id: StableLedgerID.budget(origin: origin, localKey: phone.key("budget")), origin: origin,
          name: "Food", categoryID: food.id, amount: phone.usd("50"), period: .monthly,
          rollover: false, start: SourceLocalDate(year: 2025, month: 2, day: 1)))
      try app.saveTransactionTemplate(
        LedgerTransactionTemplate(
          id: StableLedgerID.transactionTemplate(origin: origin, localKey: phone.key("template")),
          name: "Coffee", kind: .expense, categoryID: food.id, amount: phone.usd("4"),
          accountID: wallet.id, origin: origin))
      try app.saveMemo(
        LedgerMemo(
          id: StableLedgerID.memo(origin: origin, localKey: phone.key("memo")), body: "Rent due",
          date: SourceLocalDate(year: 2025, month: 2, day: 9), origin: origin))
      let receipt = try old.addReceipt(
        phone.png, origin: origin, linkedTo: expense.transactionID,
        createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      let wages = try phone.entry("tx-income", in: snapshot)

      let new = try phone.importBackup(
        "new", changes: SyntheticV19Backup.expense("tx-2", amount: "1.00"))
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let moved = try phone.entry("tx-expense", in: result)
      #expect(result.revisionTags[moved.id]?.tagIDs == [tag.id])
      let foodNow = try #require(result.categories.first { $0.name == "Food" })
      let walletNow = try #require(result.accounts.first { $0.name == "Wallet" })
      let budget = try #require(result.budgets.first)
      #expect(result.budgets.count == 1)
      #expect(budget.name == "Food" && budget.categoryID == foodNow.id)
      #expect(try budget.amount == phone.usd("50"))
      let template = try #require(result.transactionTemplates.first)
      #expect(result.transactionTemplates.count == 1)
      #expect(template.name == "Coffee" && template.categoryID == foodNow.id)
      #expect(template.accountID == walletNow.id)
      #expect(try template.amount == phone.usd("4"))
      #expect(result.memos == (try old.readSnapshot().memos))
      let receipts = try new.receiptAttachments()
      #expect(receipts.map(\.id) == [receipt.id])
      #expect(receipts.first?.transactionID == moved.transactionID)
      #expect(moved.transactionID != expense.transactionID)
      #expect(try new.receiptBytes(receipt.id) == phone.png)
      #expect(outcome.summary.conflicts == 0)
      #expect(try phone.entry("tx-income", in: result).draft.note == wages.draft.note)
    }
  }

  /// Four more accounts with 100, 200, 400 and 800 on them, marked every way the phone can.
  private static let markedAccounts =
    [("counted", "0", "0", "100"), ("left-out", "0", "1", "200"), ("deleted", "1", "0", "400"),
      ("hidden", "3", "0", "800")].map { name, state, leftOut, amount in
        """
        INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, ZDATA2, groupUid, currencyUid, ORDERSEQ)
          VALUES ('\(name)', '\(name)', '\(state)', '\(leftOut)', '1', 'cur-main', 9);
        INSERT INTO INOUTCOME (uid, assetUid, ctgUid, DO_TYPE, ZMONEY, IN_ZMONEY, AMOUNT_ACCOUNT,
            ZDATE, WDATE, ZCONTENT, ZDATA, IS_DEL, currencyUid, UTIME)
          VALUES ('tx-\(name)', '\(name)', 'cat-salary', '0', '\(amount).00', '\(amount).00',
            \(amount), '1738547395000', '2025-02-03', '', '', '0', 'cur-main', 1738547395000);
        """
      }.joined()

  private func worth(_ snapshot: LedgerStore.LedgerReadSnapshot) throws -> ExactDecimal {
    let sheet = try LedgerAccountBalanceSheet(
      accounts: snapshot.accounts, transactions: snapshot.transactions)
    return try #require(sheet.summaries.first).net
  }

  @Test("net worth leaves out what the phone leaves out, and income counts every account")
  func phoneMarksAccounts() throws {
    try withPhone { phone in
      let plain = try phone.importBackup("plain").readSnapshot()
      let store = try phone.importBackup("marked", changes: Self.markedAccounts)
      let marked = try store.readSnapshot()
      func account(_ name: String) throws -> LedgerAccount {
        try #require(marked.accounts.first { $0.name == name })
      }
      #expect(try account("counted").countsInTotals)
      #expect(try !account("left-out").includeInTotals)
      #expect(try account("left-out").lifecycle == .active && !account("left-out").hidden)
      #expect(try account("deleted").lifecycle == .tombstoned)
      #expect(try account("hidden").hidden && account("hidden").lifecycle == .active)
      #expect(try worth(marked) == worth(plain).adding(ExactDecimal("100")))
      let end = try SourceLocalDate(year: 2025, month: 3, day: 1)
      #expect(
        try LedgerNetWorthHistory.closing(
          accounts: marked.accounts, transactions: marked.transactions, unitCode: "USD",
          before: [end]) == [worth(marked)])
      func income(_ snapshot: LedgerStore.LedgerReadSnapshot) throws -> ExactDecimal {
        try LedgerPeriodStatistics(
          accounts: snapshot.accounts, categories: snapshot.categories,
          transactions: snapshot.transactions, unitCode: "USD",
          period: .init(start: SourceLocalDate(year: 2025, month: 2, day: 1), end: end)
        ).income
      }
      #expect(try income(marked) == income(plain).adding(ExactDecimal("1500")))
      _ = try LedgerStore.openForMutation(at: phone.url("marked"))
    }
  }

  @Test("the same backup again gives a v1.1.0 ledger the phone's marks and keeps the Mac's work")
  func marksAnOlderImportDropped() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old", changes: Self.markedAccounts)
      let app = LedgerApplication(store: old)
      let right = try worth(old.readSnapshot())
      // What v1.1.0 wrote: every account open, shown and counted.
      for account in try old.readSnapshot().accounts where !account.countsInTotals {
        try app.updateAccount(LedgerReimport.marking(account, with: .none))
      }
      #expect(try worth(old.readSnapshot()) == right.adding(ExactDecimal("1400")))
      // Since then the person hid one by hand, edited an entry on a deleted account and added one.
      let wallet = try #require(try old.readSnapshot().accounts.first { $0.name == "Wallet" })
      try app.updateAccount(LedgerReimport.account(wallet, named: "Wallet", hidden: true))
      try phone.edit(old, "tx-deleted") { try $0.changing(note: .some("mine")) }
      let deleted = try #require(try old.readSnapshot().accounts.first { $0.name == "deleted" })
      try phone.addExpense(
        to: old, amount: "7.25", day: 6, note: "typed", key: "a", account: deleted.id)

      let new = try phone.importBackup("new", changes: Self.markedAccounts)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try LedgerStore.openForMutation(at: phone.url("new")).readSnapshot()
      #expect(outcome.summary.accountMarksChanged == 3)
      #expect(outcome.summary.newEntries == 0 && outcome.summary.conflicts == 0)
      #expect(outcome.summary.editsKept == 1 && outcome.summary.macEntriesKept == 1)
      func account(_ name: String) throws -> LedgerAccount {
        try #require(result.accounts.first { $0.name == name })
      }
      #expect(try !account("left-out").includeInTotals && account("hidden").hidden)
      #expect(try account("deleted").lifecycle == .tombstoned)
      #expect(try account("Wallet").hidden)
      #expect(try phone.entry("tx-deleted", in: result).draft.note == "mine")
      #expect(result.transactions.count == (try old.readSnapshot().transactions.count))
    }
  }

  @Test("an account counted again on the Mac stays counted")
  func marksChangedOnTheMac() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old", changes: Self.markedAccounts)
      let account = try #require(try old.readSnapshot().accounts.first { $0.name == "left-out" })
      try LedgerApplication(store: old).updateAccount(
        LedgerReimport.marking(account, with: .none))
      let new = try phone.importBackup(
        "new", changes: Self.markedAccounts + "UPDATE ASSETS SET ZDATA='0' WHERE uid='hidden';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      #expect(result.accounts.first { $0.name == "left-out" }?.includeInTotals == true)
      #expect(result.accounts.first { $0.name == "hidden" }?.hidden == false)
      #expect(result.accounts.first { $0.name == "deleted" }?.lifecycle == .tombstoned)
      #expect(outcome.summary.accountMarksChanged == 1)
    }
  }

  @Test("accounts, groups and categories keep what the Mac changed and follow the phone elsewhere")
  func accountsAndCategories() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let snapshot = try old.readSnapshot()
      let wallet = try #require(snapshot.accounts.first { $0.name == "Wallet" })
      try app.updateAccount(try LedgerReimport.account(wallet, named: "Pocket money", hidden: true))
      let snacks = try #require(snapshot.categories.first { $0.name == "Snacks" })
      try app.updateCategory(
        LedgerCategory(
          id: snacks.id, name: "Treats", kind: snacks.kind, origin: snacks.origin,
          parentID: snacks.parentID, displayOrder: snacks.displayOrder))
      let mine = try LedgerCategory(
        id: StableLedgerID.category(origin: phone.origin, localKey: phone.key("cat")),
        name: "Hobbies", kind: .expense, origin: phone.origin)
      try app.createCategory(mine)
      let new = try phone.importBackup(
        "new",
        changes: """
          UPDATE ASSETS SET NIC_NAME='Cash' WHERE uid='acct-a';
          UPDATE ASSETS SET NIC_NAME='Main bank' WHERE uid='acct-b';
          UPDATE ASSETGROUP SET ACC_GROUP_NAME='Everyday' WHERE uid='1';
          UPDATE ZCATEGORY SET NAME='Wages' WHERE uid='cat-salary';
          INSERT INTO ZCATEGORY (uid, NAME, TYPE, STATUS, pUid, C_IS_DEL)
            VALUES ('cat-new', 'Travel', 1, 0, '0', 0);
          """)
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      #expect(Set(result.accounts.map(\.name)) == ["Pocket money", "Main bank"])
      #expect(result.accounts.first { $0.name == "Pocket money" }?.hidden == true)
      #expect(result.accountGroups.map(\.name) == ["Everyday"])
      #expect(
        Set(result.categories.map(\.name)) == ["Wages", "Food", "Treats", "Hobbies", "Travel"])
    }
  }

  @Test("a repeating entry added by both the Mac and the phone is one entry afterwards")
  func repeatsAddedOnBothSides() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      let made = try app.generateOccurrences(
        rule, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      #expect(made.count == 1)
      let day = LedgerUpcoming.literal(for: rule.start)
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense(
          "rule-1_\(day)_1", amount: "9.99", category: "cat-food", day: day, at: 1_741_000_000_000)
          + "UPDATE REPEATTRANSACTION SET NEXT_DATE=1743600000000 WHERE uid='rule-1';")
      let phoneCount = try new.readSnapshot().transactions.count
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.repeatsJoined == 1)
      #expect(outcome.summary.newEntries == 0)
      #expect(outcome.summary.macEntriesKept == 0)
      #expect(try new.readSnapshot().transactions.count == phoneCount)
      // Catching up afterwards doesn't add that day again.
      let ruleID = try phone.ruleID("rule-1", in: new)
      let updated = try #require(try new.readSnapshot().recurrenceRules.first { $0.id == ruleID })
      #expect(updated.start > rule.start)
      _ = try LedgerApplication(store: new).generateOccurrences(
        updated, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_200_000_000))
      #expect(try new.readSnapshot().transactions.count == phoneCount)
    }
  }

  @Test("a time corrected on the Mac within the same day is kept")
  func timeOfDayChangedOnTheMac() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let before = try phone.entry("tx-expense", in: old.readSnapshot()).draft.occurredAt
      let later = try SourceTemporal(
        startOf: before.localDay, in: SourceTimeZone(fixedOffsetSeconds: 19_800))
      #expect(later != before)
      try phone.edit(old, "tx-expense") { try $0.changing(occurredAt: later) }
      let new = try phone.importBackup("new")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let kept = try phone.entry("tx-expense", in: new.readSnapshot()).draft.occurredAt
      #expect(kept == later)
      #expect(outcome.summary.editsKept == 1)
      #expect(outcome.summary.conflicts == 0)
    }
  }

  @Test("an unused category renamed on the Mac stays when the phone deletes it")
  func renamedCategoryDeletedOnThePhone() throws {
    try withPhone { phone in
      let added = """
        INSERT INTO ZCATEGORY (uid, NAME, TYPE, STATUS, pUid, C_IS_DEL)
          VALUES ('cat-a', 'Travel', 1, 0, '0', 0), ('cat-b', 'Trains', 1, 0, 'cat-a', 0),
                 ('cat-c', 'Gifts', 1, 0, '0', 0);
        """
      let old = try phone.importBackup("old", changes: added)
      let trains = try #require(
        try old.readSnapshot().categories.first { $0.name == "Trains" })
      try LedgerApplication(store: old).updateCategory(
        LedgerCategory(
          id: trains.id, name: "Night trains", kind: trains.kind, origin: trains.origin,
          parentID: trains.parentID, displayOrder: trains.displayOrder))
      let new = try phone.importBackup("new")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let categories = try new.readSnapshot().categories
      // The changed one stays, with the parent it sits under. The untouched one goes.
      let kept = try #require(categories.first { $0.name == "Night trains" })
      #expect(categories.first { $0.id == kept.parentID }?.name == "Travel")
      #expect(!categories.contains { $0.name == "Gifts" })
    }
  }

  @Test("an unused account renamed on the Mac stays when the phone deletes it")
  func renamedAccountDeletedOnThePhone() throws {
    try withPhone { phone in
      let old = try phone.importBackup(
        "old",
        changes: """
          INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, groupUid, currencyUid, ORDERSEQ)
            VALUES ('acct-c', 'Card', '0', '1', 'cur-main', 3),
                   ('acct-d', 'Drawer', '0', '1', 'cur-main', 4);
          """)
      let card = try #require(try old.readSnapshot().accounts.first { $0.name == "Card" })
      try LedgerApplication(store: old).updateAccount(
        try LedgerReimport.account(card, named: "Savings card", hidden: false))
      let new = try phone.importBackup("new")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      #expect(
        Set(try new.readSnapshot().accounts.map(\.name)) == ["Wallet", "Bank", "Savings card"])
    }
  }

  @Test("a top category the phone moves under another one moves here too")
  func categoryMovedOnThePhone() throws {
    try withPhone { phone in
      let old = try phone.importBackup(
        "old", changes: "UPDATE ZCATEGORY SET pUid=' -1 ' WHERE uid='cat-snacks';")
      #expect(try old.readSnapshot().categories.first { $0.name == "Snacks" }?.parentID == nil)
      let new = try phone.importBackup("new")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let categories = try new.readSnapshot().categories
      let snacks = try #require(categories.first { $0.name == "Snacks" })
      #expect(categories.first { $0.id == snacks.parentID }?.name == "Food")
    }
  }

  @Test("categories moved into a new group on the Mac keep their order there")
  func movedCategoriesKeepTheirOrder() throws {
    try withPhone { phone in
      // First in the file, second on the phone.
      let two = """
        INSERT INTO ZCATEGORY (uid, NAME, TYPE, STATUS, pUid, C_IS_DEL, ORDERSEQ)
          VALUES ('cat-p', 'Plants', 1, 0, '0', 0, 9), ('cat-q', 'Quilts', 1, 0, '0', 0, 8);
        """
      let old = try phone.importBackup("old", changes: two)
      let app = LedgerApplication(store: old)
      let group = try LedgerCategory(
        id: StableLedgerID.category(origin: phone.origin, localKey: phone.key("group")),
        name: "Home", kind: .expense, origin: phone.origin)
      try app.createCategory(group)
      let imported = try old.readSnapshot().categories
      func move(_ name: String, to position: Int) throws {
        let category = try #require(imported.first { $0.name == name })
        try app.updateCategory(
          LedgerCategory(
            id: category.id, name: name, kind: category.kind, origin: category.origin,
            parentID: group.id, displayOrder: position))
      }
      try move("Plants", to: 0)
      try move("Quilts", to: 1)
      let new = try phone.importBackup("new", changes: two)
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let moved = try new.readSnapshot().categories.filter { $0.parentID == group.id }
      #expect(
        moved.sorted { $0.displayOrder < $1.displayOrder }.map(\.name) == ["Plants", "Quilts"])
    }
  }

  @Test("an account list without groups follows the phone's new order")
  func accountOrderWithoutGroups() throws {
    try withPhone { phone in
      let ungrouped = "DELETE FROM ASSETGROUP;"
      let old = try phone.importBackup("old", changes: ungrouped)
      #expect(try old.readSnapshot().accountGroups.isEmpty)
      let new = try phone.importBackup(
        "new", changes: ungrouped + "UPDATE ASSETS SET ORDERSEQ=5 WHERE uid='acct-a';")
      let fresh = try new.readSnapshot().accounts
      _ = try LedgerReimport.carryForward(from: old, to: new)
      #expect(try new.readSnapshot().accounts == fresh)
    }
  }

  @Test("reordering most accounts on the Mac doesn't freeze the ones left alone")
  func accountOrderMostlyMovedOnTheMac() throws {
    try withPhone { phone in
      let third =
        "DELETE FROM ASSETGROUP; INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, groupUid, currencyUid, ORDERSEQ) VALUES ('acct-c', 'Savings', '0', '1', 'cur-main', 3);"
      let old = try phone.importBackup("old", changes: third)
      let app = LedgerApplication(store: old)
      for account in try old.readSnapshot().accounts where account.name != "Wallet" {
        try app.updateAccount(
          LedgerAccount(
            id: account.id, name: account.name, currencyUnit: account.currencyUnit,
            origin: account.origin, lifecycle: account.lifecycle, groupID: account.groupID,
            displayOrder: account.name == "Bank" ? 3 : 2, hidden: account.hidden,
            includeInTotals: account.includeInTotals, variant: account.variant))
      }
      let new = try phone.importBackup(
        "new", changes: third + "UPDATE ASSETS SET ORDERSEQ=9 WHERE uid='acct-a';")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let orders = Dictionary(
        uniqueKeysWithValues: try new.readSnapshot().accounts.map { ($0.name, $0.displayOrder) })
      #expect(orders == ["Wallet": 9, "Bank": 3, "Savings": 2])
    }
  }

  @Test("a repeating rule never pairs one side's amount with the other's currency")
  func ruleMovedToAnotherCurrency() throws {
    try withPhone { phone in
      let euroAccount = """
        INSERT INTO CURRENCY (uid, NAME, ISO, MAIN_ISO, IS_DEL, RATE, IS_MAIN_CURRENCY, DECIMAL_POINT)
          VALUES ('cur-eur', 'Euro', 'EUR', 'USD', 0, 1.0, 0, 2);
        INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, groupUid, currencyUid, ORDERSEQ)
          VALUES ('acct-eur', 'Euro card', '0', '1', 'cur-eur', 3);
        """
      let old = try phone.importBackup("old", changes: euroAccount)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      try LedgerApplication(store: old).updateRecurrence(
        LedgerRecurrenceRule(
          id: rule.id, origin: rule.origin, accountID: rule.accountID,
          categoryID: rule.categoryID, kind: rule.kind, amount: phone.usd("20.00"),
          frequency: rule.frequency, interval: rule.interval, dayOfMonth: rule.dayOfMonth,
          timeZone: rule.timeZone, start: rule.start, until: rule.until, paused: rule.paused,
          skippedDates: rule.skippedDates, lifecycle: rule.lifecycle),
        scope: .thisAndFuture)
      let new = try phone.importBackup(
        "new",
        changes: euroAccount
          + "UPDATE REPEATTRANSACTION SET assetUid='acct-eur', currencyUid='cur-eur' WHERE uid='rule-1';")
      let ruleID = try phone.ruleID("rule-1", in: new)
      let fresh = try #require(try new.readSnapshot().recurrenceRules.first { $0.id == ruleID })
      #expect(fresh.amount.unitCode == "EUR")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let kept = try #require(try new.readSnapshot().recurrenceRules.first { $0.id == ruleID })
      #expect(kept.amount == (try phone.usd("20.00")))
      let wallet = try new.readSnapshot().accounts.first { $0.name == "Wallet" }
      #expect(kept.accountID == wallet?.id)
    }
  }

  @Test("statement days, goals and weekly budgets made on the Mac stay")
  func macPlansStay() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let application = LedgerApplication(store: old)
      let snapshot = try old.readSnapshot()
      let account = try #require(snapshot.accounts.first { $0.name == "Wallet" })
      let category = try #require(snapshot.categories.first { $0.kind == .expense })
      let start = try SourceLocalDate(year: 2025, month: 2, day: 3)
      let statement = try LedgerAccountStatement(accountID: account.id, closingDay: 5, dueDay: 25)
      try application.saveAccountStatement(statement)
      let amount = try CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal("70"))
      let goal = try LedgerGoal(
        id: StableLedgerID.goal(origin: phone.origin, localKey: String(repeating: "d", count: 64)),
        origin: phone.origin, name: "Trip", accountID: account.id, amount: amount, target: start)
      try application.createGoal(goal)
      let budget = try LedgerBudget(
        id: StableLedgerID.budget(
          origin: phone.origin, localKey: String(repeating: "e", count: 64)),
        origin: phone.origin, name: "Food", categoryID: category.id, amount: amount,
        period: .monthly, cycleDays: 7, rollover: false, start: start)
      try application.createBudget(budget)
      let new = try phone.importBackup(
        "new", changes: SyntheticV19Backup.expense("tx-new", amount: "3.10"))
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      // The other kind of phone gives accounts and categories other ids, so the plans follow them.
      let accountNow = try #require(result.accounts.first { $0.name == account.name })
      let categoryNow = try #require(
        result.categories.first { $0.name == category.name && $0.kind == .expense })
      #expect(
        try result.accountStatements
          == [LedgerAccountStatement(accountID: accountNow.id, closingDay: 5, dueDay: 25)])
      #expect(
        try result.goals == [
          LedgerGoal(
            id: goal.id, origin: goal.origin, name: "Trip", accountID: accountNow.id,
            amount: amount, target: start)
        ])
      #expect(
        try result.budgets == [
          LedgerBudget(
            id: budget.id, origin: budget.origin, name: "Food", categoryID: categoryNow.id,
            amount: amount, period: .monthly, cycleDays: 7, rollover: false, start: start)
        ])
    }
  }

  @Test("an account moved on the Mac into a group the phone deletes keeps that group")
  func accountMovedIntoAGroupThePhoneDeletes() throws {
    try withPhone { phone in
      let groups = """
        INSERT INTO ASSETGROUP (uid, IS_DEL, ACC_GROUP_NAME, TYPE, ORDERSEQ)
          VALUES ('2', 0, 'Cards', 1, 2);
        INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, groupUid, currencyUid, ORDERSEQ)
          VALUES ('acct-c', 'Card', '0', '2', 'cur-main', 3);
        """
      let old = try phone.importBackup("old", changes: groups)
      let snapshot = try old.readSnapshot()
      let cards = try #require(snapshot.accountGroups.first { $0.name == "Cards" })
      let wallet = try #require(snapshot.accounts.first { $0.name == "Wallet" })
      try LedgerApplication(store: old).updateAccount(
        LedgerAccount(
          id: wallet.id, name: wallet.name, currencyUnit: wallet.currencyUnit,
          origin: wallet.origin, lifecycle: wallet.lifecycle, groupID: cards.id,
          displayOrder: wallet.displayOrder, hidden: wallet.hidden,
          includeInTotals: wallet.includeInTotals, variant: wallet.variant))
      let new = try phone.importBackup("new")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let moved = try #require(result.accounts.first { $0.name == "Wallet" })
      #expect(result.accountGroups.first { $0.id == moved.groupID }?.name == "Cards")
      #expect(!result.accounts.contains { $0.name == "Card" })
    }
  }

  @Test("a receipt on one side of an imported transfer stays with the transfer")
  func receiptOnATransferSide() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let transfer = try #require(
        try old.readSnapshot().revisionHistory.first {
          $0.draft.sourceLiterals.contains { $0.field == "import.eventID.credit" }
        })
      let side = try #require(
        transfer.draft.sourceLiterals.first { $0.field == "import.eventID.credit" })
      _ = try old.addReceipt(
        phone.png, origin: phone.origin, linkedTo: side.literal,
        createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      let new = try phone.importBackup("new")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let receipt = try #require(try new.receiptAttachments().first)
      let owner = try #require(
        try new.readSnapshot().revisionHistory.first {
          $0.transactionID == receipt.transactionID && $0.revision == 1
        })
      #expect(owner.draft.sourceLiterals.contains { $0.field == "import.eventID.credit" })
    }
  }

  @Test("a repeating rule changed on the Mac keeps its account when the phone deletes both")
  func editedRuleOnADeletedAccount() throws {
    try withPhone { phone in
      let old = try phone.importBackup(
        "old",
        changes: """
          INSERT INTO ASSETS (uid, NIC_NAME, ZDATA, groupUid, currencyUid, ORDERSEQ)
            VALUES ('acct-c', 'Card', '0', '1', 'cur-main', 3);
          UPDATE REPEATTRANSACTION SET assetUid='acct-c' WHERE uid='rule-1';
          """)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      let app = LedgerApplication(store: old)
      try app.updateRecurrence(
        LedgerRecurrenceRule(
          id: rule.id, origin: rule.origin, accountID: rule.accountID,
          categoryID: rule.categoryID, kind: rule.kind, amount: phone.usd("12.00"),
          frequency: rule.frequency, interval: rule.interval, dayOfMonth: rule.dayOfMonth,
          timeZone: rule.timeZone, start: rule.start, until: rule.until, paused: rule.paused,
          skippedDates: rule.skippedDates, lifecycle: rule.lifecycle),
        scope: .thisAndFuture)
      let new = try phone.importBackup(
        "new", changes: "DELETE FROM REPEATTRANSACTION WHERE uid='rule-1';")
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let snapshot = try new.readSnapshot()
      let ruleID = try phone.ruleID("rule-1", in: new)
      let kept = try #require(snapshot.recurrenceRules.first { $0.id == ruleID })
      #expect(kept.amount == (try phone.usd("12.00")))
      #expect(snapshot.accounts.contains { $0.id == kept.accountID })
    }
  }

  @Test("a repeat both sides added with different amounts keeps the Mac's and asks for a look")
  func repeatsWithDifferentAmounts() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      let changed = try LedgerRecurrenceRule(
        id: rule.id, origin: rule.origin, accountID: rule.accountID, categoryID: rule.categoryID,
        kind: rule.kind, amount: phone.usd("12.00"), frequency: rule.frequency,
        interval: rule.interval, dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone,
        start: rule.start, until: rule.until, paused: rule.paused,
        skippedDates: rule.skippedDates, lifecycle: rule.lifecycle)
      try app.updateRecurrence(changed, scope: .thisAndFuture)
      let made = try app.generateOccurrences(
        changed, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      let day = LedgerUpcoming.literal(for: rule.start)
      let phoneAdds =
        SyntheticV19Backup.expense(
          "rule-1_\(day)_1", amount: "9.99", category: "cat-food", day: day, at: 1_741_000_000_000)
        + "UPDATE REPEATTRANSACTION SET NEXT_DATE=1743600000000 WHERE uid='rule-1';"
      let new = try phone.importBackup("new", changes: phoneAdds)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.repeatsJoined == 1)
      #expect(outcome.summary.conflicts == 1)
      let snapshot = try new.readSnapshot()
      let entry = try phone.entry("rule-1_\(day)_1", in: snapshot)
      #expect(entry.draft.effects[0].amount == (try phone.usd("12.00")))
      #expect(outcome.reviewQueue.waitingIDs(in: snapshot.transactions) == [entry.transactionID])

      // Deleted on the Mac, it stays deleted, and there is nothing to look at.
      _ = try app.tombstoneTransaction(
        transactionID: made[0].transactionID, expectedCurrentRevisionID: made[0].id,
        createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      let again = try phone.importBackup("again", changes: phoneAdds)
      let second = try LedgerReimport.carryForward(from: old, to: again)
      #expect(second.summary.conflicts == 0)
      #expect(
        try again.readSnapshot().transactions.filter {
          $0.currentRevision.lifecycle == .tombstoned
        }.count == 1)
    }
  }

  @Test("a repeat edited only on the phone takes the phone's amount and category")
  func repeatEditedOnThePhoneOnly() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      let made = try app.generateOccurrences(
        rule, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      let day = LedgerUpcoming.literal(for: rule.start)
      let phoneAdds =
        SyntheticV19Backup.expense(
          "rule-1_\(day)_1", amount: "14.50", category: "cat-snacks", day: day,
          at: 1_741_000_000_000)
        + "UPDATE REPEATTRANSACTION SET NEXT_DATE=1743600000000 WHERE uid='rule-1';"
      let new = try phone.importBackup("new", changes: phoneAdds)
      let fromPhone = try phone.entry("rule-1_\(day)_1", in: new.readSnapshot()).draft
      #expect(fromPhone.categoryID != rule.categoryID)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.repeatsJoined == 1)
      #expect(outcome.summary.conflicts == 0)
      let snapshot = try new.readSnapshot()
      let entry = try phone.entry("rule-1_\(day)_1", in: snapshot)
      #expect(entry.draft.effects[0].amount == (try phone.usd("14.50")))
      #expect(entry.draft.categoryID == fromPhone.categoryID)
      #expect(outcome.reviewQueue.waitingIDs(in: snapshot.transactions).isEmpty)

      // The Mac's entry then changed by hand to a third amount: now both chose, so it is kept
      // and pointed out, while the category only the phone changed still comes in.
      _ = try app.correctTransaction(
        transactionID: made[0].transactionID, expectedCurrentRevisionID: made[0].id,
        draft: made[0].draft.changing(amount: "11.00"), createdAt: UTCInstant(epochMilliseconds: 1_741_200_000_000))
      let again = try phone.importBackup("again", changes: phoneAdds)
      let second = try LedgerReimport.carryForward(from: old, to: again)
      #expect(second.summary.conflicts == 1)
      let both = try phone.entry("rule-1_\(day)_1", in: again.readSnapshot())
      #expect(both.draft.effects[0].amount == (try phone.usd("11.00")))
      #expect(both.draft.categoryID == fromPhone.categoryID)
    }
  }

  @Test("a repeat given different notes on each side keeps the Mac's and asks for a look")
  func repeatWithDifferentNotes() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let rule = try #require(try old.readSnapshot().recurrenceRules.first)
      let made = try app.generateOccurrences(
        rule, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      _ = try app.correctTransaction(
        transactionID: made[0].transactionID, expectedCurrentRevisionID: made[0].id,
        draft: made[0].draft.changing(note: "From the Mac"),
        createdAt: UTCInstant(epochMilliseconds: 1_741_200_000_000))
      let day = LedgerUpcoming.literal(for: rule.start)
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense(
          "rule-1_\(day)_1", amount: "9.99", category: "cat-food", day: day, at: 1_741_000_000_000)
          + "UPDATE INOUTCOME SET ZCONTENT='From the phone' WHERE uid='rule-1_\(day)_1';")
      let fromPhone = try phone.entry("rule-1_\(day)_1", in: new.readSnapshot()).draft.note
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let snapshot = try new.readSnapshot()
      let entry = try phone.entry("rule-1_\(day)_1", in: snapshot)
      #expect(fromPhone == "From the phone")
      #expect(entry.draft.note == "From the Mac")
      #expect(outcome.summary.conflicts == 1)
      #expect(outcome.reviewQueue.waitingIDs(in: snapshot.transactions) == [entry.transactionID])
    }
  }

  @Test("an entry deleted and restored on the Mac still takes the phone's changes")
  func restoredEntry() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let entry = try phone.entry("tx-expense", in: old.readSnapshot())
      _ = try app.tombstoneTransaction(
        transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
        createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      try app.reopenTransactions(
        [entry.transactionID], createdAt: UTCInstant(epochMilliseconds: 1_741_200_000_000))
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET ZMONEY='77.00', IN_ZMONEY='77.00', AMOUNT_ACCOUNT=77.0 WHERE uid='tx-expense';")
      let theirs = try phone.entry("tx-expense", in: new.readSnapshot()).draft
      #expect(theirs.effects != entry.draft.effects)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.conflicts == 0)
      let kept = try phone.entry("tx-expense", in: new.readSnapshot())
      #expect(kept.lifecycle == .active)
      #expect(kept.draft.effects == theirs.effects)
    }
  }

  @Test("the same purchase typed in on both devices is pointed out, not guessed at")
  func possibleDuplicates() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let typed = try phone.addExpense(to: old, amount: "3.1", day: 5, note: "lunch", key: "a")
      let new = try phone.importBackup(
        "new", changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "Lunch"))
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let snapshot = try new.readSnapshot()
      #expect(outcome.summary.possibleDuplicates == 1)
      #expect(
        outcome.reviewQueue.waitingIDs(in: snapshot.transactions)
          == [typed.transactionID, try phone.entry("tx-new", in: snapshot).transactionID])
    }
  }

  @Test("another phone's backup and an older backup are refused before anything is written")
  func wrongBackups() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let other = try phone.importBackup(
        "other", changes: "UPDATE INOUTCOME SET uid='z-' || uid; DELETE FROM PHOTO;")
      let checksum = try other.semanticChecksum()
      #expect(throws: LedgerReimport.Refusal.notTheSamePhone) {
        try LedgerReimport.carryForward(from: old, to: other)
      }
      #expect(try other.semanticChecksum() == checksum)
      let earlier = try phone.importBackup(
        "earlier", changes: "UPDATE INOUTCOME SET UTIME=UTIME-1000 WHERE uid='tx-expense';")
      #expect(throws: LedgerReimport.Refusal.olderBackup) {
        try LedgerReimport.carryForward(from: old, to: earlier)
      }
    }
  }

  @Test("whichever phone the backups come from, nothing is there twice")
  func everyMoveBetweenPhones() throws {
    let moves = [
      Move(from: .android, to: .iPhone), Move(from: .iPhone, to: .iPhone),
      Move(from: .iPhone, to: .android),
    ]
    try withPhone(moves) { phone in
      // Android keeps milliseconds, which an entry loses on its way to an iPhone.
      let milliseconds = "UPDATE INOUTCOME SET ZDATE='1738547260123' WHERE uid='tx-expense';"
      let old = try phone.importBackup("old", changes: milliseconds)
      try phone.addExpense(to: old, amount: "7.25", day: 6, note: "typed here", key: "a")
      let time = try SourceTemporal(
        instant: UTCInstant(epochMilliseconds: 1_738_550_000_000),
        localDateTime: SourceLocalDateTime(
          date: SourceLocalDate(year: 2025, month: 2, day: 3), hour: 8, minute: 3, second: 20,
          millisecond: 0), timeZone: SourceTimeZone(fixedOffsetSeconds: 19_800),
        precision: .millisecond, resolvedOffsetSeconds: 19_800)
      try phone.edit(old, "tx-expense") { try $0.changing(occurredAt: time) }
      let before = try old.readSnapshot()
      let new = try phone.importBackup(
        "new", changes: milliseconds + SyntheticV19Backup.expense("tx-new", amount: "3.10"))
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let after = try new.readSnapshot()
      #expect(outcome.summary.newEntries == 1)
      #expect(outcome.summary.macEntriesKept == 1)
      #expect(outcome.summary.changedOnPhone == 0)
      #expect(outcome.summary.removedOnPhone == 0)
      #expect(outcome.summary.editsKept == 1)
      #expect(outcome.summary.conflicts == 0)
      #expect(outcome.summary.possibleDuplicates == 0)
      #expect(after.transactions.count == before.transactions.count + 1)
      #expect(after.accounts.count == before.accounts.count)
      #expect(after.categories.count == before.categories.count)
      #expect(after.accountGroups.count == before.accountGroups.count)
      #expect(after.recurrenceRules.count == before.recurrenceRules.count)
      #expect(Set(phone.shown(before)).isSubset(of: phone.shown(after)))
      #expect(try phone.entry("tx-expense", in: after).draft.occurredAt == time)
      // And back to the first kind of phone.
      let back = try Phone(
        directory: phone.directory, origin: phone.origin, move: Move(from: phone.move.to, to: phone.move.from)
      ).importBackup(
        "back", changes: milliseconds + SyntheticV19Backup.expense("tx-new", amount: "3.10"))
      let returned = try LedgerReimport.carryForward(from: new, to: back)
      #expect(returned.summary.newEntries == 0)
      #expect(returned.summary.changedOnPhone == 0)
      #expect(returned.summary.conflicts == 0)
      #expect(try phone.shown(back.readSnapshot()) == phone.shown(after))
      _ = try LedgerStore.openForMutation(at: phone.url("back"))
    }
  }

  @Test("an entry edited on the old phone after moving to the new one asks for a look")
  func oldPhoneStillUsed() throws {
    try withPhone([Move(from: .android, to: .iPhone)]) { phone in
      let old = try phone.importBackup(
        "old",
        changes: """
          UPDATE INOUTCOME SET ZMONEY='15.00', IN_ZMONEY='15.00', AMOUNT_ACCOUNT=15.0,
            UTIME=UTIME+5000 WHERE uid='tx-expense';
          UPDATE INOUTCOME SET UTIME=UTIME+5000 WHERE uid='tx-income';
          """)
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense("tx-new", amount: "3.10"))
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.newEntries == 1)
      #expect(outcome.summary.changedOnPhone == 1)
      #expect(outcome.summary.conflicts == 1)
      let expense = try phone.entry("tx-expense", in: new.readSnapshot())
      #expect(outcome.reviewQueue.revisionByTransaction == [expense.transactionID: expense.id])
    }
  }

  @Test("entries only the old phone has are never dropped without a warning")
  func oldPhoneEntriesMissing() throws {
    let recent = (1...3).map {
      SyntheticV19Backup.expense(
        "tx-recent-\($0)", amount: "2.00", day: "2025-02-07", at: 1_738_900_000_000)
    }.joined()
    let edit = "UPDATE INOUTCOME SET UTIME=1738900000000 WHERE uid='tx-expense';"
    let laterEdit = "UPDATE INOUTCOME SET UTIME=1739000000000 WHERE uid='tx-income';"
    let laterEntry = SyntheticV19Backup.expense(
      "tx-later", amount: "3.00", day: "2025-02-08", at: 1_739_000_000_000)
    try withPhone([Move(from: .android, to: .iPhone)]) { phone in
      let old = try phone.importBackup("old", changes: recent + edit)
      let stale = try phone.importBackup("stale")
      #expect(throws: LedgerReimport.Refusal.olderBackup) {
        try LedgerReimport.carryForward(from: old, to: stale)
      }
      for (name, changes) in [("edit", laterEdit), ("entry", laterEntry)] {
        let new = try phone.importBackup(name, changes: changes)
        let summary = try LedgerReimport.carryForward(from: old, to: new).summary
        #expect(summary.removedOnPhone == 3)
        #expect(summary.mayMissEntries)
        #expect(!summary.mayBeOlder)
      }
    }
    // On one phone a missing entry was deleted there.
    try withPhone([Move(from: .android, to: .android)]) { phone in
      let old = try phone.importBackup("old", changes: recent)
      let new = try phone.importBackup("new", changes: laterEntry)
      let summary = try LedgerReimport.carryForward(from: old, to: new).summary
      #expect(summary.removedOnPhone == 3)
      #expect(!summary.mayMissEntries)
    }
  }

  @Test("a refund made on the Mac follows its expense into the category the phone gave it")
  func refundFollowsThePhone() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let snapshot = try old.readSnapshot()
      let expense = try phone.entry("tx-expense", in: snapshot)
      let snacks = try #require(expense.draft.categoryID)
      let account = expense.draft.effects[0].accountID
      _ = try LedgerApplication(store: old).createTransaction(
        idempotencyKey: phone.key("back"),
        draft: .refund(
          phone.usd("1"), into: account, categoryID: snacks, of: expense.transactionID,
          occurredAt: expense.draft.occurredAt, note: "back", origin: phone.origin),
        createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))

      // The phone moves the purchase from Snacks to Food.
      let refiled = try phone.importBackup(
        "refiled",
        changes: """
          UPDATE INOUTCOME SET ctgUid='cat-food', UTIME=1738900000000 WHERE uid='tx-expense';
          """)
      _ = try LedgerReimport.carryForward(from: old, to: refiled)
      let result = try refiled.readSnapshot()
      let moved = try phone.entry("tx-expense", in: result)
      let refund = try #require(
        result.transactions.first { $0.currentRevision.draft.note == "back" }?.currentRevision)
      #expect(moved.draft.categoryID != snacks)
      #expect(refund.draft.refundedTransactionID == moved.transactionID)
      #expect(refund.draft.reportCategoryID == moved.draft.categoryID)

      // The phone lowers it below what came back: which of the two is right is for a person.
      func lowered(to amount: String) throws -> Bool {
        let new = try phone.importBackup(
          "lowered-\(amount)",
          changes: """
            UPDATE INOUTCOME SET ZMONEY='\(amount)', IN_ZMONEY='\(amount)',
              AMOUNT_ACCOUNT=\(amount), UTIME=1738900000000 WHERE uid='tx-expense';
            """)
        let outcome = try LedgerReimport.carryForward(from: old, to: new)
        let current = try new.readSnapshot()
        let expense = try phone.entry("tx-expense", in: current)
        return outcome.reviewQueue.waitingIDs(in: current.transactions)
          .contains(expense.transactionID)
      }
      let below = try lowered(to: "0.50")
      let enough = try lowered(to: "2.00")
      #expect(below)
      #expect(!enough)

      // The phone turns it into income: money can't be paid back from that, so it asks too.
      let turned = try phone.importBackup(
        "turned",
        changes: """
          UPDATE INOUTCOME SET DO_TYPE='0', ctgUid='cat-salary', UTIME=1738900000000
            WHERE uid='tx-expense';
          """)
      let turnedOutcome = try LedgerReimport.carryForward(from: old, to: turned)
      let turnedResult = try turned.readSnapshot()
      let income = try phone.entry("tx-expense", in: turnedResult)
      #expect(income.draft.kind == .income)
      #expect(
        turnedOutcome.reviewQueue.waitingIDs(in: turnedResult.transactions)
          .contains(income.transactionID))

      // The phone deletes it: the refund would be money back from nothing, so it stays and asks.
      let gone = try phone.importBackup(
        "gone",
        changes: SyntheticV19Backup.expense(
          "tx-later", amount: "2.00", day: "2025-02-07", at: 1_738_900_000_000)
          + "DELETE FROM INOUTCOME WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: old, to: gone)
      let after = try gone.readSnapshot()
      let back = try #require(
        after.transactions.first { $0.currentRevision.draft.note == "back" }?.currentRevision)
      let kept = try #require(back.draft.refundedTransactionID)
      #expect(after.transactions.contains { $0.id == kept })
      #expect(outcome.reviewQueue.waitingIDs(in: after.transactions).contains(kept))
    }
  }

  @Test("a category merged on the Mac stays merged when the phone goes on using it", arguments: [
    "same format", "upgraded in between",
  ])
  func mergedCategory(ledger: String) throws {
    try withPhone { phone in
      var old = try phone.importBackup("old")
      var app = LedgerApplication(store: old)
      let before = try old.readSnapshot()
      let bought = try phone.entry("tx-expense", in: before)
      let snacks = try #require(bought.draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" })
      #expect(food.id != snacks)
      let treats = try LedgerCategory(
        id: StableLedgerID.category(origin: phone.origin, localKey: phone.key("treats")),
        name: "Treats", kind: .expense, origin: phone.origin)
      try app.createCategory(treats)
      let at = UTCInstant(epochMilliseconds: 1_738_800_000_000)
      // Snacks goes into its own parent, and that one into a category made here.
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      try app.mergeCategory(food.id, into: treats.id, createdAt: at)
      if ledger == "upgraded in between" {
        old = try LedgerV13.upgradedAgain(phone.url("old"))
        app = LedgerApplication(store: old)
        #expect(try app.snapshot().categories.filter(\.isMergedAway).count == 2)
      }

      let useAgain = """
        UPDATE INOUTCOME SET ctgUid=(SELECT ctgUid FROM INOUTCOME WHERE uid='tx-expense')
          WHERE uid='tx-new';
        """
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "lunch") + useAgain)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      func check(_ store: LedgerStore) throws {
        let result = try store.readSnapshot()
        #expect(try phone.entry("tx-new", in: result).draft.categoryID == treats.id)
        #expect(try phone.entry("tx-expense", in: result).draft.categoryID == treats.id)
        #expect(try phone.entry("tx-new", in: result).draft.mergeDestination == treats.id)
        #expect(try phone.entry("tx-expense", in: result).draft.mergeDestination == treats.id)
        let open = result.categories.filter { $0.lifecycle == .active }.map(\.name)
        #expect(open.contains("Treats") && !open.contains("Food") && !open.contains("Snacks"))
        #expect(!result.recurrenceRules.contains { $0.categoryID != treats.id && $0.kind == .expense })
      }
      try check(new)
      #expect(outcome.summary.newEntries == 1 && outcome.summary.conflicts == 0)
      _ = try LedgerStore.openForMutation(at: phone.url("new"))
      // And from the updated ledger, once more.
      let third = try phone.importBackup(
        "third",
        changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "lunch") + useAgain)
      let again = try LedgerReimport.carryForward(from: new, to: third)
      #expect(again.summary.conflicts == 0)
      #expect(again.summary.editsKept == 0)
      try check(third)
      let gone = try phone.importBackup(
        "gone", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let deletion = try LedgerReimport.carryForward(from: third, to: gone)
      #expect(deletion.summary.removedOnPhone == 2 && deletion.summary.conflicts == 0)
    }
  }

  @Test("a category that was only closed opens again when the phone uses it")
  func closedCategoryOpensAgain() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let snacks = try #require(try phone.entry("tx-expense", in: old.readSnapshot()).draft.categoryID)
      let name = try #require(try old.readSnapshot().categories.first { $0.id == snacks }?.name)
      try LedgerApplication(store: old).tombstoneCategory(snacks)
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "lunch") + """
          UPDATE INOUTCOME SET ctgUid=(SELECT ctgUid FROM INOUTCOME WHERE uid='tx-expense')
            WHERE uid='tx-new';
          """)
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let filed = try phone.entry("tx-new", in: result).draft.categoryID
      #expect(result.categories.first { $0.id == filed }?.name == name)
      #expect(result.categories.first { $0.id == filed }?.lifecycle == .active)
    }
  }

  @Test("an entry split on the Mac stays one whole purchase whatever the phone does to it")
  func splitEntryAndThePhone() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let snapshot = try old.readSnapshot()
      let bought = try phone.entry("tx-expense", in: snapshot)
      let paid = bought.draft.effects[0].amount
      let food = try #require(snapshot.categories.first { $0.name == "Food" })
      let rest = try CurrencyAmount(
        unitCode: "USD", amount: paid.amount.subtracting(ExactDecimal("1")))
      let purchase = try LedgerApplication(store: old).splitEntry(
        transactionID: bought.transactionID, expectedCurrentRevisionID: bought.id,
        purchaseID: phone.key("purchase"),
        lines: [
          LedgerSplitLine(
            id: phone.key("l1"), amount: rest, categoryID: #require(bought.draft.categoryID),
            displayOrder: 0),
          LedgerSplitLine(
            id: phone.key("l2"), amount: phone.usd("1"), categoryID: food.id, displayOrder: 1),
        ], createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))

      let edits: [(name: String, changes: String?, asks: Bool)] = [
        ("same", nil, false),
        (
          "amount",
          """
          UPDATE INOUTCOME SET ZMONEY='15.00', IN_ZMONEY='15.00', AMOUNT_ACCOUNT=15.0,
            UTIME=1738900000000 WHERE uid='tx-expense';
          """, true
        ),
        (
          "date",
          """
          UPDATE INOUTCOME SET ZDATE='1738700000000', WDATE='2025-02-05', UTIME=1738900000000
            WHERE uid='tx-expense';
          """, true
        ),
        (
          "gone",
          SyntheticV19Backup.expense(
            "tx-later", amount: "2.00", day: "2025-02-07", at: 1_738_900_000_000)
            + "DELETE FROM INOUTCOME WHERE uid='tx-expense';", true
        ),
      ]
      for edit in edits {
        let new = try phone.importBackup(edit.name, changes: edit.changes)
        let outcome = try LedgerReimport.carryForward(from: old, to: new)
        let result = try new.readSnapshot()
        let listing = LedgerApplication.splitPurchaseListing(from: result)
        #expect(listing.unreadableGroupCount == 0, "\(edit.name)")
        let kept = try #require(listing.purchases.first, "\(edit.name)")
        #expect(kept.parentAmount == purchase.parentAmount, "\(edit.name)")
        #expect(kept.occurredAt == purchase.occurredAt, "\(edit.name)")
        #expect(
          outcome.reviewQueue.waitingIDs(in: result.transactions).isEmpty != edit.asks,
          "\(edit.name)")
      }
    }
  }

  @Test("a split that the phone's amount no longer fits asks each time that amount changes")
  func splitAndTwoPhoneChanges() throws {
    try withPhone { phone in
      let first = try phone.importBackup("old")
      let bought = try phone.entry("tx-expense", in: first.readSnapshot())
      let category = try #require(bought.draft.categoryID)
      let paid = bought.draft.effects[0].amount
      let rest = try CurrencyAmount(
        unitCode: "USD", amount: paid.amount.subtracting(ExactDecimal("1")))
      _ = try LedgerApplication(store: first).splitEntry(
        transactionID: bought.transactionID, expectedCurrentRevisionID: bought.id,
        purchaseID: phone.key("purchase"),
        lines: [
          LedgerSplitLine(
            id: phone.key("l1"), amount: rest, categoryID: category, displayOrder: 0),
          LedgerSplitLine(
            id: phone.key("l2"), amount: phone.usd("1"), categoryID: category, displayOrder: 1),
        ], createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      // First exactly what the first line costs, then something else.
      var store = first
      for (index, amount) in [rest.amount.description, "80.00"].enumerated() {
        let new = try phone.importBackup(
          "change\(index)",
          changes: """
            UPDATE INOUTCOME SET ZMONEY='\(amount)', IN_ZMONEY='\(amount)',
              AMOUNT_ACCOUNT=\(amount), UTIME=\(1_738_900_000_000 + index * 1000)
              WHERE uid='tx-expense';
            """)
        let outcome = try LedgerReimport.carryForward(from: store, to: new)
        let result = try new.readSnapshot()
        let kept = try #require(LedgerApplication.splitPurchaseListing(from: result).purchases.first)
        #expect(kept.parentAmount == paid && kept.lines[0].amount == rest, "\(amount)")
        #expect(outcome.summary.conflicts == 1, "\(amount)")
        #expect(!outcome.reviewQueue.waitingIDs(in: result.transactions).isEmpty, "\(amount)")
        store = new
      }
    }
  }

  @Test(
    "a split the phone files elsewhere or turns into income stays whole and asks",
    arguments: ["ctgUid='cat-food'", "DO_TYPE='0', ctgUid='cat-salary'"])
  func splitThenPhoneChangesWhatItWasFor(change: String) throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let before = try old.readSnapshot()
      let bought = try phone.entry("tx-expense", in: before)
      let snacks = try #require(bought.draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" }?.id)
      let paid = bought.draft.effects[0].amount
      _ = try LedgerApplication(store: old).splitEntry(
        transactionID: bought.transactionID, expectedCurrentRevisionID: bought.id,
        purchaseID: phone.key("purchase"),
        lines: [
          LedgerSplitLine(
            id: phone.key("l1"),
            amount: CurrencyAmount(
              unitCode: "USD", amount: paid.amount.subtracting(ExactDecimal("1"))),
            categoryID: snacks, displayOrder: 0),
          LedgerSplitLine(
            id: phone.key("l2"), amount: phone.usd("1"), categoryID: food, displayOrder: 1),
        ], createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      let new = try phone.importBackup(
        "new",
        changes: "UPDATE INOUTCOME SET \(change), UTIME=1738900000000 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let listing = LedgerApplication.splitPurchaseListing(from: result)
      #expect(listing.unreadableGroupCount == 0)
      #expect(listing.purchases.first?.parentAmount == paid)
      // The lines stay as they were filed here, so marking it reviewed keeps them.
      let names = Dictionary(uniqueKeysWithValues: result.categories.map { ($0.id, $0.name) })
      #expect(listing.purchases.first?.lines.map { names[$0.categoryID] } == ["Snacks", "Food"])
      #expect(outcome.summary.conflicts == 1)
      #expect(!outcome.reviewQueue.waitingIDs(in: result.transactions).isEmpty)
    }
  }

  @Test("the phone can delete an entry that only moved along with a merged category")
  func deletedAfterMerge() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let before = try old.readSnapshot()
      let snacks = try #require(phone.entry("tx-expense", in: before).draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" }?.id)
      try LedgerApplication(store: old).mergeCategory(
        snacks, into: food, createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.conflicts == 0 && outcome.summary.removedOnPhone == 1)
      #expect(try new.readSnapshot().transactions.count == before.transactions.count - 1)
    }
  }

  @Test("an entry whose category was cleared on the Mac isn't deleted without asking")
  func deletedAfterClearingTheCategory() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.edit(old, "tx-expense") {
        try LedgerTransactionDraft(
          effects: $0.effects, categoryID: nil, kind: $0.kind, occurredAt: $0.occurredAt,
          note: $0.note, roundingPolicy: $0.roundingPolicy, sourceLiterals: $0.sourceLiterals,
          origin: $0.origin)
      }
      // An update that changes nothing keeps the choice, and still knows it was made here.
      let same = try phone.importBackup("same")
      #expect(try LedgerReimport.carryForward(from: old, to: same).summary.editsKept == 1)
      #expect(try phone.entry("tx-expense", in: same.readSnapshot()).draft.categoryID == nil)
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: same, to: new)
      #expect(outcome.summary.conflicts == 1 && outcome.summary.removedOnPhone == 0)
      #expect(
        try outcome.reviewQueue.waitingIDs(in: new.readSnapshot().transactions).count == 1)
    }
  }

  @Test("a split repeat asks when the phone added the same one with another amount")
  func splitRepeatWithAnotherAmount() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let before = try old.readSnapshot()
      let rule = try #require(before.recurrenceRules.first)
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      let made = try #require(try app.generateOccurrences(rule, through: rule.start, createdAt: at).first)
      let rest = try rule.amount.amount.subtracting(ExactDecimal("1"))
      let food = try #require(before.categories.first { $0.name == "Food" }?.id)
      _ = try app.splitEntry(
        transactionID: made.transactionID, expectedCurrentRevisionID: made.id,
        purchaseID: phone.key("purchase"),
        lines: [
          LedgerSplitLine(
            id: phone.key("l1"), amount: CurrencyAmount(unitCode: "USD", amount: rest),
            categoryID: food, displayOrder: 0),
          LedgerSplitLine(
            id: phone.key("l2"), amount: phone.usd("1"), categoryID: food, displayOrder: 1),
        ], createdAt: at)
      let day = LedgerUpcoming.literal(for: rule.start)
      // The phone says exactly what the first line costs.
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense(
          "rule-1_\(day)_1", amount: rest.description, category: "cat-food", day: day,
          at: 1_741_000_000_000)
          + "UPDATE REPEATTRANSACTION SET NEXT_DATE=1743600000000 WHERE uid='rule-1';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      #expect(outcome.summary.repeatsJoined == 1 && outcome.summary.conflicts == 1)
      #expect(!outcome.reviewQueue.waitingIDs(in: result.transactions).isEmpty)
      #expect(
        LedgerApplication.splitPurchaseListing(from: result).purchases.first?.parentAmount
          == rule.amount)
    }
  }

  @Test("a merge is remembered when nothing was filed in the category")
  func mergedEmptyCategory() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let before = try old.readSnapshot()
      let bought = try phone.entry("tx-expense", in: before)
      let snacks = try #require(before.categories.first { $0.id == bought.draft.categoryID })
      let food = try #require(before.categories.first { $0.id == snacks.parentID })
      // Its entries are refiled one by one first, so that the merge itself moves only a budget.
      let filed = before.transactions.filter {
        $0.currentRevision.draft.reportCategoryID == snacks.id
      }.map(\.id)
      let other = try LedgerCategory(
        id: StableLedgerID.category(origin: phone.origin, localKey: phone.key("other")),
        name: "Other", kind: .expense, origin: phone.origin)
      try app.createCategory(other)
      let at = UTCInstant(epochMilliseconds: 1_738_800_000_000)
      _ = try app.applyBulkEdit(
        LedgerBulkEditPlan.make(.category(other.id), transactionIDs: filed, in: app.snapshot()),
        createdAt: at)
      try app.mergeCategory(snacks.id, into: food.id, createdAt: at)
      let new = try phone.importBackup(
        "new",
        changes: SyntheticV19Backup.expense("tx-new", amount: "3.10", note: "lunch") + """
          UPDATE INOUTCOME SET ctgUid=(SELECT ctgUid FROM INOUTCOME WHERE uid='tx-expense')
            WHERE uid='tx-new';
          """)
      _ = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let target = try phone.entry("tx-new", in: result).draft.categoryID
      #expect(result.categories.first { $0.id == target }?.name == food.name)
      #expect(result.categories.contains { $0.name == snacks.name && $0.isMergedAway })
    }
  }

  @Test("an entry the phone sets to 0 and back is still one entry")
  func zeroAndBack() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      try phone.edit(old, "tx-expense") { try $0.changing(note: "typed here") }
      let count = try old.readSnapshot().transactions.count
      var store = old
      let steps: [(name: String, changes: String?)] = [
        ("zero", "UPDATE INOUTCOME SET ZMONEY='0', IN_ZMONEY='0', AMOUNT_ACCOUNT=0, UTIME=1738900000000 WHERE uid='tx-expense';"),
        ("still", "UPDATE INOUTCOME SET ZMONEY='0', IN_ZMONEY='0', AMOUNT_ACCOUNT=0, UTIME=1738900000000 WHERE uid='tx-expense';"),
        ("back", "UPDATE INOUTCOME SET UTIME=1738900001000 WHERE uid='tx-expense';"),
      ]
      for step in steps {
        let new = try phone.importBackup(step.name, changes: step.changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new)
        let result = try new.readSnapshot()
        #expect(result.transactions.count == count, "\(step.name)")
        #expect(
          result.transactions.filter { $0.currentRevision.draft.note == "typed here" }.count == 1,
          "\(step.name)")
        #expect(outcome.summary.conflicts == (step.name == "zero" ? 1 : 0), "\(step.name)")
        store = new
      }
    }
  }

  @Test(
    "an entry kept here and typed again on the phone is pointed out", arguments: [false, true])
  func keptEntryTypedAgain(split: Bool) throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let entry = try phone.entry("tx-expense", in: old.readSnapshot())
      let amount = try #require(entry.draft.effects.first?.amount)
      if split {
        let one = try phone.usd("1")
        let rest = try CurrencyAmount(
          unitCode: "USD", amount: amount.amount.subtracting(one.amount))
        let category = try #require(entry.draft.categoryID)
        _ = try LedgerApplication(store: old).splitEntry(
          transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
          purchaseID: phone.key("purchase"),
          lines: [
            LedgerSplitLine(
              id: phone.key("l1"), amount: rest, categoryID: category, displayOrder: 0),
            LedgerSplitLine(
              id: phone.key("l2"), amount: one, categoryID: category, displayOrder: 1),
          ], createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      } else {
        try phone.edit(old, "tx-expense") { try $0.changing(note: "typed here") }
      }
      let gone = "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';"
      let again =
        gone + SyntheticV19Backup.expense("tx-again", amount: amount.amount.description)
        + """
        UPDATE INOUTCOME SET (ZDATE, WDATE, assetUid) =
          (SELECT ZDATE, WDATE, assetUid FROM INOUTCOME WHERE uid='tx-expense')
          WHERE uid='tx-again';
        """
      if split {
        // The phone still has the first one, so another like it is just another one.
        let both = try phone.importBackup("both", changes: String(again.dropFirst(gone.count)))
        #expect(
          try LedgerReimport.carryForward(from: old, to: both).summary.possibleDuplicates == 0)
      }
      let without = try phone.importBackup("without", changes: gone)
      #expect(
        try LedgerReimport.carryForward(from: old, to: without).summary.possibleDuplicates == 0)
      // In the same update as the deletion, and in a later one.
      for store in [old, without] {
        let new = try phone.importBackup(store === old ? "together" : "later", changes: again)
        let outcome = try LedgerReimport.carryForward(from: store, to: new)
        let result = try new.readSnapshot()
        #expect(outcome.summary.possibleDuplicates == 1)
        #expect(
          outcome.reviewQueue.waitingIDs(in: result.transactions)
            .contains(try phone.entry("tx-again", in: result).transactionID))
      }
    }
  }

  @Test("undo checks the first imported version across a merge", arguments: [false, true])
  func undoImportedEntry(withRefund: Bool) throws {
    try withPhone { phone in
      let store = try phone.importBackup("old")
      let app = LedgerApplication(store: store)
      let original = try app.snapshot()
      let paid = try phone.entry("tx-expense", in: original)
      let snacks = try #require(paid.draft.categoryID)
      let food = try #require(original.categories.first { $0.name == "Food" })
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      if withRefund {
        _ = try app.createTransaction(
          idempotencyKey: phone.key("refund"),
          draft: .refund(
            phone.usd("1"), into: paid.draft.effects[0].accountID, categoryID: snacks,
            of: paid.transactionID, occurredAt: paid.draft.occurredAt, origin: phone.origin),
          createdAt: at)
      }
      // Capture the addition while the expense still has its import markers.
      let withoutExpense = LedgerStore.LedgerReadSnapshot(
        accounts: original.accounts,
        transactions: original.transactions.filter { $0.id != paid.transactionID },
        revisionHistory: original.revisionHistory.filter { $0.transactionID != paid.transactionID },
        undisplayedImportedEventCount: 0, categories: original.categories)
      let added = try #require(try LedgerEntryChange.between(withoutExpense, app.snapshot()))
      #expect(added.entries.count == (withRefund ? 2 : 1))
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      for change in [added, added.reversed, added] {
        try app.undo(change, createdAt: at)
        let snapshot = try app.snapshot()
        for entry in change.entries {
          let revision = try #require(snapshot.transactions.first {
            $0.id == entry.transactionID
          }?.currentRevision)
          #expect(revision.lifecycle == (entry.before == nil ? .tombstoned : .active))
          #expect(revision.draft.reportCategoryID == food.id)
          #expect(!revision.draft.sourceLiterals.contains { $0.field.hasPrefix("import.") })
          if entry.transactionID == paid.transactionID {
            #expect(revision.draft.mergeDestination == food.id)
          } else {
            #expect(revision.draft.refundedTransactionID == paid.transactionID)
            #expect(revision.draft.mergeDestination == nil)
          }
        }
      }
    }
  }

  @Test("undo a split and restore a deleted import through two merges")
  func undoImportedSplitAndRestore() throws {
    try withPhone { phone in
      let store = try phone.importBackup(
        "old", changes: SyntheticV19Backup.expense("other", amount: "4"))
      let app = LedgerApplication(store: store)
      let before = try app.snapshot()
      let paid = try phone.entry("tx-expense", in: before)
      let other = try phone.entry("other", in: before)
      let snacks = try #require(paid.draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" })
      let treats = try LedgerCategory(
        id: phone.key("treats"), name: "Treats", kind: .expense, origin: phone.origin)
      try app.createCategory(treats)
      try phone.split(paid, in: store)
      let split = try app.snapshot()
      let purchase = try #require(try LedgerEntryChange.between(before, split))
      try phone.delete(store, "other")
      let closed = try app.snapshot()
      let deletion = try #require(try LedgerEntryChange.between(split, closed))
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      let merged = try app.snapshot()
      try app.reopenTransactions([other.transactionID], createdAt: at)
      let restore = try #require(try LedgerEntryChange.between(merged, app.snapshot()))
      try app.mergeCategory(food.id, into: treats.id, createdAt: at)
      for change in [restore, restore.reversed, restore, deletion, deletion.reversed, deletion] {
        try app.undo(change, createdAt: at)
        let current = try phone.entry("other", in: app.snapshot())
        #expect(current.lifecycle == (change.entries.first?.before == nil ? .tombstoned : .active))
        #expect(current.draft.categoryID == treats.id && current.draft.mergeDestination == treats.id)
      }
      for change in [purchase, purchase.reversed, purchase] {
        try app.undo(change, createdAt: at)
        let current = try phone.entry("tx-expense", in: app.snapshot())
        #expect(current.draft.mergeDestination == treats.id)
        let purchases = try app.splitPurchases()
        if change == purchase {
          #expect(purchases.isEmpty)
          #expect(current.draft.effects == paid.draft.effects)
        } else {
          #expect(purchases.first?.lines.map(\.categoryID) == [treats.id, treats.id])
          #expect(purchases.first?.parentAmount == paid.draft.effects[0].amount)
        }
      }
      try app.undo(purchase.reversed, createdAt: at)
      let restored = try #require(try app.splitPurchases().first)
      let home = try LedgerCategory(
        id: phone.key("home"), name: "Home", kind: .expense, origin: phone.origin)
      try app.createCategory(home)
      let first = restored.lines[0]
      let moved = try LedgerSplitLine(id: first.id, amount: first.amount, categoryID: home.id)
      _ = try app.editSplit(
        LedgerSplitDraft(
          id: restored.id, accountID: restored.accountID, parentAmount: restored.parentAmount,
          lines: [moved, restored.lines[1]], occurredAt: restored.occurredAt,
          note: restored.note, origin: restored.origin), createdAt: at)
      let edited = try phone.entry("tx-expense", in: app.snapshot())
      #expect(edited.draft.categoryID == home.id && edited.draft.mergeDestination == nil)
    }
  }

  @Test("a manual move drops the merge mark and undo puts it back", arguments: [false, true])
  func moveAfterMerge(bulk: Bool) throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let original = try app.snapshot()
      let entry = try phone.entry("tx-expense", in: original)
      let snacks = try #require(entry.draft.categoryID)
      let food = try #require(original.categories.first { $0.name == "Food" })
      let treats = try LedgerCategory(
        id: phone.key("treats"), name: "Treats", kind: .expense, origin: phone.origin)
      try app.createCategory(treats)
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      let merged = try app.snapshot()
      let paid = try phone.entry("tx-expense", in: merged)
      if bulk {
        _ = try app.applyBulkEdit(
          LedgerBulkEditPlan.make(.category(treats.id), transactionIDs: [paid.transactionID], in: merged),
          createdAt: at)
      } else {
        var edit = LedgerEntryEdit(paid.draft)
        edit.categoryID = treats.id
        _ = try app.editEntry(
          transactionID: paid.transactionID, expectedCurrentRevisionID: paid.id, to: edit, createdAt: at)
      }
      let moved = try app.snapshot()
      #expect(try phone.entry("tx-expense", in: moved).draft.mergeDestination == nil)
      let change = try #require(try LedgerEntryChange.between(merged, moved))
      try app.undo(change, createdAt: at)
      #expect(try phone.entry("tx-expense", in: app.snapshot()).draft == paid.draft)
      try app.undo(change.reversed, createdAt: at)
      #expect(try phone.entry("tx-expense", in: app.snapshot()).draft.mergeDestination == nil)
      try app.mergeCategory(food.id, into: treats.id, createdAt: at)
      let same = try phone.importBackup("same")
      _ = try LedgerReimport.carryForward(from: old, to: same)
      let kept = try phone.entry("tx-expense", in: same.readSnapshot())
      #expect(kept.draft.categoryID == treats.id && kept.draft.mergeDestination == nil)
      let gone = try phone.importBackup(
        "gone", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: same, to: gone)
      #expect(outcome.summary.removedOnPhone == 0 && outcome.summary.conflicts == 1)
      let result = try gone.readSnapshot()
      #expect(outcome.reviewQueue.waitingIDs(in: result.transactions) == [kept.transactionID])
    }
  }

  @Test("a plain merge follows a new phone category without asking")
  func phoneRefilesAfterMerge() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let before = try app.snapshot()
      let snacks = try #require(phone.entry("tx-expense", in: before).draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" })
      try app.mergeCategory(
        snacks, into: food.id, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      let changes = """
        INSERT INTO ZCATEGORY (uid, NAME, TYPE, STATUS, pUid, C_IS_DEL)
          VALUES ('cat-home', 'Home', 1, 0, '0', 0);
        UPDATE INOUTCOME SET ctgUid='cat-home' WHERE uid='tx-expense';
        """
      let new = try phone.importBackup("new", changes: changes)
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      let result = try new.readSnapshot()
      let current = try phone.entry("tx-expense", in: result)
      #expect(result.categories.first { $0.id == current.draft.categoryID }?.name == "Home")
      #expect(current.draft.mergeDestination == nil)
      #expect(outcome.summary.conflicts == 0 && outcome.summary.editsKept == 0)
    }
  }

  @Test("a restored category ends its old merge even if both categories later go to the same place")
  func restoredMergeSource() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let before = try app.snapshot()
      let paid = try phone.entry("tx-expense", in: before)
      let snacks = try #require(before.categories.first { $0.id == paid.draft.categoryID })
      let food = try #require(before.categories.first { $0.name == "Food" })
      let treats = try LedgerCategory(
        id: phone.key("treats"), name: "Treats", kind: .expense, origin: phone.origin)
      try app.createCategory(treats)
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      try app.mergeCategory(snacks.id, into: food.id, createdAt: at)
      try app.updateCategory(snacks)
      try app.mergeCategory(snacks.id, into: treats.id, createdAt: at)
      try app.mergeCategory(food.id, into: treats.id, createdAt: at)
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.removedOnPhone == 0 && outcome.summary.conflicts == 1)
      let result = try new.readSnapshot()
      #expect(outcome.reviewQueue.waitingIDs(in: result.transactions) == [paid.transactionID])
    }
  }

  @Test("a reverted move keeps tags and merge history through a package")
  func importedMergePackage() throws {
    try withPhone([Move(from: .android, to: .android)]) { phone in
      let store = try phone.importBackup("old")
      let app = LedgerApplication(store: store)
      let tag = try LedgerTag(
        id: StableLedgerID.tag(origin: phone.origin, localKey: phone.key("trip")), name: "Trip",
        origin: phone.origin)
      try app.createTag(tag)
      try phone.edit(store, "tx-expense", tags: LedgerTagLinks([tag.id])) { $0 }
      let before = try app.snapshot()
      let paid = try phone.entry("tx-expense", in: before)
      let snacks = try #require(paid.draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" })
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      let receipt = try app.applyBulkEdit(
        LedgerBulkEditPlan.make(.category(nil), transactionIDs: [paid.transactionID], in: before),
        createdAt: at)
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      try app.revertBulkEdit(receipt, createdAt: at)
      let merged = try app.snapshot()
      let current = try phone.entry("tx-expense", in: merged)
      #expect(current.draft.categoryID == food.id && current.draft.mergeDestination == food.id)
      #expect(merged.tags(forRevision: current.id).tagIDs == [tag.id])
      let found = try app.search(.init(textContains: "food #trip"))
      #expect(found.map(\.id) == [paid.transactionID])
      for word in ["category.mergedInto", food.id] {
        #expect(try app.search(.init(textContains: word)).isEmpty)
      }
      let csv = LedgerCSVExport.data(
        found, names: .init(categories: merged.categories, tags: [tag.id: tag.name]),
        revisionTags: merged.revisionTags)
      let text = String(decoding: csv, as: UTF8.self)
      #expect(text.contains("Food") && text.contains("Trip"))
      #expect(!text.contains("category.mergedInto") && !text.contains(food.id))

      let exported = try app.exportPackage()
      let url = phone.url("restored")
      let destination = try LedgerStoreLifecycle.create(at: url).store
      try LedgerApplication(store: destination).importPackage(
        manifest: exported.manifest, payload: exported.payload)
      let reopened = try LedgerStore.openForMutation(at: url)
      let restored = try reopened.readSnapshot()
      #expect(restored.revisionHistory == merged.revisionHistory)
      #expect(restored.revisionTags == merged.revisionTags)
      #expect(try reopened.semanticChecksum() == store.semanticChecksum())
      #expect(try LedgerApplication(store: reopened).exportPackage().payload == exported.payload)
    }
  }

  @Test("a manual move before a merge still counts as an edit after another update")
  func movedBeforeMerge() throws {
    try withPhone { phone in
      let old = try phone.importBackup("old")
      let app = LedgerApplication(store: old)
      let snapshot = try old.readSnapshot()
      let entry = try phone.entry("tx-expense", in: snapshot)
      let snacks = try #require(entry.draft.categoryID)
      let food = try #require(snapshot.categories.first { $0.name == "Food" })
      var edit = LedgerEntryEdit(entry.draft)
      edit.categoryID = food.id
      let at = UTCInstant(epochMilliseconds: 1_738_800_000_000)
      _ = try app.editEntry(
        transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id, to: edit,
        createdAt: at)
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      let same = try phone.importBackup("same")
      _ = try LedgerReimport.carryForward(from: old, to: same)
      let kept = try phone.entry("tx-expense", in: same.readSnapshot())
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: same, to: new)
      let result = try new.readSnapshot()
      #expect(outcome.summary.removedOnPhone == 0 && outcome.summary.conflicts == 1)
      #expect(outcome.reviewQueue.waitingIDs(in: result.transactions) == [kept.transactionID])
      #expect(result.transactions.first { $0.id == kept.transactionID }?.currentRevision.draft.categoryID
        == kept.draft.categoryID)
    }
  }

  @Test("only the automatic move lets the phone delete an entry after another update")
  func bulkMoveAndMerge() throws {
    try withPhone { phone in
      let extra = SyntheticV19Backup.expense("manual", amount: "3")
      let old = try phone.importBackup("old", changes: extra)
      let app = LedgerApplication(store: old)
      let snapshot = try old.readSnapshot()
      let manual = try phone.entry("manual", in: snapshot)
      let snacks = try #require(manual.draft.categoryID)
      let food = try #require(snapshot.categories.first { $0.name == "Food" })
      let at = UTCInstant(epochMilliseconds: 1_738_800_000_000)
      _ = try app.applyBulkEdit(
        LedgerBulkEditPlan.make(.category(food.id), transactionIDs: [manual.transactionID], in: snapshot),
        createdAt: at)
      try app.mergeCategory(snacks, into: food.id, createdAt: at)
      let same = try phone.importBackup("same", changes: extra)
      _ = try LedgerReimport.carryForward(from: old, to: same)
      let moved = try phone.entry("manual", in: same.readSnapshot())
      let new = try phone.importBackup(
        "new", changes: "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';")
      let outcome = try LedgerReimport.carryForward(from: same, to: new)
      let result = try new.readSnapshot()
      #expect(outcome.summary.removedOnPhone == 1 && outcome.summary.conflicts == 1)
      #expect(outcome.reviewQueue.waitingIDs(in: result.transactions) == [moved.transactionID])
    }
  }

  @Test("a phone entry follows a merge even after the destination was closed")
  func closedMergeTarget() throws {
    try withPhone { phone in
      var store = try phone.importBackup("old")
      let app = LedgerApplication(store: store)
      let before = try store.readSnapshot()
      let snacks = try #require(phone.entry("tx-expense", in: before).draft.categoryID)
      let food = try #require(before.categories.first { $0.name == "Food" })
      try app.mergeCategory(
        snacks, into: food.id, createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
      try app.tombstoneCategory(food.id)
      for name in ["new", "again"] {
        let new = try phone.importBackup(
          name, changes: SyntheticV19Backup.expense("tx-new", amount: "3"))
        _ = try LedgerReimport.carryForward(from: store, to: new)
        let result = try new.readSnapshot()
        let target = try #require(result.categories.first { $0.name == "Food" })
        #expect(target.lifecycle == .tombstoned)
        #expect(result.categories.contains { $0.isMergedAway && $0.parentID == target.id })
        #expect(try phone.entry("tx-new", in: result).draft.categoryID == target.id)
        store = new
      }
    }
  }

  @Test("a phone account reopened for new entries counts once")
  func reopenedAccountCounts() throws {
    try withPhone { phone in
      var store = try phone.importBackup("old")
      let wallet = try #require(try store.readSnapshot().accounts.first { $0.name == "Wallet" })
      try LedgerApplication(store: store).tombstoneAccount(wallet.id)
      let changes = SyntheticV19Backup.expense("one", amount: "1")
        + SyntheticV19Backup.expense("two", amount: "2")
      for name in ["new", "again"] {
        let new = try phone.importBackup(name, changes: changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new)
        #expect(outcome.summary.accountMarksChanged == (name == "new" ? 1 : 0))
        let result = try new.readSnapshot()
        #expect(result.accounts.first { $0.name == "Wallet" }?.lifecycle == .active)
        store = new
      }
    }
  }

  @Test("the phone still has an edited entry whose amount became zero")
  func zeroIsNotADuplicate() throws {
    try withPhone { phone in
      var store = try phone.importBackup("old")
      try phone.edit(store, "tx-expense") { try $0.changing(note: "kept") }
      var changes = """
        UPDATE INOUTCOME SET ZMONEY='0', IN_ZMONEY='0', AMOUNT_ACCOUNT=0 WHERE uid='tx-expense';
        """
      for name in ["new", "again"] {
        changes += SyntheticV19Backup.expense(
          name, amount: "12.50", day: "2025-02-03", at: 1_738_547_260_000)
        let new = try phone.importBackup(name, changes: changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new)
        #expect(outcome.summary.possibleDuplicates == 0)
        #expect(outcome.summary.macEntriesKept == 0 && outcome.summary.editsKept == 1)
        #expect(outcome.summary.conflicts == (name == "new" ? 1 : 0))
        let result = try new.readSnapshot()
        #expect(result.transactions.contains { $0.currentRevision.draft.note == "kept" })
        store = new
      }
    }
  }

  @Test("a separator in a phone ID survives a missing entry and its return")
  func phoneKeyWithSeparator() throws {
    try withPhone { phone in
      let uid = "tx\u{1F}inside"
      let changes = SyntheticV19Backup.expense(uid, amount: "7")
      let old = try phone.importBackup("old", changes: changes)
      try phone.edit(old, uid) { try $0.changing(note: "mine") }
      let missing = try phone.importBackup("missing")
      let first = try LedgerReimport.carryForward(from: old, to: missing)
      #expect(first.summary.conflicts == 1)
      let back = try phone.importBackup("back", changes: changes)
      let second = try LedgerReimport.carryForward(from: missing, to: back)
      #expect(second.summary.newEntries == 0 && second.summary.possibleDuplicates == 0)
      let result = try back.readSnapshot()
      #expect(try phone.entry(uid, in: result).draft.note == "mine")
      #expect(try result.transactions.count == old.readSnapshot().transactions.count)
    }
  }

  @Test("a split repeat follows its merged category and asks only for a different day",
    arguments: [false, true])
  func splitRepeatAfterMerge(differentDay: Bool) throws {
    try withPhone { phone in
      let setup = "UPDATE REPEATTRANSACTION SET ctgUid='cat-snacks' WHERE uid='rule-1';"
      var store = try phone.importBackup("old", changes: setup)
      let app = LedgerApplication(store: store)
      let before = try store.readSnapshot()
      let food = try #require(before.categories.first { $0.name == "Food" })
      let at = UTCInstant(epochMilliseconds: 1_741_100_000_000)
      if !differentDay {
        let snacks = try #require(before.categories.first { $0.name == "Snacks" })
        try app.mergeCategory(snacks.id, into: food.id, createdAt: at)
      }
      let rule = try #require(try store.readSnapshot().recurrenceRules.first)
      let made = try #require(try app.generateOccurrences(rule, through: rule.start, createdAt: at).first)
      try phone.split(made, in: store)
      let day = LedgerUpcoming.literal(for: rule.start)
      let uid = "rule-1_\(day)_1"
      let when = made.draft.occurredAt.instant.epochMilliseconds + (differentDay ? 86_400_000 : 0)
      let date = try LedgerSchedule.addingDays(differentDay ? 1 : 0, to: rule.start)
      let changes = setup + SyntheticV19Backup.expense(
        uid, amount: "9.99", day: LedgerUpcoming.literal(for: date), at: when)
      var queue = LedgerReviewQueue()
      for name in ["new", "again"] {
        let new = try phone.importBackup(name, changes: changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new, waitingForReview: queue)
        let result = try new.readSnapshot()
        let first = try phone.entry(uid, in: result)
        #expect(outcome.summary.repeatsJoined == (name == "new" ? 1 : 0))
        #expect(outcome.summary.conflicts == (differentDay && name == "new" ? 1 : 0))
        #expect(first.draft.occurredAt.localDay == rule.start)
        #expect(result.categories.first { $0.id == first.draft.categoryID }?.name
          == (differentDay ? "Snacks" : "Food"))
        #expect(LedgerApplication.splitPurchaseListing(from: result).purchases.first?.parentAmount
          == rule.amount)
        queue = outcome.reviewQueue
        #expect(queue.waitingIDs(in: result.transactions).contains(first.transactionID) == differentDay)
        store = new
      }
    }
  }

  @Test("clearing a rule's category applies to an occurrence both sides made")
  func repeatWithClearedCategory() throws {
    try withPhone { phone in
      var store = try phone.importBackup("old")
      let app = LedgerApplication(store: store)
      let rule = try #require(try store.readSnapshot().recurrenceRules.first)
      let cleared = try LedgerRecurrenceRule(
        id: rule.id, origin: rule.origin, accountID: rule.accountID, categoryID: nil,
        kind: rule.kind, amount: rule.amount, frequency: rule.frequency, interval: rule.interval,
        dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone, start: rule.start, until: rule.until,
        paused: rule.paused, skippedDates: rule.skippedDates, lifecycle: rule.lifecycle)
      try app.updateRecurrence(cleared, scope: .thisAndFuture)
      _ = try app.generateOccurrences(
        cleared, through: rule.start, createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
      let day = LedgerUpcoming.literal(for: rule.start)
      let uid = "rule-1_\(day)_1"
      let changes = SyntheticV19Backup.expense(
        uid, amount: "9.99", category: "cat-food", day: day, at: 1_741_000_000_000)
      var queue = LedgerReviewQueue()
      for name in ["new", "again"] {
        let new = try phone.importBackup(name, changes: changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new, waitingForReview: queue)
        let result = try new.readSnapshot()
        let entry = try phone.entry(uid, in: result)
        #expect(entry.draft.categoryID == nil)
        #expect(outcome.summary.conflicts == (name == "new" ? 1 : 0))
        queue = outcome.reviewQueue
        #expect(queue.waitingIDs(in: result.transactions) == [entry.transactionID])
        store = new
      }
    }
  }

  @Test("a split matches only the whole payment and leaves separate expenses to match",
    arguments: [false, true])
  func splitDuplicates(phoneKeptOriginal: Bool) throws {
    try withPhone { phone in
      var store = try phone.importBackup("old")
      let entry = try phone.entry("tx-expense", in: store.readSnapshot())
      try phone.split(entry, in: store)
      let separate = try phone.addExpense(
        to: store, amount: "11.50", day: 3, note: "separate", key: "separate")
      var changes = phoneKeptOriginal ? "" : "UPDATE INOUTCOME SET IS_DEL=1 WHERE uid='tx-expense';"
      for amount in ["1", "11.50", "12.50"] {
        changes += SyntheticV19Backup.expense(
          "new-\(amount)", amount: amount, day: "2025-02-03", at: 1_738_547_260_000)
      }
      var queue = LedgerReviewQueue()
      for name in ["new", "again"] {
        let new = try phone.importBackup(name, changes: changes)
        let outcome = try LedgerReimport.carryForward(from: store, to: new, waitingForReview: queue)
        let result = try new.readSnapshot()
        queue = outcome.reviewQueue
        let waiting = queue.waitingIDs(in: result.transactions)
        let expected = phoneKeptOriginal ? 1 : 2
        #expect(outcome.summary.possibleDuplicates == (name == "again" ? 0 : expected))
        #expect(waiting.contains(separate.transactionID))
        let extra = try phone.entry("new-1", in: result)
        let total = try phone.entry("new-12.50", in: result)
        #expect(!waiting.contains(extra.transactionID))
        #expect(waiting.contains(total.transactionID) == !phoneKeptOriginal)
        store = new
      }
    }
  }

  @Test("a ledger started on the Mac takes in a phone backup and keeps all its own")
  func macLedgerTakesABackup() throws {
    try withPhone { phone in
      let old = try LedgerStoreLifecycle.create(at: phone.url("mine")).store
      let account = try LedgerAccount(
        id: StableLedgerID.account(origin: phone.origin, localKey: phone.key("acct")),
        name: "Savings", currencyUnit: "USD", origin: phone.origin)
      try LedgerApplication(store: old).createAccount(account)
      try phone.addExpense(to: old, amount: "2", day: 4, note: nil, key: "a", account: account.id)
      let new = try phone.importBackup("new")
      let count = try new.readSnapshot().transactions.count
      let outcome = try LedgerReimport.carryForward(from: old, to: new)
      #expect(outcome.summary.newEntries == count)
      #expect(outcome.summary.macEntriesKept == 1)
      #expect(try new.readSnapshot().transactions.count == count + 1)
      #expect(try new.readSnapshot().accounts.count == 3)
    }
  }
}

// MARK: - Helpers

private enum Maker { case android, iPhone }

/// The phone the ledger was first imported from, and the one its later backups come from.
private struct Move {
  let from: Maker
  let to: Maker

  /// Every test runs on one Android phone and for a move from it to an iPhone. The other two
  /// take as long again, so one test checks them; LEDGER_ATLAS_ALL_PHONES=1 runs
  /// every test on all four.
  static let all =
    [Move(from: .android, to: .android), Move(from: .android, to: .iPhone)]
    + (ProcessInfo.processInfo.environment["LEDGER_ATLAS_ALL_PHONES"] == nil
      ? [] : [Move(from: .iPhone, to: .iPhone), Move(from: .iPhone, to: .android)])
}

/// One synthetic phone and the ledgers imported from its backups.
private struct Phone {
  let directory: URL
  let origin: LedgerOrigin
  var move = Move(from: .android, to: .android)
  let png = Data(
    [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<64).map { UInt8($0) })

  func url(_ name: String) -> URL { directory.appendingPathComponent("\(name).sqlite") }

  func key(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func usd(_ amount: String) throws -> CurrencyAmount {
    try CurrencyAmount(unitCode: "USD", amount: ExactDecimal(amount))
  }

  func importBackup(
    _ name: String, changes: String? = nil, zone: String? = nil, settled: Bool = false
  ) throws -> LedgerStore {
    let backup = directory.appendingPathComponent("\(name).mmbak")
    // The first backup comes from the first phone, every later one from the second.
    if name == "old" ? move.from == .iPhone : move.to == .iPhone {
      try SyntheticIPhoneBackup.write(to: backup, marker: name, androidChanges: changes)
    } else {
      try SyntheticV19Backup.write(to: backup, marker: name, changes: changes)
    }
    let workspace = ImportWorkspace()
    let preparation = try workspace.prepare(
      .init(
        sourceURL: backup,
        stagingDatabaseURL: directory.appendingPathComponent("\(name)-stage.sqlite"),
        canonicalDatabaseURL: url(name),
        sourceTimeZone: zone.map { try SourceTimeZone(ianaIdentifier: $0) }
          ?? SourceTimeZone(fixedOffsetSeconds: 19_800),
        zoneIsSettled: settled))
    let handle = try #require(preparation.preparedHandle)
    _ = try workspace.commit(handle, approval: workspace.approve(handle))
    return try LedgerStore.openForMutation(at: url(name))
  }

  /// The current version of a phone entry, found by the phone's own identifier.
  func entry(_ uid: String, in snapshot: LedgerStore.LedgerReadSnapshot) throws
    -> LedgerTransactionRevision
  {
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
    where name.hasSuffix(".sqlite") && !name.contains("-stage") {
      guard let store = try? LedgerStore.openReadOnly(at: directory.appendingPathComponent(name))
      else { continue }
      let events = try store.importedSource().events
      for transaction in snapshot.transactions {
        let first = snapshot.revisionHistory.first {
          $0.transactionID == transaction.id && $0.revision == 1
        }
        if let event = first?.draft.sourceLiterals.first(where: { $0.field == "import.eventID" }),
          events[event.literal]?.key == "uid\u{0}" + uid
        {
          return transaction.currentRevision
        }
      }
    }
    throw SyntheticV19BackupError.sqlite
  }

  @discardableResult
  func addExpense(
    to store: LedgerStore, amount: String, day: Int, note: String?, key name: String,
    account: String? = nil
  ) throws -> LedgerTransactionRevision {
    let wallet = try account ?? store.readSnapshot().accounts.first { $0.name == "Wallet" }?.id
    return try LedgerApplication(store: store).createTransaction(
      idempotencyKey: key(name),
      draft: LedgerTransactionDraft(
        effects: [
          LedgerTransactionEffect(
            accountID: #require(wallet), direction: .decrease, amount: usd(amount))
        ], categoryID: nil, kind: .expense,
        occurredAt: SourceTemporal(
          startOf: SourceLocalDate(year: 2025, month: 2, day: day),
          in: SourceTimeZone(fixedOffsetSeconds: 19_800)), note: note, origin: origin),
      createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
  }

  func split(_ entry: LedgerTransactionRevision, in store: LedgerStore) throws {
    let category = try #require(entry.draft.categoryID)
    let rest = try entry.draft.effects[0].amount.amount.subtracting(ExactDecimal("1"))
    _ = try LedgerApplication(store: store).splitEntry(
      transactionID: entry.transactionID, expectedCurrentRevisionID: entry.id,
      purchaseID: key("purchase"),
      lines: [
        LedgerSplitLine(
          id: key("first"), amount: CurrencyAmount(unitCode: "USD", amount: rest),
          categoryID: category, displayOrder: 0),
        LedgerSplitLine(id: key("second"), amount: usd("1"), categoryID: category, displayOrder: 1),
      ], createdAt: UTCInstant(epochMilliseconds: 1_741_100_000_000))
  }

  /// The ID `store` gives a phone rule, which depends on the kind of phone.
  func ruleID(_ uid: String, in store: LedgerStore) throws -> String {
    try MoneyManagerV19Vocabulary.recurrenceRuleID(
      profileID: #require(store.importedSource().profileID), sourceRuleUID: uid)
  }

  func edit(
    _ store: LedgerStore, _ uid: String, tags: LedgerTagLinks? = nil,
    _ change: (LedgerTransactionDraft) throws -> LedgerTransactionDraft
  ) throws {
    let current = try entry(uid, in: store.readSnapshot())
    _ = try LedgerApplication(store: store).correctTransaction(
      transactionID: current.transactionID, expectedCurrentRevisionID: current.id,
      draft: change(current.draft).withoutImportMarkers(),
      createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000), tags: tags)
  }

  func delete(_ store: LedgerStore, _ uid: String) throws {
    let current = try entry(uid, in: store.readSnapshot())
    _ = try LedgerApplication(store: store).tombstoneTransaction(
      transactionID: current.transactionID, expectedCurrentRevisionID: current.id,
      createdAt: UTCInstant(epochMilliseconds: 1_738_800_000_000))
  }

  /// What the person sees of every entry, without IDs, which differ from backup to backup.
  func shown(_ snapshot: LedgerStore.LedgerReadSnapshot) -> [String] {
    let names = Dictionary(
      uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0.name) }
        + snapshot.categories.map { ($0.id, $0.name) })
    return snapshot.transactions.map {
      let draft = $0.currentRevision.draft
      let effects = draft.effects.map {
        "\(names[$0.accountID] ?? "?") \($0.direction) \($0.amount.amount.description)"
      }.sorted()
      return "\($0.currentRevision.lifecycle) \(draft.kind) \(effects)"
        + " \(draft.categoryID.flatMap { names[$0] } ?? "")"
        + " \(draft.occurredAt.localDay) \(draft.note ?? "")"
    }.sorted()
  }
}

/// Runs `body` for each kind of phone and for a person who changed from one kind to the other.
private func withPhone(
  _ moves: [Move] = Move.all, _ body: (Phone) throws -> Void
) throws {
  for move in moves {
    // SQLite refuses a path through a symlink, and macOS puts temporary files behind one.
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    do {
      try body(Phone(directory: directory, origin: .macNative(), move: move))
    } catch {
      Issue.record(error, "from \(move.from) to \(move.to)")
    }
  }
}

extension LedgerTransactionDraft {
  fileprivate var mergeDestination: String? {
    sourceLiterals.first { $0.field == "category.mergedInto" }?.literal
  }

  fileprivate func changing(
    amount: String? = nil, note: String?? = nil, occurredAt: SourceTemporal? = nil
  ) throws -> LedgerTransactionDraft {
    try LedgerTransactionDraft(
      effects: effects.map {
        try LedgerTransactionEffect(
          accountID: $0.accountID, direction: $0.direction,
          amount: amount.map {
            try CurrencyAmount(unitCode: "USD", amount: ExactDecimal($0))
          } ?? $0.amount)
      }, categoryID: categoryID, kind: kind, occurredAt: occurredAt ?? self.occurredAt,
      note: note ?? self.note,
      roundingPolicy: roundingPolicy, sourceLiterals: sourceLiterals, origin: origin)
  }

  fileprivate func withoutImportMarkers() throws -> LedgerTransactionDraft {
    try LedgerTransactionDraft(
      effects: effects, categoryID: categoryID, kind: kind, occurredAt: occurredAt, note: note,
      roundingPolicy: roundingPolicy,
      sourceLiterals: sourceLiterals.filter { !$0.field.hasPrefix("import.") }, origin: origin)
  }
}

extension LedgerReimport {
  fileprivate static func marking(
    _ account: LedgerAccount, with marks: LedgerImportedSource.AccountMarks
  ) throws -> LedgerAccount {
    try LedgerAccount(
      id: account.id, name: account.name, currencyUnit: account.currencyUnit,
      origin: account.origin, lifecycle: marks.lifecycle, groupID: account.groupID,
      displayOrder: account.displayOrder, hidden: marks.hidden,
      includeInTotals: marks.includeInTotals, variant: account.variant)
  }

  fileprivate static func account(_ account: LedgerAccount, named name: String, hidden: Bool) throws
    -> LedgerAccount
  {
    try LedgerAccount(
      id: account.id, name: name, currencyUnit: account.currencyUnit, origin: account.origin,
      lifecycle: account.lifecycle, groupID: account.groupID, displayOrder: account.displayOrder,
      hidden: hidden, includeInTotals: account.includeInTotals, variant: account.variant)
  }
}
