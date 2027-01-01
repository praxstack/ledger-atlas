import AppKit
import LedgerCore
import SwiftUI

/// One payment in a list. The same five things always sit in the same places: the category's
/// tile, who was paid, what it is filed under, the account and the amount. With room they are
/// columns on one line; without it the category and account go under the name.
struct TransactionRow<Actions: View>: View {
  let symbol: String
  /// The category the tile is coloured by. Nil for none, or for several.
  let category: String?
  var isMoneyIn = false
  let name: String
  /// The category, or what stands in its place.
  var filing: String? = nil
  /// A category to file it under, in the category's place.
  var suggestion: TransactionSuggestion? = nil
  /// The categories of a split payment; the first five show, as colour keys.
  var keys: [String] = []
  var account = ""
  var tags: [String] = []
  /// The one state the row shows in words, such as "Refund".
  var badge: String? = nil
  /// Waits for a look (To Review).
  var isUnseen = false
  var isDeleted = false
  let amount: CurrencyAmount
  let sign: LedgerDisplayFormatter.SignStyle
  /// What a transfer between currencies received.
  var conversion: String? = nil
  var isWide = false
  /// Quick actions, shown while the pointer is over the row.
  @ViewBuilder let actions: Actions

  @Environment(\.ledgerCategoryColours) private var colours

  static var filingWidth: CGFloat { 150 }
  static var accountWidth: CGFloat { 140 }

  var body: some View {
    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(.symbol(symbol), swatch: colours.swatch(for: category, isMoneyIn: isMoneyIn))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        nameLine
        if !isWide, suggestion != nil || !detail.isEmpty {
          HStack(spacing: LedgerTheme.Space.xs) {
            suggestion
            colourKeys
            detailText(detail)
          }
        }
      }
      .layoutPriority(1)
      Spacer(minLength: LedgerTheme.Space.s)
      actions
      if isWide {
        HStack(spacing: LedgerTheme.Space.xs) {
          suggestion
          colourKeys
          if suggestion == nil { detailText(filing ?? "") }
        }
        .frame(width: Self.filingWidth, alignment: .leading)
        detailText(account)
          .frame(width: Self.accountWidth, alignment: .leading)
      }
      VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
        MoneyText(amount, size: .row, sign: sign)
        if let conversion {
          detailText(conversion).monospacedDigit()
        }
      }
      .fixedSize()
      .frame(minWidth: isWide ? 110 : nil, alignment: .trailing)
    }
    .frame(minHeight: LedgerTheme.Metrics.tableRow - 4)
    .padding(.vertical, LedgerTheme.Space.xxs)
  }

  private var nameLine: some View {
    HStack(spacing: LedgerTheme.Space.s) {
      if isUnseen {
        Circle()
          .fill(LedgerTheme.accent)
          .frame(width: 7, height: 7)
          .help("Added for you and not reviewed yet")
      }
      Text(name)
        .font(LedgerTheme.Typeface.body)
        .ledgerRowInk(LedgerTheme.ink)
        .strikethrough(isDeleted)
        .lineLimit(1)
        .layoutPriority(1)
      if let badge {
        Text(badge)
          .font(LedgerTheme.Typeface.caption)
          .ledgerRowInk(LedgerTheme.inkSecondary)
          .padding(.horizontal, LedgerTheme.Space.xs + 2)
          .padding(.vertical, 1)
          .background(LedgerTheme.fieldFill, in: .capsule)
          .fixedSize()
      }
      if isWide, !tags.isEmpty { detailText(tags.joined(separator: " ")) }
    }
  }

  private var detail: String {
    ([suggestion == nil ? filing : nil, account.isEmpty ? nil : account] + tags).compactMap { $0 }
      .joined(separator: " · ")
  }

  @ViewBuilder private var colourKeys: some View {
    if !keys.isEmpty {
      HStack(spacing: LedgerTheme.Space.xxs) {
        ForEach(Array(keys.prefix(5).enumerated()), id: \.offset) {
          LedgerColorKey(colours.color(for: $0.element))
        }
      }
    }
  }

  private func detailText(_ text: String) -> some View {
    Text(text)
      .font(LedgerTheme.Typeface.caption)
      .ledgerRowInk(LedgerTheme.inkSecondary)
      .lineLimit(1)
      .truncationMode(.tail)
  }
}

