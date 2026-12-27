import Foundation
import Testing

@testable import LedgerCore

private typealias File = LedgerBankFile

private func day(_ year: Int, _ month: Int, _ day: Int) throws -> SourceLocalDate {
  try SourceLocalDate(year: year, month: month, day: day)
}

private func table(_ text: String, preferring order: File.DateOrder = .dayMonthYear) throws
  -> File.Table
{
  try File.Table(text: text, preferring: order)
}

@Test func bankAmountsAreReadTheWayBanksWriteThem() throws {
  func read(_ text: String, comma: Bool = false) -> String? {
    File.amount(text, decimalComma: comma)?.rawLiteral
  }
  #expect(read("1,250.50") == "1250.50")
  #expect(read("12,34,567.00") == "1234567.00")
  #expect(read("(12.00)") == "-12.00")
  #expect(read("-₹12") == "-12")
  #expect(read("12.00-") == "-12.00")
  #expect(read("Rs.250") == "250")
  #expect(read("Rs. 1,250.75") == "1250.75")
  #expect(read("1,250.00 DR") == "-1250.00")
  #expect(read("1,250.00 Cr.") == "1250.00")
  #expect(read("USD 5.25") == "5.25")
  #expect(read("-12.00 DR") == "-12.00")
  #expect(read("Rs. 500/-") == "500")
  #expect(read(".75") == "0.75")
  #expect(read("1.250,50", comma: true) == "1250.50")
  #expect(read("-1.250", comma: true) == "-1250")
  #expect(read("12,5", comma: true) == "12.5")
  // Not amounts, or two amounts in one.
  #expect(read("") == nil)
  #expect(read("n/a") == nil)
  #expect(read("12,5") == nil)
  #expect(read("1.2.3") == nil)
  #expect(read("2026-01-02") == nil)
  #expect(read("01/03/2026") == nil)
  #expect(File.usesDecimalComma(["1.250,50", "3,00"]))
  #expect(!File.usesDecimalComma(["1,250.50", "1,250"]))
}

@Test func bankDaysAreReadInTheOrderTheWholeFileShows() throws {
  let expected = try day(2026, 3, 14)
  for text in [
    "14/03/2026", "14-03-26", "14.3.2026", "14 Mar 2026", "14-MAR-26", "Mar 14, 2026",
    "2026-03-14", "2026-03-14T09:30:00Z", "20260314", "14/03/2026 09:30:00", "2026 Mar 14",
  ] {
    #expect(File.day(text, order: .dayMonthYear) == expected, "\(text)")
  }
  // A "T" in the month's name doesn't start a time.
  #expect(try File.day("03-OCT-2026", order: .dayMonthYear) == day(2026, 10, 3))
  #expect(try File.day("03 OCT 2026T10:00", order: .dayMonthYear) == day(2026, 10, 3))
  #expect(try File.day("AUGUST 3, 2026", order: .dayMonthYear) == day(2026, 8, 3))
  #expect(try File.day("3 SEPT 26", order: .dayMonthYear) == day(2026, 9, 3))
  #expect(try File.day("03/04/2026", order: .monthDayYear) == day(2026, 3, 4))
  #expect(try File.day("1/2'06", order: .monthDayYear) == day(2006, 1, 2))
  #expect(File.day("31/02/2026", order: .dayMonthYear) == nil)
  #expect(File.day("Closing balance", order: .dayMonthYear) == nil)
  // One day above 12 settles a whole file; without one the person has to look.
  #expect(File.dateOrder(["03/04/2026", "03/14/2026"], preferring: .dayMonthYear) == (.monthDayYear, false))
  #expect(File.dateOrder(["03/04/2026", "05/06/2026"], preferring: .dayMonthYear) == (.dayMonthYear, true))
  #expect(File.dateOrder(["04/04/2026"], preferring: .dayMonthYear) == (.dayMonthYear, false))
}

@Test func aBankCSVWithLinesAboveAndBelowTheTableIsRead() throws {
  let csv = """
    Account Name,:,Synthetic Person\r
    Statement period,01/03/2026 to 31/03/2026\r
    \r
    Txn Date,Value Date,Narration,Chq/Ref No.,Withdrawal Amt.,Deposit Amt.,Closing Balance\r
    02/03/26,02/03/26,"CORNER SHOP, MAIN ROAD",0001,"1,250.50",,"8,749.50"\r
    14/03/26,14/03/26,"SALARY ""MARCH"" PAY",0002,0.00,"52,000.00","60,749.50"\r
    ,,Total,,"1,250.50","52,000.00",\r
    """
  let table = try table(csv)
  #expect(table.suggested.isComplete)
  #expect(table.columns[2] == "Narration")
  #expect(table.suggested.date == 0)
  #expect(!table.dateOrderIsAmbiguous)
  let statement = table.statement(table.suggested)
  #expect(statement.skipped == 1)
  #expect(statement.rows.map(\.amount.rawLiteral) == ["-1250.50", "52000.00"])
  #expect(statement.rows.map(\.payee) == ["CORNER SHOP, MAIN ROAD", "SALARY \"MARCH\" PAY"])
  #expect(try statement.rows.map(\.day) == [day(2026, 3, 2), day(2026, 3, 14)])
  #expect(statement.rows.map(\.position) == [5, 6])
}

