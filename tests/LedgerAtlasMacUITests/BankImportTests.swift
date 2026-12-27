import Foundation
import LedgerCore
import LedgerStore
import Testing

@testable import LedgerAtlasMacUI

/// #174: what the bank import sheet shows and adds.
@MainActor
struct BankImportTests {
  private let origin = try! LedgerOrigin.macNative()
  private func key(_ digit: String) -> String { String(repeating: digit, count: 64) }

  private func account(_ digit: String, _ name: String, unit: String = "INR") throws -> LedgerAccount {
    try LedgerAccount(
      id: StableLedgerID.account(origin: origin, localKey: key(digit)), name: name,
      currencyUnit: unit, origin: origin)
  }

  private func category(_ digit: String, _ name: String, _ kind: LedgerCategoryKind) throws
    -> LedgerCategory
  {
    try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: key(digit)), name: name, kind: kind,
      origin: origin)
  }

  private let statement = """
    Date,Description,Debit,Credit,Balance
    03/04/2026,SHOP,120.50,,900.00
    04/04/2026,SHOP,80,,820.00
    15/04/2026,PAY,,5000,5820.00
    Total,,200.50,5000,
    """

  private func file(_ text: String) throws -> LedgerBankFile {
    try LedgerBankFile(data: Data(text.utf8))
  }

  private func make(
    _ text: String, accounts: [LedgerAccount], categories: [LedgerCategory] = []
  ) throws -> BankImport {
    BankImport(
      fileName: "statement.csv", file: try file(text), accounts: accounts, categories: categories)
  }

  @Test("A row that doesn't say its direction waits for the person")
  func unclearDirection() throws {
    let bank = try make(
      "Date,Narration,Type,Amount\n14/04/2026,A,DEBIT,10.00\n15/04/2026,B,CREDIT,20.00\n16/04/2026,C,CHECK,40.00\n",
      accounts: [try account("1", "Current")])
    let (plan, read) = try bank.plan(transactions: [])
    let built = try #require(plan)
    #expect(built.items.map(\.state) == [.new, .new, .directionUnclear])
    #expect(bank.chosen(in: built) == [0, 1])
    #expect(
      BankImport.summary(built, skipped: read.skipped)
        == "2 new · 1 doesn't say if money came in or went out")
    #expect(BankImport.note(.directionUnclear)?.contains("money in or out") == true)
  }

  @Test("A direction column read the wrong way can be turned off")
  func directionCanBeTurnedOff() throws {
    var bank = try make(
      "Date,Narration,Type,Amount\n14/04/2026,A,DR,10.00\n15/04/2026,B,CR,20.00\n",
      accounts: [try account("1", "Current")])
    #expect(bank.statement.rows.map(\.amount.rawLiteral) == ["-10.00", "20.00"])
    let reading = bank.reading
    bank.mapping?.direction = nil
    #expect(bank.reading > reading)
    #expect(bank.statement.rows.map(\.amount.rawLiteral) == ["10.00", "20.00"])
    bank.mapping?.spendingIsPositive = true
    #expect(bank.statement.rows.map(\.amount.rawLiteral) == ["-10.00", "-20.00"])
    #expect(BankImport.failure(LedgerBankFile.Error.severalAccounts).contains("more than one account"))
  }

  @Test("The only account is chosen, and a statement is summed up before anything is added")
  func oneAccount() throws {
    let current = try account("1", "Current")
    let bank = try make(statement, accounts: [current])
    #expect(bank.accountID == current.id)
    #expect(bank.usesTwoAmountColumns)
    #expect(!bank.dateOrderIsAmbiguous)
    let (plan, read) = try bank.plan(transactions: [])
    let built = try #require(plan)
    #expect(bank.problem(read) == nil)
    #expect(BankImport.summary(built, skipped: read.skipped) == "3 new · 1 line without an entry left out")
    let entries = try bank.entries(of: built, timeZone: TimeZone(identifier: "Asia/Kolkata")!)
    #expect(entries.transactions.map(\.draft.kind) == [.expense, .expense, .income])
    #expect(
      entries.transactions.map { $0.draft.effects[0].amount.amount.rawLiteral }
        == ["120.50", "80", "5000"])
  }

  @Test("An entry divided over categories is left out, and the summary says so")
  func dividedEntries() throws {
    let divided = "D14/03/2026\nT-100.00\nPShop\nSFood\n$-60.00\nS[Savings]\n$-40.00\n^\n"
    let accounts = [try account("1", "Current")]
    let bank = try make("!Type:Bank\n" + divided + "D15/03/2026\nT-5.00\nPCafe\n^\n", accounts: accounts)
    let (plan, read) = try bank.plan(transactions: [])
    #expect(
      BankImport.summary(try #require(plan), skipped: read.skipped, splitEntries: read.splitEntries)
        == "1 new · 1 divided over several categories left out: add it by hand")
    let only = try make("!Type:Bank\n" + divided, accounts: accounts)
    #expect(only.problem(only.statement)?.contains("divided over several categories") == true)
  }

  @Test("Two accounts: the person has to say which one, in the file's currency")
  func whichAccount() throws {
    let (rupees, dollars) = (try account("1", "Current"), try account("2", "Travel", unit: "USD"))
    var bank = try make(statement, accounts: [rupees, dollars])
    #expect(bank.accountID == nil)
    #expect(bank.problem(nil) == "Choose the account these entries belong to.")
    #expect(try bank.plan(transactions: []).plan == nil)
    bank.accountID = rupees.id
    #expect(bank.problem(nil) == nil)

    var ofx = try make(
      "OFXHEADER:100\n<OFX><CURDEF>USD<STMTTRN><DTPOSTED>20260403<TRNAMT>-5.00<FITID>1<NAME>CAFE</STMTTRN></OFX>",
      accounts: [rupees, dollars])
    ofx.accountID = rupees.id
    let read = ofx.statement
    #expect(ofx.problem(read) == "This file is in USD, but Current is in INR. Choose a USD account.")
    ofx.accountID = dollars.id
    #expect(ofx.problem(read) == nil)
  }

  @Test("Changing a column forgets the ticks, because the rows are other rows")
  func columns() throws {
    let current = try account("1", "Current")
    var bank = try make(statement, accounts: [current])
    let plan = try #require(try bank.plan(transactions: []).plan)
    bank.setTick(false, on: plan.items[0])
    #expect(bank.chosen(in: plan) == [1, 2])
    let reading = bank.reading
    bank.usesTwoAmountColumns = false
    #expect(bank.reading > reading)
    #expect(bank.ticks.isEmpty)
    #expect(bank.problem(nil) == "Choose the column that holds the amount.")
    bank.mapping?.amount = 2
    let read = bank.statement
    #expect(bank.problem(read) == nil)
    bank.mapping?.date = 1
    #expect(
      bank.problem(bank.statement)
        == "No line has a date and an amount in these columns. Choose other columns.")
    bank.mapping?.date = nil
    #expect(bank.problem(nil) == "Choose the column that holds the date.")
  }

  @Test("A category picked for one shop goes to its other lines, never over a choice already made")
  func categories() throws {
    let current = try account("1", "Current")
    let food = try category("3", "Food", .expense)
    let gifts = try category("4", "Gifts", .expense)
    var bank = try make(statement, accounts: [current], categories: [food, gifts])
    let plan = try #require(try bank.plan(transactions: []).plan)
    bank.setCategory(food.id, on: plan.items[0], in: plan)
    #expect(bank.categoryID(of: plan.items[1]) == food.id)
    #expect(bank.categoryID(of: plan.items[2]) == nil)
    bank.setCategory(gifts.id, on: plan.items[1], in: plan)
    #expect(bank.categoryID(of: plan.items[0]) == food.id)
    bank.setCategory(nil, on: plan.items[0], in: plan)
    let entries = try bank.entries(of: plan, timeZone: TimeZone(identifier: "UTC")!)
    #expect(entries.transactions.map(\.draft.categoryID) == [nil, gifts.id, nil])
    #expect(
      CategoryPresentation.choices(for: .expense, in: [gifts, food]).map(\.label)
        == ["Food", "Gifts"])
  }

  @Test("A file is read and added through the journey once, and waits in To Review")
  func journey() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("statement.csv")
    try Data(statement.utf8).write(to: source)
    let journey = LedgerJourney()
    let ledger = directory.appendingPathComponent("ledger.sqlite")
    _ = try LedgerStoreLifecycle.create(at: ledger)
    try journey.beginEditing(ledger)
    let now = UTCInstant(epochMilliseconds: 1_800_000_000_000)
    try journey.createAccount(account("1", "Current"))

    for expected in [3, 0] {
      let read = try await journey.readBankFileInBackground(from: source)
      let snapshot = try #require(journey.snapshot)
      let bank = BankImport(
        fileName: "statement.csv", file: try #require(read), accounts: snapshot.accounts,
        categories: snapshot.categories)
      let plan = try #require(try bank.plan(transactions: snapshot.transactions).plan)
      #expect(bank.chosen(in: plan).count == expected)
      if expected > 0 {
        try await journey.applyXLSXImportInBackground(
          bank.entries(of: plan), createdAt: now, named: "Importing the bank file…")
      }
    }
    #expect(journey.snapshot?.transactions.count == 3)
    #expect(journey.waitingReviewIDs.count == 3)
  }

  @Test("Says in words what went wrong")
  func words() {
    #expect(BankImport.failure(LedgerBankFile.Error.noEntries) == "This file has no entries to import.")
    #expect(BankImport.failure(LedgerBankFile.Error.tooManyRows).contains("50,000 lines"))
    #expect(BankImport.failure(CocoaError(.fileReadNoSuchFile)).contains("CSV, QIF or OFX"))
    #expect(BankImport.done(1, account: "Current") == "1 entry added to Current. It waits in To Review.")
    #expect(BankImport.done(4, account: "Current") == "4 entries added to Current. They wait in To Review.")
  }
}
