import Charts
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI

/// An amount as typed. With amounts hidden a field that is being changed starts empty.
struct LedgerAmountField: View {
  let title: String
  @Binding var text: String
  var keepsWhenEmpty = false
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    TextField(
      title, text: $text,
      prompt: keepsWhenEmpty && formatter.hidesAmounts
        ? Text("Leave empty to keep the amount") : nil)
  }
}

struct RecurrenceView: View {
  @Environment(\.ledgerFormatter) private var formatter
  let state: LedgerSession.State
  let rules: [LedgerRecurrenceRule]
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  /// Saves a new rule, or says why it can't be saved.
  let onCreate: (LedgerRecurrenceRule) -> String?
  let onUpdate: (LedgerRecurrenceRule) -> String?
  /// Adds what is due through the day given for one rule, or for every rule with nil.
  let onGenerate: (String?, SourceLocalDate) -> LedgerJourney.DueEntriesResult
  let open: () -> Void
  /// The ledger's time zone from settings, for which day is "today".
  var timeZone: TimeZone = .current
  /// What is due soon (#171), shown beside the rules while a ledger is open.
  var upcoming: LedgerUpcoming? = nil
  /// Dates each rule was already entered on, by rule ID.
  var entered: [String: Set<SourceLocalDate>] = [:]
  @State private var form: FormRequest?
  @State private var result: LedgerJourney.DueEntriesResult?
  @State private var problem: String?
  /// New was pressed while read-only: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false

  /// One opening of the form: a new rule, or the rule being changed.
  private struct FormRequest: Identifiable {
    let id = UUID()
    var rule: LedgerRecurrenceRule?
  }

  /// How many entries "Add all due" would add.
  static func dueCount(_ upcoming: LedgerUpcoming?) -> Int {
    guard let upcoming else { return 0 }
    return upcoming.olderOverdueCount
      + upcoming.items.filter { item in
        guard case .recurrence = item.source else { return false }
        return item.date <= upcoming.today
      }.count
  }

  /// What went wrong last, here or elsewhere, or a result that left something out.
  private var failure: String? {
    problem ?? lastFailure ?? result.flatMap { $0.problems.isEmpty ? nil : $0.message }
  }

  var body: some View {
    let today = upcoming?.today ?? LedgerPeriodRule.today(in: timeZone)
    let due = Self.dueCount(upcoming)
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 0) {
        rulesList(today: today).frame(maxWidth: .infinity, maxHeight: .infinity)
        if let upcoming {
          Divider()
          UpcomingPanel(upcoming: upcoming, accounts: accounts, categories: categories)
            .frame(width: 320)
        }
      }
      if state.isLoaded, failure != nil || result != nil || (isEditing && !rules.isEmpty) {
        LedgerActionBar {
          if isEditing, !rules.isEmpty {
            Button("New recurrence") { form = FormRequest() }
              .buttonStyle(LedgerPrimaryButtonStyle())
            if due > 0 {
              Button(due == 1 ? "Add 1 due entry" : "Add all \(due) due entries") {
                problem = nil
                result = onGenerate(nil, today)
              }
              .buttonStyle(LedgerSecondaryButtonStyle())
            }
          }
          if let failure {
            LedgerStatusLine(failure: failure)
          } else if let result {
            LedgerStatusLine(status: result.message)
          }
        }
      }
    }
    .ledgerEditToolbar(
      "recurring entries", isShown: !isEditing && state.isLoaded && !rules.isEmpty, begin: beginEditing)
    .ledgerCanvas()
    .navigationTitle("Recurring")
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { form = FormRequest() }
    .sheet(item: $form) { request in
      RecurrenceForm(
        accounts: accounts, categories: categories, rule: request.rule,
        entered: request.rule.flatMap { entered[$0.id] } ?? [], today: today,
        hidesAmounts: formatter.hidesAmounts,
        onSave: { request.rule == nil ? onCreate($0) : onUpdate($0) })
    }
  }

  private func startNew() {
    if isEditing {
      form = FormRequest()
    } else {
      opensFormWhenEditing = true
      beginEditing()
    }
  }

  private func update(_ rule: LedgerRecurrenceRule?) {
    result = nil
    problem = rule.map(onUpdate) ?? FormText.notSaved
  }

  @ViewBuilder private func rulesList(today: SourceLocalDate) -> some View {
    if rules.isEmpty {
      PlanningEmptyView(
        title: "Nothing recurring yet", systemImage: "repeat",
        message: "Set up rent, salary and subscriptions once. When one is due, add it here with one click.",
        newTitle: "New recurrence",
        canCreate: PlanningEmptyView.canCreate(accounts: accounts, categories: categories),
        state: state, failure: lastFailure, create: startNew, open: open)
    } else {
      List(rules, id: \.id) { rule in
        RecurrenceRow(
          rule: rule, accountName: accounts.first(where: { $0.id == rule.accountID })?.name,
          categoryName: categories.first(where: { $0.id == rule.categoryID })?.name,
          today: today, entered: entered[rule.id] ?? [], isEditing: isEditing,
          edit: { form = FormRequest(rule: rule) }, update: update,
          generate: {
            problem = nil
            result = onGenerate(rule.id, today)
          })
      }
      .scrollContentBackground(.hidden)
    }
  }
}

private struct RecurrenceRow: View {
  @Environment(\.ledgerCategoryColours) private var colours
  @Environment(\.ledgerFormatter) private var formatter
  let rule: LedgerRecurrenceRule
  let accountName: String?
  let categoryName: String?
  let today: SourceLocalDate
  let entered: Set<SourceLocalDate>
  let isEditing: Bool
  let edit: () -> Void
  let update: (LedgerRecurrenceRule?) -> Void
  let generate: () -> Void

  private var cadence: String { RecurrenceFields.cadence(rule.frequency, rule.interval) }

