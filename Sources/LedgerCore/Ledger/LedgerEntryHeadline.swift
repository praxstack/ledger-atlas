/// The name of an entry and the words filed with it, read from its note.
///
/// A note's first line says who was paid. Many notes also carry a run of words in angle brackets,
/// `Cursor <AI, Coding>`, which buried the name. The note itself is never changed: this only
/// decides what a row shows.
public struct LedgerEntryHeadline: Equatable, Sendable {
  /// The first line that says something once the bracketed words are out. Nil when none does.
  public let name: String?
  /// The bracketed words, in the order written, each once.
  public let labels: [String]

  public init(note: String?) {
    var name: String?
    var labels: [String] = []
    var seen: Set<String> = []
    for line in (note ?? "").split(whereSeparator: \.isNewline) {
      let (text, words) = Self.split(line)
      if name == nil, !text.isEmpty { name = text }
      for word in words where seen.insert(word.lowercased()).inserted { labels.append(word) }
    }
    self.name = name
    self.labels = labels
  }

  /// `line` without its `<…>` runs, and the words in them. "5 < 6 and 7 > 3" has none: a run
  /// starts and ends right at its brackets.
  private static func split(_ line: Substring) -> (text: String, words: [String]) {
    var rest = line
    var kept = ""
    var words: [String] = []
    while let open = rest.firstIndex(of: "<") {
      let inside = rest[rest.index(after: open)...]
      guard let close = inside.firstIndex(of: ">") else { break }
      let run = inside[..<close]
      kept += rest[..<open]
      if let first = run.first, let last = run.last, !first.isWhitespace, !last.isWhitespace,
        !run.contains("<")
      {
        words += run.split(separator: ",").map { trimmed($0) }.filter { !$0.isEmpty }
        kept += " "
      } else {
        // Not a run of words: the bracket is part of the text.
        kept += "<"
        rest = inside
        continue
      }
      rest = rest[rest.index(after: close)...]
    }
    kept += rest
    return (trimmed(kept), words)
  }

  private static func trimmed(_ text: some StringProtocol) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
