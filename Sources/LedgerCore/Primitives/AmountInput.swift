/// Reads an amount the way people write one: "1250", "1250.50", "1,250.50" or "12,34,567".
///
/// Grouping commas are dropped only when they stand where a thousands or a lakh separator can
/// stand. Anything else ("12,5,0", "4,00", "1,25") could mean two different amounts, so it is
/// refused rather than guessed: a wrong guess is wrong money.
public enum AmountInput {
  /// The plain literal `ExactDecimal` reads, or nil when `text` isn't one clear amount.
  public static func literal(_ text: String) -> String? {
    let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
    var trimmed = text.drop(while: isSpace)
    while let last = trimmed.last, isSpace(last) { trimmed.removeLast() }
    guard trimmed.contains(",") else {
      return (try? ExactDecimal(String(trimmed))) == nil ? nil : String(trimmed)
    }
    var sign = ""
    if let first = trimmed.first, first == "-" || first == "+" {
      sign = String(first)
      trimmed.removeFirst()
    }
    let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count <= 2, parts.count == 1 || !parts[1].isEmpty else { return nil }
    let groups = parts[0].split(separator: ",", omittingEmptySubsequences: false)
    guard let head = groups.first, let tail = groups.last, tail.count == 3 else { return nil }
    let middle = groups.dropFirst().dropLast()
    let isThousands = (1...3).contains(head.count) && middle.allSatisfy { $0.count == 3 }
    let isLakhs = (1...2).contains(head.count) && middle.allSatisfy { $0.count == 2 }
    guard isThousands || isLakhs else { return nil }
    let literal = sign + groups.joined() + (parts.count == 2 ? ".\(parts[1])" : "")
    return (try? ExactDecimal(literal)) == nil ? nil : literal
  }
}
