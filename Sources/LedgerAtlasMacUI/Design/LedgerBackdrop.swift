import SwiftUI

/// The window backdrop behind every screen: the canvas, with a soft colour field across the top.
///
/// Liquid Glass shows whatever is behind it. Over a flat canvas the sidebar and toolbar read as
/// grey boxes; with this field behind them they pick up colour, and the hero figure of a screen
/// sits on it instead of in a card. Cards, tables and the inspector stay solid above it, so
/// figures stay sharp (DESIGN.md, "Glass on navigation only").
///
/// The field is decoration. It is fixed to the window (content scrolls over it), it is left
/// out under Reduce Transparency, and its colours resolve to nothing under Increase Contrast.
/// Text may sit anywhere on it: `themeTextColoursStayReadableOverTheBackdrop` walks the field
/// with `Glow.strength(at:in:)` and checks every text colour against it.
struct LedgerBackdrop: View {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  /// One glow of the field: an ellipse that fades evenly from `color` at its centre to `edge`
  /// (the same hue at zero strength) at its rim.
  struct Glow {
    let color: Color
    let edge: Color
    /// The centre: across as a fraction of the backdrop's width, down in points from its top.
    let centerX: CGFloat
    let centerY: CGFloat
    /// The radii: across as a fraction of the width, down in points. Sizes across are all
    /// fractions, so the glows overlap the same way at every window width.
    let radiusX: CGFloat
    let radiusY: CGFloat

    /// How much of `color` is laid over `point`: 1 at the centre, 0 at the rim and beyond.
    func strength(at point: CGPoint, in width: CGFloat) -> CGFloat {
      let dx = (point.x - centerX * width) / (radiusX * width)
      let dy = (point.y - centerY) / radiusY
      return max(0, 1 - (dx * dx + dy * dy).squareRoot())
    }
  }

  /// The glows, in the order they are painted: teal over the middle, green from the trailing
  /// edge, a warm one from the leading edge.
  static let glows = [
    Glow(
      color: LedgerTheme.washAccent, edge: LedgerTheme.washAccentEdge,
      centerX: 0.55, centerY: -60, radiusX: 0.55, radiusY: 520),
    Glow(
      color: LedgerTheme.washPositive, edge: LedgerTheme.washPositiveEdge,
      centerX: 1, centerY: 40, radiusX: 0.4, radiusY: 420),
    Glow(
      color: LedgerTheme.washWarm, edge: LedgerTheme.washWarmEdge,
      centerX: 0.05, centerY: -40, radiusX: 0.38, radiusY: 400),
  ]

  /// How far down the window the field reaches before the plain canvas takes over: the lowest
  /// rim of any glow.
  static let fieldHeight: CGFloat = glows.map { $0.centerY + $0.radiusY }.max() ?? 0

  var body: some View {
    LedgerTheme.canvas
      .overlay(alignment: .top) {
        if !reduceTransparency {
          GeometryReader { proxy in
            let width = proxy.size.width
            ZStack {
              ForEach(Self.glows.indices, id: \.self) { index in
                let glow = Self.glows[index]
                EllipticalGradient(
                  colors: [glow.color, glow.edge], center: .center,
                  startRadiusFraction: 0, endRadiusFraction: 0.5
                )
                .frame(width: 2 * glow.radiusX * width, height: 2 * glow.radiusY)
                .position(x: glow.centerX * width, y: glow.centerY)
              }
            }
          }
          .frame(height: Self.fieldHeight)
          .clipped()
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
      }
  }
}