  var body: some View {
    let schedule = self.schedule
    HStack(spacing: LedgerTheme.Space.m) {
      // The category's own symbol and colour, as on Transactions and Categories.
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: categoryName, kind: rule.kind)),
        swatch: colours.swatch(for: categoryName, isMoneyIn: rule.kind == .income))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
          Text(categoryName ?? rule.kind.rawValue.capitalized)
            .font(LedgerTheme.Typeface.bodyEmphasis)
            .foregroundStyle(rule.lifecycle == .active ? LedgerTheme.ink : LedgerTheme.inkTertiary)
            .strikethrough(rule.lifecycle == .tombstoned)
          Spacer(minLength: LedgerTheme.Space.s)
          MoneyText(
            rule.amount, size: .row, sign: rule.kind == .income ? .always : .never,
            tone: rule.lifecycle == .active ? .automatic : .secondary)
        }
        Text([cadence, schedule, accountName].compactMap { $0 }.joined(separator: " · "))
        .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
      }
      if rule.paused { LedgerBadge("Paused", systemImage: "pause.circle", tint: LedgerTheme.warning) }
      if rule.lifecycle == .tombstoned { LedgerBadge("Closed", systemImage: "archivebox") }
      Menu {
        if rule.lifecycle == .active {
          Button("Edit rule…", action: edit)
          if !rule.paused {
            Button("Add entries due through today", action: generate)
            // One date at a time: the oldest not entered yet, which may be overdue.
            if let next = rule.nextUnentered(entered) {
              Button("Skip \(formatter.date(next))") {
                update(rule.changing(skippedDates: rule.skippedDates + [next]))
              }
            }
          }
          if let last = rule.skippedDates.max() {
            Button("Don't skip \(formatter.date(last))") {
              update(rule.changing(skippedDates: rule.skippedDates.filter { $0 != last }))
            }
          }
          Button(rule.paused ? "Resume rule" : "Pause rule") {
            update(rule.changing(paused: !rule.paused))
          }
        }
        Button(rule.lifecycle == .active ? "Close rule" : "Restore rule") {
          update(rule.changing(lifecycle: rule.lifecycle == .active ? .tombstoned : .active))
        }
      } label: {
        LedgerRowActionsLabel()
      }
      .ledgerRowActionsMenu()
      .shownWhileEditing(isEditing)
      .accessibilityLabel(
        "Actions for \(categoryName ?? rule.kind.rawValue.capitalized), \(formatter.amount(rule.amount))")
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "\(categoryName ?? rule.kind.rawValue.capitalized), \(formatter.amount(rule.amount)), "
        + [cadence, schedule, accountName].compactMap { $0 }.joined(separator: ", "))
  }

  /// "next Nov 3, 2026" while the rule runs; when it ended or is closed, when it started.
  private var schedule: String {
    if rule.lifecycle == .active, !rule.paused,
      let next = rule.nextDate(onOrAfter: today, entered: entered)
    {
      return next == today ? "next today" : "next \(formatter.date(next))"
    }
    if let until = rule.until, until < today { return "ended \(formatter.date(until))" }
    return "started \(formatter.date(rule.start))"
  }
}

