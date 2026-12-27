import AppKit
import SwiftUI

extension EnvironmentValues {
  /// The app's own ledger storage, for the Backup screen's list. Nil hides the list: the app is
  /// locked, or the open ledger isn't in that storage.
  @Entry var ledgerFiles: LedgerFilesAccess?
}

/// A value rather than closures, so the list is read again only when something changed.
struct LedgerFilesAccess: Equatable {
  let directory: URL
  let openLedger: URL
  /// The open ledger opened as it was saved, without an upgrade, so the copy an earlier upgrade
  /// kept has done its work.
  let canRemoveRecoveryCopy: Bool
}

/// Every ledger in the app's storage, with a way to see it in Finder and to be rid of it (#196).
/// Restore, merge, reset and import each make a new ledger file and keep the old one.
struct LedgerFilesCard: View {
  let access: LedgerFilesAccess
  @State private var ledgers: [LedgerFile] = []
  @State private var failure: String?
  @State private var status: String?

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Ledgers on this Mac") { Text("Kept in the app's storage") }
      VStack(alignment: .leading, spacing: 0) {
        ForEach(ledgers) { ledger in
          row(ledger)
          if ledger.id != ledgers.last?.id { LedgerRowDivider() }
        }
      }
      .padding(.horizontal, LedgerTheme.Space.m)
      .ledgerGroupBox()
      if failure != nil || status != nil {
        LedgerStatusLine(failure: failure, status: status)
      }
    }
    .ledgerCard()
    .task(id: access) { await reload() }
  }

  private func row(_ ledger: LedgerFile) -> some View {
    let isOpen = LedgerLocations.isSameFile(ledger.url, access.openLedger)
    return HStack(spacing: LedgerTheme.Space.s) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(ledger.name)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text(Self.detail(ledger, isOpen: isOpen))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: LedgerTheme.Space.s)
      if isOpen, ledger.recoveryBytes != nil, access.canRemoveRecoveryCopy {
        Button("Delete recovery copy…") { trashRecoveryCopy(of: ledger) }
          .buttonStyle(LedgerSecondaryButtonStyle())
      }
      Button("Show in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([ledger.url])
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .accessibilityLabel("Show \(ledger.name) in Finder")
      if !isOpen {
        Button("Move to Trash…") { trash(ledger) }
          .buttonStyle(LedgerDestructiveButtonStyle())
          .accessibilityLabel("Move \(ledger.name) to the Trash")
      }
    }
    .padding(.vertical, LedgerTheme.Space.s)
  }

  /// "Open now · 12 MB · changed 3 Mar 2026"
  static func detail(_ ledger: LedgerFile, isOpen: Bool) -> String {
    [
      isOpen ? "Open now" : nil,
      ByteCountFormatter.string(fromByteCount: ledger.bytes, countStyle: .file),
      ledger.changed.map { "changed \($0.formatted(date: .abbreviated, time: .omitted))" },
      ledger.recoveryBytes.map {
        "includes a \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) recovery copy from an upgrade"
      },
    ].compactMap { $0 }.joined(separator: " · ")
  }

  private func reload() async {
    let directory = access.directory
    ledgers = await Task.detached(priority: .userInitiated) {
      LedgerLocations.ledgers(in: directory)
    }.value
  }

  private func trash(_ ledger: LedgerFile) {
    guard
      Self.confirm(
        "Move “\(ledger.name)” to the Trash?",
        "The whole ledger goes, with everything the app keeps beside it. You can put it back from the Trash until you empty it.")
    else { return }
    change("“\(ledger.name)” is in the Trash.") {
      try LedgerLocations.moveToTrash(
        ledger.url, in: access.directory, openLedger: access.openLedger)
    }
  }

  private func trashRecoveryCopy(of ledger: LedgerFile) {
    guard
      Self.confirm(
        "Delete the recovery copy of “\(ledger.name)”?",
        "It is the ledger as it was before the last upgrade. The upgraded ledger has opened since, so you no longer need it. It goes to the Trash; the ledger itself isn't touched.")
    else { return }
    change("The recovery copy is in the Trash.") {
      try LedgerLocations.moveRecoveryImageToTrash(of: ledger.url, in: access.directory)
    }
  }

  private func change(_ done: String, _ action: () throws -> Void) {
    failure = nil
    status = nil
    // An import, restore or open may be using any of these files.
    if LedgerQuitGuard.shared.runningWork > 0 {
      failure = "Ledger Atlas is writing a ledger. Wait until it finishes, then try again."
      return
    }
    do {
      try action()
      status = done
    } catch {
      failure = "It could not be moved to the Trash. Choose Show in Finder and move it from there."
    }
    Task { await reload() }
  }

  static func confirm(_ title: String, _ explanation: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = explanation
    // Cancel comes first, so Return never deletes anything (#202).
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
    return alert.runModal() == .alertSecondButtonReturn
  }
}