@Test func oneAmountColumnIsReadWithItsDirectionOrItsSign() throws {
  let marked = try table(
    "Date;Description;Type;Amount\n14.03.2026;Rent;DR;1.250,00\n15.03.2026;Refund;CR;12,50\n")
  #expect(marked.suggested.decimalComma)
  #expect(marked.suggested.direction == 2)
  #expect(marked.statement(marked.suggested).rows.map(\.amount.rawLiteral) == ["-1250.00", "12.50"])

  let signed = try table("Date\tPayee\tAmount\tCategory\n2026-03-14\tCafe\t-4.50\tFood\n2026-03-15\tPay\t10\t\n")
  #expect(!signed.suggested.spendingIsPositive)
  #expect(signed.statement(signed.suggested).rows.map(\.amount.rawLiteral) == ["-4.50", "10"])
  #expect(signed.statement(signed.suggested).rows.map(\.category) == ["Food", nil])

  // A card statement without a minus lists spending.
  let card = try table("Date,Merchant,Amount\n14/03/2026,Cafe,4.50\n")
  #expect(card.suggested.spendingIsPositive)
  #expect(card.statement(card.suggested).rows.map(\.amount.rawLiteral) == ["-4.50"])
  var income = card.suggested
  income.spendingIsPositive = false
  #expect(card.statement(income).rows.map(\.amount.rawLiteral) == ["4.50"])
}

@Test func aDirectionColumnIsReadByItsWholeWords() throws {
  func amounts(_ table: File.Table, _ mapping: File.Table.Mapping? = nil) -> [String] {
    table.statement(mapping ?? table.suggested).rows.map(\.amount.rawLiteral)
  }
  // No minus anywhere: the words decide.
  let plain = try table(
    "Date,Narration,Type,Amount\n14/03/2026,A,DEPOSIT,1000.00\n15/03/2026,B,CASH WITHDRAWAL,40.00\n16/03/2026,C,Debit card,5.00\n")
  #expect(plain.suggested.direction == 2)
  #expect(amounts(plain) == ["1000.00", "-40.00", "-5.00"])

  // A minus that agrees with the words says everything, also where a word is unknown.
  let signed = try table(
    "Posting Date,Description,Type,Amount\n14/03/2026,A,CHECK_PAID,-50.00\n15/03/2026,B,DEBIT,-10.00\n16/03/2026,C,CREDIT,25.00\n17/03/2026,D,CASH WITHDRAWAL,-40.00\n")
  #expect(signed.suggested.direction == nil)
  #expect(!signed.suggested.spendingIsPositive)
  #expect(amounts(signed) == ["-50.00", "-10.00", "25.00", "-40.00"])
  // Turning the column on by hand gives the same.
  var chosen = signed.suggested
  chosen.direction = 2
  #expect(amounts(signed, chosen) == ["-50.00", "-10.00", "25.00", "-40.00"])
  #expect(signed.statement(chosen).rows.map(\.isDirectionUnclear) == [false, false, false, false])

  // Without a minus, an unknown word leaves the direction open.
  let unknown = try table(
    "Date,Narration,Type,Amount\n14/03/2026,A,DEBIT,10.00\n15/03/2026,B,CREDIT,20.00\n16/03/2026,C,CHECK,40.00\n")
  #expect(unknown.statement(unknown.suggested).rows.map(\.isDirectionUnclear) == [false, false, true])

  // Turning it off leaves the file's own signs.
  var off = plain.suggested
  off.direction = nil
  #expect(amounts(plain, off) == ["1000.00", "40.00", "5.00"])

  #expect(File.Table.isMoneyIn("Credit card payment") == nil)
  #expect(File.Table.isMoneyIn("Cr.") == true)
  #expect(File.Table.isMoneyIn("Card") == nil)
}

@Test func aValueDateIsNeverTheAmount() throws {
  let table = try table(
    "Date,Narration,Value Dt,Amount,Dr/Cr\n28/02/2026,Shop,01/03/2026,250.00,DR\n28/02/2026,Pay,01/03/2026,900.00,CR\n")
  #expect(table.suggested.amount == 3)
  #expect(table.statement(table.suggested).rows.map(\.amount.rawLiteral) == ["-250.00", "900.00"])
}

