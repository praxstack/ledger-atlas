import LedgerCore
import SwiftUI

/// One opening of the goal form: empty, or for a change.
struct GoalFormRequest: Identifiable {
  let id = UUID()
  var goal: LedgerGoal?
}

/// Says what a goal is and starts the first one.
struct GoalStartRow: View {
  let add: () -> Void

  var body: some View {
    HStack(spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol("target"),
        swatch: LedgerTheme.Swatch(color: LedgerTheme.accent, soft: LedgerTheme.accentSoft), size: 36)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text("Save for something")
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text("Pick the account you save in and how much you need. Its balance fills the goal.")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      Button("Add goal…", action: add)
        .buttonStyle(LedgerSecondaryButtonStyle())
        .accessibilityLabel("Add a savings goal")
    }
    .accessibilityElement(children: .contain)
  }
}

/// The savings goals, under the budgets (#174).
struct GoalRows: View {
  let goals: [LedgerGoal]
  let accounts: [LedgerAccount]
  let transactions: [LedgerTransactionSnapshot]
  let today: SourceLocalDate?
  let isEditing: Bool
  let edit: (LedgerGoal) -> Void
  let update: ([LedgerGoal]) -> Void

  var body: some View {
    let standing = progress
    let open = goals.filter { $0.lifecycle == .active }.sorted(by: LedgerGoal.areInOrder)
    let closed = goals.filter { $0.lifecycle != .active }.sorted(by: LedgerGoal.areInOrder)
    Text("Goals")
      .font(LedgerTheme.Typeface.cardTitle)
      .foregroundStyle(LedgerTheme.ink)
      .accessibilityAddTraits(.isHeader)
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
      // In line with the cards above and below it.
      .listRowInsets(
        EdgeInsets(
          top: LedgerTheme.Space.m, leading: LedgerTheme.Space.m, bottom: LedgerTheme.Space.xs,
          trailing: LedgerTheme.Space.m))
    ForEach(Array((open + closed).enumerated()), id: \.element.id) { index, goal in
      GoalRow(
        goal: goal, progress: standing[goal.id],
        account: accounts.first { $0.id == goal.accountID }?.name ?? "Unknown account",
        isEditing: isEditing, edit: { edit(goal) },
        moveUp: index > 0 && index < open.count ? { move(goal, by: -1) } : nil,
        moveDown: index < open.count - 1 ? { move(goal, by: 1) } : nil,
        setLifecycle: { state in
          if let changed = goal.changing(lifecycle: state) { update([changed]) }
        })
        .modifier(LedgerCardRow())
    }
  }

  private func move(_ goal: LedgerGoal, by offset: Int) {
    update(LedgerGoal.reordered(goals, moving: goal.id, by: offset))
  }

  private var progress: [String: LedgerGoalProgress] {
    guard let today,
      let sheet = try? LedgerAccountBalanceSheet(
        accounts: accounts, transactions: transactions, through: today),
      let all = try? LedgerGoalProgress.progress(of: goals, balances: sheet.balances, on: today)
    else { return [:] }
    return Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }
}

