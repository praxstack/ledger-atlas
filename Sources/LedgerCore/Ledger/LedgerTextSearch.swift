import Foundation

/// Words typed to find entries. Every word must be somewhere in the entry, in any order. Search
/// and the box above Transactions both read text this way, so they find the same entries (#282).
public struct LedgerTextSearch: Sendable {
  private struct Needle {
    let text: String
    /// "1,250" and "₹1250.00" also find an amount of 1250 however it is written.
    let amount: ExactDecimal?
    let literal: String?
  }

  private let needles: [Needle]

  public init(_ typed: String) {
    needles = Self.folded(typed).split(whereSeparator: \.isWhitespace).map { word in
      // Tags are shown as "#travel".
      let text = word.count > 1 && word.first == "#" ? String(word.dropFirst()) : String(word)
      let digits = text.first?.isCurrencySymbol == true ? String(text.dropFirst()) : text
      let literal = AmountInput.literal(digits)
      return Needle(
        text: text, amount: literal.flatMap { try? ExactDecimal($0) },
        literal: literal == text ? nil : literal)
    }
  }

  /// True when nothing was typed, which matches everything.
  public var isEmpty: Bool { needles.isEmpty }

  /// `text` comes from `text(of:…)`.
  public func matches(_ text: String, amounts: @autoclosure () -> [ExactDecimal]) -> Bool {
    needles.allSatisfy { needle in
      if text.contains(needle.text) { return true }
      if let literal = needle.literal, text.contains(literal) { return true }
      guard let wanted = needle.amount else { return false }
      // An amount is found as it is stored and as it is shown, without a long binary tail.
      return amounts().contains { $0.isSame(as: wanted) || $0.withoutBinaryNoise.isSame(as: wanted) }
    }
  }

  /// What each split purchase cost in all, from its lines, so the amount paid finds it too. A
  /// purchase whose sum goes past the exact-decimal limits is left out.
  public static func splitTotals(
    of lines: some Sequence<(purchaseID: String, amount: ExactDecimal)>
  ) -> [String: ExactDecimal] {
    var totals: [String: ExactDecimal?] = [:]
    for line in lines {
      switch totals[line.purchaseID] {
      case nil: totals[line.purchaseID] = .some(line.amount)
      case .some(let sum): totals[line.purchaseID] = .some(try? sum?.adding(line.amount))
      }
    }
    return totals.compactMapValues { $0 }
  }

  /// Everything about an entry that words can find: its kind, note, amounts, currencies,
  /// accounts, category and tags, folded.
  public static func text(
    of draft: LedgerTransactionDraft, lifecycle: LedgerLifecycleState,
    accountNames: [String: String], categoryNames: [String: String], tagNames: some Sequence<String>
  ) -> String {
    var words = draft.kindName
    func add(_ word: String?) {
      guard let word, !word.isEmpty else { return }
      words += " "
      words += word
    }
    add(draft.note)
    // A line of a split shows its own description, but the purchase's note is about it too.
    add(draft.sourceLiterals.first { $0.field == "split.note" && $0.literal != draft.note }?.literal)
    for effect in draft.effects {
      add(effect.amount.amount.rawLiteral)
      add(effect.amount.unitCode)
      add(accountNames[effect.accountID])
    }
    if let categoryID = draft.reportCategoryID { add(categoryNames[categoryID]) }
    for name in tagNames { add(name) }
    if lifecycle == .tombstoned { add("closed") }
    return folded(words)
  }

  /// Lowercased and without accents, so "cafe" finds "Café".
  static func folded(_ text: String) -> String {
    // Most entries are plain ASCII, where lowercasing is all there is to do and much faster.
    if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
    return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      .lowercased()
  }
}

extension ExactDecimal {
  /// The same number, however many zeros it was written with.
  fileprivate func isSame(as other: ExactDecimal) -> Bool { !(self < other) && !(other < self) }
}

extension Character {
  fileprivate var isCurrencySymbol: Bool {
    unicodeScalars.count == 1
      && unicodeScalars.first?.properties.generalCategory == .currencySymbol
  }
}
