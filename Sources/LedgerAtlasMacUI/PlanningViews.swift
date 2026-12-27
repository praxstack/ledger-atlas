import Charts
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore
import SwiftUI

private enum PlanningSupport {
  static func date(_ text: String) -> SourceLocalDate? {
    let parts = text.split(separator: "-")
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
      let day = Int(parts[2])
    else { return nil }
    return try? SourceLocalDate(year: year, month: month, day: day)
  }

  static func today() -> SourceLocalDate {
    let components = Calendar.current.dateComponents([.year, .month, .day], from: .now)
    return (try? SourceLocalDate(
      year: components.year ?? 2000, month: components.month ?? 1, day: components.day ?? 1))!
  }

  static func todayText() -> String {
    let date = today()
    return String(format: "%04d-%02d-%02d", date.year, date.month, date.day)
  }

  /// The first date on or after `day` the rule still produces, nil once it has ended.
  static func nextDate(of rule: LedgerRecurrenceRule, onOrAfter day: SourceLocalDate) -> SourceLocalDate? {
    let skipped = Set(rule.skippedDates)
    for index in firstIndex(of: rule, near: day)..<LedgerSchedule.maximumOccurrences {
      guard let date = try? LedgerSchedule.occurrence(
        index, from: rule.start, frequency: rule.frequency, interval: rule.interval,
        dayOfMonth: rule.dayOfMonth)
      else { return nil }
      if let until = rule.until, date > until { return nil }
      if date >= day, !skipped.contains(date) { return date }
    }
    return nil
  }

  /// An occurrence index just before `day`, so `nextDate` skips the rule's history instead of
  /// walking it from the start.
  private static func firstIndex(of rule: LedgerRecurrenceRule, near day: SourceLocalDate) -> Int {
    let start = rule.start
    let steps: Int
    switch rule.frequency {
    case .monthly:
      steps = ((day.year - start.year) * 12 + day.month - start.month) / rule.interval
    case .yearly:
      steps = (day.year - start.year) / rule.interval
    case .daily, .weekly:
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
      guard
        let from = calendar.date(from: DateComponents(year: start.year, month: start.month, day: start.day)),
        let to = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)),
        let days = calendar.dateComponents([.day], from: from, to: to).day
      else { return 0 }
      steps = (rule.frequency == .weekly ? days / 7 : days) / rule.interval
    }
    return min(max(0, steps - 1), LedgerSchedule.maximumOccurrences - 1)
  }

  static func generatedID(_ prefix: String) -> String {
    SHA256.hash(data: Data("ledger-atlas/\(prefix)/\(UUID().uuidString)".utf8))
      .map { String(format: "%02x", $0) }.joined()
  }
}

struct RecurrenceView: View {
  let state: LedgerSession.State
  let rules: [LedgerRecurrenceRule]
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  let onCreate: (LedgerRecurrenceRule) -> Void
  let onUpdate: (LedgerRecurrenceRule, LedgerEditScope) -> Void
  let onGenerate: (LedgerRecurrenceRule, SourceLocalDate) -> Void
  let open: () -> Void
  /// The ledger's time zone from settings, for which day is "today".
  var timeZone: TimeZone = .current
  /// What is due soon (#171), shown beside the rules while a ledger is open.
  var upcoming: LedgerUpcoming? = nil
  @State private var showingForm = false
  /// New was pressed while read-only: the form opens once editing has begun.
  @State private var opensFormWhenEditing = false

