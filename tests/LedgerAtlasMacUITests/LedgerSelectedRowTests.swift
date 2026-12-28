import AppKit
import LedgerCore
import SwiftUI
import Testing

@testable import LedgerAtlasMacUI

/// The system fills a selected row with the person's accent colour while its list has the focus.
/// Everything on the row turns light then, in light mode too: dark text on that blue can't be read.
@MainActor
@Test func selectedRowsUseTheTextColourMadeForTheirFill() throws {
  let amount = try CurrencyAmount(unitCode: "INR", amount: ExactDecimal("1234.50"))
  let parts: [(name: String, view: AnyView)] = [
    ("name", AnyView(Text("Groceries").ledgerRowInk(LedgerTheme.ink))),
    ("detail", AnyView(Text("Cash · #Weekend").ledgerRowInk(LedgerTheme.inkSecondary))),
    ("spending", AnyView(MoneyText(amount, size: .row))),
    ("money in", AnyView(MoneyText(amount, size: .row, sign: .always))),
    ("tile", AnyView(LedgerIconTile(.symbol("cart"), swatch: LedgerTheme.swatch(for: "Groceries")))),
  ]
  for (name, view) in parts {
    let plain = try lightestInk(of: view, prominence: .standard)
    let selected = try lightestInk(of: view, prominence: .increased)
    #expect(plain < 0.32, "\(name): not a dark ink on a plain row (\(plain))")
    #expect(selected > 0.95, "\(name): not readable on a selected row (\(selected))")
  }
}

/// The WCAG luminance of the lightest solid pixel of a view drawn on nothing, in light mode.
@MainActor
private func lightestInk(of view: AnyView, prominence: BackgroundProminence) throws -> CGFloat {
  let renderer = ImageRenderer(
    content: view.environment(\.backgroundProminence, prominence).environment(\.colorScheme, .light))
  renderer.scale = 4
  let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
  var lightest: CGFloat = 0
  var solid = 0
  for x in 0..<image.pixelsWide {
    for y in 0..<image.pixelsHigh {
      guard let colour = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), colour.alphaComponent > 0.9
      else { continue }
      solid += 1
      let linear = [colour.redComponent, colour.greenComponent, colour.blueComponent].map {
        $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
      }
      lightest = max(lightest, 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2])
    }
  }
  #expect(solid > 0, "nothing solid was drawn")
  return lightest
}