extension TransactionRow where Actions == EmptyView {
  /// A search result, laid out like a Transactions row on two lines.
  init(
    _ entry: LedgerBrowseEntry, _ words: TransactionPresentation, conversion: String?
  ) {
    self.init(entry, words, conversion: conversion) { EmptyView() }
  }
}

extension TransactionRow {
  init(
    _ entry: LedgerBrowseEntry, _ words: TransactionPresentation, conversion: String?,
    isUnseen: Bool = false, looksRepeated: Bool = false,
    suggestion: TransactionSuggestion? = nil, isWide: Bool = false,
    @ViewBuilder actions: () -> Actions
  ) {
    let signed = LedgerBrowseList.signedAmount(entry)
    self.init(
      symbol: LedgerCategorySymbol.name(for: words.category, kind: entry.reportKind),
      category: words.category, isMoneyIn: words.isMoneyIn, name: words.name, filing: words.filing,
      suggestion: suggestion, account: words.account, tags: words.tags,
      badge: looksRepeated
        ? "Twice?" : entry.isRefund && words.name != words.kind ? words.kind : nil, isUnseen: isUnseen,
      isDeleted: entry.lifecycle == .tombstoned, amount: signed.amount, sign: signed.sign,
      conversion: conversion, isWide: isWide, actions: actions)
  }
}

/// A category for an entry without one. Pressing it files the entry there.
struct TransactionSuggestion: View {
  let category: String
  let accept: () -> Void

  var body: some View {
    Button(action: accept) {
      Label("\(category)?", systemImage: "sparkles")
        .labelStyle(.titleAndIcon)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.ink)
        .lineLimit(1)
        .padding(.horizontal, LedgerTheme.Space.s)
        .padding(.vertical, LedgerTheme.Space.xxs)
        .background(LedgerTheme.accentSoft, in: .capsule)
        .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .help("File under \(category), like the others with this name")
    .accessibilityLabel("\(category), suggested category")
  }
}

// MARK: Selection

/// A list row's background: a soft accent fill and a bar at its leading edge while it is
/// selected. The system's own fill is the person's accent colour at full strength, which on a
/// list of figures shouts over them.
struct LedgerSelectedRowBackground: View {
  let isSelected: Bool
  /// The arrow keys move this selection: an accent line goes round it.
  var hasFocus = false
  var barInset = LedgerTheme.Space.s

  var body: some View {
    if isSelected {
      RoundedRectangle(cornerRadius: LedgerTheme.Radius.row)
        .fill(LedgerTheme.selectionFill)
        .overlay(alignment: .leading) {
          Capsule().fill(LedgerTheme.accent).frame(width: 3)
            .padding(.vertical, barInset)
        }
        .overlay {
          if hasFocus {
            RoundedRectangle(cornerRadius: LedgerTheme.Radius.row)
              .strokeBorder(LedgerTheme.accent, lineWidth: 1)
          }
        }
    }
  }
}

/// Turns off the system's fill for selected rows in the table this view sits in, and says so. If
/// a macOS version builds its list from something else, nothing changes: the system's fill stays
/// and the row's inks follow it (`ledgerRowInk`).
struct QuietTableSelection: NSViewRepresentable {
  let isQuiet: () -> Void

  func makeNSView(context: Context) -> Finder { Finder(isQuiet: isQuiet) }
  func updateNSView(_ view: Finder, context: Context) { view.apply() }

  final class Finder: NSView {
    private let isQuiet: () -> Void
    private var hasReported = false

    init(isQuiet: @escaping () -> Void) {
      self.isQuiet = isQuiet
      super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      apply()
    }

    func apply() {
      guard window != nil, let table = enclosingScrollView?.documentView as? NSTableView else {
        return
      }
      if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
      guard !hasReported else { return }
      hasReported = true
      // Not while SwiftUI is still updating the row this sits in. Every row says it once, and the
      // row may be gone by then: without the word, a selected row would have no fill at all.
      Task { [isQuiet] in isQuiet() }
    }
  }
}

/// Keeps a selected row's own inks once the system's strong fill is off.
struct QuietRowInks: ViewModifier {
  let isQuiet: Bool
  @Environment(\.backgroundProminence) private var prominence

  func body(content: Content) -> some View {
    content.environment(\.backgroundProminence, isQuiet ? .standard : prominence)
  }
}
