import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

struct CategoriesView: View {
  let state: LedgerSession.State
  let rows: [LedgerJourney.SurfaceRow]
  let categories: [LedgerCategory]
  var transactions: [LedgerTransactionSnapshot] = []
  /// The open ledger, for this month's figure on each row (added up off the main thread).
  var snapshot: LedgerStore.LedgerReadSnapshot? = nil
  /// `LedgerJourney.snapshotGeneration`: moves on every new snapshot.
  var generation: Int = 0
  var settings: LedgerProductSettings? = nil
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  let saveCategory: (LedgerCategory) -> Void
  let createCategory: (LedgerCategory) -> Void
  var mergeCategory: ((LedgerCategoryMergePlan) -> Void)? = nil
  let open: () -> Void
  @State private var showingCategoryForm = false
  @State private var editingCategory: LedgerCategory?
  @State private var mergingCategory: LedgerCategory?
  /// The category being drilled into; nil shows the top level.
  @State private var focusID: String?
  @State private var figures: CategoryMonthFigures?
  /// New category was pressed on the empty screen: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false
  @Environment(\.ledgerFormatter) private var formatter

  private var tree: CategoryTree { CategoryTree(categories) }

  var body: some View {
    let tree = self.tree
    let usage = CategoryUsage.counts(transactions, in: tree)
    let focus = focusID.flatMap { tree[$0] }
    VStack(alignment: .leading, spacing: 0) {
      if !categories.isEmpty {
        HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.m) {
          // At the top level the window title already says where this is.
          if let focus {
            CategoryBreadcrumbs(path: tree.path(to: focus.id), select: { focusID = $0 })
          }
          let visibleCount = tree.children(of: focus?.id).count
          if focus != nil { Spacer(minLength: LedgerTheme.Space.s) }
          if let figures {
            Text(
              "\(ledgerCount(visibleCount, "category", "categories")) · amounts for \(formatter.monthTitle(figures.month))")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
              .fixedSize()
          }
          if focus == nil { Spacer(minLength: 0) }
        }
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.vertical, LedgerTheme.Space.m)
        let visible = tree.children(of: focus?.id)
        if visible.isEmpty {
          LedgerEmptyState(
            "No subcategories", systemImage: "tag",
            message: "Subcategories split a category further, such as Groceries under Food.")
        } else {
          List(visible, id: \.id) { category in
            CategoryTreeRow(
              category: category, tree: tree, usage: usage[category.id] ?? CategoryUsage(),
              month: figures?.line(for: category), monthTitle: figures.map { formatter.monthTitle($0.month) },
              isEditing: isEditing, save: saveCategory, edit: { editingCategory = $0 },
              merge: mergeCategory != nil && snapshot != nil ? { mergingCategory = $0 } : nil,
              drillIn: { focusID = $0 })
          }
        }
      } else if !rows.isEmpty {
        LedgerSurfaceRowList(rows: rows)
      } else {
        if case .loaded = state {
          LedgerEmptyState(
            "No categories yet", systemImage: "tag",
            message: "Categories say what money was for, such as Groceries, Rent or Salary."
          ) {
            Button("New category") {
              if isEditing {
                showingCategoryForm = true
              } else {
                opensFormWhenEditing = true
                beginEditing()
              }
            }
            .buttonStyle(LedgerPrimaryButtonStyle())
          }
        } else {
          LedgerSessionEmptyState(
            state: state, title: "No categories yet", systemImage: "tag", message: "",
            failure: lastFailure, open: open)
        }
      }
      if showsActionBar {
        LedgerActionBar {
          if isEditing, hasContent {
            // Only an open, visible category can take new subcategories (the store rule).
            let canAddChild = focus.map { $0.lifecycle == .active && !$0.hidden } ?? true
            Button(focus == nil ? "New category" : "New subcategory") { showingCategoryForm = true }
              .buttonStyle(LedgerPrimaryButtonStyle())
              .disabled(!canAddChild)
              .help(canAddChild ? "" : "Restore or show this category before adding subcategories.")
              .accessibilityLabel(focus.map { "New subcategory of \($0.name)" } ?? "New category")
          }
          LedgerStatusLine(failure: lastFailure)
        }
      }
    }
    .ledgerEditToolbar("categories", isShown: !isEditing && hasContent, begin: beginEditing)
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { showingCategoryForm = true }
    .ledgerCanvas()
    .navigationTitle(focus?.name ?? "Categories")
    .task(id: figuresKey) {
      guard let snapshot, let settings else {
        figures = nil
        return
      }
      let today = LedgerPeriodRule.today(in: settings.timeZone)
      let rule = settings.periodRule
      let built = await Task.detached(priority: .userInitiated) {
        try? CategoryMonthFigures(snapshot: snapshot, today: today, rule: rule)
      }.value
      guard !Task.isCancelled else { return }
      figures = built
    }
    .onChange(of: categories) { _, updated in
      // A reload can remove the focused category; fall back to the top level.
      if let focusID, !updated.contains(where: { $0.id == focusID }) { self.focusID = nil }
    }
    .sheet(isPresented: $showingCategoryForm) {
      CategoryForm(categories: categories, initialParentID: focus?.id, onSave: { category in
        createCategory(category)
        showingCategoryForm = false
      })
    }
    .sheet(isPresented: Binding(
      get: { editingCategory != nil }, set: { if !$0 { editingCategory = nil } })) {
      if let editingCategory {
        CategoryEditForm(category: editingCategory, categories: categories) { revised in
          saveCategory(revised)
          self.editingCategory = nil
        }
      }
    }
    .sheet(isPresented: mergeSheetIsShown) {
      if let mergingCategory, let snapshot {
        CategoryMergeForm(category: mergingCategory, snapshot: snapshot) { mergeCategory?($0) }
      }
    }
  }

  private var mergeSheetIsShown: Binding<Bool> {
    Binding(get: { mergingCategory != nil }, set: { if !$0 { mergingCategory = nil } })
  }

  private var hasContent: Bool { !categories.isEmpty || !rows.isEmpty }

  /// The empty screen has its own New category button, and says itself why there is no ledger.
  private var showsActionBar: Bool {
    if hasContent { return isEditing || lastFailure != nil }
    if case .loaded = state { return lastFailure != nil }
    return false
  }

  /// Changes with every new snapshot and when settings move the period.
  private var figuresKey: Int {
    var hasher = Hasher()
    hasher.combine(generation)
    hasher.combine(snapshot == nil)
    hasher.combine(settings?.periodRule)
    hasher.combine(settings?.timeZone.identifier)
    return hasher.finalize()
  }
}

