import LedgerCore
import Testing

@Suite("Entry headline")
struct LedgerEntryHeadlineTests {
  @Test("the name is the first line without its bracketed words")
  func namesTheEntry() {
    let headline = LedgerEntryHeadline(note: "Editor plan <Software, Work ,Yearly>\nInvoice 12")
    #expect(headline.name == "Editor plan")
    #expect(headline.labels == ["Software", "Work", "Yearly"])
  }

  @Test("a plain note names the entry as it is, tidied")
  func keepsPlainNotes() {
    #expect(LedgerEntryHeadline(note: "  Corner   bakery 👥 ").name == "Corner bakery 👥")
    #expect(LedgerEntryHeadline(note: "\n \nTaxi\nhome").name == "Taxi")
  }

  @Test("words only, on their own line or alone, leave the name to the next line")
  func findsTheNameAfterWords() {
    let below = LedgerEntryHeadline(note: "<Food>\nWeekly market\n<food, Home>")
    #expect(below.name == "Weekly market")
    // Each word once, whatever its case.
    #expect(below.labels == ["Food", "Home"])
    let alone = LedgerEntryHeadline(note: "<Food>")
    #expect(alone.name == nil)
    #expect(alone.labels == ["Food"])
  }

  @Test("signs that aren't a run of words stay in the name")
  func keepsOtherBrackets() {
    for note in ["5 < 6 and 7 > 3", "Paid <half", "a > b", "Tea <>"] {
      let headline = LedgerEntryHeadline(note: note)
      #expect(headline.name == note)
      #expect(headline.labels.isEmpty)
    }
    let both = LedgerEntryHeadline(note: "2 < 3 <Work> done")
    #expect(both.name == "2 < 3 done")
    #expect(both.labels == ["Work"])
  }

  @Test("no note, no name")
  func emptyNotes() {
    #expect(LedgerEntryHeadline(note: nil) == LedgerEntryHeadline(note: " \n "))
    #expect(LedgerEntryHeadline(note: nil).name == nil)
  }
}