/// Makes a recurring rule, or changes one (#272).
private struct RecurrenceForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let rule: LedgerRecurrenceRule?
  let entered: Set<SourceLocalDate>
  let hidesAmounts: Bool
  /// Nil once saved, or why it wasn't.
  let onSave: (LedgerRecurrenceRule) -> String?
  private let original: RecurrenceFields
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var fields: RecurrenceFields
  @State private var problem: String?

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory], rule: LedgerRecurrenceRule?,
    entered: Set<SourceLocalDate>, today: SourceLocalDate, hidesAmounts: Bool,
    onSave: @escaping (LedgerRecurrenceRule) -> String?
  ) {
    self.accounts = accounts
    self.categories = categories
    self.rule = rule
    self.entered = entered
    self.hidesAmounts = hidesAmounts
    self.onSave = onSave
    original =
      rule.map {
        RecurrenceFields($0, entered: entered, today: today, hidesAmounts: hidesAmounts)
      }
      ?? RecurrenceFields(accountID: EntryAccounts.choices(accounts).first?.id ?? "", today: today)
    _fields = State(initialValue: original)
  }

  var body: some View {
    LedgerFormSheet(
      rule == nil ? "New recurring entry" : "Edit recurring entry",
      confirm: rule == nil ? "Create" : "Save", width: 460, problem: problem, save: save
    ) {
      Picker("Type", selection: $fields.kind) {
        Text("Expense").tag(LedgerEntryType.expense)
        Text("Income").tag(LedgerEntryType.income)
      }
      LedgerAmountField(title: "Amount", text: $fields.amount, keepsWhenEmpty: rule != nil)
      EntryAccountPicker(
        title: "Account",
        accounts: EntryAccounts.choices(accounts, keeping: Set([rule?.accountID].compactMap { $0 })),
        selection: $fields.accountID)
      EntryCategoryPicker(
        categories: categories, kind: fields.kind == .income ? .income : .expense,
        kept: rule?.categoryID, selection: $fields.categoryID)
      dates
      if rule != nil {
        LedgerFormNote("Changes what is added from now on. Entries already added stay as they are.")
      }
    }
    .onChange(of: fields.kind) { _, kind in
      let wanted: LedgerCategoryKind = kind == .income ? .income : .expense
      if categories.first(where: { $0.id == fields.categoryID })?.kind != wanted {
        fields.categoryID = nil
      }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var dates: some View {
    Picker("Repeats", selection: $fields.frequency) {
      ForEach(LedgerRecurrenceFrequency.allCases, id: \.self) {
        Text($0.rawValue.capitalized).tag($0)
      }
    }
    Stepper(
      RecurrenceFields.cadence(fields.frequency, fields.interval), value: $fields.interval,
      in: 1...max(366, original.interval))
    EntryDateField(rule == nil ? "First date" : "Next date", day: $fields.day)
    if fields.frequency == .monthly {
      Toggle("On the last day of each month", isOn: $fields.onLastDay)
    }
    Toggle("Ends", isOn: $fields.ends)
    if fields.ends { EntryDateField("Last date", day: $fields.end) }
  }

  private func save() {
    let reading =
      rule.map {
        fields.reading(
          changing: $0, from: original, entered: entered, accounts: accounts,
          hidesAmounts: hidesAmounts, date: { formatter.date($0) })
      } ?? fields.reading(accounts: accounts, timeZone: TimeZone.current.identifier)
    switch reading {
    case .problem(let text): problem = text
    case .value(let rule):
      problem = onSave(rule)
      if problem == nil { dismiss() }
    }
  }
}

struct InstallmentsView: View {
  @Environment(\.ledgerCategoryColours) private var colours
  @Environment(\.ledgerFormatter) private var formatter
  let state: LedgerSession.State
  let plans: [LedgerInstallmentPlan]
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let transactions: [LedgerTransactionSnapshot]
  let today: SourceLocalDate?
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  /// Saves a new plan, or says why it can't be saved.
  let onCreate: (LedgerInstallmentPlan, SourceTemporal) -> String?
  /// Makes a cancelled plan active again, with the payments cancelling it closed.
  let onRestorePlan: (LedgerInstallmentPlan) -> Void
  /// Cancels a plan and closes its payments dated after the day given. A plan cancelled by an
  /// older version, which left its payments counting, is closed the same way.
  let onCancelPlan: (LedgerInstallmentPlan, SourceLocalDate) -> Void
  let open: () -> Void
  /// Kept while its dialog closes, so the words don't change on the way out.
  @State private var question: Question?
  @State private var isAsking = false

  /// What stopping or restoring a plan will do, worked out before asking.
  private struct Question {
    enum Change { case stop, restore }
    let change: Change
    let plan: LedgerInstallmentPlan
    let title: String
    let day: SourceLocalDate
    let message: String
  }
  @State private var showingForm = false
  /// New was pressed while read-only: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if plans.isEmpty {
        PlanningEmptyView(
          title: "No installment plans yet", systemImage: "calendar.badge.clock",
          message: "Split one purchase into exact monthly entries that add up to the price.",
          newTitle: "New installment plan",
          canCreate: PlanningEmptyView.canCreate(accounts: accounts, categories: categories),
          state: state, failure: lastFailure, create: startNew, open: open)
      } else {
        let progress = today.map {
          PlanningInsights.installmentProgress(plans: plans, transactions: transactions, today: $0)
        } ?? [:]
        if let left = PlanningInsights.installmentsLeft(plans: plans, progress: progress) {
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
            Text("Left to pay")
              .font(LedgerTheme.Typeface.captionEmphasis)
              .foregroundStyle(LedgerTheme.inkSecondary)
              .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
              MoneyText(left, size: .hero, sign: .never, tone: .neutral)
              MoneyText(left, size: .large, sign: .never, tone: .neutral)
            }
            if plans.contains(where: {
              $0.lifecycle == .active && $0.principal.unitCode != left.unitCode
            }) {
              Text("Plans in other currencies are listed below and are not added in.")
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
            }
          }
          .accessibilityElement(children: .combine)
          .padding(.horizontal, LedgerTheme.Space.xl)
          .padding(.top, LedgerTheme.Space.m)
          .padding(.bottom, LedgerTheme.Space.s)
        }
        List(plans, id: \.id) { plan in
          row(plan, progress: progress[plan.id]).modifier(LedgerCardRow())
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
      if state.isLoaded, lastFailure != nil || (isEditing && !plans.isEmpty) {
        LedgerActionBar {
          if isEditing, !plans.isEmpty {
            Button("New installment plan") { showingForm = true }.buttonStyle(LedgerPrimaryButtonStyle())
          }
          LedgerStatusLine(failure: lastFailure)
        }
      }
    }
    .ledgerEditToolbar(
      "installment plans", isShown: !isEditing && state.isLoaded && !plans.isEmpty, begin: beginEditing)
    .ledgerCanvas()
    .navigationTitle("Installments")
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { showingForm = true }
    .sheet(isPresented: $showingForm) {
      InstallmentForm(accounts: accounts, categories: categories, onSave: onCreate)
    }
    .confirmationDialog(
      question?.change == .restore ? "Restore this plan?" : "Stop this plan's payments?",
      isPresented: $isAsking, presenting: question
    ) { item in
      switch item.change {
      case .stop:
        Button("Stop \(item.title)", role: .destructive) { onCancelPlan(item.plan, item.day) }
        Button("Keep plan", role: .cancel) {}
      case .restore:
        Button("Restore \(item.title)") { onRestorePlan(item.plan) }
        Button("Leave it cancelled", role: .cancel) {}
      }
    } message: { item in
      Text(item.message)
    }
  }

  private func startNew() {
    if isEditing {
      showingForm = true
    } else {
      opensFormWhenEditing = true
      beginEditing()
    }
  }

  static func cancelMessage(payments: Int) -> String {
    switch payments {
    case 0: "No payments are left after today. The ones already made stay in your ledger."
    case 1: "The 1 payment dated after today is closed and stops counting. Payments already made stay. You can restore the plan later."
    default: "The \(payments) payments dated after today are closed and stop counting. Payments already made stay. You can restore the plan later."
    }
  }

  /// `first` is the earliest of their dates, which has passed when the plan was cancelled a
  /// while ago.
  static func restoreMessage(payments: Int, from first: String) -> String {
    payments == 1
      ? "The payment dated \(first) comes back and counts again."
      : "\(payments) payments come back and count again on their own dates, the first on \(first)."
  }

  /// Restore is offered while every payment is in the ledger or can come back with the plan; a
  /// plan without them would show the wrong amount left.
  @ViewBuilder private func actions(
    for plan: LedgerInstallmentPlan, title: String, progress: PlanningInsights.InstallmentProgress?
  ) -> some View {
    if plan.lifecycle == .active || progress?.nextDate != nil {
      Button(plan.lifecycle == .active ? "Cancel plan" : "Stop payments") {
        askToCancel(plan, title: title)
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .accessibilityLabel("Stop the payments of \(title)")
    }
    if plan.lifecycle == .cancelled {
      let days = LedgerApplication.paymentsToReopen(planID: plan.id, in: transactions)
        .map(\.currentRevision.draft.occurredAt.localDay)
      if progress?.left != nil || !days.isEmpty {
        Button("Restore") { askToRestore(plan, title: title, days: days) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityLabel("Restore installment plan \(title)")
      }
    }
  }

  private func askToCancel(_ plan: LedgerInstallmentPlan, title: String) {
    let day = today ?? EntryDateField.today()
    let payments = LedgerApplication.paymentsToClose(planID: plan.id, after: day, in: transactions)
    question = Question(
      change: .stop, plan: plan, title: title, day: day,
      message: Self.cancelMessage(payments: payments.count))
    isAsking = true
  }

  /// Asks first when payments come back, because they change what was spent.
  private func askToRestore(
    _ plan: LedgerInstallmentPlan, title: String, days: [SourceLocalDate]
  ) {
    guard let first = days.min() else {
      onRestorePlan(plan)
      return
    }
    question = Question(
      change: .restore, plan: plan, title: title, day: first,
      message: Self.restoreMessage(payments: days.count, from: formatter.date(first)))
    isAsking = true
  }

  private func row(_ plan: LedgerInstallmentPlan, progress: PlanningInsights.InstallmentProgress?)
    -> some View
  {
    let accountName = accounts.first(where: { $0.id == plan.accountID })?.name ?? "Unknown account"
    let categoryName = categories.first(where: { $0.id == plan.categoryID })
      .map { CategoryPresentation.label($0, in: categories) }
    let title = categoryName ?? accountName
    let paid = progress?.paid ?? plan.completedCount
    let isActive = plan.lifecycle == .active
    let detail = [
      "\(paid) of \(plan.occurrenceCount) payments",
      isActive ? progress?.nextDate.map { "next \(formatter.date($0))" } : nil,
      categoryName == nil ? nil : accountName,
    ].compactMap { $0 }.joined(separator: " · ")
    return HStack(spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: categoryName, kind: .expense)),
        swatch: colours.swatch(for: categoryName), size: 36)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(title)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(isActive ? LedgerTheme.ink : LedgerTheme.inkTertiary)
          .strikethrough(plan.lifecycle == .cancelled)
          .lineLimit(1)
        Text(detail)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .lineLimit(1)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      if !isActive { LedgerBadge(plan.lifecycle.rawValue.capitalized, systemImage: "archivebox") }
      VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
        if isActive, let left = progress?.left {
          HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.xs) {
            MoneyText(left, size: .figure, sign: .never, tone: .neutral)
            Text("left").font(LedgerTheme.Typeface.secondary).foregroundStyle(LedgerTheme.inkSecondary)
          }
          Text("of \(formatter.parts(plan.principal, sign: .never).text)")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkTertiary)
        } else {
          MoneyText(plan.principal, size: .row, sign: .never, tone: isActive ? .neutral : .secondary)
        }
      }
      LedgerProgressRing(
        fraction: progress?.fraction ?? Double(paid) / Double(plan.occurrenceCount),
        tint: colours.swatch(for: categoryName).color, diameter: 40, lineWidth: 5)
      if isEditing { actions(for: plan, title: title, progress: progress) }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      [
        "Installment plan, \(title)",
        isActive ? progress?.left.map { "\(formatter.amount($0)) left" } : nil,
        "\(formatter.amount(plan.principal)) in all", detail,
      ].compactMap { $0 }.joined(separator: ", "))
  }
}