/// This month's money per category, subcategories included, in the ledger's main currency.
/// It is the same report Insights and Overview use, so the figures match theirs.
struct CategoryMonthFigures: Sendable {
  struct Line {
    let amount: CurrencyAmount
    /// Share of the month's spending (or income) of the same kind, 0...1.
    let share: Double
    let isIncome: Bool
  }

  let unitCode: String
  let month: SourceLocalDate
  /// Per kind, so a category ID can never mix income with spending.
  let expenseTotals: [String: ExactDecimal]
  let incomeTotals: [String: ExactDecimal]
  let expense: Double
  let income: Double

  init(snapshot: LedgerStore.LedgerReadSnapshot, today: SourceLocalDate, rule: LedgerPeriodRule) throws {
    let day = InsightsReport.openingDay(in: snapshot, today: today, .month, rule: rule)
    let report = try InsightsReport(
      snapshot: snapshot, kind: .month, containing: day, unitCode: nil, rule: rule,
      today: today)
    unitCode = report.unitCode
    month = report.period.start
    expenseTotals = Dictionary(
      report.statistics.expenseCategories.map { ($0.id, $0.totalAmount) }, uniquingKeysWith: { first, _ in first })
    incomeTotals = Dictionary(
      report.statistics.incomeCategories.map { ($0.id, $0.totalAmount) }, uniquingKeysWith: { first, _ in first })
    expense = Double(report.statistics.expense.description) ?? 0
    income = Double(report.statistics.income.description) ?? 0
  }

