import AppKit
import LedgerCore
import SwiftUI

/// What Transactions should show when another screen sends the person there: the entries behind a
/// figure, or one entry. Kept by the root view until the list has read the ledger.
struct LedgerEntriesRequest: Equatable, Sendable {
  var accountID: String?
  var categoryID: String?
  /// A day in the month to show. Nil leaves the month to the list.
  var day: SourceLocalDate?
  /// The days to show, when a figure counts other days than one month on Transactions.
  var dates: ClosedRange<SourceLocalDate>?
  /// An entry to select, by its ID.
  var entryID: String?
  /// A split purchase to select, by its ID.
  var splitPurchaseID: String?
}

/// Goes to Transactions for the entries behind a figure.
struct LedgerShowEntries {
  let show: @MainActor (LedgerEntriesRequest) -> Void

  @MainActor func callAsFunction(_ request: LedgerEntriesRequest) { show(request) }
}

extension EnvironmentValues {
  /// Set by the root view. Nil where there is no list to go to, as in a preview: rows are plain
  /// then.
  @Entry var ledgerShowEntries: LedgerShowEntries?
  /// What the list was sent here for, until it has shown it.
  @Entry var ledgerEntriesRequest: Binding<LedgerEntriesRequest?> = .constant(nil)
  /// New Transaction was chosen in the menu bar and its form isn't open yet.
  @Entry var ledgerStartsEntry: Binding<Bool> = .constant(false)
  /// The account chosen in the sidebar. Transactions is filtered by it, and choosing another
  /// account in its Filter menu moves the sidebar along.
  @Entry var ledgerFocusedAccount: Binding<String?> = .constant(nil)
}

/// Every way to Transactions from another screen: a figure, one entry, the account chosen in the
/// sidebar and File > New Transaction….
struct LedgerEntriesRouting: ViewModifier {
  @Binding var selection: AppDestination
  @Binding var focusedAccountID: String?
  /// A ledger is open and the app isn't locked.
  let canAdd: Bool
  @State private var request: LedgerEntriesRequest?
  @State private var startsEntry = false

  func body(content: Content) -> some View {
    content
      .environment(
        \.ledgerShowEntries,
        LedgerShowEntries { asked in
          focusedAccountID = asked.accountID
          request = asked
          selection = .ledger
        }
      )
      .environment(\.ledgerEntriesRequest, $request)
      .environment(\.ledgerFocusedAccount, $focusedAccountID)
      .environment(\.ledgerStartsEntry, $startsEntry)
      .onChange(of: selection) { _, destination in
        // What no list has shown by now must not filter a later visit.
        guard destination != .ledger else { return }
        request = nil
        startsEntry = false
      }
      .onReceive(
        NotificationCenter.default.publisher(for: LedgerAtlasRootView.newTransactionRequested)
      ) { _ in
        guard canAdd, !Self.hasOpenForm else { return }
        if selection != .ledger { focusedAccountID = nil }
        startsEntry = true
        selection = .ledger
      }
  }
}

extension LedgerEntriesRouting {
  /// A form is open over the window. Changing the screen under it would take it away, half filled.
  @MainActor fileprivate static var hasOpenForm: Bool {
    [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }
      .contains { $0.isSheet || $0.attachedSheet != nil }
  }
}

/// A row that opens the entries behind it. Plain when there is nowhere to go.
struct LedgerEntriesLink<Label: View>: View {
  let request: LedgerEntriesRequest?
  let hint: String
  /// How far the pointer's fill reaches past the row, inside a padded card.
  var outset = LedgerTheme.Space.s
  @ViewBuilder let label: Label
  @Environment(\.ledgerShowEntries) private var showEntries

  var body: some View {
    if let request, let showEntries {
      Button {
        showEntries(request)
      } label: {
        label
          .contentShape(.rect)
          .ledgerHoverHighlight(radius: LedgerTheme.Radius.row, outset: outset)
      }
      .buttonStyle(LedgerEntriesLinkStyle())
      .accessibilityHint(hint)
    } else {
      label
    }
  }
}

private struct LedgerEntriesLinkStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .modifier(LedgerPressFeedback(isPressed: configuration.isPressed))
      .modifier(LedgerFocusRing(radius: LedgerTheme.Radius.control))
  }
}
