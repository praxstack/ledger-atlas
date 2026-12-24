import SwiftUI

/// The Ledger Atlas mark (Assets/Brand/ledger-atlas-mark.svg) drawn in SwiftUI: a ledger opened
/// along the tilted axis of a globe, a solid cover and three pages, on the accent tile.
/// Drawing it keeps the welcome screen on brand even where the app icon is not bundled, such
/// as test runs, where `applicationIconImage` is the generic folder.
struct LedgerAtlasMark: View {
  var size: CGFloat = 72

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        .fill(LedgerTheme.accent)
      Canvas { context, canvas in
        Self.draw(in: &context, side: min(canvas.width, canvas.height))
      }
      .frame(width: size * 0.7, height: size * 0.7)
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }

  /// The SVG's 64-unit drawing scaled to `side`: a disc, cut along the spine and along the edges
  /// of the pages. Each page edge is half an ellipse between the poles, a meridian.
  private static func draw(in context: inout GraphicsContext, side: CGFloat) {
    let unit = side / 64
    let radius: CGFloat = 29
    let disc = CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)
    var cuts = Path()
    cuts.move(to: CGPoint(x: 0, y: -radius))
    cuts.addLine(to: CGPoint(x: 0, y: radius))
    for width in [0.37, 0.69] as [CGFloat] {
      // A half circle from pole to pole, squeezed sideways into this page's edge.
      var edge = Path()
      edge.addArc(
        center: .zero, radius: radius, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
      cuts.addPath(edge, transform: CGAffineTransform(scaleX: width, y: 1))
    }

    context.drawLayer { layer in
      layer.scaleBy(x: unit, y: unit)
      layer.translateBy(x: 32, y: 32)
      layer.rotate(by: .degrees(23.4))
      layer.fill(Path(ellipseIn: disc), with: .color(LedgerTheme.onAccent))
      layer.blendMode = .destinationOut
      layer.stroke(cuts, with: .color(LedgerTheme.onAccent), lineWidth: 2.75)
    }
  }
}