  /// Nil for a category with no money this month, or one that is neither income nor expense.
  func line(for category: LedgerCategory) -> Line? {
    let totals = category.kind == .income ? incomeTotals : expenseTotals
    guard category.kind != .neutral, let total = totals[category.id], total.isPositive || total.isNegative,
      let amount = try? CurrencyAmount(unitCode: unitCode, amount: total)
    else { return nil }
    let isIncome = category.kind == .income
    let whole = isIncome ? income : expense
    let value = Double(total.description) ?? 0
    return Line(amount: amount, share: whole > 0 ? min(max(value / whole, 0), 1) : 0, isIncome: isIncome)
  }
}

struct CategoryBreadcrumbs: View {
  let path: [LedgerCategory]
  let select: (String?) -> Void

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: LedgerTheme.Space.xs) {
        crumb("All categories", id: nil, isCurrent: path.isEmpty)
        ForEach(Array(path.enumerated()), id: \.element.id) { index, category in
          Image(systemName: "chevron.right")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkTertiary)
            .accessibilityHidden(true)
          crumb(category.name, id: category.id, isCurrent: index == path.count - 1)
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Category path")
  }

  @ViewBuilder private func crumb(_ title: String, id: String?, isCurrent: Bool) -> some View {
    if isCurrent {
      Text(title)
        .font(LedgerTheme.Typeface.screenTitle)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
    } else {
      Button(title) { select(id) }
        .buttonStyle(LedgerLinkButtonStyle())
        .accessibilityLabel(title)
        .font(LedgerTheme.Typeface.secondary)
    }
  }
}

struct CategoryTreeRow: View {
  @Environment(\.ledgerCategoryColours) private var colours
  @Environment(\.ledgerFormatter) private var formatter
  let category: LedgerCategory
  let tree: CategoryTree
  let usage: CategoryUsage
  var month: CategoryMonthFigures.Line? = nil
  /// The month `month` is for: the newest one with entries, not always this month.
  var monthTitle: String? = nil
  let isEditing: Bool
  let save: (LedgerCategory) -> Void
  let edit: (LedgerCategory) -> Void
  var merge: ((LedgerCategory) -> Void)? = nil
  let drillIn: (String) -> Void

  private var childCount: Int { tree.children(of: category.id).count }
  private var siblings: [LedgerCategory] { tree.children(of: tree.parent(of: category.id)?.id) }

  private var summary: String {
    var parts = [Self.kindLabel(category.kind)]
    if category.lifecycle == .tombstoned { parts.append("closed") }
    parts.append(usage.total == 1 ? "1 transaction" : "\(usage.total) transactions")
    if childCount > 0 {
      parts.append("\(usage.direct) not in a subcategory")
      parts.append(childCount == 1 ? "1 subcategory" : "\(childCount) subcategories")
    }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      LedgerIconTile(.symbol(Self.symbol(for: category)), swatch: colours.swatch(for: category.name))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(category.name)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(category.lifecycle == .active ? LedgerTheme.ink : LedgerTheme.inkTertiary)
          .strikethrough(category.lifecycle == .tombstoned)
        Text(summary).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
      }
      Spacer(minLength: LedgerTheme.Space.s)
      // A closed category is out of the pickers anyway; a merge leaves it hidden as its mark.
      if category.hidden, category.lifecycle == .active { LedgerBadge("Hidden", systemImage: "eye.slash") }
      if let month {
        VStack(alignment: .trailing, spacing: LedgerTheme.Space.xs) {
          MoneyText(
            month.amount, size: .row, sign: month.isIncome ? .always : .never,
            tone: month.isIncome ? .automatic : .neutral)
          LedgerProgressTrack(
            fraction: month.share, tint: colours.color(for: category.name), height: 4)
            .frame(width: 72)
            .accessibilityHidden(true)
        }
      }
      if isEditing { actions }
      if childCount > 0 {
        Button { drillIn(category.id) } label: {
          Image(systemName: "chevron.right")
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(LedgerTheme.inkTertiary)
            .frame(width: 28, height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Open subcategories of \(category.name)")
      }
    }
    .padding(.vertical, LedgerTheme.Space.xs)
    .contentShape(Rectangle())
    .onTapGesture(count: 2) { if childCount > 0 { drillIn(category.id) } }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(
      "\(category.name), \(summary)\(category.hidden && category.lifecycle == .active ? ", hidden" : "")"
        + (month.map { ", \(formatter.amount($0.amount)) in \(monthTitle ?? "the month shown")" } ?? ""))
  }

