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

/// The three ways to look at Transactions.
enum TransactionsView: String, CaseIterable {
  case list, calendar, months

  var title: String {
    switch self {
    case .list: "List"
    case .calendar: "Calendar"
    case .months: "Months"
    }
  }
}

/// Transactions: a month at a time under its figures, as a list, a calendar or a row per month,
/// with search, filters and a selection that stays on screen after an edit.
struct LedgerBrowseList: View {
  let transactions: [LedgerTransactionSnapshot]
  let hiddenIDs: Set<String>
  /// Lines of `splitPurchases`: counted in every total, but not rows of their own.
  var splitLineIDs: Set<String> = []
  /// Lines of any split purchase, also where they are rows of their own, as in To Review. Deleting
  /// one would delete its purchase.
  var purchaseLineIDs: Set<String> = []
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
  /// False for To Review: every entry in one list, without months.
  var showsPeriod = true
  /// Entries the app added that wait for a look (#238).
  var waitingIDs: Set<String> = []
  var markReviewed: (([String]) -> Void)?
  /// Every revision of the entries, for which of two look-alikes was written first.
  var revisionHistory: [LedgerTransactionRevision] = []
  /// Pairs of look-alike entries the person said are two payments (`LedgerEntryHints.pairKey`).
  var distinctPairs: Set<String> = []
  /// Files an entry under the category suggested for it. Nil while the ledger is read-only.
  var fileUnder: ((String, String) -> Void)?
  /// Files an entry under any category, or none. Read-only, it begins editing first.
  var setCategory: ((String, String?) -> Void)?
  /// Two entries that look alike are two payments.
  var keepBoth: ((String, String) -> Void)?

  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerToday) private var today
  @Environment(\.ledgerMonthStartDay) private var monthStartDay
  @Environment(\.ledgerWindowWidth) private var windowWidth
  @Environment(\.ledgerEntriesRequest) private var entriesRequest
  @Environment(\.ledgerFocusedAccount) private var focusedAccount
  /// The inspector as the person last left it, kept across visits and launches: -1 until they
  /// touch it, then 0 hidden or 1 shown. Until then the first settled layout picks a default by
  /// width, so a small display is not left with a cramped table (see `body`).
  @AppStorage(LedgerBrowseList.inspectorDefaultsKey) private var inspectorChoiceRaw = -1
  /// The size of the list and what is above it, without the inspector.
  @State private var measuredSize: CGSize = .zero
  @State private var browser = LedgerBrowser(transactions: [])
  /// What the person's own entries suggest: a category, or that a payment was written twice.
  @State private var hints = LedgerEntryHints.none
  /// What an entry of each kind can be filed under, sorted once and not for every row.
  @State private var categoryChoices: [LedgerTransactionKind: [(id: String, label: String)]] = [:]
  @State private var view: TransactionsView = .list
  @State private var filter = LedgerBrowseFilter()
  /// The month on show, unless the list covers all time.
  @State private var month: LedgerBrowseMonth?
  @State private var showsAllTime = false
  /// How many rows a list of all time shows so far.
  @State private var rowLimit = LedgerBrowseList.rowStep
  /// The person asked for the entries dated after today.
  @State private var showsLater = false
  /// How many entries this view matches that are dated after today.
  @State private var laterCount = 0
  /// Entries dated after today are left out. Never so when there is nothing else to show.
  @State private var hidesLater = false
  @State private var page: LedgerBrowsePage?
  @State private var totals: [LedgerBrowseTotal] = []
  /// What the month before came to, up to the same day while the month on show is running.
  @State private var before: MonthBefore?
  /// The months with entries under the filters, newest first.
  @State private var months: [LedgerBrowseMonthSummary] = []
  /// How many entries the view matches, for "Select all N".
  @State private var matchCount = 0
  /// The selected split purchase. It isn't in `selectedIDs`, whose entries bulk actions change: a
  /// split is edited as a whole.
  @State private var selectedSplitID: String?
  /// The refunds of the selected entry, or the purchase it refunds.
  @State private var related: [LedgerBrowseEntry] = []
  /// The system's strong fill for selected rows is off, so the row draws its own.
  @State private var hasQuietSelection = false
  /// What the selected entries add up to, when more than one is selected (#237).
  @State private var selectionTotals: [LedgerBrowseTotal] = []
  @State private var calendarDays: [LedgerBrowseDay] = []
  @State private var emptyDays: [SourceLocalDate] = []
  /// True until the first index of this ledger is built; large ledgers build off the main thread.
  @State private var isLoading = true
  /// Bumped on every rebuild so a slower, older build never replaces a newer one.
  @State private var buildGeneration = 0
  /// Counts refreshes, after which the selected row is scrolled to. Listing more rows isn't one:
  /// it must not jump back to a row selected higher up.
  @State private var refreshes = 0

  /// The detail width that leaves room for the table beside a 320 pt inspector. Below it the
  /// inspector starts hidden; ⌥⌘I still shows it.
  static let inspectorAutoShowWidth: CGFloat = 780
  /// From this width on, a row's category and account are columns.
  static let columnsWidth: CGFloat = 760
  /// Under this height the header's figures are smaller, so the list keeps most of the room.
  static let fullHeaderHeight: CGFloat = 560
  /// How many more rows "Show more" adds.
  static let rowStep = 200
  /// In a window narrower than this, the views fold into one menu. Side by side they pushed New into the toolbar's overflow menu. It goes by the window and not by this screen's own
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

  /// Text, the entries to review and a budget's days are looked for in every month; everything else narrows the
  /// month on show.
  private var isSearching: Bool { Self.isSearch(filter) }

  private var coversAllTime: Bool {
    guard showsPeriod else { return true }
    return view == .months || (view == .list && (showsAllTime || isSearching))
  }

  private var period: TransactionPeriodHeader.Period {
    guard let month, !coversAllTime else {
      if let dates = filter.dates { return .dates(dates) }
      return view == .list && isSearching ? .results : .allTime
    }
    return .month(month)
  }

  /// What the view asks the browser for: the person's filter in the period on show.
  private var query: LedgerBrowseFilter {
    var query = filterWithSubcategories
    query.month = coversAllTime ? nil : month
    return query
  }

  /// The person's filter, where a category stands for its subcategories too, as in every figure.
  private var filterWithSubcategories: LedgerBrowseFilter {
    guard let id = filter.categoryID else { return filter }
    var whole = filter
    whole.subcategoryIDs = CategoryTree(categories).descendantIDs(of: id)
    return whole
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

  /// The entry Return edits. For a split purchase it is one of its lines: editing a line opens
  /// the whole purchase.
  private var returnEditsID: String? {
    if let selectedSplit {
      return page?.entries.first { $0.splitPurchaseID == selectedSplit.id }?.id
    }
    return selectedEntry?.lifecycle == .active ? selectedEntry?.id : nil
  }

  /// Whether the list on screen has the purchase. In another month it hasn't, and then the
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
    // In four parts, because one chain is more than the type checker can handle in reasonable
    // time.
    routedLayout
      .onChange(of: selectedIDs) { _, picked in
        if !picked.isEmpty { selectedSplitID = nil }
        refreshSelection()
      }
      .onChange(of: selectedSplitID) { _, _ in refreshSelection() }
      .onChange(of: showsLater) { _, _ in refresh() }
      .onChange(of: today) { _, _ in refresh() }
      .onChange(of: monthStartDay) { _, _ in restartMonth() }
      .onChange(of: waitingIDs) { _, waiting in
        if filter.onlyIDs != nil { filter.onlyIDs = waiting.isEmpty ? nil : waiting }
      }
  }

  /// Follows what other screens ask this one to show.
  private var routedLayout: some View {
    watchedLayout
      // The account chosen in the sidebar and the one in the Filter menu are the same one.
      .onChange(of: focusedAccount.wrappedValue) { _, account in
        if showsPeriod { filter.accountID = account }
      }
      .onChange(of: filter.accountID) { _, account in
        if showsPeriod { focusedAccount.wrappedValue = account }
      }
      .onChange(of: entriesRequest.wrappedValue) { _, _ in showRequestedEntries() }
  }

  private var watchedLayout: some View {
    layout
      .focusedSceneValue(\.ledgerViewCSV, csvExport)
      .onAppear {
        if showsPeriod, let account = focusedAccount.wrappedValue { filter.accountID = account }
        rebuild()
      }
      .onChange(of: transactions) { _, _ in rebuild() }
      .onChange(of: hiddenIDs) { _, _ in rebuild() }
      .onChange(of: splitLineIDs) { _, _ in rebuild() }
      .onChange(of: splitPurchases) { _, _ in refresh() }
      .onChange(of: revisionTags) { _, _ in rebuild() }
      .onChange(of: tags) { _, _ in rebuild() }
      .onChange(of: categories) { _, _ in rebuild() }
      .onChange(of: distinctPairs) { _, _ in rebuild() }
      .onChange(of: view) { _, _ in
        if view == .months {
          filter.day = nil
          // Months has no rows to select, so nothing there may be acted on out of sight.
          selectedIDs = []
          selectedSplitID = nil
        }
        filter.day = Self.day(in: filter, after: filter, coversAllTime: coversAllTime)
        refresh()
      }
      .onChange(of: filter) { old, new in
        // What waits for a look can be in any month, so it is listed and not laid on a calendar.
        if old.onlyIDs == nil, new.onlyIDs != nil { view = .list }
        filter.day = Self.day(in: new, after: old, coversAllTime: coversAllTime)
        rowLimit = Self.rowStep
        refresh()
      }
      .onChange(of: rowLimit) { _, _ in refreshPage() }
  }

  private var layout: some View {
    VStack(alignment: .leading, spacing: 0) {
      TransactionFilterBar(
        filter: $filter, accounts: accounts, categories: categories, tags: tags,
        hasSplits: !splitPurchases.isEmpty, waitingIDs: waitingIDs)
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.top, LedgerTheme.Space.m)
        .padding(.bottom, LedgerTheme.Space.s)
      if showsPeriod, !isLoading, browser.rowCount + splitPurchases.count > 0 {
        header
          .padding(.horizontal, LedgerTheme.Space.l)
          .padding(.bottom, LedgerTheme.Space.m)
      }
      if view == .calendar {
        calendarGrid
          .padding(.horizontal, LedgerTheme.Space.l)
          .padding(.bottom, LedgerTheme.Space.s)
      }
      bulkBar
      laterBar
      Divider().overlay(LedgerTheme.hairline)
      content
    }
    .ledgerCanvas()
    .navigationSubtitle(subtitle)
    // Until the default below is chosen the inspector is hidden, so this is the whole detail width.
    .onGeometryChange(for: CGSize.self) { $0.size } action: { measuredSize = $0 }
    .task(id: measuredSize.width > 0) {
      // The split view settles its columns over the first frames, so the default waits for a
      // moment and reads the width then. It decides once; after that only the toggle counts.
      guard inspectorChoice == nil, measuredSize.width > 0 else { return }
      try? await Task.sleep(for: .milliseconds(250))
      guard !Task.isCancelled, inspectorChoice == nil, measuredSize.width > 0 else { return }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        inspectorChoice = measuredSize.width >= Self.inspectorAutoShowWidth
      }
    }
    .inspector(isPresented: showsInspector) {
      LedgerTransactionInspector(
        entry: selectedEntry, purchase: selectedSplit, accountNames: accountNames,
        categoryNames: categoryNames, tagNames: tagNames, edit: editEntry, editSplit: editSplit,
        related: related, show: reveal, suggestion: suggestion, twin: twin)
        .inspectorColumnWidth(min: 260, ideal: LedgerTheme.Metrics.inspectorWidth, max: 400)
    }
    .toolbar {
      // The view switcher sits in the toolbar like any Mac app's (Mail, Finder), which keeps
      // the content for the filters, the totals and the table.
      if showsPeriod { ToolbarItem(placement: .principal) { viewPicker } }
      ToolbarItem {
        // A toolbar item speaks its label's title (an accessibility label is not used there), so
        // the title itself says what pressing it does.
        Button {
          showsInspector.wrappedValue.toggle()
          // Opening the inspector on nothing shows an empty panel; show the first entry.
          // Months lists no entries, so there it stays empty.
          if showsInspector.wrappedValue, view != .months, selectedIDs.isEmpty,
            selectedSplit == nil, let first = page?.entries.first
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

  /// File > Export > CSV: every row this view matches, in the order shown (#170), and each line of a
  /// split purchase. Entries dated after today are in it, shown or not: a file has
  /// no line saying some are left out.
  private var csvExport: LedgerViewCSV? {
    guard !isLoading else { return nil }
    // Not the index on screen: after an edit in a large ledger that one is behind for a moment, and
    // would pick the entries by their old dates.
    let build = browserBuild
    let filter = query
    let transactions = transactions
    let revisionTags = revisionTags
    let names = LedgerCSVExport.Names(
      accounts: accountNames, categories: categories, tags: tagNames)
    return LedgerViewCSV(
      periodName: filter.month.map(LedgerViewCSV.periodName) ?? "all-time",
      message: LedgerViewCSV.message(
        period: filter.month.map(formatter.monthTitle), isFiltered: filter.isActive,
        // With one day picked the file holds that day alone.
        hidesLater: hidesLater && filter.day == nil)
    ) {
      let browser = build()
      let byID = Dictionary(
        transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let shown = browser.counted(mode: .daily, filter: filter).compactMap {
        byID[browser.entries[$0].id]
      }
      return LedgerCSVExport.data(shown, names: names, revisionTags: revisionTags)
    }
  }

  // MARK: Views

  /// A narrow window folds the views into one menu named after the current view. macOS 27 leaves the
  /// words out of a toolbar menu or pop-up picker in an app built with the macOS 26 SDK, so the
  /// label style has to ask for them, although this label has no icon.
  @ViewBuilder private var viewPicker: some View {
    if windowWidth > 0, windowWidth < Self.viewTabsMinimumWindowWidth {
      Menu {
        viewChoices.pickerStyle(.inline)
      } label: {
        Text(view.title)
      }
      .labelStyle(.titleAndIcon)
      .fixedSize()
      .accessibilityLabel("Ledger view")
      .accessibilityValue(view.title)
    } else {
      viewChoices.pickerStyle(.segmented).fixedSize().accessibilityLabel("Ledger view")
    }
  }

  private var viewChoices: some View {
    Picker("Ledger view", selection: $view) {
      ForEach(TransactionsView.allCases, id: \.self) { view in
        Text(view.title).tag(view)
      }
    }
    .labelsHidden()
  }

  // MARK: Summary

  /// "55 transactions" in the period on show, or "55 of 312 transactions" when a filter or
  /// search goes through them all.
  private var subtitle: String {
    guard let page else { return "" }
    let total = browser.rowCount + splitPurchases.count
    let shown = view == .months ? months.reduce(0) { $0 + $1.count } : page.matchCount
    let noun = shown == 1 ? "transaction" : "transactions"
    return filter.isActive && coversAllTime && total != shown
      ? "\(shown) of \(total) \(noun)" : "\(shown) \(noun)"
  }

  /// What the header says about the month before the one on show.
  private struct MonthBefore: Equatable {
    let totals: [LedgerBrowseTotal]
    let month: LedgerBrowseMonth
    let upToSameDay: Bool
  }

  private var header: some View {
    TransactionPeriodHeader(
      period: period, totals: totals, days: coversAllTime ? [] : calendarDays,
      comparison: comparison, months: months, showsBars: view == .list,
      isCompact: view != .list || measuredSize.height < Self.fullHeaderHeight,
      selectedDay: $filter.day, showMonth: showMonth, showAllTime: showAllTime)
  }

  private var comparison: String? {
    let unit = TransactionPresentation.leadingUnit(
      days: calendarDays, months: months, totals: totals)
    guard let before, let unit,
      let spending = totals.first(where: { $0.unitCode == unit })?.expense,
      let earlier = before.totals.first(where: { $0.unitCode == unit })?.expense
    else { return nil }
    // A month that starts on another day than the 1st has no name of its own.
    let name = before.month.startDay == 1 ? before.month.dates.first.map(formatter.monthName) : nil
    return TransactionPresentation.comparison(
      spending: spending, before: earlier, unitCode: unit, month: name,
      upToSameDay: before.upToSameDay, formatter: formatter)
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
    if let month {
      LedgerCalendarMonth(
        month: month, days: calendarDays, selectedDay: $filter.day, emptyDays: emptyDays,
        addEntry: addEntry)
    }
  }

  /// The setting "Month starts on day" changed.
  private func restartMonth() {
    month = month.map {
      LedgerMonthGrid.month($0, startingOn: monthStartDay, picked: filter.day, today: today)
    }
    refresh()
  }

  private func showMonth(_ month: LedgerBrowseMonth) {
    // Words and To Review look through every month, so going to one leaves them. The calendar
    // looks for them in its own month, so there they stay.
    let leavesSearch = isSearching && coversAllTime
    self.month = month
    showsAllTime = false
    if view == .months { view = .list }
    if leavesSearch {
      filter.text = ""
      filter.onlyIDs = nil
      filter.dates = nil
    }
    filter.day = nil
    selectedIDs = []
    selectedSplitID = nil
    refresh()
  }

  /// The day that stays picked once the filter changed from `old` to `new`. Words and To Review
  /// are looked for in every month, so there a day would only hide what they find.
  static func day(
    in new: LedgerBrowseFilter, after old: LedgerBrowseFilter, coversAllTime: Bool
  ) -> SourceLocalDate? {
    let startsReview = old.onlyIDs == nil && new.onlyIDs != nil
    return startsReview || (coversAllTime && isSearch(new)) ? nil : new.day
  }

  private static func isSearch(_ filter: LedgerBrowseFilter) -> Bool {
    !filter.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter.onlyIDs != nil
      || filter.dates != nil
  }

  private func showAllTime() {
    filter.day = nil
    filter.dates = nil
    showsAllTime = true
    if view != .list { view = .list }
    rowLimit = Self.rowStep
    refresh()
  }

  /// The category suggested for the selected entry.
  private var suggestion: LedgerTransactionInspector.Suggestion? {
    guard let selectedID, let hint = hints.categories[selectedID],
      let name = categoryNames[hint.categoryID]
    else { return nil }
    return .init(
      category: name, count: hint.count,
      accept: fileUnder.map { file in { file(selectedID, hint.categoryID) } })
  }

  /// The entry the selected one looks like. To Review lists only what waits, so there it can be
  /// shown but not gone to.
  private var twin: LedgerTransactionInspector.Twin? {
    guard let selectedID, let id = hints.repeats[selectedID] else { return nil }
    let listed = browser.entry(id: id)
    guard
      let entry = listed
        ?? LedgerBrowser(transactions: transactions.filter { $0.id == id }).entry(id: id)
    else { return nil }
    return .init(
      entry: entry, isListed: listed != nil,
      keepBoth: keepBoth.map { keep in { keep(id, selectedID) } },
      delete: tombstone.map { delete in { delete(selectedID) } })
  }

  /// Goes to an entry, whatever is on show: its month, without filters that leave it out.
  private func reveal(_ id: String) {
    guard browser.entry(id: id) != nil else { return }
    let purchaseID = browser.entry(id: id)?.splitPurchaseID
    let current = filterWithSubcategories
    let place =
      purchaseID.map { browser.pageIndex(ofSplitPurchase: $0, mode: .daily, filter: current) }
      ?? browser.pageIndex(of: id, mode: .daily, filter: current)
    if place == nil { filter = LedgerBrowseFilter() }
    selectedSplitID = nil
    selectedIDs = [id]
    refresh(following: true)
  }

  /// Shows what another screen sent the person here for, once the ledger has been read.
  private func showRequestedEntries() {
    guard showsPeriod, !isLoading, let request = entriesRequest.wrappedValue else { return }
    entriesRequest.wrappedValue = nil
    view = .list
    showsAllTime = false
    // A budget and a month's spending count the whole period, later entries included. An account's
    // balance stops at today.
    showsLater = request.day != nil || request.dates != nil
    filter = LedgerBrowseFilter(accountID: request.accountID, categoryID: request.categoryID)
    if let day = request.day {
      month = LedgerBrowseMonth(containing: day, startDay: monthStartDay)
    }
    if let dates = request.dates {
      let own = LedgerBrowseMonth(containing: dates.lowerBound, startDay: monthStartDay)
      // Also for a stretch of days: Calendar shows them in their month.
      month = own
      // A budget that runs with that month needs no filter of its own.
      if own.dates.first != dates.lowerBound || own.dates.last != dates.upperBound {
        filter.dates = dates
      }
    }
    selectedIDs = request.entryID.map { [$0] } ?? []
    selectedSplitID = request.entryID == nil ? request.splitPurchaseID : nil
    refresh(following: true)
  }

  // MARK: Entries

  @ViewBuilder private var content: some View {
    let state = LedgerBrowseContent.state(
      isLoading: isLoading, entryCount: browser.rowCount + splitPurchases.count,
      matchCount: view == .months ? months.count : page?.matchCount,
      filterActive: filter.isActive)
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
        message: "No entries are dated in this month."
      ) { earlierButton }
    case .noMatches:
      LedgerEmptyState(
        "No matching transactions", systemImage: "line.3.horizontal.decrease.circle",
        message: coversAllTime
          ? "Nothing matches these filters." : "Nothing in this month matches these filters."
      ) {
        Button("Clear filters") { filter = LedgerBrowseFilter() }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .keyboardShortcut(.escape, modifiers: [])
        if !coversAllTime, view == .list, !months.isEmpty {
          Button("Look in all time", action: showAllTime)
            .buttonStyle(LedgerSecondaryButtonStyle())
        }
      }
    case .entries:
      if view == .months {
        TransactionMonthsList(
          months: months, isWide: measuredSize.width >= Self.columnsWidth, show: showMonth)
      } else {
        entryList
      }
    }
  }

  /// The nearest earlier month with something to show.
  private var earlierMonth: LedgerBrowseMonth? {
    guard let month, !coversAllTime else { return nil }
    return months.first { $0.month < month }?.month
  }

  @ViewBuilder private var earlierButton: some View {
    if let earlierMonth {
      Button("Continue to \(formatter.monthTitle(earlierMonth))") { showMonth(earlierMonth) }
        .buttonStyle(LedgerSecondaryButtonStyle())
    }
  }

  /// Under the last row: the rest of a long list, or the month before.
  @ViewBuilder private var listFoot: some View {
    let left = coversAllTime ? max(0, (page?.matchCount ?? 0) - rowLimit) : 0
    if left > 0 || earlierMonth != nil {
      HStack {
        Spacer()
        if left > 0 {
          Button("Show more (\(left) left)") { rowLimit += Self.rowStep }
            .buttonStyle(LedgerSecondaryButtonStyle())
        } else {
          earlierButton
        }
        Spacer()
      }
      .padding(.vertical, LedgerTheme.Space.m)
      .selectionDisabled()
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
    }
  }

  private var entryList: some View {
    let purchases = purchasesByID
    let waitingLines = Dictionary(grouping: waitingIDs.compactMap { browser.entry(id: $0) }) {
      $0.splitPurchaseID ?? ""
    }
    return ScrollViewReader { proxy in
      List(selection: listSelection) {
        ForEach(page?.sections ?? []) { section in
          Section {
            ForEach(section.entries) { entry in
              if let purchase = entry.splitPurchaseID.flatMap({ purchases[$0] }) {
                splitRow(
                  purchase, entry: entry, waiting: waitingLines[purchase.id, default: []].map(\.id))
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
        listFoot
      }
      .scrollContentBackground(.hidden)
      .onDeleteCommand(perform: tombstone == nil ? nil : { deleteSelection() })
      .onKeyPress(.return) {
        guard let editEntry, let id = returnEditsID else { return .ignored }
        editEntry(id)
        return .handled
      }
      .onChange(of: refreshes) { _, _ in
        if let selectedID, page?.entries.contains(where: { $0.id == selectedID }) == true {
          proxy.scrollTo(selectedID)
        } else if let selectedSplit {
          proxy.scrollTo(Self.splitTag(selectedSplit.id))
        }
      }
      .onChange(of: period) { _, _ in
        // Another month starts at its newest day, not where the last one was scrolled to. The
        // bottom anchor keeps the day's heading above its first row.
        guard selectedIDs.isEmpty, selectedSplitID == nil, let first = page?.entries.first else {
          return
        }
        proxy.scrollTo(first.splitPurchaseID.map(Self.splitTag) ?? first.id, anchor: .bottom)
      }
    }
  }

  private func entryRow(_ entry: LedgerBrowseEntry) -> some View {
    LedgerHoverReader(
      outset: LedgerTheme.Space.xs, isSelected: selectedIDs.contains(entry.id)
    ) { hovered in
      row(entry, hovered: hovered)
    }
    .modifier(QuietRowInks(isQuiet: hasQuietSelection))
    .background { QuietTableSelection { hasQuietSelection = true } }
    .listRowBackground(
      LedgerSelectedRowBackground(isSelected: hasQuietSelection && selectedIDs.contains(entry.id))
        .padding(.horizontal, LedgerTheme.Space.s))
    .tag(entry.id)
    .id(entry.id)
    .contextMenu {
      if let editEntry, entry.lifecycle == .active {
        Button("Edit…") { editEntry(entry.id) }
      }
      if let setCategory, entry.lifecycle == .active, !purchaseLineIDs.contains(entry.id),
        let choices = categoryChoices[entry.reportKind], !choices.isEmpty
      {
        Menu("Set Category") {
          Button("No Category") { setCategory(entry.id, nil) }
          Divider()
          ForEach(choices, id: \.id) { choice in
            Button(choice.label) { setCategory(entry.id, choice.id) }
          }
        }
      }
      if let refund, entry.lifecycle == .active, entry.kind == .expense {
        Button("Refund…") { refund(entry.id) }
      }
      if let splitEntry, entry.lifecycle == .active, entry.kind == .expense {
        Button("Split…") { splitEntry(entry.id) }
      }
      Button("Duplicate") { copy(entry.id) }
      if let changeDate, entry.lifecycle == .active {
        Button("Change date…") { changeDate(entry.id) }
      }
      if let editTags, entry.lifecycle == .active {
        Button("Edit tags…") { editTags(entry.id) }
      }
      if let saveAsTemplate, entry.lifecycle == .active {
        Button("Save as template…") { saveAsTemplate(entry.id) }
      }
      if let fileUnder, let hint = hints.categories[entry.id],
        let category = categoryNames[hint.categoryID]
      {
        Button("File under \(category)") { fileUnder(entry.id, hint.categoryID) }
      }
      if let keepBoth, let other = hints.repeats[entry.id] {
        Button("Keep Both") { keepBoth(other, entry.id) }
      }
      if let markReviewed, waitingIDs.contains(entry.id) {
        Button("Mark Reviewed") { markReviewed([entry.id]) }
      }
      deleteOrRestore(entry)
    }
  }

  /// Delete, or Restore for a deleted entry. On a row that is part of a larger selection it acts
  /// on the whole selection, as a context menu does everywhere on the Mac; that asks first.
  @ViewBuilder private func deleteOrRestore(_ entry: LedgerBrowseEntry) -> some View {
    let deletable = deletableIDs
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
    } else if !canDelete(entry.id) {
      EmptyView()
    } else if several, let bulkEdit {
      Button("Delete \(deletable.count) transactions…", role: .destructive) {
        bulkEdit(.delete, deletable)
      }
    } else if let tombstone {
      Button("Delete transaction", role: .destructive) { tombstone(entry.id) }
    }
  }

  /// The selected entries that can be changed one by one. A large ledger is listed again in the
  /// background, so for a moment the list still has an entry that is by now only the first line of
  /// its split; changing that line would change the split.
  private var changeableIDs: [String] { selectedIDs.filter { !splitLineIDs.contains($0) } }

  private func canDelete(_ id: String) -> Bool {
    !splitLineIDs.contains(id) && !purchaseLineIDs.contains(id)
  }

  private var deletableIDs: [String] { selectedIDs.filter(canDelete) }

  /// The Delete key: one entry goes at once, with Undo Delete under the list; several ask first.
  private func deleteSelection() {
    if selectedIDs.count > 1 {
      let deletable = deletableIDs
      if !deletable.isEmpty { bulkEdit?(.delete, deletable) }
    } else if let selectedEntry, selectedEntry.lifecycle == .active {
      guard canDelete(selectedEntry.id) else { return }
      tombstone?(selectedEntry.id)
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
    guard section.rowCount == 1 else { return false }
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
    let title = Self.sectionTitle(section.id, formatter: formatter, today: today)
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

  /// One entry: who was paid, what it is filed under, the account and the signed amount. The kind,
  /// time and markers are spoken, and shown in the inspector, so the row stays one glance tall.
  private func row(_ entry: LedgerBrowseEntry, hovered: Bool = false) -> some View {
    let words = TransactionPresentation(
      entry, accountNames: accountNames, categoryNames: categoryNames, tagNames: tagNames,
      formatter: formatter)
    let signed = Self.signedAmount(entry)
    let conversion = formatter.conversion(of: entry)
    let isUnseen = waitingIDs.contains(entry.id)
    let looksRepeated = hints.repeats[entry.id] != nil
    let hint = hints.categories[entry.id]
    let suggested = hint.flatMap { categoryNames[$0.categoryID] }
    return TransactionRow(
      entry, words, conversion: conversion, isUnseen: isUnseen, looksRepeated: looksRepeated,
      suggestion: fileUnder.flatMap { file in
        hint.flatMap { hint in
          suggested.map { name in
            .init(category: name) { file(entry.id, hint.categoryID) }
          }
        }
      },
      isWide: measuredSize.width >= Self.columnsWidth
    ) {
      if hovered, entry.lifecycle == .active {
        HStack(spacing: LedgerTheme.Space.xs) {
          if let editEntry {
            rowAction("Edit transaction", symbol: "pencil") { editEntry(entry.id) }
          }
          rowAction("Duplicate transaction", symbol: "plus.square.on.square") { copy(entry.id) }
          if let editTags {
            rowAction("Edit tags", symbol: "tag") { editTags(entry.id) }
          }
        }
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      words.spoken(
        amount: formatter.hidesAmounts
          ? LedgerDisplayFormatter.hiddenAmountLabel
          : formatter.parts(signed.amount, sign: signed.sign).text,
        conversion: conversion,
        markers: entry.indicators.map(Self.indicatorLabel)
          + (isUnseen ? ["not reviewed yet"] : [])
          + (looksRepeated ? ["maybe entered twice"] : [])
          + (suggested.map { ["suggested category \($0)"] } ?? [])))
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

  /// "Today, Monday 28 December" for a day.
  static func sectionTitle(
    _ id: String, formatter: LedgerDisplayFormatter, today: SourceLocalDate?
  ) -> String {
    let parts = id.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3,
      let date = try? SourceLocalDate(year: parts[0], month: parts[1], day: parts[2])
    else { return id }
    return formatter.dayTitle(date, today: today)
  }

  /// A split purchase on its day, like any other entry. It opens to show its parts.
  /// Any of its lines can be the one that waits for a look.
  private func splitRow(
    _ purchase: LedgerSplitPurchase, entry: LedgerBrowseEntry, waiting: [String]
  ) -> some View {
    DisclosureGroup {
      ForEach(purchase.lines, id: \.id) { line in
        SplitLineRow(line: line, categoryNames: categoryNames)
          // A line is changed by editing its purchase.
          .selectionDisabled()
          .listRowBackground(Color.clear)
      }
    } label: {
      SplitPurchaseRow(
        purchase: purchase, accountNames: accountNames, categoryNames: categoryNames,
        tags: entry.tagIDs.compactMap { tagNames[$0] }, isUnseen: !waiting.isEmpty,
        isWide: measuredSize.width >= Self.columnsWidth)
        .modifier(QuietRowInks(isQuiet: hasQuietSelection))
        .background { QuietTableSelection { hasQuietSelection = true } }
    }
    .listRowBackground(
      LedgerSelectedRowBackground(
        isSelected: hasQuietSelection && selectedIDs.isEmpty && selectedSplitID == purchase.id
      )
      .padding(.horizontal, LedgerTheme.Space.s))
    .contextMenu {
      if let editSplit {
        Button("Edit split…") { editSplit(purchase) }
      }
      if let markReviewed, !waiting.isEmpty {
        Button("Mark Reviewed") { markReviewed(waiting) }
      }
      if let closeSplit {
        Button("Delete purchase", role: .destructive) { closeSplit(purchase) }
      }
    }
  }

  // MARK: Bulk edit (#168)

  /// Shown while more than one entry is selected: how many, a way to select every entry this
  /// view matches, and the bulk actions. They need editing, like every change.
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
          .help("Select every entry this view shows. Split purchases are edited one by one.")
      }
      Spacer(minLength: LedgerTheme.Space.s)
      if let bulkEdit {
        let ids = changeableIDs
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
    let deletable = deletableIDs
    Button("Delete…", role: .destructive) { bulkEdit(.delete, deletable) }
      .fixedSize()
      .disabled(deletable.isEmpty)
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
    if !hidesLater, let today {
      selectedIDs = selectedIDs.filter { id in
        browser.entry(id: id).map { $0.occurredAt.date <= today } ?? false
      }
      if selectedIDs.isEmpty, let date = selectedDate, date > today { selectedSplitID = nil }
      filter.day = Self.day(filter.day, hidingAfter: today)
    }
    showsLater = hidesLater
  }

  /// A picked day after today is shown whatever the setting, so hiding the later ones drops it.
  static func day(_ picked: SourceLocalDate?, hidingAfter today: SourceLocalDate)
    -> SourceLocalDate?
  {
    picked.flatMap { $0 > today ? nil : $0 }
  }

  /// Every entry this view matches, also those not listed yet (⌘A selects the rows).
  private func selectAllMatching() {
    selectedIDs = Set(browser.matches(mode: .daily, filter: shownQuery).map { browser.entries[$0].id })
  }

  // MARK: State

  /// New snapshot (after an edit, copy or close): re-sort and keep the selection on screen.
  /// Small ledgers index at once. Large ones index off the main thread, so the window stays
  /// responsive; the previous index stays on screen (or "Loading ledger…" the first time).
  private func rebuild() {
    let browserBuild = browserBuild
    let transactions = transactions
    let revisionHistory = revisionHistory
    let categories = categories
    let distinctPairs = distinctPairs
    categoryChoices = Dictionary(
      uniqueKeysWithValues: [LedgerTransactionKind.expense, .income].map {
        ($0, CategoryPresentation.choices(for: $0, in: categories))
      })
    let build: @Sendable () -> (LedgerBrowser, LedgerEntryHints) = {
      (
        browserBuild(),
        LedgerEntryHints(
          transactions: transactions, history: revisionHistory, categories: categories,
          dismissed: distinctPairs)
      )
    }
    buildGeneration += 1
    guard transactions.count > Self.backgroundIndexThreshold else {
      let (built, hints) = build()
      self.hints = hints
      apply(built)
      return
    }
    let generation = buildGeneration
    Task {
      let (built, hints) = await Task.detached(priority: .userInitiated) { build() }.value
      guard generation == buildGeneration else { return }
      self.hints = hints
      apply(built)
    }
  }

  /// Indexes the entries as they are now.
  private var browserBuild: @Sendable () -> LedgerBrowser {
    let transactions = transactions
    let hiddenIDs = hiddenIDs
    let splitLineIDs = splitLineIDs
    let accountNames = accountNames
    let categoryNames = categoryNames
    let revisionTags = revisionTags
    let tagNames = tagNames
    return {
      LedgerBrowser(
        transactions: transactions, hiding: hiddenIDs, countingWithoutRows: splitLineIDs,
        accountNames: accountNames, categoryNames: categoryNames, revisionTags: revisionTags,
        tagNames: tagNames)
    }
  }

  static let backgroundIndexThreshold = 5_000

  private func apply(_ built: LedgerBrowser) {
    let added = isLoading ? nil : Self.dayAdded(to: built, since: browser, exceptFor: waitingIDs)
    browser = built
    isLoading = false
    if month == nil {
      month = LedgerMonthGrid.openingMonth(
        newestFirst: browser.entries.lazy.map(\.occurredAt.date),
        today: today ?? EntryDateField.today(), startDay: monthStartDay)
    }
    // What the person just saved shows, also when it is the first entry of its month.
    if let added, !coversAllTime, month?.contains(added) == false {
      month = LedgerBrowseMonth(containing: added, startDay: monthStartDay)
      filter.day = nil
      selectedIDs = []
      selectedSplitID = nil
    }
    refresh(following: true)
    showRequestedEntries()
  }

  /// The day of the entries that are new in `built`. Nil without any, or when they are dated on
  /// several days, as after an import: then the month on show stays. What the app added by itself
  /// waits in To Review and moves nothing.
  static func dayAdded(
    to built: LedgerBrowser, since old: LedgerBrowser, exceptFor waitingIDs: Set<String> = []
  ) -> SourceLocalDate? {
    var day: SourceLocalDate?
    for entry in built.entries
    where old.entry(id: entry.id) == nil && !waitingIDs.contains(entry.id) {
      if let day, day != entry.occurredAt.date { return nil }
      day = entry.occurredAt.date
    }
    return day
  }

  /// The day of what is selected, the latest of several.
  private var selectedDate: SourceLocalDate? {
    guard selectedIDs.isEmpty else {
      return selectedIDs.compactMap { browser.entry(id: $0)?.occurredAt.date }.max()
    }
    return splitPurchases.first { $0.id == selectedSplitID }?.occurredAt.localDateTime.date
  }

  /// - Parameter following: goes to the month of the selected entry, when a changed ledger or a
  ///   link put it in another one.
  private func refresh(following: Bool = false) {
    if let split = Self.splitReplacing(selectedIDs, in: browser) {
      selectedIDs = []
      selectedSplitID = split
    }
    if following, !coversAllTime, let date = selectedDate, let month,
      !month.contains(date) || (filter.day != nil && filter.day != date)
    {
      self.month = LedgerBrowseMonth(containing: date, startDay: monthStartDay)
      filter.day = nil
    }
    var matches = browser.matches(mode: .daily, filter: query)
    if let today, listsUpToToday, view != .calendar {
      if selectedIDs.count < 2, let date = selectedDate, date > today { showsLater = true }
      // Counted for the whole month, so its bars stay the same when one of its days is picked. A
      // picked day after today is itself shown.
      var wholePeriod = query
      wholePeriod.day = nil
      let count = browser.count(after: today, mode: .daily, filter: wholePeriod)
      laterCount = count.later
      hidesLater =
        !showsLater && count.later > 0 && count.later < count.all
        && !(filter.day.map { $0 > today } ?? false)
      if hidesLater { matches.removeAll { browser.entries[$0].occurredAt.date > today } }
    } else {
      laterCount = 0
      hidesLater = false
    }
    let shown = shownQuery
    matchCount = matches.count
    // Keep only what this view still shows, so the bulk bar never counts entries a filter has
    // hidden and the inspector never shows March beside a list of April.
    if !selectedIDs.isEmpty {
      let visible = selectedIDs.intersection(matches.map { browser.entries[$0].id })
      if visible != selectedIDs { selectedIDs = visible }
    }
    // Selected rows past the first stretch of a long list are listed too, so nothing out of sight
    // is deleted or changed with the rest.
    let splitPage = selectedSplitID.flatMap {
      browser.pageIndex(ofSplitPurchase: $0, mode: .daily, filter: shown, pageSize: Self.rowStep)
    }
    if splitPage == nil { selectedSplitID = nil }
    let entryPage = browser.pageIndex(
      ofLastOf: selectedIDs, mode: .daily, filter: shown, pageSize: Self.rowStep)
    if let stretch = entryPage ?? splitPage {
      rowLimit = max(rowLimit, (stretch + 1) * Self.rowStep)
    }
    totals = browser.totals(mode: .daily, filter: shown)
    var everyMonth = filterWithSubcategories
    everyMonth.through = hidesLater && coversAllTime ? today : nil
    months = browser.months(startDay: monthStartDay, filter: everyMonth)
    refreshSelection()
    refreshPage()
    refreshMonth()
    refreshes += 1
  }

  private func refreshSelection() {
    selectionTotals = selectedIDs.count > 1 ? browser.totals(of: selectedIDs) : []
    related =
      if let selectedID {
        Self.related(to: selectedID, in: browser, transactions: transactions)
      } else if selectedIDs.isEmpty, let selectedSplitID {
        Self.refunds(ofSplit: selectedSplitID, in: browser, transactions: transactions)
      } else {
        []
      }
  }

  /// The purchase a refund pays back, or the refunds of a purchase, newest first.
  static func related(
    to id: String, in browser: LedgerBrowser, transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerBrowseEntry] {
    guard let entry = browser.entry(id: id) else { return [] }
    if entry.isRefund {
      let refunded = transactions.first { $0.id == id }?
        .currentRevision.draft.refundedTransactionID
      return refunded.flatMap { browser.entry(id: $0) }.map { [$0] } ?? []
    }
    guard entry.kind == .expense else { return [] }
    return refunds(of: [id], in: browser, transactions: transactions)
  }

  /// What came back from a split purchase. A refund is made from an entry, so it names one of the
  /// purchase's parts.
  static func refunds(
    ofSplit purchaseID: String, in browser: LedgerBrowser,
    transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerBrowseEntry] {
    let parts = browser.entries.filter { $0.splitPurchaseID == purchaseID }.map(\.id)
    return refunds(of: Set(parts), in: browser, transactions: transactions)
  }

  private static func refunds(
    of ids: Set<String>, in browser: LedgerBrowser, transactions: [LedgerTransactionSnapshot]
  ) -> [LedgerBrowseEntry] {
    let refunds = transactions.filter { transaction in
      guard transaction.currentRevision.lifecycle == .active,
        let paidFor = transaction.currentRevision.draft.refundedTransactionID
      else { return false }
      return ids.contains(paidFor)
    }
    return refunds.compactMap { browser.entry(id: $0.id) }.sorted { $0.occurredAt > $1.occurredAt }
  }

  private func refreshPage() {
    // A month is listed whole.
    let size = coversAllTime ? rowLimit : max(1, browser.entries.count)
    page = browser.page(mode: .daily, filter: shownQuery, pageIndex: 0, pageSize: size)
  }

  /// What the header and the calendar say about the month on show.
  private func refreshMonth() {
    guard let month, !coversAllTime else {
      calendarDays = []
      emptyDays = []
      before = nil
      return
    }
    var shown = shownQuery
    shown.day = nil
    calendarDays = browser.calendar(month, filter: shown)
    before = monthBefore(month)
    guard view == .calendar else {
      emptyDays = []
      return
    }
    // Under a filter, a day without a match isn't a day without an entry.
    emptyDays =
      addEntry == nil || shown.isActive
      ? []
      : LedgerMonthGrid.emptyDays(
        in: month,
        entriesOn: transactions.lazy.filter { $0.currentRevision.lifecycle == .active }
          .map(\.currentRevision.draft.occurredAt.localDay),
        today: today ?? LedgerPeriodRule.today(in: .current))
  }

  /// Only for a whole month that has begun: a single day, or a month still ahead, compares with
  /// nothing.
  private func monthBefore(_ month: LedgerBrowseMonth) -> MonthBefore? {
    guard view == .list, filter.day == nil, let today,
      let previous = LedgerMonthGrid.month(month, movedBy: -1)
    else { return nil }
    let isRunning = month.contains(today)
    guard isRunning || month < LedgerBrowseMonth(containing: today, startDay: monthStartDay),
      // Entries dated ahead are in this month's figures, so the same days wouldn't be compared.
      !isRunning || laterCount == 0 || hidesLater
    else { return nil }
    return MonthBefore(
      totals: browser.totalsOfMonth(
        before: month, through: isRunning ? today : nil, filter: filterWithSubcategories),
      month: previous, upToSameDay: isRunning)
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
        // A day with more refunded than spent is spending below zero, not spending.
        return formatter.parts(amount, sign: .negativeOnly).text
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
      let hasIncome = figures.income.amount.isPositive || figures.income.amount.isNegative
      // Refunds can take the spending below zero.
      let hasExpense = figures.expense.amount.isPositive || figures.expense.amount.isNegative
      let income = formatter.parts(figures.income, sign: .negativeOnly).text
      let expense = formatter.parts(figures.expense, sign: .negativeOnly).text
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
  case loading, emptyLedger, emptyMonth, noMatches, entries

  package static func state(
    isLoading: Bool, entryCount: Int, matchCount: Int?, filterActive: Bool
  ) -> LedgerBrowseContent {
    if isLoading { return .loading }
    if entryCount == 0 && !filterActive { return .emptyLedger }
    guard matchCount == 0 else { return .entries }
    return filterActive ? .noMatches : .emptyMonth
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