  var body: some View {
    let today = LedgerPeriodRule.today(in: timeZone)
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 0) {
        rulesList(today: today).frame(maxWidth: .infinity, maxHeight: .infinity)
        if let upcoming {
          Divider()
          UpcomingPanel(upcoming: upcoming, accounts: accounts, categories: categories)
            .frame(width: 320)
        }
      }
      if state.isLoaded, lastFailure != nil || (isEditing && !rules.isEmpty) {
        LedgerActionBar {
          if isEditing, !rules.isEmpty {
            Button("New recurrence") { showingForm = true }.buttonStyle(LedgerPrimaryButtonStyle())
          }
          LedgerStatusLine(failure: lastFailure)
        }
      }
    }
    .ledgerEditToolbar(
      "recurring entries", isShown: !isEditing && state.isLoaded && !rules.isEmpty, begin: beginEditing)
    .ledgerCanvas()
    .navigationTitle("Recurring")
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { showingForm = true }
    .sheet(isPresented: $showingForm) {
      RecurrenceForm(accounts: accounts, categories: categories, onSave: onCreate)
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

  @ViewBuilder private func rulesList(today: SourceLocalDate) -> some View {
    if rules.isEmpty {
      PlanningEmptyView(
        title: "Nothing recurring yet", systemImage: "repeat",
        message: "Rent, salary and subscriptions can be added on their dates automatically.",
        newTitle: "New recurrence",
        canCreate: PlanningEmptyView.canCreate(accounts: accounts, categories: categories),
        state: state, failure: lastFailure, create: startNew, open: open)
    } else {
      List(rules, id: \.id) { rule in
        RecurrenceRow(
          rule: rule, accountName: accounts.first(where: { $0.id == rule.accountID })?.name,
          categoryName: categories.first(where: { $0.id == rule.categoryID })?.name,
          today: today, isEditing: isEditing,
          toggle: { onUpdate($0, .thisAndFuture) },
          generate: { onGenerate(rule, today) })
      }
      .scrollContentBackground(.hidden)
    }
  }
}

private struct RecurrenceRow: View {
  @Environment(\.ledgerFormatter) private var formatter
  let rule: LedgerRecurrenceRule
  let accountName: String?
  let categoryName: String?
  let today: SourceLocalDate
  let isEditing: Bool
  let toggle: (LedgerRecurrenceRule) -> Void
  let generate: () -> Void

  private var cadence: String {
    let unit: String =
      switch rule.frequency {
      case .daily: rule.interval == 1 ? "day" : "days"
      case .weekly: rule.interval == 1 ? "week" : "weeks"
      case .monthly: rule.interval == 1 ? "month" : "months"
      case .yearly: rule.interval == 1 ? "year" : "years"
      }
    return rule.interval == 1 ? "Every \(unit)" : "Every \(rule.interval) \(unit)"
  }

  var body: some View {
    let schedule = self.schedule
    HStack(spacing: LedgerTheme.Space.m) {
      // The category's own symbol and colour, as on Transactions and Categories.
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: categoryName, kind: rule.kind)),
        swatch: LedgerTheme.swatch(for: categoryName ?? accountName ?? rule.id))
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
          Button(rule.paused ? "Resume rule" : "Pause rule") {
            guard let revised = try? LedgerRecurrenceRule(
              id: rule.id, origin: rule.origin, accountID: rule.accountID, categoryID: rule.categoryID,
              kind: rule.kind, amount: rule.amount, frequency: rule.frequency, interval: rule.interval,
              dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone, start: rule.start, until: rule.until,
              paused: !rule.paused, skippedDates: rule.skippedDates, lifecycle: rule.lifecycle)
            else { return }
            toggle(revised)
          }
          Button("Generate through today", action: generate)
        }
        Button(rule.lifecycle == .active ? "Close rule" : "Restore rule") {
          guard let revised = try? LedgerRecurrenceRule(
            id: rule.id, origin: rule.origin, accountID: rule.accountID, categoryID: rule.categoryID,
            kind: rule.kind, amount: rule.amount, frequency: rule.frequency, interval: rule.interval,
            dayOfMonth: rule.dayOfMonth, timeZone: rule.timeZone, start: rule.start, until: rule.until,
            paused: rule.paused, skippedDates: rule.skippedDates,
            lifecycle: rule.lifecycle == .active ? .tombstoned : .active)
          else { return }
          toggle(revised)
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
      let next = PlanningSupport.nextDate(of: rule, onOrAfter: today)
    {
      return next == today ? "next today" : "next \(formatter.date(next))"
    }
    if let until = rule.until, until < today { return "ended \(formatter.date(until))" }
    return "started \(formatter.date(rule.start))"
  }
}