private struct InstallmentForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let onSave: (LedgerInstallmentPlan, SourceTemporal) -> String?
  @Environment(\.dismiss) private var dismiss
  @State private var fields: InstallmentFields
  @State private var problem: String?

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory],
    onSave: @escaping (LedgerInstallmentPlan, SourceTemporal) -> String?
  ) {
    self.accounts = accounts
    self.categories = categories
    self.onSave = onSave
    _fields = State(
      initialValue: InstallmentFields(
        accountID: EntryAccounts.choices(accounts).first?.id ?? "",
        firstDay: EntryDateField.today()))
  }

  var body: some View {
    LedgerFormSheet("New installment plan", confirm: "Create", problem: problem, save: save) {
      LedgerAmountField(title: "Total amount", text: $fields.principal)
      TextField("Number of monthly payments", text: $fields.count)
      EntryAccountPicker(
        title: "Account", accounts: EntryAccounts.choices(accounts), selection: $fields.accountID)
      EntryCategoryPicker(
        categories: categories, kind: .expense, selection: $fields.categoryID)
      EntryDateField("First payment", day: $fields.firstDay)
      LedgerFormNote("Adds every payment now, one a month, adding up to exactly the total.")
    }
    .accessibilityElement(children: .contain)
  }

  private func save() {
    switch fields.reading(accounts: accounts) {
    case .problem(let text): problem = text
    case .value(let (plan, firstPayment)):
      problem = onSave(plan, firstPayment)
      if problem == nil { dismiss() }
    }
  }
}

struct BudgetsView: View {
  @Environment(\.ledgerFormatter) private var formatter
  let state: LedgerSession.State
  let budgets: [LedgerBudget]
  let categories: [LedgerCategory]
  let accounts: [LedgerAccount]
  let transactions: [LedgerTransactionSnapshot]
  /// Today in the person's time zone; budgets are evaluated for the period containing it.
  let today: SourceLocalDate?
  /// When a month starts, by Settings; a new budget starts with it.
  var periodRule = LedgerPeriodRule()
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  /// Saves a new budget, or says why it can't be saved.
  let onCreate: (LedgerBudget) -> String?
  let onUpdate: (LedgerBudget) -> String?
  var goals: [LedgerGoal] = []
  var onCreateGoal: (LedgerGoal) -> String? = { _ in FormText.notSaved }
  /// Saves one goal, or every goal whose place in the order changed.
  var onUpdateGoals: ([LedgerGoal]) -> String? = { _ in FormText.notSaved }
  let open: () -> Void
  @State private var goalForm: GoalFormRequest?
  @State private var opensGoalFormWhenEditing = false
  @State private var form: FormRequest?
  @State private var problem: String?
  /// A form was asked for while read-only: `formWhenEditing` opens once editing has begun.
  @State private var opensFormWhenEditing = false
  @State private var formWhenEditing: FormRequest?

  /// One opening of the budget form: empty, filled in from a suggestion, or for a change.
  private struct FormRequest: Identifiable {
    let id = UUID()
    var suggestion: PlanningInsights.BudgetSuggestion?
    /// The budget being changed.
    var budget: LedgerBudget?
  }

  /// One budget with how it stands today (nil before it starts or once it is closed).
  fileprivate struct Entry: Identifiable {
    let budget: LedgerBudget
    let status: LedgerBudgetStatus?
    let category: String
    var id: String { budget.id }
  }

  private var entries: [Entry] {
    budgets.map { budget in
      Entry(
        budget: budget, status: status(of: budget),
        category: categories.first(where: { $0.id == budget.categoryID })?.name ?? "Unknown category")
    }
  }

