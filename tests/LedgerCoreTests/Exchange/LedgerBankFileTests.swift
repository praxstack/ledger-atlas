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
