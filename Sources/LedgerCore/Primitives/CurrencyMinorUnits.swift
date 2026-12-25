/// How many decimal places a currency's smallest unit has (ISO 4217), for dividing money.
public enum CurrencyMinorUnits {
  private static let none: Set<String> = [
    "BIF", "CLP", "DJF", "GNF", "ISK", "JPY", "KMF", "KRW", "PYG", "RWF", "UGX", "UYI", "VND",
    "VUV", "XAF", "XOF", "XPF",
  ]
  private static let three: Set<String> = ["BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND"]
  private static let four: Set<String> = ["CLF", "UYW"]

  /// 2 for a currency that isn't listed.
  public static func digits(for unitCode: String) -> Int {
    if none.contains(unitCode) { return 0 }
    if three.contains(unitCode) { return 3 }
    return four.contains(unitCode) ? 4 : 2
  }
}

extension CurrencyAmount {
  /// The decimal places a share of this amount is rounded to: the currency's own, or more when
  /// the amount itself is finer. `100` and `100.00` give the same answer.
  public var shareScale: Int {
    // `description` drops trailing zeros, so how the amount was typed doesn't matter.
    let used = (try? ExactDecimal(amount.description))?.sourceScale ?? amount.sourceScale
    return max(CurrencyMinorUnits.digits(for: unitCode), used)
  }
}
