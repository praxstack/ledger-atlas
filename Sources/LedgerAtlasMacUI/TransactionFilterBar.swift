import LedgerCore
import SwiftUI

/// Search, one Filter menu, and a token for each filter that is on. Beside the menu are only the two
/// filters used most, what waits for a look and Splits, and only when the ledger has any, so a list with no filters has no row of "All …" menus above it.
struct TransactionFilterBar: View {
  @Binding var filter: LedgerBrowseFilter
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let tags: [LedgerTag]
  let hasSplits: Bool
  /// Entries the app added that nobody has looked at yet.
  let waitingIDs: Set<String>

  @Environment(\.ledgerFormatter) private var formatter
  @FocusState private var searchIsFocused: Bool
  @FocusState private var menuIsFocused: Bool

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      searchField.frame(minWidth: 180, idealWidth: 240, maxWidth: 260)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: LedgerTheme.Space.s) {
          filterMenu
          if !waitingIDs.isEmpty, filter.onlyIDs == nil {
            Button(LedgerReviewMode.waitingText(waitingIDs.count)) { filter.onlyIDs = waitingIDs }
              .buttonStyle(LedgerSecondaryButtonStyle())
              .help("Show what was added for you and not reviewed yet")
          }
          if hasSplits, !filter.splitsOnly {
            Button("Splits") { filter.splitsOnly = true }
              .buttonStyle(LedgerSecondaryButtonStyle())
              .help("Show only payments split over several categories")
          }
          ForEach(tokens) { token in
            Button {
              token.remove(&filter)
            } label: {
              HStack(spacing: LedgerTheme.Space.xs) {
                Text(token.title).lineLimit(1)
                Image(systemName: "xmark").font(LedgerTheme.Typeface.captionEmphasis)
              }
            }
            .buttonStyle(LedgerPrimaryButtonStyle())
            .help("Remove this filter")
            .accessibilityLabel("Remove filter: \(token.title)")
          }
          if filter.isActive {
            Button("Clear filters") { filter = LedgerBrowseFilter() }
              .buttonStyle(.plain)
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.accent)
              .accessibilityLabel("Clear filters")
              .keyboardShortcut("k", modifiers: [.command, .shift])
          }
        }
      }
      // On macOS 26 a scroll view right under the toolbar draws the toolbar's edge effect over
      // itself, which washed this row out to white in light mode.
      .hidingScrollEdgeEffect()
    }
    .focusedSceneValue(\.ledgerFind, { searchIsFocused = true })
  }

  private var searchField: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      Image(systemName: "magnifyingglass")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
        .accessibilityHidden(true)
      TextField("Search", text: $filter.text, prompt: Text("Search all transactions"))
        .textFieldStyle(.plain)
        .font(LedgerTheme.Typeface.secondary)
        .focused($searchIsFocused)
        .accessibilityLabel("Search ledger")
      if !filter.text.isEmpty {
        Button {
          filter.text = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkTertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, LedgerTheme.Space.s)
    .frame(height: 26)
    .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.control))
    .overlay(focusRing(searchIsFocused))
  }

  /// The keyboard focus ring for the plain search field and menu (Full Keyboard Access).
  private func focusRing(_ focused: Bool) -> some View {
    RoundedRectangle(cornerRadius: LedgerTheme.Radius.control)
      .strokeBorder(focused ? LedgerTheme.accent : LedgerTheme.hairline, lineWidth: focused ? 2 : 0.5)
  }

  // MARK: Menu

  private var filterMenu: some View {
    Menu {
      belongsTo
      Divider()
      looksLike
    } label: {
      menuLabel
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .focused($menuIsFocused)
    .help("Show only some transactions")
    .accessibilityLabel("Filter")
    .accessibilityValue(tokens.isEmpty ? "none" : tokens.map(\.title).joined(separator: ", "))
  }

  @ViewBuilder private var belongsTo: some View {
    choice("Account", "All accounts", $filter.accountID, accountOptions)
    choice("Category", "All categories", $filter.categoryID, categoryOptions)
    if !tags.isEmpty { choice("Tag", "All tags", $filter.tagID, tagOptions) }
    Menu("Kind") {
      ForEach(LedgerTransactionKind.allCases, id: \.self) { kind in
        Toggle(kind.rawValue.capitalized, isOn: kindBinding(kind))
      }
    }
  }

  /// Open accounts in their own order, then the closed ones, whose entries are still here.
  private var accountOptions: [(String, String)] {
    accounts.filter { $0.lifecycle == .active }.map { ($0.id, $0.name) }
      + accounts.filter { $0.lifecycle != .active }.map { ($0.id, "\($0.name) (closed)") }
  }

  /// Like the accounts, by full name. A merged category has no entries left to show.
  private var categoryOptions: [(String, String)] {
    let tree = CategoryTree(categories)
    func named(_ isOpen: Bool) -> [(String, String)] {
      categories.filter { ($0.lifecycle == .active) == isOpen && !$0.isMergedAway }
        .map { ($0.id, tree.label(for: $0.id) ?? $0.name) }
        .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }
    return named(true) + named(false).map { ($0.0, "\($0.1) (closed)") }
  }

  private var tagOptions: [(String, String)] {
    AnnotationPresentation.sortedTags(tags).map { ($0.id, $0.name) }
  }

  @ViewBuilder private var looksLike: some View {
    Toggle("With a note", isOn: $filter.withNote)
    if hasSplits { Toggle("Split purchases", isOn: $filter.splitsOnly) }
    Toggle("Show deleted", isOn: $filter.includesClosed)
  }

  private var menuLabel: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      Image(systemName: "line.3.horizontal.decrease")
        .font(LedgerTheme.Typeface.captionEmphasis)
      Text("Filter").font(LedgerTheme.Typeface.secondary.weight(.medium))
    }
    .foregroundStyle(LedgerTheme.ink)
    .padding(.horizontal, 10)
    .frame(height: 26)
    .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.control))
    .overlay(focusRing(menuIsFocused))
    .contentShape(.rect)
  }

  private func choice(
    _ title: String, _ all: String, _ selection: Binding<String?>, _ options: [(String, String)]
  ) -> some View {
    Menu(title) {
      Picker(title, selection: selection) {
        Text(all).tag(String?.none)
        ForEach(options, id: \.0) { option in
          Text(option.1).tag(Optional(option.0))
        }
      }
      .pickerStyle(.inline)
      .labelsHidden()
    }
  }

  private func kindBinding(_ kind: LedgerTransactionKind) -> Binding<Bool> {
    Binding(
      get: { filter.kinds.contains(kind) },
      set: { isOn in
        if isOn { filter.kinds.insert(kind) } else { filter.kinds.remove(kind) }
      })
  }

  // MARK: Tokens

  private struct Token: Identifiable {
    let id: String
    let title: String
    let remove: (inout LedgerBrowseFilter) -> Void
  }

  /// The filters that are on. The search text shows in its own field, and a picked day in the
  /// month's header.
  private var tokens: [Token] {
    var result: [Token] = []
    if let id = filter.accountID {
      let name = accounts.first { $0.id == id }?.name ?? "Account"
      result.append(Token(id: "account", title: name) { $0.accountID = nil })
    }
    if let id = filter.categoryID {
      let name = categories.first { $0.id == id }?.name ?? "Category"
      result.append(Token(id: "category", title: name) { $0.categoryID = nil })
    }
    if let dates = filter.dates {
      let title = "\(formatter.date(dates.lowerBound)) – \(formatter.date(dates.upperBound))"
      result.append(Token(id: "dates", title: title) { $0.dates = nil })
    }
    if let id = filter.tagID {
      let name = tags.first { $0.id == id }?.name ?? "Tag"
      result.append(Token(id: "tag", title: "#\(name)") { $0.tagID = nil })
    }
    for kind in LedgerTransactionKind.allCases where filter.kinds.contains(kind) {
      result.append(
        Token(id: kind.rawValue, title: kind.rawValue.capitalized) { $0.kinds.remove(kind) })
    }
    if filter.withNote { result.append(Token(id: "note", title: "With a note") { $0.withNote = false }) }
    if filter.splitsOnly {
      result.append(Token(id: "splits", title: "Splits") { $0.splitsOnly = false })
    }
    if filter.onlyIDs != nil {
      result.append(Token(id: "review", title: "To review") { $0.onlyIDs = nil })
    }
    if !filter.includesClosed {
      result.append(Token(id: "deleted", title: "Deleted hidden") { $0.includesClosed = true })
    }
    return result
  }
}
