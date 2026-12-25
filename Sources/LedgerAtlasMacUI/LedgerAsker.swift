import Foundation
import LedgerCore

/// What Search shows for a question.
enum LedgerAsked: Equatable, Sendable {
  /// Ordinary search text, or no ledger is open.
  case search
  /// Reads like a question, but isn't understood; `isRewording` while the model looks.
  /// `unknown` are words of it that nothing in the ledger mentions.
  case unclear(isRewording: Bool, unknown: [String] = [])
  /// A sum went past the exact-decimal limits.
  case tooLarge
  /// `reworded` is the sentence the on-device model made of the question, when it was needed.
  case answer(LedgerAnswer, reworded: String?)

  /// Text matches come first when there are any: "What a Burger" is a memo, not a question the
  /// app failed to read. A question the rules read themselves is answered either way.
  func isShown(whenTextMatches hasMatches: Bool) -> Bool {
    switch self {
    case .search: false
    case .unclear, .answer(_, reworded: .some): !hasMatches
    case .tooLarge, .answer(_, reworded: nil): true
    }
  }
}

/// Reads a question and adds up its answer from one state of the ledger.
struct LedgerAsker: Sendable {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let tags: [LedgerTag]
  let transactions: [LedgerTransactionSnapshot]
  let revisionTags: [String: LedgerTagLinks]
  let today: SourceLocalDate
  let rule: LedgerPeriodRule

  /// Asked about often, and always readable by the rules.
  static let examples = [
    "How much did I spend last month?",
    "Which category did I spend the most on this year?",
    "What was my biggest expense this year?",
  ]

  /// Reads every entry, so call it off the main actor.
  func ask(_ text: String, reworded: String? = nil) -> LedgerAsked {
    let names = LedgerQuestionNames(categories: categories, tags: tags, accounts: accounts)
    let mayReword = reworded == nil && LedgerQuestionModel.isAvailable
    switch LedgerQuestionReader.read(reworded ?? text, names: names, today: today, rule: rule) {
    case .search:
      return reworded == nil ? .search : .unclear(isRewording: false)
    case .unclear:
      return .unclear(isRewording: mayReword)
    case .question(let question):
      guard
        let answer = LedgerAnswer(
          question, accounts: accounts, categories: categories, tags: tags,
          transactions: transactions, revisionTags: revisionTags, today: today)
      else { return .tooLarge }
      // "Nothing found" is only true of words the ledger knows; others were misread.
      if answer.count == 0, !question.words.isEmpty {
        let unknown = LedgerAnswer.unknownWords(
          in: question.words, accounts: accounts, categories: categories, tags: tags,
          transactions: transactions, revisionTags: revisionTags)
        if !unknown.isEmpty { return .unclear(isRewording: mayReword, unknown: unknown) }
      }
      return .answer(answer, reworded: reworded)
    }
  }

  /// Names the model may use: active ones only, categories first.
  var knownNames: [String] {
    categories.filter { $0.lifecycle == .active && !$0.hidden }.map(\.name)
      + tags.filter { $0.lifecycle == .active }.map(\.name)
  }
}