  var body: some View {
    let entries = self.entries
    let summary = Self.summary(
      of: entries.compactMap { entry in entry.status.map { (budget: entry.budget, status: $0) } },
      categories: categories, today: today)
    let nextBudget = suggestion(unit: summary?.available.unitCode ?? mainUnit)
    VStack(alignment: .leading, spacing: 0) {
      if budgets.isEmpty, goals.isEmpty {
        PlanningEmptyView(
          title: "No budgets yet",
          message: "Set what a category may cost each month, and see how much is left as you spend.",
          newTitle: "New budget",
          canCreate: PlanningEmptyView.canCreate(accounts: accounts, categories: categories),
          state: state, failure: lastFailure, create: { start() }, open: open)
        // The first step, made from what the ledger already shows.
        if let nextBudget {
          BudgetSuggestionRow(suggestion: nextBudget) { start(nextBudget) }
            .ledgerCard(padding: LedgerTheme.Space.l)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .padding(LedgerTheme.Space.xl)
        }
        if canSave {
          GoalStartRow(add: startGoal)
            .ledgerCard(padding: LedgerTheme.Space.l)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .padding([.horizontal, .bottom], LedgerTheme.Space.xl)
        }
      } else {
        // What is left across every budget is the screen's one hero figure, straight on the
        // backdrop; each budget is a card under it.
        if let summary {
          BudgetsHero(summary: summary)
            .padding(.horizontal, LedgerTheme.Space.xl)
            .padding(.top, LedgerTheme.Space.m)
            .padding(.bottom, LedgerTheme.Space.s)
        }
        List {
          ForEach(entries) { entry in
            BudgetRow(
              entry: entry, today: today, isEditing: isEditing,
              edit: { form = FormRequest(budget: entry.budget) },
              update: { problem = $0.map(onUpdate) ?? FormText.notSaved })
              .modifier(LedgerCardRow())
          }
          if let summary, let period = summary.period {
            let days = PlanningInsights.spendingByDay(
              categoryIDs: summary.categoryIDs, unit: summary.available.unitCode, from: period.start,
              through: period.end, transactions: transactions, accounts: accounts)
            // Nothing spent yet this period: an empty chart would say less than no card.
            if days.contains(where: { OverviewModel.double($0.spent) != 0 }) {
              BudgetDaysCard(days: days, summary: summary).modifier(LedgerCardRow())
            }
          }
          if let nextBudget {
            BudgetSuggestionRow(suggestion: nextBudget) { start(nextBudget) }
              .modifier(LedgerCardRow())
          }
          if goals.isEmpty {
            if canSave { GoalStartRow(add: startGoal).modifier(LedgerCardRow()) }
          } else {
            GoalRows(
              goals: goals, accounts: accounts, transactions: transactions, today: today,
              isEditing: isEditing, edit: { goalForm = GoalFormRequest(goal: $0) },
              update: { problem = onUpdateGoals($0) })
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
      if state.isLoaded, problem ?? lastFailure != nil || (isEditing && hasContent) {
        LedgerActionBar {
          if isEditing, hasContent {
            Button("New budget") { start() }.buttonStyle(LedgerPrimaryButtonStyle())
            Button("New goal", action: startGoal)
              .buttonStyle(LedgerSecondaryButtonStyle())
              .disabled(!canSave)
          }
          LedgerStatusLine(failure: problem ?? lastFailure)
        }
      }
    }
    .ledgerEditToolbar(
      "budgets", isShown: !isEditing && state.isLoaded && hasContent, begin: beginEditing)
    .ledgerCanvas()
    .navigationTitle("Budgets")
    .sheet(item: $form) { request in
      BudgetForm(
        accounts: accounts, categories: categories, suggestion: request.suggestion,
        budget: request.budget, today: today ?? EntryDateField.today(), rule: periodRule,
        hidesAmounts: formatter.hidesAmounts,
        onSave: { request.budget == nil ? onCreate($0) : onUpdate($0) })
    }
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { form = formWhenEditing }
    .modifier(
      GoalFormSheet(
        request: $goalForm, opensWhenEditing: $opensGoalFormWhenEditing, isEditing: isEditing,
        goals: goals, accounts: accounts, today: today ?? EntryDateField.today(),
        hidesAmounts: formatter.hidesAmounts, onCreate: onCreateGoal,
        onUpdate: { onUpdateGoals([$0]) }))
  }

  private var hasContent: Bool { !budgets.isEmpty || !goals.isEmpty }
  /// A goal needs an open account to save in.
  private var canSave: Bool {
    state.isLoaded && accounts.contains { $0.lifecycle == .active }
  }

  private func startGoal() {
    if isEditing {
      goalForm = GoalFormRequest()
    } else {
      opensGoalFormWhenEditing = true
      beginEditing()
    }
  }

  /// The currency most open accounts use, for a suggestion before there is any budget.
  private var mainUnit: String? {
    Dictionary(grouping: accounts.filter { $0.lifecycle == .active }, by: \.currencyUnit)
      .max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
  }

  private func suggestion(unit: String?) -> PlanningInsights.BudgetSuggestion? {
    guard state.isLoaded, let unit, let today else { return nil }
    return PlanningInsights.budgetSuggestion(
      budgets: budgets, accounts: accounts, categories: categories, transactions: transactions,
      unit: unit, today: today)
  }

  /// Opens the form, filled in when it starts from a suggestion. Read-only, it begins editing
  /// first.
  private func start(_ suggestion: PlanningInsights.BudgetSuggestion? = nil) {
    let request = FormRequest(suggestion: suggestion)
    if isEditing {
      form = request
    } else {
      formWhenEditing = request
      opensFormWhenEditing = true
      beginEditing()
    }
  }

  private func status(of budget: LedgerBudget) -> LedgerBudgetStatus? {
    guard let today else { return nil }
    return try? budget.status(
      on: today, transactions: transactions, accounts: accounts, categories: categories)
  }

  static func fraction(_ status: LedgerBudgetStatus) -> Double {
    let available = Double(status.available.description) ?? 0
    let spent = Double(status.spent.description) ?? 0
    return available > 0 ? spent / available : (spent > 0 ? 2 : 0)
  }

  /// "77%"; nil when the budget allows nothing, where a share means nothing.
  static func percent(_ status: LedgerBudgetStatus) -> String? {
    guard status.available.isPositive else { return nil }
    // A tiny limit can make the share of spending, or of a refund, larger than any whole number
    // the app can hold.
    return "\(Int(min(max(fraction(status) * 100, -999_999), 999_999).rounded()))%"
  }

  /// "Spent ₹4,200.00 of ₹6,000.00 · ₹1,800.00 left · ends 30 Nov 2026", in the display style.
  static func describe(
    _ status: LedgerBudgetStatus, formatter: LedgerDisplayFormatter, unit: String
  ) -> String {
    func money(_ value: ExactDecimal) -> String {
      (try? CurrencyAmount(unitCode: unit, amount: value)).map {
        formatter.parts($0, sign: .never).text
      } ?? formatter.plain(value, unitCode: unit)
    }
    let left = status.overspent.map { "over by \(money($0))" } ?? "\(money(status.remaining)) left"
    let carried = status.carried.isPositive ? " (includes \(money(status.carried)) rolled over)" : ""
    return
      "Spent \(money(status.spent)) of \(money(status.available)), \(left)\(carried), ends \(formatter.date(status.periodEnd))"
  }

  // MARK: Totals

  /// Every running budget in one currency, added up.
  struct Summary {
    /// One budget's spending as a share of everything the budgets allow.
    struct Segment: Identifiable {
      let id: String
      /// The budget's category, whose colour it wears.
      let category: String
      let share: Double
    }

    /// What is left, or how far over, always as a positive amount.
    let headline: CurrencyAmount
    let isOver: Bool
    let spent: CurrencyAmount
    let available: CurrencyAmount
    let segments: [Segment]
    /// The categories these budgets watch, subcategories included.
    let categoryIDs: Set<String>
    /// The one period every budget shares, when they do.
    let period: (start: SourceLocalDate, end: SourceLocalDate)?
    /// Today's place in the period, when every budget shares one period.
    let day: Int?
    let periodLength: Int?
    /// Running budgets in other currencies, which are listed but never added in.
    let otherCurrencies: Int
    /// Budgets over their limit while the headline says that money is left. Nil when the headline
    /// is over too, or when no budget is.
    let overLimit: Int?
    /// Budgets listed but not added in, because their category belongs to another budget's.
    let inside: Int

    var insideLine: String? {
      switch inside {
      case 0: nil
      case 1: "1 budget is inside another one's category, so it is listed but not added in"
      default: "\(inside) budgets are inside another one's category, so they are listed but not added in"
      }
    }

    var overLimitLine: String? {
      overLimit.map {
        "\($0) \($0 == 1 ? "budget below is over its limit" : "budgets below are over their limits")"
      }
    }

    /// How much of the period has passed, 0...1.
    var elapsed: Double? {
      guard let day, let periodLength, periodLength > 0 else { return nil }
      return min(max(Double(day) / Double(periodLength), 0), 1)
    }
  }

  private static func isCounted(
    _ lhs: (budget: LedgerBudget, status: LedgerBudgetStatus),
    before rhs: (budget: LedgerBudget, status: LedgerBudgetStatus)
  ) -> Bool {
    let days = (lhs.status.periodLength, rhs.status.periodLength)
    if days.0 != days.1 { return days.0 > days.1 }
    let limits = (lhs.status.available, rhs.status.available)
    return limits.0 != limits.1 ? limits.0 < limits.1 : lhs.budget.id < rhs.budget.id
  }

  /// The totals for the currency most budgets use; amounts in different currencies are never
  /// added together. Nil when no budget is running today. A budget on a subcategory of another
  /// budget's category is part of that budget, so it is listed but not added in again. Of
  /// several budgets on one category, such as one a week and one a month, only the one with the
  /// longest period is added, because they all count the same spending. Between two as long, the
  /// smaller limit counts.
  static func summary(
    of standing: [(budget: LedgerBudget, status: LedgerBudgetStatus)],
    categories: [LedgerCategory], today: SourceLocalDate?
  ) -> Summary? {
    let byUnit = Dictionary(grouping: standing, by: { $0.budget.amount.unitCode })
    guard
      let lead = byUnit.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) })
    else { return nil }
    let watched = lead.value.map { $0.budget.watchedCategoryIDs(in: categories) }
    func isInside(_ item: (budget: LedgerBudget, status: LedgerBudgetStatus)) -> Bool {
      zip(lead.value, watched).contains { other, ids in
        other.budget.categoryID != item.budget.categoryID && ids.contains(item.budget.categoryID)
      }
    }
    let counted = lead.value.filter { item in
      guard
        lead.value.filter({ $0.budget.categoryID == item.budget.categoryID })
          .max(by: { isCounted($1, before: $0) })?.budget.id == item.budget.id
      else { return false }
      return !isInside(item)
    }
    guard
      let first = counted.first,
      var spent = try? ExactDecimal("0"),
      var available = try? ExactDecimal("0")
    else { return nil }
    for item in counted {
      guard let nextSpent = try? spent.adding(item.status.spent),
        let nextAvailable = try? available.adding(item.status.available)
      else { return nil }
      spent = nextSpent
      available = nextAvailable
    }
    let isOver = spent > available
    guard
      let difference = try? (isOver ? spent.subtracting(available) : available.subtracting(spent)),
      let headline = try? CurrencyAmount(unitCode: lead.key, amount: difference),
      let spentAmount = try? CurrencyAmount(unitCode: lead.key, amount: spent),
      let availableAmount = try? CurrencyAmount(unitCode: lead.key, amount: available)
    else { return nil }

    let over = standing.count { $0.status.isOverBudget }
    let limit = Double(available.description) ?? 0
    let segments = counted.map { item in
      Summary.Segment(
        id: item.budget.id,
        category: categories.first { $0.id == item.budget.categoryID }?.name ?? item.budget.name,
        share: limit > 0 ? max(0, (Double(item.status.spent.description) ?? 0) / limit) : 0)
    }
    var day: Int?
    var length: Int?
    let onePeriod = counted.allSatisfy {
      $0.status.periodStart == first.status.periodStart && $0.status.periodEnd == first.status.periodEnd
    }
    if onePeriod, let today {
      let total = days(from: first.status.periodStart, to: first.status.periodEnd) + 1
      let passed = days(from: first.status.periodStart, to: today) + 1
      if total > 0, (1...total).contains(passed) {
        day = passed
        length = total
      }
    }
    return Summary(
      headline: headline, isOver: isOver, spent: spentAmount, available: availableAmount,
      segments: segments, categoryIDs: watched.reduce(into: []) { $0.formUnion($1) },
      period: onePeriod ? (first.status.periodStart, first.status.periodEnd) : nil,
      day: day, periodLength: length,
      otherCurrencies: standing.count - lead.value.count,
      overLimit: isOver || over == 0 ? nil : over,
      inside: lead.value.count(where: isInside))
  }