/// One goal as a card: what it is for, what is saved, and a ring for how far along it is.
private struct GoalRow: View {
  let goal: LedgerGoal
  let progress: LedgerGoalProgress?
  let account: String
  let isEditing: Bool
  let edit: () -> Void
  let moveUp: (() -> Void)?
  let moveDown: (() -> Void)?
  let setLifecycle: (LedgerLifecycleState) -> Void
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let isOpen = goal.lifecycle == .active
    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(.symbol("target"), swatch: LedgerTheme.swatch(for: goal.name), size: 36)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(goal.name)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(isOpen ? LedgerTheme.ink : LedgerTheme.inkTertiary)
          .strikethrough(!isOpen)
          .lineLimit(1)
        Text(caption)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .lineLimit(1)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      if let progress {
        VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
          HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.xs) {
            if let saved = money(progress.saved) {
              MoneyText(saved, size: .figure, sign: .never, tone: .neutral)
            }
            Text("saved")
              .font(LedgerTheme.Typeface.secondary)
              .foregroundStyle(LedgerTheme.inkSecondary)
          }
          // On two lines where one is too narrow, so the months left are never cut off.
          let detail = GoalText.detail(progress, formatter: formatter)
          ViewThatFits(in: .horizontal) {
            Text(detail).lineLimit(1)
            Text(detail.replacingOccurrences(of: " · ", with: "\n"))
              .lineLimit(2)
              .multilineTextAlignment(.trailing)
          }
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(progress.isPastTarget && !progress.isReached
            ? LedgerTheme.negative : LedgerTheme.inkTertiary)
        }
        ZStack {
          LedgerProgressRing(
            fraction: GoalText.fraction(progress), tint: LedgerTheme.paletteColor(for: goal.name))
          Text(GoalText.percent(progress))
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(LedgerTheme.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, LedgerTheme.Space.s)
        }
        .frame(width: 52, height: 52)
      } else {
        MoneyText(goal.amount, size: .row, sign: .never, tone: .secondary)
      }
      Menu {
        if isOpen { Button("Edit goal…", action: edit) }
        if let moveUp { Button("Move up", action: moveUp) }
        if let moveDown { Button("Move down", action: moveDown) }
        Button(isOpen ? "Close goal" : "Restore goal") {
          setLifecycle(isOpen ? .tombstoned : .active)
        }
      } label: {
        LedgerRowActionsLabel()
      }
      .ledgerRowActionsMenu()
      .shownWhileEditing(isEditing)
      .accessibilityLabel("Actions for goal \(goal.name)")
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(spoken)
  }

  private var caption: String {
    guard goal.lifecycle == .active else { return "Closed · \(account)" }
    return goal.target.map { "In \(account) · by \(formatter.date($0))" } ?? "In \(account)"
  }

  private var spoken: String {
    let amount = formatter.parts(goal.amount, sign: .never).text
    guard let progress else { return "Goal \(goal.name), \(amount), closed" }
    let saved = money(progress.saved).map { formatter.parts($0, sign: .never).text } ?? ""
    return "Goal \(goal.name), \(saved) saved. \(caption). \(GoalText.detail(progress, formatter: formatter))"
  }

  private func money(_ value: ExactDecimal) -> CurrencyAmount? {
    try? CurrencyAmount(unitCode: goal.amount.unitCode, amount: value)
  }
}

/// A goal's progress in words.
enum GoalText {
  static func fraction(_ progress: LedgerGoalProgress) -> Double {
    let amount = OverviewModel.double(progress.goal.amount.amount)
    return amount > 0 ? min(max(OverviewModel.double(progress.saved) / amount, 0), 1) : 0
  }

  /// "77%", rounded down so that 100% means the goal is reached.
  static func percent(_ progress: LedgerGoalProgress) -> String {
    if progress.isReached { return "100%" }
    // In decimals: as a Double, 29 of 100 is 28.999….
    guard let saved = Decimal(string: progress.saved.description, locale: nil),
      let amount = Decimal(string: progress.goal.amount.amount.description, locale: nil), amount > 0
    else { return "\(min(Int(fraction(progress) * 100), 99))%" }
    let share = max(0, min(saved * 100 / amount, 99))
    return "\(Int(NSDecimalNumber(decimal: share).doubleValue))%"
  }

  /// "of ₹60,000.00 · About ₹4,200.00 a month for 6 months".
  static func detail(_ progress: LedgerGoalProgress, formatter: LedgerDisplayFormatter) -> String {
    let unit = progress.goal.amount.unitCode
    let whole = "of \(formatter.parts(progress.goal.amount, sign: .never).text)"
    if progress.isReached { return "\(whole) · Reached" }
    let left =
      (try? CurrencyAmount(unitCode: unit, amount: progress.remaining)).map {
        "\(formatter.parts($0, sign: .never).text) to go"
      } ?? ""
    if progress.isPastTarget { return "\(whole) · \(left), date passed" }
    guard let months = progress.monthsLeft, months > 1,
      let share = monthlyShare(progress.remaining, unit: unit, months: months)
    else { return "\(whole) · \(left)" }
    return
      "\(whole) · About \(formatter.parts(share, sign: .never).text) a month for \(months) months"
  }