private struct RecurrenceForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  let onSave: (LedgerRecurrenceRule) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var accountID = ""
  @State private var categoryID: String?
  @State private var kind: LedgerTransactionKind = .expense
  @State private var amount = ""
  @State private var frequency: LedgerRecurrenceFrequency = .monthly
  @State private var interval = "1"
  @State private var dayOfMonth = ""
  @State private var start = PlanningSupport.todayText()
  @State private var until = ""

  var body: some View {
    Form {
      Picker("Account", selection: $accountID) {
        Text("Choose account…").tag("")
        ForEach(accounts.filter { $0.lifecycle == .active }, id: \.id) { Text($0.name).tag($0.id) }
      }
      Picker("Category", selection: $categoryID) {
        Text("No category").tag(String?.none)
        ForEach(categories.filter { $0.lifecycle == .active && !$0.hidden }, id: \.id) {
          Text(CategoryPresentation.label($0, in: categories)).tag(Optional($0.id))
        }
      }
      Picker("Kind", selection: $kind) {
        Text("Income").tag(LedgerTransactionKind.income)
        Text("Expense").tag(LedgerTransactionKind.expense)
      }
      TextField("Amount", text: $amount)
      Picker("Frequency", selection: $frequency) {
        ForEach(LedgerRecurrenceFrequency.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
      }
      TextField("Interval", text: $interval)
      TextField("Day of month (optional)", text: $dayOfMonth)
      TextField("Start date (YYYY-MM-DD)", text: $start)
      TextField("Until date (optional)", text: $until)
      Text("Time zone: \(TimeZone.current.identifier)").font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
        Spacer()
        Button("Create") { create() }.disabled(!valid)
      }
    }
    .padding(20)
    .frame(width: 460)
    .onAppear { if accountID.isEmpty { accountID = accounts.first(where: { $0.lifecycle == .active })?.id ?? "" } }
  }

  private var valid: Bool {
    !accountID.isEmpty && !amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && Int(interval).map { $0 > 0 } == true && PlanningSupport.date(start) != nil
  }

  private func create() {
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.recurrenceRule(origin: origin, localKey: PlanningSupport.generatedID("recurrence")),
      let account = accounts.first(where: { $0.id == accountID }),
      let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(amount)),
      let startDate = PlanningSupport.date(start), let interval = Int(interval), interval > 0,
      let timeZone = try? SourceTimeZone(ianaIdentifier: TimeZone.current.identifier)
    else { return }
    let dayText = dayOfMonth.trimmingCharacters(in: .whitespacesAndNewlines)
    let day: Int?
    if dayText.isEmpty {
      day = nil
    } else {
      guard let parsed = Int(dayText), (1...31).contains(parsed) else { return }
      day = parsed
    }
    let untilDate = until.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : PlanningSupport.date(until)
    guard until.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || untilDate != nil,
      let rule = try? LedgerRecurrenceRule(
        id: id, origin: origin, accountID: accountID, categoryID: categoryID, kind: kind,
        amount: money, frequency: frequency, interval: interval, dayOfMonth: day,
        timeZone: timeZone, start: startDate, until: untilDate)
    else { return }
    onSave(rule)
    dismiss()
  }
}

struct InstallmentsView: View {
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
  let onCreate: (LedgerInstallmentPlan, SourceTemporal) -> Void
  let onUpdate: (LedgerInstallmentPlan) -> Void
  /// Cancels a plan and closes its payments dated after the day given. A plan cancelled by an
  /// older version, which left its payments counting, is closed the same way.
  let onCancelPlan: (LedgerInstallmentPlan, SourceLocalDate) -> Void
  let open: () -> Void
  @State private var cancelling: Cancellation?