  /// Whole days from `start` to `end` (negative when `end` is earlier).
  static func days(from start: SourceLocalDate, to end: SourceLocalDate) -> Int {
    LedgerPeriodRule.days(from: end) - LedgerPeriodRule.days(from: start)
  }

  /// `amount` spread over `days`, rounded down to a whole unit; nil under one unit a day.
  static func perDay(_ amount: ExactDecimal, unit: String, days: Int) -> CurrencyAmount? {
    guard days > 0 else { return nil }
    let share = ((Double(amount.description) ?? 0) / Double(days)).rounded(.down)
    guard share >= 1, share < 1e15, let whole = try? ExactDecimal(String(Int(share))) else { return nil }
    return try? CurrencyAmount(unitCode: unit, amount: whole)
  }

  /// "About ₹208.00 a day for 8 days": what is left, spread over the days left in the period
  /// (today included), rounded down to a whole unit. Nil when over budget or under one unit a day.
  static func dailyAllowance(
    _ status: LedgerBudgetStatus, today: SourceLocalDate, unit: String, formatter: LedgerDisplayFormatter
  ) -> String? {
    let daysLeft = days(from: today, to: status.periodEnd) + 1
    guard !status.isOverBudget, let amount = perDay(status.remaining, unit: unit, days: daysLeft)
    else { return nil }
    let span = daysLeft == 1 ? "today" : "a day for \(daysLeft) days"
    return "About \(formatter.parts(amount, sign: .never).text) \(span)"
  }
}

/// The top of Budgets: what is left across every budget, as the screen's hero figure, and one
/// bar showing where the spending went and how far through the period today is.
private struct BudgetsHero: View {
  let summary: BudgetsView.Summary
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      HStack(alignment: .lastTextBaseline, spacing: LedgerTheme.Space.l) {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
          Text(summary.isOver ? "Over budget by" : "Left to spend")
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(summary.isOver ? LedgerTheme.negative : LedgerTheme.inkSecondary)
            .accessibilityAddTraits(.isHeader)
          ViewThatFits(in: .horizontal) {
            MoneyText(summary.headline, size: .hero, sign: .never, tone: .neutral)
            MoneyText(summary.headline, size: .large, sign: .never, tone: .neutral)
          }
        }
        Spacer(minLength: LedgerTheme.Space.s)
        VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
          Text(spentLine)
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
          if let day = summary.day, let length = summary.periodLength {
            Text("Day \(day) of \(length)")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
        }
      }
      BudgetPaceBar(segments: summary.segments, elapsed: summary.elapsed)
      if let inside = summary.insideLine {
        Text(inside)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let overLimit = summary.overLimitLine {
        Text(overLimit)
          .font(LedgerTheme.Typeface.captionEmphasis)
          .foregroundStyle(LedgerTheme.negative)
      }
      if summary.otherCurrencies > 0 {
        Text("Budgets in other currencies are listed below and are not added in.")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
    }
    .accessibilityElement(children: .combine)
  }

  private var spentLine: String {
    "\(formatter.parts(summary.spent, sign: .never).text) of \(formatter.parts(summary.available, sign: .never).text) spent"
  }
}

/// One bar for every budget: a segment per budget, as wide as its spending's share of the whole
/// allowance, and a marker for today. Spending that ends left of the marker is ahead of pace.
private struct BudgetPaceBar: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let segments: [BudgetsView.Summary.Segment]
  let elapsed: Double?

  var body: some View {
    GeometryReader { proxy in
      // Over the whole allowance, the segments share the full width.
      let scale = max(segments.reduce(0) { $0 + $1.share }, 1)
      ZStack(alignment: .leading) {
        Capsule().fill(LedgerTheme.track).frame(height: 8)
        HStack(spacing: 2) {
          ForEach(segments) { segment in
            Rectangle()
              .fill(colours.color(for: segment.category))
              .frame(width: max(0, proxy.size.width * segment.share / scale - 2), height: 8)
          }
        }
        .clipShape(.capsule)
        if let elapsed {
          Capsule()
            .fill(LedgerTheme.ink)
            .frame(width: 2, height: 18)
            .offset(x: proxy.size.width * elapsed - 1)
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
    }
    .frame(height: 18)
    .accessibilityHidden(true)
  }
}

/// A straight line across the middle, for a chart's key.
private struct DashedRule: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.minX, y: rect.midY))
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
    return path
  }
}

