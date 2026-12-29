import LedgerAtlasMacUI
import Testing

@Test func ledgerBrowseShowsEachOperationalState() {
  func state(loading: Bool = false, entries: Int, matches: Int?, filtered: Bool = false)
    -> LedgerBrowseContent
  {
    LedgerBrowseContent.state(
      isLoading: loading, entryCount: entries, matchCount: matches, filterActive: filtered)
  }
  // Loading wins until the first index is built.
  #expect(state(loading: true, entries: 0, matches: nil) == .loading)
  // A ledger with nothing in it says so.
  #expect(state(entries: 0, matches: 0) == .emptyLedger)
  // Filters that match nothing offer to clear them, even on an empty ledger.
  #expect(state(entries: 0, matches: 0, filtered: true) == .noMatches)
  #expect(state(entries: 5, matches: 0, filtered: true) == .noMatches)
  // A month without entries says the month is empty.
  #expect(state(entries: 5, matches: 0) == .emptyMonth)
  // Otherwise the entries show.
  #expect(state(entries: 5, matches: 3, filtered: true) == .entries)
  #expect(state(entries: 5, matches: nil) == .entries)
}
