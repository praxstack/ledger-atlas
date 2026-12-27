import LedgerCore
import LedgerStore
import SwiftUI

/// Lends the window's ledger to the menu bar while the window has one.
struct LedgerQuickEntryDesk: ViewModifier {
  let journey: LedgerJourney
  let isLocked: Bool
  let settings: LedgerProductSettings

  func body(content: Content) -> some View {
    content
      .onChange(of: isLocked, initial: true) { _, _ in lend() }
      .onChange(of: settings) { _, _ in lend() }
      .onDisappear { LedgerQuickEntry.shared.use(nil) }
  }

  private func lend() {
    LedgerQuickEntry.shared.use(
      .init(
        journey: journey, isLocked: isLocked,
        formatter: LedgerDisplayFormatter(settings: settings)))
  }
}

/// What the menu bar item opens: the same entry form as the window's, or why there is none.
public struct LedgerQuickEntryPanel: View {
  private let quickEntry: LedgerQuickEntry
  private let openApp: () -> Void

  public init(quickEntry: LedgerQuickEntry = .shared, openApp: @escaping () -> Void) {
    self.quickEntry = quickEntry
    self.openApp = openApp
  }

  public var body: some View {
    if let snapshot = quickEntry.snapshot, let formatter = quickEntry.formatter {
      NativeTransactionForm(
        accounts: snapshot.accounts, categories: snapshot.categories, tags: snapshot.tags,
        entries: snapshot.transactions, showsCancel: false,
        onSave: { submissionID, amount, kind, accountID, categoryID, note, day, tags in
          quickEntry.save(
            submissionID: submissionID, amount: amount, kind: kind, accountID: accountID,
            categoryID: categoryID, note: note, day: day, tags: tags)
        }
      )
      .environment(\.ledgerFormatter, formatter)
    } else {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        Text(Self.message(quickEntry.availability))
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
          .fixedSize(horizontal: false, vertical: true)
        if quickEntry.availability != .busy {
          Button("Open Ledger Atlas", action: openApp)
            .buttonStyle(LedgerPrimaryButtonStyle())
        }
      }
      .padding(LedgerTheme.Space.l)
      .frame(width: 280, alignment: .leading)
    }
  }

  static func message(_ availability: LedgerQuickEntry.Availability) -> String {
    switch availability {
    case .locked: "Ledger Atlas is locked. Unlock it to add an entry."
    case .noLedger: "Open a ledger to add an entry from here."
    case .busy: "The ledger is being changed. Try again in a moment."
    case .ready: ""
    }
  }
}