  /// What is left spread over the months, rounded up to a whole unit so that it is enough.
  static func monthlyShare(_ remaining: ExactDecimal, unit: String, months: Int) -> CurrencyAmount? {
    guard months > 0 else { return nil }
    let share = (OverviewModel.double(remaining) / Double(months)).rounded(.up)
    guard share >= 1, share < 1e15, let whole = try? ExactDecimal(String(Int(share))) else {
      return nil
    }
    return try? CurrencyAmount(unitCode: unit, amount: whole)
  }
}

/// Opens the goal form over the Budgets screen.
struct GoalFormSheet: ViewModifier {
  @Binding var request: GoalFormRequest?
  @Binding var opensWhenEditing: Bool
  let isEditing: Bool
  let goals: [LedgerGoal]
  let accounts: [LedgerAccount]
  let today: SourceLocalDate
  let hidesAmounts: Bool
  let onCreate: (LedgerGoal) -> String?
  let onUpdate: (LedgerGoal) -> String?

  func body(content: Content) -> some View {
    content
      .sheet(item: $request) { request in
        GoalForm(
          goal: request.goal, goals: goals, accounts: accounts, today: today,
          hidesAmounts: hidesAmounts, onSave: request.goal == nil ? onCreate : onUpdate)
      }
      .ledgerOpensForm($opensWhenEditing, isEditing: isEditing) { request = GoalFormRequest() }
  }
}

private struct GoalForm: View {
  let goal: LedgerGoal?
  let goals: [LedgerGoal]
  let accounts: [LedgerAccount]
  let hidesAmounts: Bool
  /// Nil once saved, or why it wasn't.
  let onSave: (LedgerGoal) -> String?
  @Environment(\.dismiss) private var dismiss
  @State private var fields: GoalFields
  @State private var problem: String?

  init(
    goal: LedgerGoal?, goals: [LedgerGoal], accounts: [LedgerAccount], today: SourceLocalDate,
    hidesAmounts: Bool, onSave: @escaping (LedgerGoal) -> String?
  ) {
    self.goal = goal
    self.goals = goals
    self.accounts = accounts
    self.hidesAmounts = hidesAmounts
    self.onSave = onSave
    _fields = State(
      initialValue: goal.map { GoalFields($0, today: today, hidesAmounts: hidesAmounts) }
        ?? GoalFields(accountID: "", today: today))
  }

  private var choices: [LedgerAccount] {
    EntryAccounts.choices(accounts, keeping: Set([goal?.accountID].compactMap { $0 }))
  }

  var body: some View {
    LedgerFormSheet(
      goal == nil ? "New goal" : "Edit goal", confirm: goal == nil ? "Create" : "Save",
      width: 440, problem: problem, save: save
    ) {
      TextField("What for", text: $fields.name)
      LedgerAmountField(title: "Amount", text: $fields.amount, keepsWhenEmpty: goal != nil)
      Picker("Saved in", selection: $fields.accountID) {
        if fields.accountID.isEmpty { Text("Choose account…").tag("") }
        ForEach(choices, id: \.id) { Text(EntryAccounts.label($0)).tag($0.id) }
      }
      Toggle("By a date", isOn: $fields.hasTarget)
      if fields.hasTarget { EntryDateField("Date", day: $fields.target) }
      LedgerFormNote(
        "The account's balance counts toward the goal. Goals in the same account share it, the first in the list first."
      )
    }
    .accessibilityElement(children: .contain)
  }

  private func save() {
    switch fields.reading(
      changing: goal, goals: goals, accounts: accounts, hidesAmounts: hidesAmounts)
    {
    case .problem(let text): problem = text
    case .value(let goal):
      problem = onSave(goal)
      if problem == nil { dismiss() }
    }
  }
}
