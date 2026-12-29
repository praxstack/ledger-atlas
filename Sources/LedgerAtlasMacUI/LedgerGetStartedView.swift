import AppKit
import SwiftUI

/// Get Started: the few things that make Ledger Atlas yours, in order, each one click away.
/// Bringing over the Money Manager history comes first and shows as done once a ledger is
/// open; the rest open the screen where that step happens.
struct LedgerGetStartedView: View {
  /// A ledger is open, so the later steps have somewhere to go.
  let hasLedger: Bool
  /// The open ledger came from an import, so step one is done.
  let historyImported: Bool
  /// What the open ledger already has, so a finished step says so instead of asking again.
  var progress = Progress()
  /// Why the ledger didn't open or upgrade, when that is why none is open.
  var ledgerFailure: String?
  let importDisabled: Bool
  let importBackup: () -> Void
  let show: (AppDestination) -> Void

  /// Approved wording (Prax, 2026-11-07) for what happens after the first import.
  static let afterImportNote =
    "From today, log on the Mac. A newer phone backup can update this ledger later: import it and choose Update This Ledger."

  struct Progress: Equatable {
    var hasAccounts = false
    var hasEntries = false
    var hasBudget = false
    var hasPasscode = false

    /// Whether a step's work is there. A backup leaves nothing in the ledger to look for, so
    /// that step never claims to be done.
    func isDone(_ stepID: String) -> Bool {
      switch stepID {
      case "accounts": hasAccounts
      case "log": hasEntries
      case "budget": hasBudget
      case "lock": hasPasscode
      default: false
      }
    }
  }

  struct Step: Identifiable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
    let action: String
    let destination: AppDestination?
  }

  static let laterSteps: [Step] = [
    Step(
      id: "accounts", symbol: "building.columns.fill", title: "Set up your accounts",
      detail: "Bank accounts, cards and cash. Every entry belongs to one.",
      action: "Open Accounts", destination: .accounts),
    Step(
      id: "log", symbol: "plus.circle.fill", title: "Log new spending here",
      detail: afterImportNote, action: "Open Transactions", destination: .ledger),
    Step(
      id: "budget", symbol: "chart.bar.fill", title: "Set a monthly budget",
      detail: "Pick the categories you want to keep an eye on and how much each month.",
      action: "Open Budgets", destination: .budgets),
    Step(
      id: "backup", symbol: "externaldrive.fill", title: "Make your first backup",
      detail: "A backup is one file you can keep anywhere and restore exactly.",
      action: "Open Backup & Restore", destination: .backupRestore),
    Step(
      id: "lock", symbol: "lock.fill", title: "Lock the app with a passcode",
      detail: "Hides every amount and account until you unlock.",
      action: "Open Settings", destination: .settings),
  ]

  var body: some View {
    LedgerCardColumn {
      header
      VStack(spacing: 0) {
        importStep
        ForEach(Self.laterSteps) { step in
          LedgerRowDivider()
            .padding(.leading, LedgerTheme.Space.l + LedgerTheme.Metrics.iconTile + LedgerTheme.Space.m)
          row(step)
        }
      }
      .ledgerCard(padding: 0)
      Label("Everything stays on this Mac. Nothing is uploaded.", systemImage: "lock")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
    }
    .navigationTitle("Get Started")
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      Text("Make Ledger Atlas yours")
        .font(LedgerTheme.Typeface.display)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Text(Self.intro(hasLedger: hasLedger, historyImported: historyImported))
      .font(LedgerTheme.Typeface.body)
      .foregroundStyle(LedgerTheme.inkSecondary)
      .fixedSize(horizontal: false, vertical: true)
      .ledgerReadableWidth()
      if let ledgerFailure {
        LedgerStatusLine(failure: ledgerFailure).textSelection(.enabled).ledgerReadableWidth()
      }
    }
  }

  static func intro(hasLedger: Bool, historyImported: Bool) -> String {
    if historyImported { return "Your history is here. These short steps keep it up to date and safe." }
    if hasLedger { return "Your ledger is ready. These short steps make it useful." }
    return "Start by bringing over your Money Manager history; the rest takes a few minutes."
  }

  private var importDetail: String {
    if historyImported { return "Done. Import Review shows what came across." }
    return hasLedger
      ? "Optional. It makes a new ledger from the backup; the one you have open stays as it is."
      : "Choose the backup, check it, then approve. The backup is only read, never changed."
  }

  /// Step one: done with a check once history is in, the main action while there is no ledger,
  /// and a quieter choice in a ledger that was started by hand.
  private var importStep: some View {
    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(historyImported ? "checkmark" : "square.and.arrow.down"),
        swatch: historyImported ? LedgerTheme.palette[2] : LedgerTheme.palette[5])
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text("Bring over your Money Manager history")
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text(importDetail)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      if historyImported {
        Button("Open Import Review") { show(.importReview) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityLabel("Open Import Review")
      } else {
        Group {
          if hasLedger {
            Button("Choose Backup…", action: importBackup).buttonStyle(LedgerSecondaryButtonStyle())
          } else {
            Button(action: importBackup) {
              Label("Choose Backup…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(LedgerPrimaryButtonStyle())
          }
        }
        .disabled(importDisabled)
        .accessibilityLabel("Choose Money Manager backup to import")
        .help("Import a Money Manager backup (⇧⌘I)")
      }
    }
    .padding(LedgerTheme.Space.l)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(historyImported ? "Step 1, done: bring over your Money Manager history" : "Step 1: bring over your Money Manager history")
  }

  private func row(_ step: Step) -> some View {
    let isDone = hasLedger && progress.isDone(step.id)
    return HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(isDone ? "checkmark" : step.symbol),
        swatch: isDone ? LedgerTheme.palette[2] : LedgerTheme.swatch(for: step.id))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(step.title)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text(step.detail)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: LedgerTheme.Space.m)
      if isDone { LedgerBadge("Done") }
      if let destination = step.destination {
        Button(step.action) { show(destination) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          // Settings works without a ledger; the other screens have nothing to show yet.
          .disabled(!hasLedger && destination != .settings)
          .help(!hasLedger && destination != .settings ? "Open or create a ledger first." : "")
          .accessibilityLabel(step.action)
      }
    }
    .padding(LedgerTheme.Space.l)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(step.title)\(isDone ? ", done" : ""). \(step.detail)")
  }
}
