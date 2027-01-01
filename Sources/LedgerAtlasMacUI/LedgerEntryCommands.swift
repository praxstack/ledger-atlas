import SwiftUI

extension FocusedValues {
  /// Puts the cursor in the search field of the screen on show.
  @Entry var ledgerFind: (@MainActor @Sendable () -> Void)?
}

/// File > New Transaction… (⌘N), from any screen, and Edit > Find… (⌘F): the search field of
/// Transactions or Search while one of them is on show, otherwise the Search screen.
public struct LedgerEntryCommands: Commands {
  @FocusedValue(\.ledgerFind) private var find

  public init() {}

  public var body: some Commands {
    CommandGroup(before: .newItem) {
      Button("New Transaction…") {
        NotificationCenter.default.post(
          name: LedgerAtlasRootView.newTransactionRequested, object: nil)
      }
      .keyboardShortcut("n", modifiers: .command)
      Divider()
    }
    CommandGroup(after: .textEditing) {
      Button("Find…") {
        if let find { find() } else { LedgerGoCommands.show(.search) }
      }
      .keyboardShortcut("f", modifiers: .command)
    }
  }
}
