import Foundation

#if canImport(FoundationModels)
  import FoundationModels
#endif

/// Rewords a question `LedgerQuestionReader` can't read, with Apple's model on this Mac.
///
/// The model sees the question as typed (which can hold an amount or a date) and up to 60 names
/// of categories and tags. It never sees entries or balances, nothing leaves the Mac, and it
/// never works out a figure: its sentence goes back through the same rules, and the reading is
/// shown beside the answer.
enum LedgerQuestionModel {
  /// False on a Mac without Apple Intelligence, or before macOS 26. Questions the rules can
  /// read work everywhere.
  static var isAvailable: Bool {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) { return SystemLanguageModel.default.availability == .available }
    #endif
    return false
  }

  /// The question in words the rules know, or nil when the model can't help.
  static func reword(_ question: String, names: [String]) async -> String? {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *), isAvailable {
        let session = LanguageModelSession(instructions: instructions(names: names))
        guard let answer = try? await session.respond(to: String(question.prefix(300))) else { return nil }
        return firstLine(answer.content)
      }
    #endif
    return nil
  }

  static func instructions(names: [String]) -> String {
    let known = names.prefix(60).map { $0.replacingOccurrences(of: "\n", with: " ") }
      .joined(separator: ", ")
    return """
      You reword questions about a person's own spending records. Do not answer them.
      Reply with one line in one of these shapes, or with the word none:
      how much did I spend on SUBJECT PERIOD?
      how much did I earn PERIOD?
      how much did I save PERIOD?
      how many times did I pay SUBJECT PERIOD?
      what was my biggest expense PERIOD?
      how much do I spend a month on SUBJECT?
      which category did I spend the most on PERIOD?
      SUBJECT is one of these names, or a word from the question: \(known).
      PERIOD is a phrase such as today, last week, this month, last 3 months, in October, in 2026. \
      Leave out SUBJECT or PERIOD when the question has none.
      """
  }

  /// One short line, or nil for "none" and anything that isn't a rewording.
  static func firstLine(_ text: String) -> String? {
    let line = text.split(whereSeparator: \.isNewline).first
      .map { $0.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\"“”`*"))) }
    guard let line, !line.isEmpty, line.count <= 160, !line.lowercased().hasPrefix("none") else { return nil }
    return line
  }
}
