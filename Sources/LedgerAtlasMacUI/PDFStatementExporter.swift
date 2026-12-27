import AppKit
import CoreGraphics
import Foundation
import LedgerCore
import LedgerStore

/// A statement with one section per currency. Amounts in different currencies are never
/// added together, because the ledger has no exchange rate to do it honestly.
public struct LedgerStatement: Equatable, Sendable {
  public let reports: [LedgerReport]

  public init(reports: [LedgerReport]) {
    self.reports = reports
  }

  /// One report for every currency that counts toward totals, in currency-code order.
  public init(snapshot: LedgerStore.LedgerReadSnapshot) throws {
    self.reports = try Self.unitCodes(in: snapshot).map {
      try LedgerApplication.report(from: snapshot, unitCode: $0)
    }
  }

  /// The currency a screen opens on: the one with the most entries on open accounts that count
  /// in totals, so one euro wallet doesn't lead a rupee ledger because E sorts before I.
  public static func mainUnitCode(
    of units: [String], in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> String {
    guard units.count > 1 else { return units[0] }
    let unitByAccount = Dictionary(
      snapshot.accounts.filter(\.countsInTotals).map { ($0.id, $0.currencyUnit) },
      uniquingKeysWith: { first, _ in first })
    var counts: [String: Int] = [:]
    for transaction in snapshot.transactions where transaction.currentRevision.lifecycle == .active {
      for effect in transaction.currentRevision.draft.effects {
        if let unit = unitByAccount[effect.accountID] { counts[unit, default: 0] += 1 }
      }
    }
    let most = units.compactMap { counts[$0] }.max()
    return units.first { counts[$0] == most && most != nil } ?? units[0]
  }

  /// Currencies of open, visible accounts that count toward totals, plus any other currency
  /// used by the transactions the report counts. Falls back to a single currency so an empty
  /// ledger still shows its record counts.
  public static func unitCodes(in snapshot: LedgerStore.LedgerReadSnapshot) -> [String] {
    let countedIDs = Set(snapshot.accounts.filter(\.countsInActivity).map(\.id))
    var units = Set(snapshot.accounts.filter(\.countsInTotals).map(\.currencyUnit))
    for transaction in snapshot.transactions where transaction.currentRevision.lifecycle == .active {
      for effect in transaction.currentRevision.draft.effects where countedIDs.contains(effect.accountID) {
        units.insert(effect.amount.unitCode)
      }
    }
    if units.isEmpty {
      return [snapshot.accounts.first?.currencyUnit ?? "USD"]
    }
    return units.sorted()
  }

  /// Plain text for screen readers, the Statistics screen and the PDF.
  public var text: String {
    guard let first = reports.first else { return "" }
    guard reports.count > 1 else { return first.accessibleTable }
    let codes = reports.map(\.unitCode).joined(separator: ", ")
    var lines = [
      first.title,
      "Shown separately by currency: \(codes). Amounts in different currencies are never added together.",
    ]
    for report in reports {
      lines += ["", "\(report.unitCode)"] + report.currencyLines
    }
    if !first.inventoryLines.isEmpty {
      lines += [""] + first.inventoryLines
    }
    return lines.joined(separator: "\n")
  }
}

public enum LedgerPDFStatementExporter {
  public enum Error: Swift.Error, Equatable, Sendable {
    case invalidDestination
    case writeFailed
  }

  public static func export(_ report: LedgerReport, to url: URL) throws {
    try export(LedgerStatement(reports: [report]), to: url)
  }

  public static func export(_ statement: LedgerStatement, to url: URL) throws {
    try export(
      lines: statement.text.split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init), to: url)
  }

  /// Writes `lines` as a plain, paginated PDF. The PDF is output only: nothing reads it back.
  public static func export(lines: [String], to url: URL) throws {
    let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    guard url.isFileURL, !url.path.isEmpty, !isDirectory else { throw Error.invalidDestination }
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data),
      let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
    else { throw Error.writeFailed }
    let pageSize = CGSize(width: 612, height: 792)
    let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
    let lineHeight = font.ascender - font.descender + 4
    let linesPerPage = max(1, Int((pageSize.height - 72) / lineHeight))
    // Pages are cut by line count, so no line may wrap when drawn: a wrapped line would push
    // the page past its rectangle and the overflow would be clipped. Each line is broken to
    // what its rendered width allows, measured with the font that draws it, so wide
    // characters and fallback fonts are measured too, not counted.
    let width = pageSize.width - 72 - 2
    let drawn = wrapped(lines.map { $0.replacingOccurrences(of: "\t", with: "    ") }) {
      NSAttributedString(string: $0, attributes: attributes).size().width <= width
    }
    for pageLines in stride(from: 0, to: max(drawn.count, 1), by: linesPerPage).map({ index in
      Array(drawn[index..<min(index + linesPerPage, drawn.count)])
    }) {
      context.beginPDFPage(nil)
      let graphics = NSGraphicsContext(cgContext: context, flipped: true)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = graphics
      // Each line at its own fixed baseline: drawn as one block, a fallback font with taller
      // lines (CJK, say) would push the page's last lines past its rectangle and clip them.
      for (row, line) in pageLines.enumerated() {
        NSAttributedString(string: line, attributes: attributes).draw(
          at: CGPoint(x: 36, y: 36 + CGFloat(row) * lineHeight))
      }
      NSGraphicsContext.restoreGraphicsState()
      context.endPDFPage()
    }
    context.closePDF()
    do {
      // The save panel has already asked before replacing an existing file.
      try SavedFile.write(data as Data, to: url, replacing: true)
    } catch SavedFile.Error.notAFile {
      throw Error.invalidDestination
    } catch {
      throw Error.writeFailed
    }
  }

  /// `lines` broken so none is longer than `columns` characters.
  package static func wrapped(_ lines: [String], columns: Int) -> [String] {
    let columns = max(columns, 8)
    return wrapped(lines) { $0.count <= columns }
  }

  /// `lines` broken so each piece `fits`. A line breaks at its last space that fits, or
  /// mid-word when a word alone is too long; the continuation keeps the line's leading indent
  /// plus two spaces so it reads as the same entry. Every piece keeps at least one character,
  /// so a line always makes progress.
  package static func wrapped(_ lines: [String], fits: (String) -> Bool) -> [String] {
    var result: [String] = []
    for line in lines {
      guard !fits(line) else {
        result.append(line)
        continue
      }
      let indentCount = min(line.prefix { $0 == " " }.count, 8)
      let continuation = String(repeating: " ", count: indentCount + 2)
      var remaining = Substring(line)
      var prefix = ""
      while !remaining.isEmpty, !fits(prefix + remaining) {
        // The most characters of `remaining` that fit after `prefix`, by binary search.
        var low = 1
        var high = remaining.count
        while low < high {
          let mid = (low + high + 1) / 2
          if fits(prefix + remaining.prefix(mid)) { low = mid } else { high = mid - 1 }
        }
        var end = remaining.index(remaining.startIndex, offsetBy: low)
        // Break at the last space inside what fits, unless that leaves only indent.
        if end < remaining.endIndex, remaining[end] != " ",
          let space = remaining[remaining.startIndex..<end].lastIndex(of: " "),
          !remaining[remaining.startIndex..<space].allSatisfy({ $0 == " " })
        {
          end = space
        }
        result.append(prefix + String(remaining[remaining.startIndex..<end]))
        remaining = remaining[end...].drop { $0 == " " }
        prefix = continuation
      }
      if !remaining.isEmpty { result.append(prefix + String(remaining)) }
    }
    return result
  }
}
