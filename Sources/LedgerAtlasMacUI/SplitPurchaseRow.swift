import LedgerCore
import SwiftUI

/// A split purchase in Transactions and Search: one row with its name, its categories and all that
/// was paid, so a search or filter that matches one line doesn't show a partial amount as if it
/// were the whole expense.
struct SplitPurchaseRow: View {
  let purchase: LedgerSplitPurchase
  let accountNames: [String: String]
  let categoryNames: [String: String]
  var tags: [String] = []
  var isUnseen = false
  var isWide = false
  /// Whether its parts show under it. Nil where they can't be shown.
  var showsLines: Binding<Bool>? = nil
  @Environment(\.ledgerFormatter) private var formatter

  static let kindName = "Split purchase"

  /// Its categories, each named once, in the order of its lines.
  static func categories(
    of purchase: LedgerSplitPurchase, names: [String: String]
  ) -> [String] {
    var seen = Set<String>()
    return purchase.lines.map(\.categoryID).filter { seen.insert($0).inserted }
      .compactMap { names[$0] }
  }

  static func title(_ purchase: LedgerSplitPurchase) -> String {
    LedgerEntryHeadline(note: purchase.note).name ?? kindName
  }

  static func detail(
    _ purchase: LedgerSplitPurchase, accountNames: [String: String],
    categoryNames: [String: String], tags: [String]
  ) -> String {
    let categories = categories(of: purchase, names: categoryNames).joined(separator: ", ")
    return [
      accountNames[purchase.accountID], categories.isEmpty ? nil : "Split: \(categories)",
    ].compactMap { $0 }.joined(separator: " · ")
      + tags.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
      .map { " · #\($0)" }.joined()
  }

  var body: some View {
    let title = Self.title(purchase)
    let detail = Self.detail(
      purchase, accountNames: accountNames, categoryNames: categoryNames, tags: tags)
    let total = Self.spent(purchase)
    let names = Self.categories(of: purchase, names: categoryNames)
    let spoken = [
      title, title == Self.kindName ? nil : Self.kindName,
      ledgerCount(purchase.lines.count, "part", "parts"), detail.isEmpty ? nil : detail,
      formatter.hidesAmounts
        ? LedgerDisplayFormatter.hiddenAmountLabel : formatter.parts(total, sign: .always).text,
    ].compactMap { $0 }.joined(separator: ", ")

    TransactionRow(
      symbol: Self.symbol, swatch: LedgerTheme.swatch(for: Self.kindName), name: title,
      filing: ledgerCount(names.count, "category", "categories"),
      keys: names.map(LedgerTheme.paletteColor(for:)),
      account: accountNames[purchase.accountID] ?? "", tags: tags.map { "#\($0)" }, isUnseen: isUnseen,
      amount: total, sign: .always, isWide: isWide
    ) {
      if let showsLines {
        Button {
          showsLines.wrappedValue.toggle()
        } label: {
          Image(systemName: showsLines.wrappedValue ? "chevron.up" : "chevron.down")
            .font(LedgerTheme.Typeface.captionEmphasis)
            .ledgerRowInk(LedgerTheme.inkSecondary)
            .frame(width: 28, height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Self.linesTitle(shown: showsLines.wrappedValue))
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(isUnseen ? "\(spoken), not reviewed yet" : spoken)
    .accessibilityActions {
      if let showsLines {
        Button(Self.linesTitle(shown: showsLines.wrappedValue)) {
          showsLines.wrappedValue.toggle()
        }
      }
    }
  }

  static let symbol = "square.split.2x1"

  static func linesTitle(shown: Bool) -> String { shown ? "Hide its parts" : "Show its parts" }

  /// A purchase is money out, shown with a minus like any expense.
  static func spent(_ purchase: LedgerSplitPurchase) -> CurrencyAmount {
    let amount = purchase.parentAmount
    guard let zero = try? ExactDecimal("0"), let negative = try? zero.subtracting(amount.amount),
      let result = try? CurrencyAmount(unitCode: amount.unitCode, amount: negative)
    else { return amount }
    return result
  }
}

/// One line of a split purchase: what it was for and its part of the amount.
struct SplitLineRow: View {
  let line: LedgerSplitLine
  let categoryNames: [String: String]
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let category = categoryNames[line.categoryID] ?? "Category"
    let title = line.description ?? category
    let detail = line.description == nil ? nil : category
    HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
      LedgerColorKey(LedgerTheme.paletteColor(for: category))
      Text(title).font(LedgerTheme.Typeface.body).ledgerRowInk(LedgerTheme.ink)
      if let detail {
        Text(detail).font(LedgerTheme.Typeface.caption).ledgerRowInk(LedgerTheme.inkSecondary)
      }
      Spacer(minLength: LedgerTheme.Space.s)
      MoneyText(line.amount, size: .row).fixedSize()
    }
    .lineLimit(1)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      [
        title, detail,
        formatter.hidesAmounts
          ? LedgerDisplayFormatter.hiddenAmountLabel : formatter.parts(line.amount).text,
      ].compactMap { $0 }.joined(separator: ", "))
  }
}
