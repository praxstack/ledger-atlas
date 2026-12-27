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

  package init() {}

  /// Reads the folder again. While the app is locked the list is empty: a ledger's name is the
  /// person's own words, and the File menu still shows on the lock screen.
  package func refresh(locked: Bool, directory: URL? = nil) {
    guard !locked, let directory = directory ?? (try? LedgerLocations.ledgersDirectory()) else {
      ledgers = []
      return
    }
    ledgers = Self.list(in: directory)
  }

  /// The ledger files in `directory`. Hidden files (an import still being written) and what
  /// SQLite keeps beside a ledger are left out.
  package nonisolated static func list(in directory: URL) -> [SavedLedger] {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
    return
      files
      .compactMap { file -> SavedLedger? in
        guard file.pathExtension == "sqlite",
          let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true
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

/// File > Open Saved Ledger.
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

/// Welcome's list of the ledgers already on this Mac.
struct SavedLedgerList: View {
  let ledgers: [SavedLedger]
  let open: (URL) -> Void

  @Environment(\.locale) private var locale
  @State private var showsAll = false
  /// Enough to find the ledger someone was just using without pushing the import card away.
  static let shortCount = 4

  private var shown: [SavedLedger] {
    showsAll ? ledgers : Array(ledgers.prefix(Self.shortCount))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      LedgerCardHeader("Ledgers on this Mac")
      ForEach(shown) { ledger in
        LedgerRow(ledger.name, detail: changed(ledger)) {
          Button("Open") { open(ledger.url) }
            .buttonStyle(LedgerSecondaryButtonStyle())
            .accessibilityLabel("Open \(ledger.name)")
            .accessibilityHint("Opens this ledger where it is. Nothing is copied.")
        }
        if ledger.id != shown.last?.id { LedgerRowDivider() }
      }
      if ledgers.count > shown.count {
        Button("Show all \(ledgers.count)") { showsAll = true }
          .buttonStyle(LedgerLinkButtonStyle())
          .accessibilityLabel("Show all \(ledgers.count) ledgers")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .ledgerCard()
  }

  private func changed(_ ledger: SavedLedger) -> String? {
    ledger.lastChanged.map {
      "Last changed "
        + $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }
  }
}