/// The period day by day: what the budgeted categories cost each day, against an even share of
/// the allowance. Days over that share stand out. Moving the pointer over a bar shows its day.
private struct BudgetDaysCard: View {
  let days: [PlanningInsights.SpendingDay]
  let summary: BudgetsView.Summary
  /// The day number under the pointer.
  @State private var selection: String?
  @Environment(\.ledgerFormatter) private var formatter

  private var unit: String { summary.available.unitCode }
  /// The allowance spread evenly over the period.
  private var evenShare: Double {
    OverviewModel.double(summary.available.amount) / Double(max(days.count, 1))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Day by day") {
        if let advice { Text(advice) }
      }
      if days.contains(where: { $0.spent.isPositive }) {
        chart
        evenShareKey
      } else {
        // An empty chart is only an axis with nothing on it.
        Text("Nothing spent in this period yet.")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
    }
  }

  private var chart: some View {
    Chart {
      ForEach(days) { day in
        BarMark(
          x: .value("Day", String(day.number)),
          y: .value("Spent", OverviewModel.double(day.spent)), width: .ratio(0.7)
        )
        .foregroundStyle(
          OverviewModel.double(day.spent) > evenShare ? LedgerTheme.warning : LedgerTheme.inkTertiary)
        .cornerRadius(2.5)
      }
      RuleMark(y: .value("Even share", evenShare))
        .foregroundStyle(LedgerTheme.inkTertiary)
        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
      if let selected = days.first(where: { String($0.number) == selection }) {
        RuleMark(x: .value("Day", String(selected.number)))
          .foregroundStyle(LedgerTheme.hairline)
          .annotation(
            position: .top, spacing: 0,
            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
          ) {
            readout(selected)
          }
      }
    }
    .chartXSelection(value: $selection)
    .chartXAxis {
      AxisMarks(values: axisDays) { _ in
        AxisValueLabel().font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
      }
    }
    .chartYAxis {
      AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
        AxisGridLine().foregroundStyle(LedgerTheme.hairlineSoft)
        AxisValueLabel {
          if let number = value.as(Double.self) {
            Text(formatter.compactAxis(number, unitCode: unit))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkTertiary)
          }
        }
      }
    }
    .frame(height: 130)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Spending day by day")
    .accessibilityValue(spokenSummary)
  }

  /// The dashed line is a different figure from the advice above it, so it says which.
  private var evenShareKey: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      DashedRule()
        .stroke(LedgerTheme.inkTertiary, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        .frame(width: 18, height: 1)
        .accessibilityHidden(true)
      Text("Even share, \(formatter.compactAxis(evenShare, unitCode: unit)) a day")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
    }
  }

  /// "Stay under ₹568.00 a day to finish on budget", while there is something left to spread.
  private var advice: String? {
    guard !summary.isOver, let today = summary.day,
      let share = BudgetsView.perDay(
        summary.headline.amount, unit: unit, days: days.count - today + 1)
    else { return nil }
    return "Stay under \(formatter.parts(share, sign: .never).text) a day to finish on budget"
  }

  /// The first day, every fifth, and the last when it does not crowd the one before. In a week,
  /// every day.
  private var axisDays: [String] {
    days.map(\.number).filter {
      days.count <= 7 || $0 == 1 || ($0 % 5 == 0 && days.count - $0 > 1) || $0 == days.count
    }.map(String.init)
  }

  private func readout(_ day: PlanningInsights.SpendingDay) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
      Text(formatter.date(day.date))
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
      if let amount = try? CurrencyAmount(unitCode: unit, amount: day.spent) {
        MoneyText(amount, size: .row, sign: .never, tone: .neutral)
      }
    }
    .modifier(LedgerChartReadout())
  }

  private var spokenSummary: String {
    let spending = days.filter { $0.spent.isPositive }
    guard let largest = spending.max(by: { $0.spent < $1.spent }),
      let amount = try? CurrencyAmount(unitCode: unit, amount: largest.spent)
    else { return "Nothing spent in this period yet." }
    let over = days.filter { OverviewModel.double($0.spent) > evenShare }.count
    return
      "Spending on \(spending.count) of \(days.count) days, \(over) over an even share. The most was \(formatter.parts(amount, sign: .never).text) on \(formatter.date(largest.date))."
  }
}

/// The next budget worth setting, from what the ledger already shows, with the form one click
/// away and filled in.
private struct BudgetSuggestionRow: View {
  let suggestion: PlanningInsights.BudgetSuggestion
  let add: () -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol("plus"),
        swatch: LedgerTheme.Swatch(color: LedgerTheme.accent, soft: LedgerTheme.accentSoft), size: 36)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text("Set a budget for \(suggestion.categoryName)")
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text(
          "It has no limit yet. You spend about \(formatter.parts(suggestion.monthly, sign: .never).text) a month on it."
        )
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      Button("Add budget…", action: add)
        .buttonStyle(LedgerSecondaryButtonStyle())
        .accessibilityLabel("Add a budget for \(suggestion.categoryName)")
        .help("Opens the budget form with this category and amount filled in")
    }
    .accessibilityElement(children: .contain)
  }
}