  /// What cancelling a plan will do, worked out before asking.
  private struct Cancellation {
    let plan: LedgerInstallmentPlan
    let title: String
    let day: SourceLocalDate
    let payments: Int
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
      "Stop this plan's payments?",
      isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
      presenting: cancelling
    ) { item in
      Button("Stop \(item.title)", role: .destructive) {
        onCancelPlan(item.plan, item.day)
        cancelling = nil
      }
      Button("Keep plan", role: .cancel) { cancelling = nil }
    } message: { item in
      Text(Self.cancelMessage(payments: item.payments))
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
    case 1: "The 1 payment dated after today is closed and stops counting. Payments already made stay. This can't be undone."
    default: "The \(payments) payments dated after today are closed and stop counting. Payments already made stay. This can't be undone."
    }
  }

  /// Restore is offered only while every payment is still in the ledger: cancelling closes the
  /// ones ahead, and a plan without them would show the wrong amount left.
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
    if plan.lifecycle == .cancelled, progress?.left != nil {
      Button("Restore") {
        guard let revised = try? LedgerInstallmentPlan(
          id: plan.id, origin: plan.origin, accountID: plan.accountID, categoryID: plan.categoryID,
          principal: plan.principal, occurrenceCount: plan.occurrenceCount,
          completedCount: plan.completedCount, lifecycle: .active)
        else { return }
        onUpdate(revised)
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .accessibilityLabel("Restore installment plan \(title)")
    }
  }

  private func askToCancel(_ plan: LedgerInstallmentPlan, title: String) {
    let day = today ?? EntryDateField.today()
    cancelling = Cancellation(
      plan: plan, title: title, day: day,
      payments: LedgerApplication.paymentsToClose(
        planID: plan.id, after: day, in: transactions
      ).count)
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
        swatch: LedgerTheme.swatch(for: title), size: 36)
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
        tint: LedgerTheme.paletteColor(for: title), diameter: 40, lineWidth: 5)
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
  let onSave: (LedgerInstallmentPlan, SourceTemporal) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var accountID = ""
  @State private var categoryID: String?
  @State private var principal = ""
  @State private var occurrenceCount = "2"
  @State private var firstDay = EntryDateField.today()

  var body: some View {
    Form {
      Picker("Account", selection: $accountID) {
        Text("Choose account…").tag("")
        ForEach(accounts.filter { $0.lifecycle == .active }, id: \.id) { Text($0.name).tag($0.id) }
      }
      Picker("Category", selection: $categoryID) {
        Text("No category").tag(String?.none)
        ForEach(categories.filter { $0.lifecycle == .active && !$0.hidden }, id: \.id) {
          Text(CategoryPresentation.label($0, in: categories)).tag(Optional($0.id))
        }
      }
      TextField("Principal amount", text: $principal)
      TextField("Number of monthly entries", text: $occurrenceCount)
      EntryDateField("First payment", day: $firstDay)
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
        Spacer()
        Button("Create") { create() }.disabled(accountID.isEmpty || principal.isEmpty || Int(occurrenceCount) == nil)
      }
    }
    .padding(20).frame(width: 420)
    .onAppear { if accountID.isEmpty { accountID = accounts.first(where: { $0.lifecycle == .active })?.id ?? "" } }
  }

  private func create() {
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.installmentPlan(origin: origin, localKey: PlanningSupport.generatedID("installment")),
      let account = accounts.first(where: { $0.id == accountID }),
      let amount = try? CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(principal)),
      let count = Int(occurrenceCount), count > 0,
      let plan = try? LedgerInstallmentPlan(
        id: id, origin: origin, accountID: accountID, categoryID: categoryID,
        principal: amount, occurrenceCount: count),
      let occurredAt = try? LedgerJourney.nativeTemporal(on: firstDay)
    else { return }
    onSave(plan, occurredAt)
    dismiss()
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
  let isEditing: Bool
  let lastFailure: String?
  let beginEditing: () -> Void
  let onCreate: (LedgerBudget) -> Void
  let onUpdate: (LedgerBudget) -> Void
  let open: () -> Void
  @State private var form: FormRequest?
  /// A form was asked for while read-only: `formWhenEditing` opens once editing has begun.
  @State private var opensFormWhenEditing = false
  @State private var formWhenEditing: FormRequest?

  /// One opening of the New budget form, empty or filled in from a suggestion.
  private struct FormRequest: Identifiable {
    let id = UUID()
    var suggestion: PlanningInsights.BudgetSuggestion?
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
      if budgets.isEmpty {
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
            BudgetRow(entry: entry, today: today, isEditing: isEditing, onUpdate: onUpdate)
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
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
      if state.isLoaded, lastFailure != nil || (isEditing && !budgets.isEmpty) {
        LedgerActionBar {
          if isEditing, !budgets.isEmpty {
            Button("New budget") { start() }.buttonStyle(LedgerPrimaryButtonStyle())
          }
          LedgerStatusLine(failure: lastFailure)
        }
      }
    }
    .ledgerEditToolbar(
      "budgets", isShown: !isEditing && state.isLoaded && !budgets.isEmpty, begin: beginEditing)
    .ledgerCanvas()
    .navigationTitle("Budgets")
    .sheet(item: $form) { request in
      BudgetForm(
        accounts: accounts, categories: categories, suggestion: request.suggestion, onSave: onCreate)
    }
    .ledgerOpensForm($opensFormWhenEditing, isEditing: isEditing) { form = formWhenEditing }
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
      let name: String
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

    /// How much of the period has passed, 0...1.
    var elapsed: Double? {
      guard let day, let periodLength, periodLength > 0 else { return nil }
      return min(max(Double(day) / Double(periodLength), 0), 1)
    }
  }

  /// The totals for the currency most budgets use; amounts in different currencies are never
  /// added together. Nil when no budget is running today. A budget on a subcategory of another
  /// budget's category is part of that budget, so it is listed but not added in again.
  static func summary(
    of standing: [(budget: LedgerBudget, status: LedgerBudgetStatus)],
    categories: [LedgerCategory], today: SourceLocalDate?
  ) -> Summary? {
    let byUnit = Dictionary(grouping: standing, by: { $0.budget.amount.unitCode })
    guard
      let lead = byUnit.max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) })
    else { return nil }
    let watched = lead.value.map { $0.budget.watchedCategoryIDs(in: categories) }
    let counted = lead.value.filter { item in
      !zip(lead.value, watched).contains { other, ids in
        other.budget.categoryID != item.budget.categoryID && ids.contains(item.budget.categoryID)
      }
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

    let limit = Double(available.description) ?? 0
    let segments = counted.map { item in
      Summary.Segment(
        id: item.budget.id, name: item.budget.name,
        share: limit > 0 ? (Double(item.status.spent.description) ?? 0) / limit : 0)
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
      otherCurrencies: standing.count - lead.value.count)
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
              .fill(LedgerTheme.paletteColor(for: segment.name))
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
      // The dashed line is a different figure from the advice above it, so it says which.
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
  }

  /// "Stay under ₹568.00 a day to finish on budget", while there is something left to spread.
  private var advice: String? {
    guard !summary.isOver, let today = summary.day,
      let share = BudgetsView.perDay(
        summary.headline.amount, unit: unit, days: days.count - today + 1)
    else { return nil }
    return "Stay under \(formatter.parts(share, sign: .never).text) a day to finish on budget"
  }

  /// The first day, every fifth, and the last when it does not crowd the one before.
  private var axisDays: [String] {
    days.map(\.number).filter {
      $0 == 1 || ($0 % 5 == 0 && days.count - $0 > 1) || $0 == days.count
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
  let entry: BudgetsView.Entry
  let today: SourceLocalDate?
  let isEditing: Bool
  let onUpdate: (LedgerBudget) -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let budget = entry.budget
    let unit = budget.amount.unitCode
    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: entry.category, kind: .expense)),
        swatch: LedgerTheme.swatch(for: entry.category), size: 36)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(budget.name)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(budget.lifecycle == .active ? LedgerTheme.ink : LedgerTheme.inkTertiary)
          .strikethrough(budget.lifecycle == .tombstoned)
          .lineLimit(1)
        Text(
          [entry.category, budget.period.rawValue.capitalized, budget.rollover ? "Rolls over" : nil]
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
            fraction: BudgetsView.fraction(status), tint: LedgerTheme.paletteColor(for: budget.name))
          if let percent = Self.percent(status) {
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
      if isEditing {
        Button(budget.lifecycle == .active ? "Close" : "Restore") {
          guard let revised = try? LedgerBudget(
            id: budget.id, origin: budget.origin, name: budget.name, categoryID: budget.categoryID,
            amount: budget.amount, period: budget.period, rollover: budget.rollover,
            start: budget.start, lifecycle: budget.lifecycle == .active ? .tombstoned : .active)
          else { return }
          onUpdate(revised)
        }
        .buttonStyle(.borderless)
      }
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

  /// "77%"; nil when the budget allows nothing, where a share means nothing.
  static func percent(_ status: LedgerBudgetStatus) -> String? {
    guard status.available.isPositive else { return nil }
    return "\(Int((BudgetsView.fraction(status) * 100).rounded()))%"
  }
}