@Test func aQuoteThatNeverClosesIsRefused() throws {
  let rest = "15/03/2026,Cafe,-4.00\n16/03/2026,Books,-9.00\n"
  #expect(throws: File.Error.unreadable) {
    try table("Date,Payee,Amount\n14/03/2026,\"Bob,-1.00\n" + rest)
  }
  // The next quote in the file closes it, in the middle of nothing.
  #expect(throws: File.Error.unreadable) {
    try table("Date,Payee,Amount\n14/03/2026,\"Bob,-1.00\n" + rest + "17/03/2026,\"Shop, Main\",-2.00\n")
  }
  // A note over two lines is fine, and so is a quote inside a cell.
  let notes = try table(
    "Date,Payee,Amount\n14/03/2026,\"Bob\nand Ann\",-1.00\n15/03/2026,5\" pipe,-2.00\n")
  #expect(notes.statement(notes.suggested).rows.map(\.payee) == ["Bob and Ann", "5\" pipe"])
}

@Test func aFileWithSeveralAccountsIsRefused() throws {
  func ofx(_ first: String, _ second: String) -> Data {
    func statement(_ kind: String, _ entry: String) -> String {
      """
      <STMTRS><CURDEF>INR<BANKACCTFROM><BANKID>1<ACCTID>42<ACCTTYPE>\(kind)</BANKACCTFROM>
      <BANKTRANLIST>\(entry)</BANKTRANLIST></STMTRS>
      """
    }
    return Data(
      ("<OFX>" + statement("CHECKING", first) + statement("SAVINGS", second) + "</OFX>").utf8)
  }
  let entry =
    "<STMTTRN><DTPOSTED>20260314<TRNAMT>-5.00<FITID>1<BANKACCTTO><ACCTID>77</BANKACCTTO></STMTTRN>"
  #expect(throws: File.Error.severalAccounts) { try File(data: ofx(entry, entry)) }
  // An account without entries changes nothing, nor does the other side of a transfer.
  guard case .ofx(let one) = try File(data: ofx(entry + entry, "")) else {
    Issue.record("not read as OFX")
    return
  }
  #expect(one.rows.count == 2)

  func list(_ name: String) -> String {
    "!Account\nN\(name)\nTBank\n^\n!Type:Bank\nD14/03/2026\nT-5.00\nPShop\n^\n"
  }
  #expect(throws: File.Error.severalAccounts) {
    try File(data: Data((list("Current") + list("Savings")).utf8))
  }
  guard case .qif(let records) = try File(data: Data((list("Current") + list("Current")).utf8))
  else {
    Issue.record("not read as QIF")
    return
  }
  #expect(records.count == 2)
}

@Test func aCSVWithoutTitlesGetsNumberedColumnsAndASuggestion() throws {
  let bare = try table("14/03/2026,Cafe at the corner,-4.50\n15/03/2026,Bookshop,-12.00\n")
  #expect(bare.columns == ["Column 1", "Column 2", "Column 3"])
  #expect(bare.suggested.date == 0)
  #expect(bare.suggested.payee == 1)
  #expect(bare.suggested.amount == 2)
  #expect(bare.statement(bare.suggested).rows.count == 2)

  let unreadable = try table("a,b\nc,d\n")
  #expect(!unreadable.suggested.isComplete)
}

@Test func qifEntriesKeepTheirCategoryAndTransfers() throws {
  let qif = """
    !Type:Cat
    NFood
    ^
    !Type:Bank
    D14/03/2026
    T-1,250.50
    PCorner shop
    MWeekly
    LFood:Groceries/Home
    SFood:Groceries
    $-1,250.50
    ^
    D15/03/2026
    T-500.00
    PTo savings
    L[Savings]
    ^
    DSoon
    T5
    ^
    """
  guard case .qif(let records) = try File(data: Data(qif.utf8)) else {
    Issue.record("not read as QIF")
    return
  }
  let order = File.qifDateOrder(records, preferring: .monthDayYear)
  #expect(order.order == .dayMonthYear)
  #expect(!order.isAmbiguous)
  let statement = File.statement(ofQIF: records, order: order.order)
  #expect(statement.skipped == 1)
  #expect(statement.rows.map(\.category) == ["Food:Groceries", nil])
  #expect(statement.rows.map(\.transferAccount) == [nil, "Savings"])
  #expect(statement.rows.first?.note == "Corner shop · Weekly")
}

/// The total alone would be one expense, and the part moved to Savings would be gone.
@Test func aQIFEntryDividedOverCategoriesIsLeftOutAndCounted() throws {
  let qif = """
    !Type:Bank
    D14/03/2026
    T-100.00
    PShop
    LFood
    SFood
    $-60.00
    S[Savings]
    $-40.00
    ^
    D15/03/2026
    T-5.00
    PCafe
    LFood
    ^
    """
  guard case .qif(let records) = try File(data: Data(qif.utf8)) else {
    Issue.record("not read as QIF")
    return
  }
  let statement = File.statement(ofQIF: records, order: .dayMonthYear)
  #expect(statement.rows.map(\.payee) == ["Cafe"])
  #expect(statement.splitEntries == 1)
  #expect(statement.skipped == 0)
}