  static func kindLabel(_ kind: LedgerCategoryKind) -> String {
    switch kind {
    case .income: "Income"
    case .expense: "Expense"
    case .neutral: "Adjustment"
    }
  }

  /// A symbol for what the money was for; unrecognised names fall back to the kind's arrow.
  static func symbol(for category: LedgerCategory) -> String {
    let kind: LedgerTransactionKind =
      switch category.kind {
      case .income: .income
      case .expense: .expense
      case .neutral: .adjustment
      }
    return LedgerCategorySymbol.name(for: category.name, kind: kind)
  }

  private var actions: some View {
    let index = siblings.firstIndex(where: { $0.id == category.id }) ?? 0
    let closeBlocker = tree.closeBlocker(for: category.id)
    let restoreBlocker = tree.restoreBlocker(for: category.id)
    return Menu {
      Button("Edit category…") { edit(category) }
      if let merge, category.lifecycle == .active {
        Button("Merge into…") { merge(category) }
          .disabled(closeBlocker != nil)
          .help(closeBlocker ?? "File everything in it under another category.")
      }
      Button("Move up") { move(by: -1) }.disabled(index == 0)
      Button("Move down") { move(by: 1) }.disabled(index >= siblings.count - 1)
      Divider()
      if category.lifecycle != .active {
        EmptyView()
      } else if category.hidden {
        Button("Show category") { update { try $0.with(hidden: false) } }
      } else {
        Button("Hide category") { update { try $0.with(hidden: true) } }
          .disabled(closeBlocker != nil)
          .help(closeBlocker ?? "Hide it from pickers without changing past transactions.")
      }
      if category.lifecycle == .active {
        Button("Close category") { update { try $0.with(lifecycle: .tombstoned) } }
          .disabled(closeBlocker != nil)
          .help(closeBlocker ?? "Past transactions keep this category.")
      } else {
        Button("Restore category") { update { try $0.with(lifecycle: .active) } }
          .disabled(restoreBlocker != nil)
          .help(restoreBlocker ?? "Make it available again.")
      }
    } label: {
      LedgerRowActionsLabel()
    }
    .ledgerRowActionsMenu()
    .fixedSize()
    .accessibilityLabel("Actions for \(category.name)")
  }

  private func move(by offset: Int) {
    for revised in tree.reordered(category.id, by: offset) { save(revised) }
  }

  private func update(_ change: (LedgerCategory) throws -> LedgerCategory) {
    guard let revised = try? change(category) else { return }
    save(revised)
  }
}

struct CategoryEditForm: View {
  let category: LedgerCategory
  let categories: [LedgerCategory]
  let onSave: (LedgerCategory) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var parentID: String?
  @State private var hidden: Bool

  init(category: LedgerCategory, categories: [LedgerCategory], onSave: @escaping (LedgerCategory) -> Void) {
    self.category = category
    self.categories = categories
    self.onSave = onSave
    _name = State(initialValue: category.name)
    _parentID = State(initialValue: category.parentID)
    _hidden = State(initialValue: category.hidden)
  }