/// One budget as a card: what it is, what is left, and a ring for how much is used.
private struct BudgetRow: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let entry: BudgetsView.Entry
  let today: SourceLocalDate?
  let isEditing: Bool
  let edit: () -> Void
  let update: (LedgerBudget?) -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let budget = entry.budget
    let unit = budget.amount.unitCode
    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerEntriesLink(
        request: LedgerEntriesRequest(
          categoryID: budget.categoryID,
          dates: entry.status.map { $0.periodStart...$0.periodEnd }),
        hint: "Shows the budget's entries on the Transactions screen."
      ) {
        HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
          LedgerIconTile(
            .symbol(LedgerCategorySymbol.name(for: entry.category, kind: .expense)),
            swatch: colours.swatch(for: entry.category), size: 36)
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
            Text(budget.name)
              .font(LedgerTheme.Typeface.bodyEmphasis)
              .foregroundStyle(budget.lifecycle == .active ? LedgerTheme.ink : LedgerTheme.inkTertiary)
              .strikethrough(budget.lifecycle == .tombstoned)
              .lineLimit(1)
            Text(
              [entry.category, budget.cycleLabel, budget.rollover ? "Rolls over" : nil]
                .compactMap { $0 }.joined(separator: " · ")
            )
            .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkTertiary)
            .lineLimit(1)
          }
          Spacer(minLength: LedgerTheme.Space.m)
          if let status = entry.status {
            VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
              HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.xs) {
                if let figure = try? CurrencyAmount(unitCode: unit, amount: status.overspent ?? status.remaining) {
                  MoneyText(figure, size: .figure, sign: .never, tone: .neutral)
                }
                Text(status.isOverBudget ? "over" : "left")
                  .font(LedgerTheme.Typeface.secondary)
                  .foregroundStyle(status.isOverBudget ? LedgerTheme.negative : LedgerTheme.inkSecondary)
              }
              Text(detail(status, unit: unit))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
                .lineLimit(1)
            }
            ZStack {
              LedgerProgressRing(
                fraction: BudgetsView.fraction(status), tint: colours.color(for: entry.category))
              if let percent = BudgetsView.percent(status) {
                Text(percent)
                  .font(LedgerTheme.Typeface.captionEmphasis)
                  .foregroundStyle(LedgerTheme.ink)
                  .lineLimit(1)
                  .minimumScaleFactor(0.7)
                  .padding(.horizontal, LedgerTheme.Space.s)
              }
            }
            .frame(width: 52, height: 52)
          } else {
            MoneyText(budget.amount, size: .row, sign: .never, tone: .secondary)
          }
        }
      }
      Menu {
        if budget.lifecycle == .active { Button("Edit budget…", action: edit) }
        Button(budget.lifecycle == .active ? "Close budget" : "Restore budget") {
          update(
            budget.changing(lifecycle: budget.lifecycle == .active ? .tombstoned : .active))
        }
      } label: {
        LedgerRowActionsLabel()
      }
      .ledgerRowActionsMenu()
      .shownWhileEditing(isEditing)
      .accessibilityLabel("Actions for budget \(budget.name)")
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "Budget \(budget.name), \(formatter.parts(budget.amount, sign: .never).text)"
        + (entry.status.map { ". " + BudgetsView.describe($0, formatter: formatter, unit: unit) } ?? ""))
  }

  /// "₹5,446.15 of ₹7,107.70 · About ₹208.00 a day for 8 days", or when the period ends.
  private func detail(_ status: LedgerBudgetStatus, unit: String) -> String {
    func money(_ value: ExactDecimal) -> String {
      (try? CurrencyAmount(unitCode: unit, amount: value)).map {
        formatter.parts($0, sign: .never).text
      } ?? formatter.plain(value, unitCode: unit)
    }
    let pace =
      today.flatMap { BudgetsView.dailyAllowance(status, today: $0, unit: unit, formatter: formatter) }
      ?? "Ends \(formatter.date(status.periodEnd))"
    return "\(money(status.spent)) of \(money(status.available)) · \(pace)"
  }
}

/// Makes a budget, or changes one (#272).
private struct BudgetForm: View {
  let categories: [LedgerCategory]
  let budget: LedgerBudget?
  let hidesAmounts: Bool
  /// Nil once saved, or why it wasn't.
  let onSave: (LedgerBudget) -> String?
  /// The currencies a budget can be in: those of the open accounts.
  private let units: [String]
  @Environment(\.dismiss) private var dismiss
  @State private var fields: BudgetFields
  @State private var problem: String?

  init(
    accounts: [LedgerAccount], categories: [LedgerCategory],
    suggestion: PlanningInsights.BudgetSuggestion?, budget: LedgerBudget?, today: SourceLocalDate,
    rule: LedgerPeriodRule, hidesAmounts: Bool, onSave: @escaping (LedgerBudget) -> String?
  ) {
    self.categories = categories
    self.budget = budget
    self.hidesAmounts = hidesAmounts
    self.onSave = onSave
    var fields =
      budget.map { BudgetFields($0, hidesAmounts: hidesAmounts) }
      ?? BudgetFields(
        unit: NewAccountDefaults.currency(accounts: accounts), today: today, rule: rule)
    if let suggestion {
      fields.name = suggestion.categoryName
      fields.categoryID = suggestion.categoryID
      fields.unit = suggestion.monthly.unitCode
      // With amounts hidden (#173), opening a form must not show one, so the field starts empty.
      if !hidesAmounts { fields.amount = suggestion.monthly.amount.withoutBinaryNoise.description }
    }
    units = Set(
      accounts.filter { $0.lifecycle == .active }.map(\.currencyUnit) + [fields.unit]
    ).sorted()
    _fields = State(initialValue: fields)
  }

  var body: some View {
    LedgerFormSheet(
      budget == nil ? "New budget" : "Edit budget", confirm: budget == nil ? "Create" : "Save",
      width: 440, problem: problem, save: save
    ) {
      Picker("Category", selection: $fields.categoryID) {
        if fields.categoryID.isEmpty { Text("Choose category…").tag("") }
        ForEach(
          EntryCategoryPicker.choices(categories, kind: .expense, keeping: budget?.categoryID),
          id: \.id
        ) { category in
          Text(CategoryPresentation.label(category, in: categories)).tag(category.id)
        }
      }
      TextField("Name (optional)", text: $fields.name)
      LedgerAmountField(title: "Limit", text: $fields.amount, keepsWhenEmpty: budget != nil)
      if units.count > 1, budget == nil {
        Picker("Currency", selection: $fields.unit) {
          ForEach(units, id: \.self) { Text($0).tag($0) }
        }
      }
      Picker("Period", selection: $fields.cycle) {
        ForEach(BudgetCycle.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      if fields.cycle == .days {
        TextField("Days in each period", text: $fields.dayCount)
      }
      Toggle("Roll unused amount forward", isOn: $fields.rollover)
      EntryDateField("Starts", day: $fields.start)
      LedgerFormNote(fields.cycle.startNote)
      if budget != nil, fields.rollover {
        LedgerFormNote("What rolls over is worked out again, from the start and with this limit.")
      }
    }
    .accessibilityElement(children: .contain)
  }

  private func save() {
    switch fields.reading(changing: budget, categories: categories, hidesAmounts: hidesAmounts) {
    case .problem(let text): problem = text
    case .value(let budget):
      problem = onSave(budget)
      if problem == nil { dismiss() }
    }
  }
}

/// A planning screen with nothing on it yet: what it is for and the button that makes the first
/// one, or why there is no ledger.
private struct PlanningEmptyView: View {
  let title: String
  var systemImage = "calendar.badge.plus"
  let message: String
  /// "New budget".
  let newTitle: String
  /// These all record into an account and a category.
  let canCreate: Bool
  let state: LedgerSession.State
  let failure: String?
  let create: () -> Void
  let open: () -> Void

  var body: some View {
    if state.isLoaded {
      LedgerEmptyState(
        title, systemImage: systemImage,
        message: canCreate ? message : "\(message) Add an account and a category first."
      ) {
        Button(newTitle, action: create)
          .buttonStyle(LedgerPrimaryButtonStyle())
          .disabled(!canCreate)
      }
    } else {
      LedgerSessionEmptyState(
        state: state, title: title, systemImage: systemImage, message: "", failure: failure, open: open)
    }
  }

  static func canCreate(accounts: [LedgerAccount], categories: [LedgerCategory]) -> Bool {
    accounts.contains { $0.lifecycle == .active }
      && categories.contains { $0.lifecycle == .active && !$0.hidden }
  }
}

extension LedgerSession.State {
  /// A ledger is open, so an empty planning screen offers editing rather than opening one.
  fileprivate var isLoaded: Bool {
    if case .loaded = self { return true }
    return false
  }
}