@Test func whatDecidesAmountsAndDaysMayComeLateInAFile() throws {
  var lines = ["Date,Payee,Amount"]
  lines += (0..<510).map { "0\($0 % 9 + 1)/03/2026,Pay,\($0 + 1).00" }
  lines += (0..<520).map { "14/03/2026,Rent,-\($0 + 1).00" }
  let file = try table(lines.joined(separator: "\n"))
  #expect(!file.suggested.spendingIsPositive)
  #expect(file.suggested.dateOrder == .dayMonthYear)
  let statement = file.statement(file.suggested)
  #expect(statement.rows.count == 1_030)
  #expect(statement.goesBothWays)
  #expect(statement.rows.first?.amount.rawLiteral == "1.00")
  #expect(statement.rows.last?.amount.rawLiteral == "-520.00")
}

/// A card's file lists purchases plainly and a payment to the card with a minus.
@Test func aCardFileWithAPaymentKeepsItsPurchasesAsSpending() throws {
  let card = try table(
    "Date,Merchant,Amount\n14/03/2026,Cafe,25.00\n15/03/2026,Payment,-500.00\n16/03/2026,Shop,40.00\n")
  #expect(card.suggested.spendingIsPositive)
  let statement = card.statement(card.suggested)
  #expect(statement.rows.map(\.amount.rawLiteral) == ["-25.00", "500.00", "-40.00"])
  #expect(statement.goesBothWays)
  // Purchases alone need no second look.
  let plain = try table("Date,Merchant,Amount\n14/03/2026,Cafe,25.00\n")
  #expect(!plain.statement(plain.suggested).goesBothWays)
}

@Test func ofxIsReadAsSGMLAndAsXML() throws {
  let sgml = """
    OFXHEADER:100
    DATA:OFXSGML

    <OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS><CURDEF>INR
    <BANKTRANLIST>
    <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20260314120000[+5.5:IST]<TRNAMT>-1250.50<FITID>A1<NAME>Corner &amp; Sons
    <MEMO>Groceries</STMTTRN>
    <STMTTRN><TRNTYPE>CREDIT<DTPOSTED>20260315<TRNAMT>10.00<FITID>A2<NAME>Interest</STMTTRN>
    <STMTTRN><DTPOSTED>soon<TRNAMT>1<FITID>A3</STMTTRN>
    </BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>
    """
  let xml = """
    <?xml version="1.0"?><?OFX OFXHEADER="200"?>
    <OFX><STMTRS><CURDEF>INR</CURDEF><BANKTRANLIST>
    <STMTTRN><DTPOSTED>20260314</DTPOSTED><TRNAMT>-1250.50</TRNAMT><FITID>A1</FITID>
    <PAYEE><NAME>Corner &amp; Sons</NAME></PAYEE><MEMO>Groceries</MEMO></STMTTRN>
    </BANKTRANLIST></STMTRS></OFX>
    """
  guard case .ofx(let old) = try File(data: Data(sgml.utf8)),
    case .ofx(let new) = try File(data: Data(xml.utf8))
  else {
    Issue.record("not read as OFX")
    return
  }
  #expect(old.currency == "INR")
  #expect(old.skipped == 1)
  #expect(old.rows.count == 2)
  #expect(old.rows.first == new.rows.first)
  #expect(old.rows.first?.payee == "Corner & Sons")
  #expect(old.rows.first?.amount.rawLiteral == "-1250.50")
  #expect(old.rows.first?.reference == "A1")
}

@Test func filesThatAreNotStatementsAreRefused() throws {
  #expect(throws: File.Error.unreadable) { try File(data: Data([0x50, 0x4B, 3, 4, 0, 0, 0])) }
  #expect(throws: File.Error.noEntries) { try File(data: Data("<OFX></OFX>".utf8)) }
  #expect(throws: File.Error.noEntries) { try File(data: Data("!Type:Invst\nD1/1/2026\nT5\n^\n".utf8)) }
  #expect(throws: File.Error.noEntries) { try File(data: Data()) }
  // An old Windows export.
  let old = try File(data: Data([0x44, 0x61, 0x74, 0x65, 0x2C, 0x4E, 0x61, 0x6D, 0x65, 0x2C, 0x41, 0x6D, 0x6F, 0x75, 0x6E, 0x74, 0x0A]) + Data("14/03/2026,Caf".utf8) + Data([0xE9]) + Data(",-4\n".utf8))
  guard case .table(let table) = old else {
    Issue.record("not read as a table")
    return
  }
  #expect(table.statement(table.suggested).rows.map(\.payee) == ["Café"])
}