  private var tree: CategoryTree { CategoryTree(categories) }

  var body: some View {
    let tree = self.tree
    let parents = tree.validParents(for: category.kind, movingID: category.id)
    let hideBlocker = category.hidden ? nil : tree.closeBlocker(for: category.id)
    LedgerFormSheet("Edit category", canConfirm: !trimmedName.isEmpty, save: save) {
      TextField("Category name", text: $name)
      Picker("Inside", selection: $parentID) {
        Text("Top level").tag(String?.none)
        if let current = category.parentID, !parents.contains(where: { $0.id == current }) {
          // Keep the current parent selectable even if it is now hidden or closed.
          Text(tree.label(for: current) ?? "Current category").tag(Optional(current))
        }
        ForEach(parents, id: \.id) {
          Text(tree.label(for: $0.id) ?? $0.name).tag(Optional($0.id))
        }
      }
      .disabled(category.isMergedAway)
      if category.lifecycle == .active {
        Toggle("Hide this category", isOn: $hidden).disabled(hideBlocker != nil)
        if let hideBlocker, !hidden { LedgerFormNote(hideBlocker) }
      }
      if category.isMergedAway {
        LedgerFormNote("Restore this category before moving it. Restoring ends the merge for future entries.")
      } else {
        LedgerFormNote("Past transactions keep this category when you rename or move it.")
      }
    }
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func save() {
    let movedParent = parentID != category.parentID
    // A moved category goes to the end of its new siblings.
    let order = movedParent
      ? FormText.nextOrder(tree.children(of: parentID).filter { $0.id != category.id }.map(\.displayOrder))
      : category.displayOrder
    guard let revised = try? category.with(
      name: trimmedName, parentID: .some(parentID),
      displayOrder: order, hidden: hidden)
    else { return }
    onSave(revised)
    dismiss()
  }
}

struct CategoryForm: View {
  let categories: [LedgerCategory]
  let onSave: (LedgerCategory) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var kind: LedgerCategoryKind
  @State private var parentID: String?

  init(
    categories: [LedgerCategory], initialParentID: String? = nil,
    onSave: @escaping (LedgerCategory) -> Void
  ) {
    self.categories = categories
    self.onSave = onSave
    let parent = initialParentID.flatMap { id in
      categories.first { $0.id == id && $0.lifecycle == .active && !$0.hidden }
    }
    _kind = State(initialValue: parent?.kind ?? .expense)
    _parentID = State(initialValue: parent?.id)
  }

  private var tree: CategoryTree { CategoryTree(categories) }

  var body: some View {
    let tree = self.tree
    LedgerFormSheet(
      parentID == nil ? "New category" : "New subcategory", confirm: "Create category",
      canConfirm: !trimmedName.isEmpty, save: create
    ) {
      TextField("Category name", text: $name)
      Picker("For", selection: $kind) {
        ForEach(LedgerCategoryKind.allCases, id: \.self) {
          Text(CategoryTreeRow.kindLabel($0)).tag($0)
        }
      }
      Picker("Inside", selection: $parentID) {
        Text("Top level").tag(String?.none)
        ForEach(tree.validParents(for: kind), id: \.id) { category in
          Text(tree.label(for: category.id) ?? category.name).tag(Optional(category.id))
        }
      }
    }
    .onChange(of: kind) { _, newKind in
      // A subcategory must have its parent's kind.
      if let parentID, tree[parentID]?.kind != newKind { self.parentID = nil }
    }
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func create() {
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.category(origin: origin, localKey: Self.generatedID()),
      let category = try? LedgerCategory(
        id: id, name: trimmedName, kind: kind, origin: origin, parentID: parentID,
        displayOrder: FormText.nextOrder(tree.children(of: parentID).map(\.displayOrder)))
    else { return }
    onSave(category)
    dismiss()
  }

  private static func generatedID() -> String {
    SHA256.hash(data: Data("ledger-atlas/category/\(UUID().uuidString)".utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
