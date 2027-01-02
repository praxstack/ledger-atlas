import Foundation
import LedgerCore
import LedgerStore

/// The entries a receipt can belong to, in the words of their rows in Transactions (#355).
struct ReceiptEntries: Sendable {
  /// What a row on Receipts says about an entry.
  struct Words: Equatable {
    let name: String
    /// "5 Aug 2026 · Eating out · Axis Card".
    let detail: String
    let amount: String
    /// The amount for VoiceOver.
    let spokenAmount: String

    /// One line: "Café Blue · 5 Aug 2026 · Eating out · Axis Card · −₹120.50".
    var line: String { [name, detail, amount].joined(separator: " · ") }
    var spoken: String { [name, detail, spokenAmount].joined(separator: ", ") }
  }

  private let browser: LedgerBrowser
  private let finder: LedgerEntryFinder
  private let accountNames: [String: String]
  private let categoryNames: [String: String]
  private let tagNames: [String: String]
  private let formatter: LedgerDisplayFormatter

  /// - Parameter only: Just these entries, when one name is all that is needed.
  init(
    _ snapshot: LedgerStore.LedgerReadSnapshot?, only ids: Set<String>? = nil,
    formatter: LedgerDisplayFormatter
  ) {
    func names(_ pairs: [(String, String)]) -> [String: String] {
      Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
    accountNames = names(snapshot?.accounts.map { ($0.id, $0.name) } ?? [])
    categoryNames = names(snapshot?.categories.map { ($0.id, $0.name) } ?? [])
    tagNames = names(snapshot?.tags.map { ($0.id, $0.name) } ?? [])
    self.formatter = formatter
    var transactions = snapshot?.transactions ?? []
    if let ids { transactions.removeAll { !ids.contains($0.id) } }
    // A receipt shows what the whole purchase cost, so that amount finds the lines of a split.
    let lines = transactions.lazy.filter {
      $0.currentRevision.lifecycle != .tombstoned && LedgerEntryEdit.isSplitLine($0)
    }.map(\.id)
    browser = LedgerBrowser(
      transactions: transactions, countingWithoutRows: Set(lines), accountNames: accountNames,
      categoryNames: categoryNames, revisionTags: snapshot?.revisionTags ?? [:],
      tagNames: tagNames)
    finder = LedgerEntryFinder(browser, locale: formatter.locale)
  }

  var hidesAmounts: Bool { formatter.hidesAmounts }

  /// At most 20 entries for what was typed.
  func matches(_ typed: String) -> [LedgerBrowseEntry] { finder.matches(typed) }

  /// Nil when the ledger on screen doesn't have the entry.
  func words(for id: String) -> Words? { browser.entry(id: id).map(words) }

  func words(for entry: LedgerBrowseEntry) -> Words {
    let shown = TransactionPresentation(
      entry, accountNames: accountNames, categoryNames: categoryNames, tagNames: tagNames,
      formatter: formatter)
    let signed = LedgerBrowseList.signedAmount(entry)
    let amount = formatter.parts(signed.amount, sign: signed.sign).text
    let whole = browser.splitTotal(of: entry).flatMap {
      try? CurrencyAmount(unitCode: entry.amount.unitCode, amount: $0)
    }
    let details: [String?] = [
      formatter.date(entry.occurredAt.date), shown.filing,
      shown.account.isEmpty ? nil : shown.account,
      whole.map { "part of \(formatter.parts($0, sign: .never).text)" },
      entry.lifecycle == .tombstoned ? "deleted" : nil,
    ]
    return Words(
      name: shown.name, detail: details.compactMap { $0 }.joined(separator: " · "),
      amount: amount,
      spokenAmount: formatter.hidesAmounts ? LedgerDisplayFormatter.hiddenAmountLabel : amount)
  }
}
