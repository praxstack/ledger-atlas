import AppKit
import LedgerCore
import SwiftUI
import UniformTypeIdentifiers

/// The rows the ledger view shows right now, ready to save as CSV (#170). The ledger view
/// publishes it while it is in front; File > Export > CSV saves it.
struct LedgerViewCSV: Sendable {
  /// "2026-12", "2026-12-15-to-2027-01-14" or "all-time", for the suggested file name.
  let periodName: String
  /// Which entries the file holds, for the save window.
  let message: String
  /// Builds the file from the view's current period and filter.
  let data: @Sendable () -> Data

  /// "2026-12", or the first and last day of a month that starts on another day than the 1st.
  static func periodName(_ month: LedgerBrowseMonth) -> String {
    guard month.startDay > 1, let first = month.dates.first, let last = month.dates.last else {
      return String(format: "%04d-%02d", month.year, month.month)
    }
    return "\(LedgerPeriodStatistics.isoText(first))-to-\(LedgerPeriodStatistics.isoText(last))"
  }

  /// - Parameters:
  ///   - period: "December 2026", or nil for all time.
  ///   - hidesLater: The list leaves out entries dated after today, which the file has.
  static func message(period: String?, isFiltered: Bool, hidesLater: Bool) -> String {
    let entries = period.map { "The entries of \($0)" } ?? "The entries of all time"
    return entries + (isFiltered ? " that match this view's filters." : ".")
      + (hidesLater ? " Entries dated after today are included, although the list hides them." : "")
  }
}

extension FocusedValues {
  @Entry var ledgerViewCSV: LedgerViewCSV?
}

/// File > Export > CSV of This View… It is enabled only while a ledger view is in front.
public struct LedgerViewExportCommands: Commands {
  @FocusedValue(\.ledgerViewCSV) private var csv

  public init() {}

  public var body: some Commands {
    CommandGroup(replacing: .importExport) {
      Menu("Export") {
        Button("CSV of This View…") {
          if let csv { Self.save(csv) }
        }
        .disabled(csv == nil)
      }
    }
  }

  static let csvType = UTType(filenameExtension: "csv") ?? .commaSeparatedText

  /// Asks before a plaintext copy is written (as every export does), then writes only the
  /// file the person picked.
  @MainActor
  static func save(_ csv: LedgerViewCSV) {
    let warning = NSAlert()
    warning.alertStyle = .warning
    warning.messageText = LedgerJourney.plaintextExportWarning.title
    warning.informativeText = LedgerJourney.plaintextExportWarning.message
    warning.addButton(withTitle: "Continue")
    warning.addButton(withTitle: "Cancel")
    guard warning.runModal() == .alertFirstButtonReturn else { return }

    let panel = NSSavePanel()
    panel.title = "Export CSV"
    panel.prompt = "Export"
    panel.allowedContentTypes = [csvType]
    panel.nameFieldStringValue = "ledger-atlas-\(csv.periodName).csv"
    panel.message = csv.message
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try SavedFile.write(csv.data(), to: url, replacing: true)
    } catch {
      let failure = NSAlert()
      failure.alertStyle = .warning
      failure.messageText = "The CSV file could not be saved."
      failure.informativeText = "Choose another place and try again."
      failure.runModal()
    }
  }
}
