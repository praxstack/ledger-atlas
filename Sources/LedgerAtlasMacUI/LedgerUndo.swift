import Foundation
import LedgerCore
import LedgerStore
import SwiftUI

/// Edit › Undo and Redo for entries (#174). The window's own undo manager keeps the list, so ⌘Z
/// still belongs to the text being typed while a field is in use, and the menu names what it
/// takes back: "Undo Delete 3 Entries".
@MainActor
final class LedgerUndo {
  private let journey: LedgerJourney
  private weak var manager: UndoManager?
  /// Undo pressed twice quickly: the second waits for the first to be written.
  private var last: Task<Void, Never>?

  init(journey: LedgerJourney) { self.journey = journey }

  func use(_ manager: UndoManager?) {
    guard manager !== self.manager else { return }
    self.manager?.removeAllActions(withTarget: self)
    self.manager = manager
  }

  /// Another ledger, or none: nothing in the list applies any more.
  func forget() { manager?.removeAllActions(withTarget: self) }

  func register(_ change: LedgerEntryChange, name: String? = nil) {
    guard let manager else { return }
    let name = name ?? change.name
    manager.registerUndo(withTarget: self) { undo in
      MainActor.assumeIsolated {
        // Registered while undoing, the way back becomes the Redo.
        undo.register(change.reversed, name: name)
        undo.takeBack(change)
      }
    }
    manager.setActionName(name)
  }

  private func takeBack(_ change: LedgerEntryChange) {
    let previous = last
    last = Task { [journey, weak self] in
      await previous?.value
      do {
        try await journey.undo(
          change, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
      } catch {
        journey.recordFailure(LedgerJourney.undoMessage(for: error))
        // Whatever comes before it in the list was made on top of what is not there.
        self?.forget()
      }
    }
  }

  /// For tests: until everything asked for is written.
  func settle() async { await last?.value }
}

/// Registers every change to the entries with the window's undo manager.
struct LedgerUndoRegistration: ViewModifier {
  let journey: LedgerJourney
  @Environment(\.undoManager) private var undoManager
  @State private var undo: LedgerUndo?

  func body(content: Content) -> some View {
    content
      .onChange(of: undoManager.map(ObjectIdentifier.init), initial: true) { _, _ in
        let undo = undo ?? LedgerUndo(journey: journey)
        undo.use(undoManager)
        self.undo = undo
      }
      .onChange(of: journey.lastEntryChange?.number) { _, number in
        guard number != nil, let change = journey.lastEntryChange?.change else { return }
        undo?.register(change)
      }
      .onChange(of: journey.ledgerURL) { _, _ in undo?.forget() }
  }
}
