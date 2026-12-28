import AppKit
import LedgerCore
import LedgerStore
import SwiftUI

extension EnvironmentValues {
  /// The width of the window's content. 0 until the first layout.
  @Entry var ledgerWindowWidth: CGFloat = 0
}

/// Tells the screens inside how wide the window is.
struct MeasuresWindowWidth: ViewModifier {
  @State private var width: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .environment(\.ledgerWindowWidth, width)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
  }
}

/// Daily, Calendar, Monthly, Total and Note views over `LedgerBrowser`, with filters, paging and
/// a selection that stays on its page after an edit.
struct LedgerBrowseList: View {
  let transactions: [LedgerTransactionSnapshot]
  let hiddenIDs: Set<String>
  /// Lines of `splitPurchases`: counted in every total, but not rows of their own.
  var splitLineIDs: Set<String> = []
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let splitPurchases: [LedgerSplitPurchase]
  /// The selected entries. One shows in the inspector; more than one shows the bulk bar (#168).
  @Binding var selectedIDs: Set<String>
  let copy: (String) -> Void
  /// Deletes one entry. Nil while the ledger is read-only.
  var tombstone: ((String) -> Void)?
  /// Brings deleted entries back (#236). Nil while the ledger is read-only.
  var reopen: (([String]) -> Void)?
  var tags: [LedgerTag] = []
  /// Tag links by revision ID, from the snapshot.
  var revisionTags: [String: LedgerTagLinks] = [:]
  var editEntry: ((String) -> Void)?
  var refund: ((String) -> Void)?
  var splitEntry: ((String) -> Void)?
  var changeDate: ((String) -> Void)?
  var editTags: ((String) -> Void)?
  var saveAsTemplate: ((String) -> Void)?
  var editSplit: ((LedgerSplitPurchase) -> Void)?
  var closeSplit: ((LedgerSplitPurchase) -> Void)?
  /// A bulk change on the given entries (#168). Nil while the ledger is read-only.
  var bulkEdit: ((LedgerBulkChange, [String]) -> Void)?
  /// Opens the entry form on a day the calendar shows as empty (#174).
  var addEntry: ((SourceLocalDate) -> Void)?
  /// The list opens at today and says how many entries are dated later (#285). False lists
  /// everything.
  var listsUpToToday = true

  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerToday) private var today
  @Environment(\.ledgerWindowWidth) private var windowWidth
  /// The inspector as the person last left it, kept across visits and launches: -1 until they
  /// touch it, then 0 hidden or 1 shown. Until then the first settled layout picks a default by
  /// width, so a small display is not left with a cramped table (see `body`).
  @AppStorage(LedgerBrowseList.inspectorDefaultsKey) private var inspectorChoiceRaw = -1
  /// The latest detail width, measured while the inspector is hidden.
  @State private var measuredWidth: CGFloat = 0
  @FocusState private var searchIsFocused: Bool
  @FocusState private var focusedFilter: String?
  @State private var browser = LedgerBrowser(transactions: [])
  @State private var mode: LedgerBrowseMode = .daily
  @State private var filter = LedgerBrowseFilter()
  @State private var pageIndex = 0
  /// The person asked for the entries dated after today.
  @State private var showsLater = false
  /// How many entries this view matches that are dated after today.
  @State private var laterCount = 0
  /// Entries dated after today are left out. Never so when there is nothing else to show.
  @State private var hidesLater = false
  @State private var page: LedgerBrowsePage?
  @State private var totals: [LedgerBrowseTotal] = []
  /// The floating totals' measured height; the list leaves that much room under its last row.
  @State private var totalsBarHeight: CGFloat = 0
  /// How many entries the view matches across all pages, for "Select all N".
  @State private var matchCount = 0
  /// The selected split purchase. It isn't in `selectedIDs`, whose entries bulk actions change: a
  /// split is edited as a whole.
  @State private var selectedSplitID: String?
  /// What the selected entries add up to, when more than one is selected (#237).
  @State private var selectionTotals: [LedgerBrowseTotal] = []
  @State private var calendarMonth: LedgerBrowseMonth?
  @State private var calendarDays: [LedgerBrowseDay] = []
  @State private var emptyDays: [SourceLocalDate] = []
  /// True until the first index of this ledger is built; large ledgers build off the main thread.
  @State private var isLoading = true
  /// Bumped on every rebuild so a slower, older build never replaces a newer one.
  @State private var buildGeneration = 0

  /// The detail width that leaves room for the table beside a 320 pt inspector. Below it the
  /// inspector starts hidden; ⌥⌘I still shows it.
  static let inspectorAutoShowWidth: CGFloat = 780
  /// In a window narrower than this, the five views fold into one menu. Side by side they pushed
  /// New into the toolbar's overflow menu. It goes by the window and not by this screen's own
  /// width: the picker's shape and the inspector change that width, so the two could keep
  /// changing each other without end.
  static let viewTabsMinimumWindowWidth: CGFloat = 1_100
  static let inspectorDefaultsKey = "transactions.inspector"
  static let showInspectorTitle = "Show Inspector"
  static let hideInspectorTitle = "Hide Inspector"

  private var inspectorChoice: Bool? {
    get { inspectorChoiceRaw < 0 ? nil : inspectorChoiceRaw == 1 }
    nonmutating set { inspectorChoiceRaw = newValue.map { $0 ? 1 : 0 } ?? -1 }
  }

  private var accountNames: [String: String] {
    Dictionary(accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  private var categoryNames: [String: String] {
    Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  private var tagNames: [String: String] {
    Dictionary(tags.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  /// What the view asks the browser for: the person's filter, and in Calendar the month on show,
  /// so its list and totals are that month's.
  private var query: LedgerBrowseFilter {
    var query = filter
    if mode == .calendar { query.month = calendarMonth }
    return query
  }

  /// The one selected entry; nil when none or several are selected.
  private var selectedID: String? { selectedIDs.count == 1 ? selectedIDs.first : nil }

  private var selectedEntry: LedgerBrowseEntry? {
    guard let selectedID else { return nil }
    return page?.entries.first { $0.id == selectedID }
  }

  private var purchasesByID: [String: LedgerSplitPurchase] {
    Dictionary(splitPurchases.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  private var selectedSplit: LedgerSplitPurchase? {
    guard let selectedSplitID, selectedIDs.isEmpty,
      Self.isShown(splitPurchase: selectedSplitID, on: page)
    else { return nil }
    return splitPurchases.first { $0.id == selectedSplitID }
  }

  /// Whether the page on screen has the purchase. After turning the page it hasn't, and then the
  /// inspector and the Delete key leave it alone.
  static func isShown(splitPurchase id: String, on page: LedgerBrowsePage?) -> Bool {
    page?.entries.contains { $0.splitPurchaseID == id } == true
  }

  /// The purchase to select instead of the one selected entry, once that entry was split and is
  /// only its first line.
  static func splitReplacing(_ selectedIDs: Set<String>, in browser: LedgerBrowser) -> String? {
    guard selectedIDs.count == 1, let id = selectedIDs.first else { return nil }
    return browser.entry(id: id)?.splitPurchaseID
  }

  /// What is highlighted in the list: entries by ID, or one split purchase.
  private var listSelection: Binding<Set<String>> {
    Binding(
      get: {
        selectedIDs.isEmpty ? Set(selectedSplitID.map { [Self.splitTag($0)] } ?? []) : selectedIDs
      },
      set: { picked in
        let choice = Self.selection(picked, splitIDs: splitPurchases.lazy.map(\.id))
        selectedIDs = choice.entries
        selectedSplitID = choice.split
      })
  }

  /// Apart from every transaction ID, because an older split has its first line's ID.
  static func splitTag(_ purchaseID: String) -> String { "split purchase \(purchaseID)" }

  /// Splits picked rows into entries and a split purchase. A purchase is only selected on its own,
  /// so Shift-click and ⌘A leave it out and bulk actions never meet its lines.
  static func selection(
    _ picked: Set<String>, splitIDs: some Sequence<String>
  ) -> (entries: Set<String>, split: String?) {
    let splits = splitIDs.filter { picked.contains(splitTag($0)) }
    let entries = picked.subtracting(splits.map(splitTag))
    return (entries, entries.isEmpty && splits.count == 1 ? splits[0] : nil)
  }

  private var showsInspector: Binding<Bool> {
    Binding(get: { inspectorChoice ?? false }, set: { inspectorChoice = $0 })
  }

  var body: some View {
    // In three parts, because one chain is more than the type checker can handle in reasonable
    // time.
    watchedLayout
      .onChange(of: selectedIDs) { _, picked in
        if !picked.isEmpty { selectedSplitID = nil }
        refreshSelectionTotals()
      }
      .onChange(of: showsLater) { _, _ in refresh(keepingSelection: true) }
      .onChange(of: today) { _, _ in refresh(keepingSelection: true) }
  }

  private var watchedLayout: some View {
    layout
      .focusedSceneValue(\.ledgerViewCSV, csvExport)
      .onAppear { rebuild() }
      .onChange(of: transactions) { _, _ in rebuild() }
      .onChange(of: hiddenIDs) { _, _ in rebuild() }
      .onChange(of: splitLineIDs) { _, _ in rebuild() }
      .onChange(of: splitPurchases) { _, _ in refresh(keepingSelection: true) }
      .onChange(of: revisionTags) { _, _ in rebuild() }
      .onChange(of: tags) { _, _ in rebuild() }
      .onChange(of: mode) { _, _ in
        if mode != .calendar { filter.day = nil }
        refresh(keepingSelection: true)
      }
      .onChange(of: filter) { _, _ in refresh(keepingSelection: true) }
      .onChange(of: pageIndex) { _, _ in refreshPage() }
  }

  private var layout: some View {
    VStack(alignment: .leading, spacing: 0) {
      controls
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.top, LedgerTheme.Space.m)
        .padding(.bottom, LedgerTheme.Space.s)
      if mode == .calendar {
        calendarGrid
          .padding(.horizontal, LedgerTheme.Space.l)
          .padding(.bottom, LedgerTheme.Space.s)
      }
      bulkBar
      laterBar
      Divider().overlay(LedgerTheme.hairline)
      content
      pager
    }
    .ledgerCanvas()
    .navigationSubtitle(subtitle)
    // Measured while the inspector is still hidden, so this is the whole detail width.
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measuredWidth = $0 }
    .task(id: measuredWidth > 0) {
      // The split view settles its columns over the first frames, so the default waits for a
      // moment and reads the width then. It decides once; after that only the toggle counts.
      guard inspectorChoice == nil, measuredWidth > 0 else { return }
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled, inspectorChoice == nil, measuredWidth > 0 else { return }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        inspectorChoice = measuredWidth >= Self.inspectorAutoShowWidth
      }
    }
    .inspector(isPresented: showsInspector) {
      LedgerTransactionInspector(
        entry: selectedEntry, purchase: selectedSplit, accountNames: accountNames,
        categoryNames: categoryNames, tagNames: tagNames, edit: editEntry, editSplit: editSplit)
        .inspectorColumnWidth(min: 260, ideal: LedgerTheme.Metrics.inspectorWidth, max: 400)
    }
    .toolbar {
      // The view switcher sits in the toolbar like any Mac app's (Mail, Finder), which keeps
      // the content for the filters, the totals and the table.
      ToolbarItem(placement: .principal) { modePicker }
      ToolbarItem {
        // A toolbar item speaks its label's title (an accessibility label is not used there), so
        // the title itself says what pressing it does.
        Button {
          showsInspector.wrappedValue.toggle()
          // Opening the inspector on nothing shows an empty panel; show the first entry.
          if showsInspector.wrappedValue, selectedIDs.isEmpty, selectedSplit == nil,
            let first = page?.entries.first
          {
            if let purchaseID = first.splitPurchaseID {
              selectedSplitID = purchaseID
            } else {
              selectedIDs = [first.id]
            }
          }
        } label: {
          Label(
            showsInspector.wrappedValue ? Self.hideInspectorTitle : Self.showInspectorTitle,
            systemImage: "sidebar.trailing")
        }
        .accessibilityLabel(
          showsInspector.wrappedValue ? Self.hideInspectorTitle : Self.showInspectorTitle)
        .help("Show or hide transaction details (⌥⌘I)")
        .keyboardShortcut("i", modifiers: [.command, .option])
      }
    }
  }

  /// File > Export > CSV: every row this view matches (all pages), in the order shown (#170), and
  /// each line of a split purchase. Entries dated after today are in it, shown or not: a file has
  /// no line saying some are left out.
  private var csvExport: LedgerViewCSV {
    let browser = browser
    let mode = mode
    let filter = query
    let transactions = transactions
    let revisionTags = revisionTags
    let names = LedgerCSVExport.Names(
      accounts: accountNames, categories: categories, tags: tagNames)
    return LedgerViewCSV(modeName: mode.rawValue) {
      let byID = Dictionary(
        transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let shown = browser.counted(mode: mode, filter: filter).compactMap {
        byID[browser.entries[$0].id]
      }
      return LedgerCSVExport.data(shown, names: names, revisionTags: revisionTags)
    }
  }

  // MARK: Controls

  /// Search and filter chips in one row. The chips scroll sideways rather than widen the
  /// window; the view switcher is in the toolbar.
  private var controls: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      searchField.frame(minWidth: 180, idealWidth: 240, maxWidth: 260)
      filterChips
    }
  }

  /// A narrow window folds the views into one menu named after the current view. macOS 27 leaves the
  /// words out of a toolbar menu or pop-up picker in an app built with the macOS 26 SDK, so the
  /// label style has to ask for them, although this label has no icon.
  @ViewBuilder private var modePicker: some View {
    if windowWidth > 0, windowWidth < Self.viewTabsMinimumWindowWidth {
      Menu {
        modeChoices.pickerStyle(.inline)
      } label: {
        Text(mode.title)
      }
      .labelStyle(.titleAndIcon)
      .fixedSize()
      .accessibilityLabel("Ledger view")
      .accessibilityValue(mode.title)
    } else {
      modeChoices.pickerStyle(.segmented).fixedSize().accessibilityLabel("Ledger view")
    }
  }

  private var modeChoices: some View {
    Picker("Ledger view", selection: $mode) {
      ForEach(LedgerBrowseMode.allCases, id: \.self) { mode in
        Text(mode.title).tag(mode)
      }
    }
    .labelsHidden()
  }

  private var searchField: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      Image(systemName: "magnifyingglass")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
        .accessibilityHidden(true)
      TextField("Search", text: $filter.text, prompt: Text("Search notes, amounts, accounts"))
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

  /// The keyboard focus ring for the plain search field and chips (Full Keyboard Access).
  private func focusRing(_ focused: Bool, ring: Color = LedgerTheme.accent) -> some View {
    RoundedRectangle(cornerRadius: LedgerTheme.Radius.control)
      .strokeBorder(focused ? ring : LedgerTheme.hairline, lineWidth: focused ? 2 : 0.5)
  }

  private var filterChips: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: LedgerTheme.Space.s) {
        filterMenu(accountTitle, active: filter.accountID != nil, label: "Filter by account") {
          Picker("Account", selection: $filter.accountID) {
            Text("All accounts").tag(String?.none)
            ForEach(accounts, id: \.id) { account in
              Text(account.name).tag(Optional(account.id))
            }
          }
          .pickerStyle(.inline)
        }
        filterMenu(categoryTitle, active: filter.categoryID != nil, label: "Filter by category") {
          Picker("Category", selection: $filter.categoryID) {
            Text("All categories").tag(String?.none)
            ForEach(categories, id: \.id) { category in
              Text(category.name).tag(Optional(category.id))
            }
          }
          .pickerStyle(.inline)
        }
        if !tags.isEmpty {
          filterMenu(tagTitle, active: filter.tagID != nil, label: "Filter by tag") {
            Picker("Tag", selection: $filter.tagID) {
              Text("All tags").tag(String?.none)
              ForEach(AnnotationPresentation.sortedTags(tags), id: \.id) { tag in
                Text(tag.name).tag(Optional(tag.id))
              }
            }
            .pickerStyle(.inline)
          }
        }
        filterMenu(
          kindsTitle, active: !filter.kinds.isEmpty || !filter.includesClosed, label: "Filter by kind"
        ) {
          ForEach(LedgerTransactionKind.allCases, id: \.self) { kind in
            Toggle(kind.rawValue.capitalized, isOn: kindBinding(kind))
          }
          Divider()
          Toggle("Show deleted", isOn: $filter.includesClosed)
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

  private var accountTitle: String {
    filter.accountID.flatMap { accountNames[$0] } ?? "All accounts"
  }

  private var categoryTitle: String {
    filter.categoryID.flatMap { categoryNames[$0] } ?? "All categories"
  }

  private var tagTitle: String {
    filter.tagID.flatMap { tagNames[$0] }.map { "#\($0)" } ?? "All tags"
  }

  private var kindsTitle: String {
    let kinds = LedgerTransactionKind.allCases.filter { filter.kinds.contains($0) }
      .map { $0.rawValue.capitalized }
    let base = kinds.isEmpty ? "All kinds" : kinds.joined(separator: ", ")
    return filter.includesClosed ? base : "\(base) · deleted hidden"
  }

  /// A filter chip that opens a menu. An active filter is told three ways: its own value as the
  /// title, a check mark, and the solid accent fill (on-accent text keeps 4.5:1 and 7:1).
  private func filterMenu<Content: View>(
    _ title: String, active: Bool, label: String, @ViewBuilder content: () -> Content
  ) -> some View {
    Menu {
      content()
    } label: {
      HStack(spacing: LedgerTheme.Space.xs) {
        if active {
          Image(systemName: "checkmark").font(LedgerTheme.Typeface.caption.weight(.bold))
        }
        Text(title).font(LedgerTheme.Typeface.secondary.weight(.medium)).lineLimit(1)
        Image(systemName: "chevron.down").font(LedgerTheme.Typeface.caption.weight(.semibold))
      }
      .foregroundStyle(active ? LedgerTheme.onAccent : LedgerTheme.ink)
      .padding(.horizontal, 10)
      .frame(height: 26)
      .background(
        active ? LedgerTheme.accent : LedgerTheme.fieldFill,
        in: .rect(cornerRadius: LedgerTheme.Radius.control))
      .overlay(focusRing(focusedFilter == label, ring: active ? LedgerTheme.ink : LedgerTheme.accent))
      .contentShape(.rect)
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .focused($focusedFilter, equals: label)
    .accessibilityLabel(label)
    .accessibilityValue(title)
  }

  private func kindBinding(_ kind: LedgerTransactionKind) -> Binding<Bool> {
    Binding(
      get: { filter.kinds.contains(kind) },
      set: { isOn in
        if isOn { filter.kinds.insert(kind) } else { filter.kinds.remove(kind) }
      })
  }

  // MARK: Summary

  /// "55 transactions", or "55 of 312 transactions" while a filter or search narrows them.
  private var subtitle: String {
    guard let page else { return "" }
    let total = browser.rowCount + splitPurchases.count
    let shown = page.matchCount
    let noun = shown == 1 ? "transaction" : "transactions"
    return filter.isActive && total != shown
      ? "\(shown) of \(total) \(noun)" : "\(shown) \(noun)"
  }

  /// Money in, spending and net for what is shown, in a bar that floats over the foot of the
  /// list, so the rows start right under the filters and the totals stay in view while they
  /// scroll. Solid, not glass: figures are never set on glass. One group per currency, side by
  /// side while they fit and stacked when they do not.
  private var totalsBar: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .lastTextBaseline, spacing: LedgerTheme.Space.xxl) { totalsGroups }
      VStack(alignment: .leading, spacing: LedgerTheme.Space.s) { totalsGroups }
    }
    .padding(.horizontal, LedgerTheme.Space.xxl)
    .padding(.vertical, LedgerTheme.Space.s)
    .background(LedgerTheme.card, in: .rect(cornerRadius: LedgerTheme.Radius.panel, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: LedgerTheme.Radius.panel, style: .continuous)
        .strokeBorder(LedgerTheme.hairline)
    }
    .shadow(color: LedgerTheme.cardShadow, radius: 12, y: 4)
    // Combined, so VoiceOver reads the captions and figures as one line.
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder private var totalsGroups: some View {
    ForEach(totals, id: \.unitCode) { total in
      HStack(alignment: .lastTextBaseline, spacing: LedgerTheme.Space.xl) {
        if let figures = Self.summaryFigures(total) {
          // Money in is green with "+"; spending stays in ink; net carries its sign.
          LedgerSummaryFigure("Money in", MoneyText(figures.income, size: .row, sign: .always))
          LedgerSummaryFigure("Spending", MoneyText(figures.expense, size: .row, sign: .never, tone: .neutral))
          LedgerSummaryFigure("Net", MoneyText(figures.net, size: .row, sign: .always))
        } else {
          Text(Self.describe([total], formatter: formatter))
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
    }
  }

  /// In, Out and Net (in minus out) for one currency, when the browser could total it.
  static func summaryFigures(_ total: LedgerBrowseTotal) -> (
    income: CurrencyAmount, expense: CurrencyAmount, net: CurrencyAmount
  )? {
    guard let income = total.income, let expense = total.expense,
      let net = try? income.subtracting(expense),
      let incomeAmount = try? CurrencyAmount(unitCode: total.unitCode, amount: income),
      let expenseAmount = try? CurrencyAmount(unitCode: total.unitCode, amount: expense),
      let netAmount = try? CurrencyAmount(unitCode: total.unitCode, amount: net)
    else { return nil }
    return (incomeAmount, expenseAmount, netAmount)
  }

  // MARK: Calendar

  @ViewBuilder private var calendarGrid: some View {
    if let calendarMonth {
      LedgerCalendarMonth(
        month: calendarMonth, days: calendarDays, selectedDay: $filter.day, show: showMonth,
        emptyDays: emptyDays, addEntry: addEntry)
    }
  }

  private func showMonth(_ month: LedgerBrowseMonth) {
    calendarMonth = month
    // Clearing the day refreshes by itself; without one, the new month has to.
    if filter.day == nil { refresh(keepingSelection: true) } else { filter.day = nil }
  }

  // MARK: Entries

  @ViewBuilder private var content: some View {
    let state = LedgerBrowseContent.state(
      isLoading: isLoading, entryCount: browser.rowCount + splitPurchases.count,
      matchCount: page?.matchCount, filterActive: filter.isActive,
      mode: mode)
    switch state {
    case .loading:
      ProgressView("Loading ledger…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Loading ledger")
    case .emptyLedger:
      LedgerEmptyState(
        "No transactions yet", systemImage: "tray",
        message: "Add income, an expense or a transfer and it appears here.")
    case .emptyMonth:
      LedgerEmptyState(
        "Nothing this month", systemImage: "calendar",
        message: "No entries are dated in this month. Use the arrows to look at another one.")
    case .noNotes:
      LedgerEmptyState(
        "No notes yet", systemImage: "note.text",
        message: "Entries that carry a note are listed here.")
    case .noMatches:
      LedgerEmptyState(
        "No matching transactions", systemImage: "line.3.horizontal.decrease.circle",
        message: mode == .calendar
          ? "Nothing in this month matches these filters." : "Nothing matches these filters."
      ) {
        Button("Clear filters") { filter = LedgerBrowseFilter() }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .keyboardShortcut(.escape, modifiers: [])
      }
    case .entries:
      entryList
    }
  }

  private var entryList: some View {
    let purchases = purchasesByID
    return ScrollViewReader { proxy in
      List(selection: listSelection) {
        ForEach(page?.sections ?? []) { section in
          Section {
            ForEach(section.entries) { entry in
              if let purchase = entry.splitPurchaseID.flatMap({ purchases[$0] }) {
                splitRow(purchase, tagIDs: entry.tagIDs)
                  .tag(Self.splitTag(purchase.id))
                  .id(Self.splitTag(purchase.id))
              } else {
                entryRow(entry)
              }
            }
          } header: {
            sectionHeader(section, purchases: purchases)
          }
        }
      }
      .onDeleteCommand(perform: tombstone == nil ? nil : { deleteSelection() })
      // The last row clears the floating totals, however tall they are (larger text, or
      // several currencies stacked).
      .contentMargins(
        .bottom, totals.isEmpty ? 0 : totalsBarHeight + LedgerTheme.Space.xxl, for: .scrollContent)
      .overlay(alignment: .bottom) {
        if !totals.isEmpty {
          totalsBar
            .onGeometryChange(for: CGFloat.self) { proxy in
              proxy.size.height
            } action: { height in
              totalsBarHeight = height
            }
            .padding(.horizontal, LedgerTheme.Space.l)
            .padding(.bottom, LedgerTheme.Space.m)
        }
      }
      .onChange(of: page) { _, _ in
        if let selectedID, page?.entries.contains(where: { $0.id == selectedID }) == true {
          proxy.scrollTo(selectedID)
        } else if let selectedSplit {
          proxy.scrollTo(Self.splitTag(selectedSplit.id))
        }
      }
    }
  }

  private func entryRow(_ entry: LedgerBrowseEntry) -> some View {
    LedgerHoverReader(outset: LedgerTheme.Space.xs) { hovered in
      row(entry, hovered: hovered)
    }
    .tag(entry.id)
    .id(entry.id)
    .contextMenu {
      if let editEntry, entry.lifecycle == .active {
        Button("Edit…") { editEntry(entry.id) }
      }
      if let refund, entry.lifecycle == .active, entry.kind == .expense {
        Button("Refund…") { refund(entry.id) }
      }
      if let splitEntry, entry.lifecycle == .active, entry.kind == .expense {
        Button("Split…") { splitEntry(entry.id) }
      }
      Button("Copy transaction") { copy(entry.id) }
      if let changeDate, entry.lifecycle == .active {
        Button("Change date…") { changeDate(entry.id) }
      }
      if let editTags, entry.lifecycle == .active {
        Button("Edit tags…") { editTags(entry.id) }
      }
      if let saveAsTemplate, entry.lifecycle == .active {
        Button("Save as template…") { saveAsTemplate(entry.id) }
      }
      deleteOrRestore(entry)
    }
  }

  /// Delete, or Restore for a deleted entry. On a row that is part of a larger selection it acts
  /// on the whole selection, as a context menu does everywhere on the Mac; that asks first.
  @ViewBuilder private func deleteOrRestore(_ entry: LedgerBrowseEntry) -> some View {
    let several = selectedIDs.count > 1 && selectedIDs.contains(entry.id)
    if entry.lifecycle == .tombstoned {
      if let reopen {
        Button(several ? "Restore selected transactions" : "Restore transaction") {
          reopen(
            several
              ? browser.entries.filter {
                $0.lifecycle == .tombstoned && selectedIDs.contains($0.id)
              }.map(\.id) : [entry.id])
        }
      }
    } else if several, let bulkEdit {
      Button("Delete \(selectedIDs.count) transactions…", role: .destructive) {
        bulkEdit(.delete, Array(selectedIDs))
      }
    } else if let tombstone {
      Button("Delete transaction", role: .destructive) { tombstone(entry.id) }
    }
  }

  /// The Delete key: one entry goes at once, with Undo Delete under the list; several ask first.
  private func deleteSelection() {
    if selectedIDs.count > 1 {
      bulkEdit?(.delete, Array(selectedIDs))
    } else if let selectedID,
      browser.entries.first(where: { $0.id == selectedID })?.lifecycle == .active
    {
      tombstone?(selectedID)
    } else if let selectedSplit {
      closeSplit?(selectedSplit)
    }
  }

  /// A quick action that shows on a row while the pointer is over it. The same actions are
  /// in the row's context menu, which is how the keyboard and VoiceOver reach them.
  private func rowAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(LedgerTheme.Typeface.caption)
        .ledgerRowInk(LedgerTheme.inkSecondary)
        .frame(width: 28, height: 28)
        .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.control))
    }
    .buttonStyle(.plain)
    .help(title)
    .accessibilityLabel(title)
  }

  /// A one-entry day's total repeats the row's amount, so it is left out. Under a filter, a split
  /// purchase shows what was paid while the total counts only the lines that match.
  static func totalRepeatsRow(
    _ section: LedgerBrowseSection, purchases: [String: LedgerSplitPurchase]
  ) -> Bool {
    guard section.entries.count == 1 else { return false }
    guard let purchase = section.entries[0].splitPurchaseID.flatMap({ purchases[$0] }) else {
      return true
    }
    let paid = purchase.parentAmount.amount
    return section.totals.count == 1
      && section.totals[0].expense.map { !($0 < paid) && !(paid < $0) } == true
  }

  private func sectionHeader(
    _ section: LedgerBrowseSection, purchases: [String: LedgerSplitPurchase]
  ) -> some View {
    let title = Self.sectionTitle(section.id, formatter: formatter)
    let totals =
      Self.totalRepeatsRow(section, purchases: purchases)
      ? "" : Self.describe(section.totals, formatter: formatter, omittingZero: true)
    return HStack(alignment: .firstTextBaseline) {
      Text(title)
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.inkSecondary)
      Spacer()
      if !totals.isEmpty {
        Text(totals)
          .font(LedgerTheme.Typeface.caption)
          .monospacedDigit()
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
    }
    .ledgerPinnedHeader()
    .accessibilityElement(children: .combine)
    .accessibilityLabel(totals.isEmpty ? title : "\(title), \(totals)")
  }

  /// One entry in two short lines: what it was for, then where the money moved and how it is
  /// tagged; the signed amount on the right. The kind, time and markers are spoken, and shown in
  /// the inspector, so the row stays one glance tall.
  private func row(_ entry: LedgerBrowseEntry, hovered: Bool = false) -> some View {
    let category = entry.categoryID.flatMap { categoryNames[$0] }
    let account = entry.accountIDs.compactMap { accountNames[$0] }.joined(separator: " → ")
    let title = category ?? entry.kindName.capitalized
    let signed = Self.signedAmount(entry)
    let amountText = formatter.parts(signed.amount, sign: signed.sign).text
    let conversion = formatter.conversion(of: entry)
    let time = String(format: "%02d:%02d", entry.occurredAt.hour, entry.occurredAt.minute)
    // Say the kind in words when the title is a category, so income and expense never rely on
    // colour, sign or category names alone.
    let kind = category == nil ? nil : entry.kindName.capitalized
    let spokenDetail = [kind, account.isEmpty ? nil : account, time].compactMap { $0 }
      .joined(separator: " · ")
    let markers = entry.indicators.map(Self.indicatorLabel).joined(separator: ", ")
    let tagNamesSorted = entry.tagIDs.compactMap { tagNames[$0] }.sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }
    let tagLine = tagNamesSorted.map { "#\($0)" }.joined(separator: " ")
    // A refund has its category's name, so it says what it is beside the account.
    let refund = entry.isRefund && category != nil ? "Refund" : nil
    let shownDetail = ([refund, account.isEmpty ? nil : account, entry.note] + tagNamesSorted.map { "#\($0)" })
      .compactMap { $0 }.joined(separator: " · ")
    return HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: category, kind: entry.reportKind)),
        swatch: LedgerTheme.swatch(for: title))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(title)
          .font(LedgerTheme.Typeface.body)
          .ledgerRowInk(LedgerTheme.ink)
          .strikethrough(entry.lifecycle == .tombstoned)
          .lineLimit(1)
        if !shownDetail.isEmpty {
          Text(shownDetail)
            .font(LedgerTheme.Typeface.caption)
            .ledgerRowInk(LedgerTheme.inkSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .layoutPriority(1)
      Spacer(minLength: LedgerTheme.Space.s)
      HStack(spacing: LedgerTheme.Space.xs) {
        ForEach(entry.indicators, id: \.self) { indicator in
          Image(systemName: Self.indicatorSymbol(indicator))
            .font(LedgerTheme.Typeface.caption)
            .ledgerRowInk(LedgerTheme.inkTertiary)
            .help(Self.indicatorLabel(indicator))
        }
      }
      .accessibilityHidden(true)
      if hovered, entry.lifecycle == .active {
        HStack(spacing: LedgerTheme.Space.xs) {
          if let editEntry {
            rowAction("Edit transaction", symbol: "pencil") { editEntry(entry.id) }
          }
          rowAction("Copy transaction", symbol: "doc.on.doc") { copy(entry.id) }
          if let editTags {
            rowAction("Edit tags", symbol: "tag") { editTags(entry.id) }
          }
        }
      }
      VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
        MoneyText(signed.amount, size: .row, sign: signed.sign)
        if let conversion {
          Text(conversion)
            .font(LedgerTheme.Typeface.caption)
            .monospacedDigit()
            .ledgerRowInk(LedgerTheme.inkTertiary)
            .lineLimit(1)
        }
      }
      .fixedSize()
    }
    .frame(minHeight: LedgerTheme.Metrics.tableRow - 4)
    .padding(.vertical, LedgerTheme.Space.xxs)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      [
        title, spokenDetail.isEmpty ? nil : spokenDetail, amountText, conversion, entry.note,
        tagLine.isEmpty ? nil : "tags \(tagLine)", markers.isEmpty ? nil : markers,
      ].compactMap { $0 }
        .joined(separator: ", "))
  }

  /// Money in shows "+", spending "−"; transfers and adjustments move money without a sign. A
  /// refund is money in.
  static func signedAmount(_ entry: LedgerBrowseEntry) -> (
    amount: CurrencyAmount, sign: LedgerDisplayFormatter.SignStyle
  ) {
    if entry.isRefund { return (entry.amount, .always) }
    switch entry.kind {
    case .income:
      return (entry.amount, .always)
    case .expense:
      guard let zero = try? ExactDecimal("0"),
        let negative = try? zero.subtracting(entry.amount.amount),
        let amount = try? CurrencyAmount(unitCode: entry.amount.unitCode, amount: negative)
      else { return (entry.amount, .never) }
      return (amount, .always)
    case .transfer, .adjustment:
      return (entry.amount, .never)
    }
  }

  /// "Monday, 2 November 2026" for a day, "November 2026" for a month.
  static func sectionTitle(_ id: String, formatter: LedgerDisplayFormatter) -> String {
    if id == "total" { return "All transactions" }
    let parts = id.split(separator: "-").compactMap { Int($0) }
    if parts.count == 3, let date = try? SourceLocalDate(year: parts[0], month: parts[1], day: parts[2]) {
      return formatter.date(date, style: .full)
    }
    if parts.count == 2, let date = try? SourceLocalDate(year: parts[0], month: parts[1], day: 1) {
      return formatter.monthTitle(date)
    }
    return id
  }

  /// A split purchase on its day, like any other entry. It opens to show its lines.
  private func splitRow(_ purchase: LedgerSplitPurchase, tagIDs: [String]) -> some View {
    DisclosureGroup {
      ForEach(purchase.lines, id: \.id) { line in
        SplitLineRow(line: line, categoryNames: categoryNames)
          // A line is changed by editing its purchase.
          .selectionDisabled()
      }
    } label: {
      SplitPurchaseRow(
        purchase: purchase, accountNames: accountNames, categoryNames: categoryNames,
        tags: tagIDs.compactMap { tagNames[$0] })
    }
    .contextMenu {
      if let editSplit {
        Button("Edit split…") { editSplit(purchase) }
      }
      if let closeSplit {
        Button("Delete purchase", role: .destructive) { closeSplit(purchase) }
      }
    }
  }

  @ViewBuilder private var pager: some View {
    if let page, page.pageCount > 1 {
      HStack(spacing: LedgerTheme.Space.s) {
        Button("Previous page") { pageIndex = max(0, page.pageIndex - 1) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .disabled(page.pageIndex == 0)
          .keyboardShortcut("[", modifiers: .command)
        Text("Page \(page.pageIndex + 1) of \(page.pageCount)")
          .font(LedgerTheme.Typeface.caption)
          .monospacedDigit()
          .foregroundStyle(LedgerTheme.inkSecondary)
          .accessibilityLabel("Page \(page.pageIndex + 1) of \(page.pageCount)")
        Button("Next page") { pageIndex = min(page.pageCount - 1, page.pageIndex + 1) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .disabled(page.pageIndex + 1 >= page.pageCount)
          .keyboardShortcut("]", modifiers: .command)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, LedgerTheme.Space.l)
      .padding(.vertical, LedgerTheme.Space.s)
    }
  }

  // MARK: Bulk edit (#168)

  /// Shown while more than one entry is selected: how many, a way to select every entry this
  /// view matches (all pages), and the bulk actions. They need editing, like every change.
  @ViewBuilder private var bulkBar: some View {
    if selectedIDs.count > 1 {
      // Narrow (the inspector open in a small window): the three changes share one menu.
      ViewThatFits(in: .horizontal) {
        bulkBarRow(compact: false)
        bulkBarRow(compact: true)
      }
      .padding(.horizontal, LedgerTheme.Space.l)
      .padding(.vertical, LedgerTheme.Space.s)
      .background(LedgerTheme.recessed)
      .overlay(alignment: .top) { Divider().overlay(LedgerTheme.hairline) }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Bulk actions for \(selectedIDs.count) selected entries")
    }
  }

  private func bulkBarRow(compact: Bool) -> some View {
    HStack(spacing: LedgerTheme.Space.m) {
      Text("\(selectedIDs.count) selected")
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.ink)
        .fixedSize()
      if let total = Self.selectionSummary(selectionTotals, formatter: formatter) {
        Text(total)
          .font(LedgerTheme.Typeface.caption.monospacedDigit())
          .foregroundStyle(LedgerTheme.inkSecondary)
          .lineLimit(1)
          .truncationMode(.tail)
          .layoutPriority(compact ? 0 : 1)
          .fixedSize(horizontal: !compact, vertical: false)
          .help("What the selected entries add up to. Transfers and adjustments count as neither in nor out.")
          .accessibilityLabel(
            "Selection total: "
              + (formatter.hidesAmounts ? LedgerDisplayFormatter.hiddenAmountLabel : total))
      }
      if selectedIDs.count < matchCount {
        Button("Select all \(matchCount)") { selectAllMatching() }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .fixedSize()
          .help("Select every entry this view shows, on every page. Split purchases are edited one by one.")
      }
      Spacer(minLength: LedgerTheme.Space.s)
      if let bulkEdit {
        let ids = Array(selectedIDs)
        if compact {
          Menu("Change") { bulkMenus(bulkEdit, ids) }
            .fixedSize()
            .help("Set the category, add or remove a tag, or delete the selected entries")
            .accessibilityLabel("Change")
        } else {
          bulkMenus(bulkEdit, ids)
        }
      } else {
        Text("Press Edit to change them.")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .fixedSize()
      }
      if compact {
        Button {
          selectedIDs = []
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Clear selection")
        .help("Clear selection")
      } else {
        Button("Clear selection") { selectedIDs = [] }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .fixedSize()
      }
    }
  }

  /// Set category, Add tag, Remove tag and Delete. Each keeps its visible title as its spoken name.
  @ViewBuilder private func bulkMenus(
    _ bulkEdit: @escaping (LedgerBulkChange, [String]) -> Void, _ ids: [String]
  ) -> some View {
    Menu("Set category") {
      Button("No Category") { bulkEdit(.category(nil), ids) }
      Divider()
      ForEach(bulkCategories, id: \.id) { category in
        Button(CategoryPresentation.label(category, in: categories)) {
          bulkEdit(.category(category.id), ids)
        }
      }
    }
    .fixedSize()
    .help("Set the category of the selected entries")
    .accessibilityLabel("Set category")
    Menu("Add tag") {
      ForEach(tags.filter { $0.lifecycle == .active }, id: \.id) { tag in
        Button(tag.name) { bulkEdit(.addTag(tag.id), ids) }
      }
    }
    .fixedSize()
    .disabled(!tags.contains { $0.lifecycle == .active })
    .help("Add a tag to the selected entries")
    .accessibilityLabel("Add tag")
    Menu("Remove tag") {
      ForEach(tags, id: \.id) { tag in
        Button(tag.name) { bulkEdit(.removeTag(tag.id), ids) }
      }
    }
    .fixedSize()
    .disabled(tags.isEmpty)
    .help("Remove a tag from the selected entries")
    .accessibilityLabel("Remove tag")
    Button("Delete…", role: .destructive) { bulkEdit(.delete, ids) }
      .fixedSize()
      .help("Delete the selected entries. You can bring them back.")
      .accessibilityLabel("Delete selected entries")
  }

  private var bulkCategories: [LedgerCategory] {
    categories.filter { $0.lifecycle == .active && !$0.hidden }
      .sorted { CategoryPresentation.label($0, in: categories) < CategoryPresentation.label($1, in: categories) }
  }

  /// What the list shows: the filters, without the entries dated after today while those are left
  /// out.
  private var shownQuery: LedgerBrowseFilter {
    var shown = query
    shown.through = hidesLater ? today : nil
    return shown
  }

  /// Says that entries dated after today exist, and shows or hides them.
  @ViewBuilder private var laterBar: some View {
    if laterCount > 0, hidesLater || showsLater {
      HStack(spacing: LedgerTheme.Space.s) {
        Text(Self.laterText(laterCount))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
        Spacer(minLength: LedgerTheme.Space.s)
        Button(hidesLater ? "Show" : "Hide", action: toggleLater)
          .buttonStyle(LedgerLinkButtonStyle())
          .accessibilityLabel(
            hidesLater ? "Show entries dated after today" : "Hide entries dated after today")
      }
      .padding(.horizontal, LedgerTheme.Space.l)
      .padding(.bottom, LedgerTheme.Space.s)
    }
  }

  static func laterText(_ count: Int) -> String {
    count == 1 ? "1 entry is dated after today." : "\(count) entries are dated after today."
  }

  private func toggleLater() {
    // A selected entry is always shown, so hiding the later ones lets go of them first.
    if showsLater, let today {
      selectedIDs = selectedIDs.filter { id in
        browser.entry(id: id).map { $0.occurredAt.date <= today } ?? false
      }
    }
    showsLater.toggle()
  }

  /// Every entry this view shows, on every page (⌘A selects the rows on this page).
  private func selectAllMatching() {
    selectedIDs = Set(browser.matches(mode: mode, filter: shownQuery).map { browser.entries[$0].id })
  }

  // MARK: State

  /// New snapshot (after an edit, copy or close): re-sort and keep the selection on screen.
  /// Small ledgers index at once. Large ones index off the main thread, so the window stays
  /// responsive; the previous index stays on screen (or "Loading ledger…" the first time).
  private func rebuild() {
    let transactions = transactions
    let hiddenIDs = hiddenIDs
    let splitLineIDs = splitLineIDs
    let accountNames = accountNames
    let categoryNames = categoryNames
    let revisionTags = revisionTags
    let tagNames = tagNames
    let build: @Sendable () -> LedgerBrowser = {
      LedgerBrowser(
        transactions: transactions, hiding: hiddenIDs, countingWithoutRows: splitLineIDs,
        accountNames: accountNames, categoryNames: categoryNames, revisionTags: revisionTags,
        tagNames: tagNames)
    }
    buildGeneration += 1
    guard transactions.count > Self.backgroundIndexThreshold else {
      apply(build())
      return
    }
    let generation = buildGeneration
    Task {
      let built = await Task.detached(priority: .userInitiated) { build() }.value
      guard generation == buildGeneration else { return }
      apply(built)
    }
  }

  static let backgroundIndexThreshold = 5_000

  private func apply(_ built: LedgerBrowser) {
    browser = built
    isLoading = false
    if calendarMonth == nil {
      calendarMonth = LedgerMonthGrid.openingMonth(
        newestFirst: browser.entries.lazy.map(\.occurredAt.date),
        today: today ?? EntryDateField.today())
    }
    refresh(keepingSelection: true)
  }

  private func refresh(keepingSelection: Bool) {
    if let split = Self.splitReplacing(selectedIDs, in: browser) {
      selectedIDs = []
      selectedSplitID = split
    }
    var matches = browser.matches(mode: mode, filter: query)
    if let today, listsUpToToday, mode != .calendar {
      if let selectedID, let entry = browser.entry(id: selectedID), entry.occurredAt.date > today {
        showsLater = true
      }
      let count = browser.count(after: today, mode: mode, filter: query)
      laterCount = count.later
      hidesLater = !showsLater && count.later > 0 && count.later < count.all
      if hidesLater { matches.removeAll { browser.entries[$0].occurredAt.date > today } }
    } else {
      laterCount = 0
      hidesLater = false
    }
    let shown = shownQuery
    matchCount = matches.count
    // Several selected: keep only what this view still shows, so the bulk bar never counts
    // entries a filter has hidden. In Calendar that goes for one entry too, or the inspector
    // would show March beside a list of April.
    if selectedIDs.count > 1 || mode == .calendar {
      let shown = Set(matches.map { browser.entries[$0].id })
      selectedIDs.formIntersection(shown)
    }
    let splitPage = selectedSplitID.flatMap {
      browser.pageIndex(ofSplitPurchase: $0, mode: mode, filter: shown)
    }
    if splitPage == nil { selectedSplitID = nil }
    if keepingSelection, let selectedID,
      let index = browser.pageIndex(of: selectedID, mode: mode, filter: shown)
    {
      pageIndex = index
    } else if keepingSelection, selectedIDs.isEmpty, let splitPage {
      pageIndex = splitPage
    } else {
      pageIndex = 0
    }
    totals = browser.totals(mode: mode, filter: shown)
    refreshSelectionTotals()
    refreshPage()
    refreshCalendar()
  }

  private func refreshSelectionTotals() {
    selectionTotals = selectedIDs.count > 1 ? browser.totals(of: selectedIDs) : []
  }

  private func refreshPage() {
    page = browser.page(mode: mode, filter: shownQuery, pageIndex: pageIndex)
  }

  private func refreshCalendar() {
    guard mode == .calendar, let calendarMonth else { return }
    calendarDays = browser.calendar(
      year: calendarMonth.year, month: calendarMonth.month, filter: filter)
    // Under a filter, a day without a match isn't a day without an entry.
    var others = filter
    others.day = nil
    emptyDays =
      addEntry == nil || others.isActive
      ? []
      : LedgerMonthGrid.emptyDays(
        in: calendarMonth,
        entriesOn: transactions.lazy.filter { $0.currentRevision.lifecycle == .active }
          .map(\.currentRevision.draft.occurredAt.localDay),
        today: today ?? LedgerPeriodRule.today(in: .current))
  }

  // MARK: Text

  /// "In ₹78,000.00 · Out ₹4,862.50" per currency, in the display formatter's style. With
  /// `omittingZero`, a side with no money is left out ("Out ₹450.00" for a day of spending).
  static func describe(
    _ totals: [LedgerBrowseTotal], formatter: LedgerDisplayFormatter, omittingZero: Bool = false
  ) -> String {
    totals.compactMap { total -> String? in
      func text(_ value: ExactDecimal?) -> String? {
        guard let value, let amount = try? CurrencyAmount(unitCode: total.unitCode, amount: value)
        else { return "unavailable" }
        if omittingZero, !value.isPositive, !value.isNegative { return nil }
        return formatter.parts(amount, sign: .never).text
      }
      let sides = [text(total.income).map { "In \($0)" }, text(total.expense).map { "Out \($0)" }]
        .compactMap { $0 }
      return sides.isEmpty ? nil : sides.joined(separator: " · ")
    }
    .joined(separator: "; ")
  }

  /// What a selection adds up to (#237), by the summary row's rules, one part per currency:
  /// "Spending ₹1,429.00", "Money in ₹500.00", or "In ₹40,000.00 · Out ₹6,210.00 · Net
  /// +₹33,790.00" when there is both. Nil when nothing selected moves money in or out (only
  /// transfers, say). Hidden amounts are masked like every other figure.
  static func selectionSummary(
    _ totals: [LedgerBrowseTotal], formatter: LedgerDisplayFormatter
  ) -> String? {
    let parts = totals.compactMap { total -> String? in
      guard let figures = summaryFigures(total) else {
        return "\(total.unitCode) total unavailable"
      }
      let hasIncome = figures.income.amount.isPositive
      let hasExpense = figures.expense.amount.isPositive
      let income = formatter.parts(figures.income, sign: .never).text
      let expense = formatter.parts(figures.expense, sign: .never).text
      switch (hasIncome, hasExpense) {
      case (true, true):
        let net = formatter.parts(figures.net, sign: .always).text
        return "In \(income) · Out \(expense) · Net \(net)"
      case (true, false): return "Money in \(income)"
      case (false, true): return "Spending \(expense)"
      case (false, false): return nil
      }
    }
    return parts.isEmpty ? nil : parts.joined(separator: "; ")
  }

  static func indicatorSymbol(_ indicator: LedgerBrowseIndicator) -> String {
    switch indicator {
    case .note: "note.text"
    case .edited: "pencil"
    case .closed: "xmark.circle"
    case .transfer: "arrow.left.arrow.right"
    case .conversion: "dollarsign.arrow.circlepath"
    }
  }

  static func indicatorLabel(_ indicator: LedgerBrowseIndicator) -> String {
    switch indicator {
    case .note: "has a note"
    case .edited: "edited"
    case .closed: "deleted"
    case .transfer: "transfer"
    case .conversion: "currency conversion"
    }
  }
}

/// What the ledger's entry area shows. Pure, so each operational state is testable.
package enum LedgerBrowseContent: Equatable {
  case loading, emptyLedger, emptyMonth, noNotes, noMatches, entries

  package static func state(
    isLoading: Bool, entryCount: Int, matchCount: Int?, filterActive: Bool,
    mode: LedgerBrowseMode
  ) -> LedgerBrowseContent {
    if isLoading { return .loading }
    if entryCount == 0 && !filterActive { return .emptyLedger }
    if let matchCount, matchCount == 0, filterActive || mode == .note {
      return mode == .note && !filterActive ? .noNotes : .noMatches
    }
    if mode == .calendar, matchCount == 0 { return .emptyMonth }
    return .entries
  }
}

extension View {
  /// Hides the macOS 26 scroll edge effect on the given edges; earlier systems draw none.
  /// Its opaque band is painted in the system window colour, not the canvas, so in light
  /// mode it showed as a white strip under the toolbar.
  @ViewBuilder
  func hidingScrollEdgeEffect(_ edges: Edge.Set = .all) -> some View {
    if #available(macOS 26.0, *) {
      scrollEdgeEffectHidden(true, for: edges)
    } else {
      self
    }
  }

  /// Puts the screen on the backdrop, toolbar included. macOS 26 draws a near white plate behind
  /// the whole toolbar on screens whose list starts under a filter bar or a headline, which cut
  /// the backdrop off there, so the plate is left out. The scroll edge effect goes with it, so
  /// the backdrop itself is drawn once more over the toolbar's strip: content scrolls away under
  /// it instead of behind the screen's title. macOS 15 keeps its own toolbar material.
  @ViewBuilder
  func toolbarOverBackdrop() -> some View {
    if #available(macOS 26.0, *) {
      toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background { LedgerBackdrop().ignoresSafeArea() }
        .overlay { BackdropToolbarCover() }
    } else {
      background { LedgerBackdrop().ignoresSafeArea() }
    }
  }

  /// Uses the soft macOS 26 scroll edge effect on the given edges: content fades under the
  /// toolbar (so its items stay readable when scrolled) without the opaque band the hard
  /// style paints in the system window colour.
  @ViewBuilder
  func softScrollEdgeEffect(_ edges: Edge.Set) -> some View {
    if #available(macOS 26.0, *) {
      scrollEdgeEffectStyle(.soft, for: edges)
    } else {
      self
    }
  }
}

/// The backdrop over the toolbar's strip only: whole behind the title and subtitle, fading out
/// over the strip's last points. The same view in the same frame as the one behind the screen,
/// so nothing shows while no content is under it.
private struct BackdropToolbarCover: View {
  /// Where the fade starts, as a fraction of the toolbar's height: just under the subtitle.
  private static let fadeStart = 0.75

  var body: some View {
    GeometryReader { proxy in
      let strip = proxy.safeAreaInsets.top
      LedgerBackdrop()
        .mask(alignment: .top) {
          Rectangle()
            .fill(
              LinearGradient(
                stops: [
                  .init(color: LedgerTheme.canvas, location: Self.fadeStart),
                  .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom))
            .frame(height: strip)
        }
        .ignoresSafeArea()
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
