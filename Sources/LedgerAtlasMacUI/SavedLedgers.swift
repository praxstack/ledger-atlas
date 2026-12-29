import Foundation
import Observation
import SwiftUI

/// A ledger in the app's own storage.
package struct SavedLedger: Identifiable, Equatable, Sendable {
  package let url: URL
  /// The name the person gave it: the file name without its extension.
  package let name: String
  package let lastChanged: Date?
  package var id: String { url.path }
}

/// The ledgers this Mac already has, newest first.
///
/// Ledgers live in a folder macOS keeps out of sight, and the open panel doesn't reliably start
/// there. Without this list someone whose last ledger wasn't reopened had no way back to it.
@MainActor
@Observable
package final class SavedLedgers {
  package static let shared = SavedLedgers()

  package private(set) var ledgers: [SavedLedger] = []
  /// Whether the folder holds any database at all, also one that isn't a ledger.
  package private(set) var hasFiles = false

  package init() {}

  /// Reads the folder again. While the app is locked the list is empty: a ledger's name is the
  /// person's own words, and the File menu still shows on the lock screen.
  package func refresh(locked: Bool, directory: URL? = nil) {
    guard !locked, let directory = directory ?? (try? LedgerLocations.ledgersDirectory()) else {
      ledgers = []
      hasFiles = false
      return
    }
    ledgers = Self.list(in: directory)
    hasFiles = !LedgerLocations.ledgers(in: directory).isEmpty
  }

  /// The ledger files in `directory`. Hidden files (an import still being written) and what
  /// SQLite keeps beside a ledger are left out, and so is another app's database.
  package nonisolated static func list(in directory: URL) -> [SavedLedger] {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
    return
      files
      .compactMap { file -> SavedLedger? in
        guard file.pathExtension == "sqlite",
          let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true, LedgerLocations.isLedger(file) != false
        else { return nil }
        return SavedLedger(
          url: file, name: file.deletingPathExtension().lastPathComponent,
          lastChanged: values.contentModificationDate)
      }
      .sorted {
        let (first, second) = ($0.lastChanged ?? .distantPast, $1.lastChanged ?? .distantPast)
        return first == second
          ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : first > second
      }
  }
}

/// File > Open Saved Ledger, and Manage Ledgers… for the list with sizes and Move to Trash.
public struct SavedLedgerMenu: View {
  public init() {}

  public var body: some View {
    let ledgers = SavedLedgers.shared.ledgers
    Menu("Open Saved Ledger") {
      ForEach(ledgers) { ledger in
        Button(ledger.name) {
          NotificationCenter.default.post(
            name: LedgerAtlasRootView.openSavedLedgerRequested, object: ledger.url)
        }
      }
    }
    .disabled(ledgers.isEmpty)
    // The list is on the Backup screen, and on Welcome while no ledger is open.
    Button("Manage Ledgers…") { LedgerGoCommands.show(.backupRestore) }
      .disabled(!SavedLedgers.shared.hasFiles)
  }
}

/// Keeps the list current as ledgers are made, opened and closed, and opens the one chosen from
/// the File menu.
struct SavedLedgerUpdates: ViewModifier {
  let openLedger: URL?
  let isLocked: Bool
  let open: (URL) -> Void

  func body(content: Content) -> some View {
    content
      .onChange(of: openLedger, initial: true) { SavedLedgers.shared.refresh(locked: isLocked) }
      .onChange(of: isLocked) { _, locked in SavedLedgers.shared.refresh(locked: locked) }
      .onReceive(
        NotificationCenter.default.publisher(for: LedgerAtlasRootView.openSavedLedgerRequested)
      ) { note in
        if let url = note.object as? URL { open(url) }
      }
  }
}