private struct BudgetForm: View {
  let accounts: [LedgerAccount]
  let categories: [LedgerCategory]
  var suggestion: PlanningInsights.BudgetSuggestion?
  let onSave: (LedgerBudget) -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.ledgerFormatter) private var formatter
  @State private var name = ""
  @State private var accountID = ""
  @State private var categoryID = ""
  @State private var amount = ""
  @State private var period: LedgerBudget.Period = .monthly
  @State private var rollover = false
  @State private var start = PlanningSupport.todayText()

  var body: some View {
    Form {
      TextField("Budget name", text: $name)
      Picker("Account currency", selection: $accountID) {
        Text("Choose account…").tag("")
        ForEach(accounts.filter { $0.lifecycle == .active }, id: \.id) { Text("\($0.name) (\($0.currencyUnit))").tag($0.id) }
      }
      Picker("Category", selection: $categoryID) {
        Text("Choose category…").tag("")
        ForEach(categories.filter { $0.lifecycle == .active && !$0.hidden }, id: \.id) { category in
          Text(CategoryPresentation.label(category, in: categories)).tag(category.id)
        }
      }
      TextField("Amount", text: $amount)
      Picker("Period", selection: $period) {
        ForEach(LedgerBudget.Period.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
      }
      Toggle("Roll unused amount forward", isOn: $rollover)
      TextField("Start date (YYYY-MM-DD)", text: $start)
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
        Spacer()
        Button("Create") { create() }.disabled(!valid)
      }
    }
    .padding(20).frame(width: 440)
    .onAppear {
      if let suggestion, name.isEmpty, amount.isEmpty {
        name = suggestion.categoryName
        categoryID = suggestion.categoryID
        // With amounts hidden (#173), opening a form must not show one, so the field starts empty.
        if !formatter.hidesAmounts { amount = suggestion.monthly.amount.description }
        // With no open account in that currency, the person chooses: another account would turn
        // the figure into a different currency.
        accountID =
          accounts.first {
            $0.lifecycle == .active && $0.currencyUnit == suggestion.monthly.unitCode
          }?.id ?? ""
      } else if accountID.isEmpty { accountID = accounts.first(where: { $0.lifecycle == .active })?.id ?? "" }
      if categoryID.isEmpty { categoryID = categories.first(where: { $0.lifecycle == .active && !$0.hidden })?.id ?? "" }
    }
  }

  private var valid: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !accountID.isEmpty
      && !categoryID.isEmpty && !amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && PlanningSupport.date(start) != nil
  }

  private func create() {
    guard let origin = try? LedgerOrigin.macNative(),
      let id = try? StableLedgerID.budget(origin: origin, localKey: PlanningSupport.generatedID("budget")),
      let account = accounts.first(where: { $0.id == accountID }),
      let money = try? CurrencyAmount(unitCode: account.currencyUnit, amount: ExactDecimal(amount)),
      let startDate = PlanningSupport.date(start),
      let budget = try? LedgerBudget(
        id: id, origin: origin, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
        categoryID: categoryID, amount: money, period: period, rollover: rollover, start: startDate)
    else { return }
    onSave(budget)
    dismiss()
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
