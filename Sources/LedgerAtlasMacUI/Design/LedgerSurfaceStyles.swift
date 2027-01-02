import SwiftUI

/// Surfaces and controls of the Ledger Atlas look.
///
/// Glass belongs to navigation only (the sidebar and toolbar float above the content, as in
/// macOS 26). Cards, tables and the inspector are solid so figures stay sharp. On macOS 26 the
/// floating pieces use Liquid Glass; on macOS 15 they use the system materials. Both turn
/// solid by themselves when Reduce Transparency is on.
extension View {
  /// A raised card on the canvas: solid fill, hairline edge, 14 pt corners.
  public func ledgerCard(padding: CGFloat = LedgerTheme.Space.xl) -> some View {
    modifier(LedgerCardModifier(padding: padding))
  }

  /// A grouped box for key-value rows (inspector, sheets).
  public func ledgerGroupBox() -> some View {
    modifier(LedgerHairlineBox(radius: LedgerTheme.Radius.group, shadow: false))
  }

  /// A floating glass capsule for toolbar-like control groups drawn inside content.
  public func ledgerGlassCapsule() -> some View {
    modifier(LedgerGlassModifier(shape: .capsule))
  }

  /// A floating glass panel (rounded rectangle).
  public func ledgerGlassPanel(cornerRadius: CGFloat = LedgerTheme.Radius.panel) -> some View {
    modifier(LedgerGlassModifier(shape: .rounded(cornerRadius)))
  }

  /// Marks a screen that sits straight on the window backdrop. The root view paints the
  /// backdrop (`LedgerBackdrop`: the canvas plus its colour field) once behind every screen, so
  /// a screen adds no fill of its own; an opaque one here would hide the colour field.
  public func ledgerCanvas() -> some View {
    self
  }

  /// Pointer feedback for rows and quiet controls: a soft fill while the pointer is over them.
  public func ledgerHoverHighlight(radius: CGFloat = LedgerTheme.Radius.row, outset: CGFloat = 0) -> some View {
    modifier(LedgerHoverHighlight(radius: radius, outset: outset))
  }

  /// The solid band behind a list section's header (a day, a month, an account group). The
  /// header stays at the top of the list while its section scrolls under it, and macOS 26 draws
  /// nothing behind it, so without a band the header and the row passing under it are read on
  /// top of each other. It is the canvas colour, so it only shows where the backdrop has colour,
  /// and it fills the header's whole row: the list insets a header by 4 pt above and below and
  /// 16 pt at the sides, where slivers of the passing row would show.
  func ledgerPinnedHeader() -> some View {
    padding(.vertical, LedgerTheme.Space.xs)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        LedgerTheme.canvas
          .padding(.horizontal, -LedgerTheme.Space.l)
          .padding(.vertical, -LedgerTheme.Space.xs)
      }
      .background { PinnedHeadingWatch().accessibilityHidden(true) }
  }
}

/// Hands its content whether the pointer is over it, and draws the hover fill behind it: for a
/// selectable row that shows quick actions while hovered. A selected row keeps its own fill alone:
/// with both, its inks fall below 4.5:1.
struct LedgerHoverReader<Content: View>: View {
  let radius: CGFloat
  /// How far the fill reaches past the content's edges (a row inside list insets).
  let outset: CGFloat
  let isSelected: Bool
  let content: (Bool) -> Content
  @State private var isHovered = false

  init(
    radius: CGFloat = LedgerTheme.Radius.row, outset: CGFloat = 0, isSelected: Bool = false,
    @ViewBuilder content: @escaping (Bool) -> Content
  ) {
    self.radius = radius
    self.outset = outset
    self.isSelected = isSelected
    self.content = content
  }

  static func drawsFill(isHovered: Bool, isSelected: Bool) -> Bool { isHovered && !isSelected }

  var body: some View {
    content(isHovered)
      .background {
        if Self.drawsFill(isHovered: isHovered, isSelected: isSelected) {
          LedgerHoverShape(radius: radius).padding(-outset)
        }
      }
      .contentShape(.rect)
      .onHover { isHovered = $0 }
  }
}

/// The small card a chart shows beside the pointer. Solid, so its figures stay sharp over the
/// marks and the backdrop.
struct LedgerChartReadout: ViewModifier {
  func body(content: Content) -> some View {
    content
      .padding(.horizontal, LedgerTheme.Space.m)
      .padding(.vertical, LedgerTheme.Space.s)
      .background(LedgerTheme.card, in: .rect(cornerRadius: LedgerTheme.Radius.group))
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.group).strokeBorder(LedgerTheme.hairline)
      }
  }
}

/// A card that is one row of a `List`: the list keeps its rows for the keyboard and VoiceOver,
/// and draws no separators or fill of its own. A plain list keeps 8 pt of its own on each side,
/// so 12 pt here lines the card up with the 20 pt margin of the screen above it.
struct LedgerCardRow: ViewModifier {
  func body(content: Content) -> some View {
    content
      .ledgerCard(padding: LedgerTheme.Space.l)
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
      .listRowInsets(
        EdgeInsets(
          top: LedgerTheme.Space.xs, leading: LedgerTheme.Space.m, bottom: LedgerTheme.Space.xs,
          trailing: LedgerTheme.Space.m))
  }
}

/// A colour for text or a symbol in a list row that can be selected. While the row has the
/// system's strong selection fill (the list has the focus and the window is active) the colour
/// gives way to the one made for that fill, because the theme's inks can't be read on it.
struct LedgerRowInk: ViewModifier {
  let color: Color
  @Environment(\.backgroundProminence) private var prominence

  func body(content: Content) -> some View {
    content.foregroundStyle(prominence == .increased ? LedgerTheme.onSelection : color)
  }
}

extension View {
  func ledgerRowInk(_ color: Color) -> some View { modifier(LedgerRowInk(color: color)) }
}

/// What marks a row or control under the pointer.
private struct LedgerHoverShape: View {
  let radius: CGFloat

  var body: some View {
    RoundedRectangle(cornerRadius: radius)
      .fill(LedgerTheme.hoverFill)
      .strokeBorder(LedgerTheme.hoverEdge)
      .allowsHitTesting(false)
  }
}

/// A soft fill under a view while the pointer is over it. The fill appears at once and has no
/// animation, so it needs no Reduce Motion branch. A disabled control shows none.
struct LedgerHoverHighlight: ViewModifier {
  let radius: CGFloat
  /// How far the fill reaches past the view's edges (a row inside a padded card).
  let outset: CGFloat
  @Environment(\.isEnabled) private var isEnabled
  @State private var isHovered = false

  func body(content: Content) -> some View {
    content
      .background {
        if isHovered && isEnabled {
          LedgerHoverShape(radius: radius).padding(-outset)
        }
      }
      .onHover { isHovered = $0 }
  }
}

struct LedgerCardModifier: ViewModifier {
  let padding: CGFloat

  func body(content: Content) -> some View {
    content
      .padding(padding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .modifier(LedgerHairlineBox(radius: LedgerTheme.Radius.card, shadow: true))
  }
}

/// A solid card fill with a one-pixel hairline edge (0.5 pt drew nothing on 1x screens) and,
/// for raised cards, a soft light-mode shadow.
struct LedgerHairlineBox: ViewModifier {
  let radius: CGFloat
  let shadow: Bool
  @Environment(\.displayScale) private var displayScale

  func body(content: Content) -> some View {
    content
      .background {
        RoundedRectangle(cornerRadius: radius)
          .fill(LedgerTheme.card)
          .shadow(color: shadow ? LedgerTheme.cardShadow : .clear, radius: 3, y: 1)
      }
      .overlay(
        RoundedRectangle(cornerRadius: radius)
          .strokeBorder(LedgerTheme.hairline, lineWidth: 1 / max(displayScale, 1))
      )
  }
}

enum LedgerGlassShape {
  case capsule
  case rounded(CGFloat)
}

struct LedgerGlassModifier: ViewModifier {
  let shape: LedgerGlassShape
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  func body(content: Content) -> some View {
    switch shape {
    case .capsule: glass(content, in: Capsule())
    case .rounded(let radius): glass(content, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
  }

  @ViewBuilder
  private func glass<S: Shape>(_ content: Content, in shape: S) -> some View {
    if reduceTransparency {
      content.background(LedgerTheme.card, in: shape).overlay(shape.stroke(LedgerTheme.hairline, lineWidth: 0.5))
    } else {
      // Swift 6.2 ships with the macOS 26 SDK, the first with `glassEffect`; older
      // toolchains build the material fallback only.
      #if compiler(>=6.2)
        if #available(macOS 26, *) {
          content.glassEffect(.regular, in: shape)
        } else {
          content.background(.regularMaterial, in: shape).overlay(shape.stroke(LedgerTheme.hairline, lineWidth: 0.5))
        }
      #else
        content.background(.regularMaterial, in: shape).overlay(shape.stroke(LedgerTheme.hairline, lineWidth: 0.5))
      #endif
    }
  }
}

/// A filled button gives a little under the pointer while it is held down.
struct LedgerPressFeedback: ViewModifier {
  let isPressed: Bool
  @Environment(\.ledgerReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content
      .scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
      .animation(MotionPolicy.pressAnimation(reduceMotion: reduceMotion), value: isPressed)
  }
}

/// A filled button's colours: its own, or quiet grey while it can't be used, because a custom
/// style loses the system's disabled look. Theme colours and not a fade, so the label stays
/// readable and follows Increase Contrast.
private struct LedgerButtonColours: ViewModifier {
  let label: Color
  let fill: Color
  let radius: CGFloat
  @Environment(\.isEnabled) private var isEnabled

  func body(content: Content) -> some View {
    content
      .foregroundStyle(isEnabled ? label : LedgerTheme.inkTertiary)
      .background(isEnabled ? fill : LedgerTheme.fieldFill, in: .rect(cornerRadius: radius))
  }
}

/// The one primary action on a surface: accent fill, white label.
public struct LedgerPrimaryButtonStyle: ButtonStyle {
  public var large: Bool

  public init(large: Bool = false) { self.large = large }

  public func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(large ? Font.system(.body, weight: .semibold) : Font.system(.callout, weight: .semibold))
      .padding(.horizontal, large ? 16 : 11)
      .frame(height: large ? 34 : 26)
      .modifier(
        LedgerButtonColours(
          label: LedgerTheme.onAccent,
          fill: configuration.isPressed ? LedgerTheme.accentPressed : LedgerTheme.accent,
          radius: large ? 9 : LedgerTheme.Radius.control)
      )
      .contentShape(.rect)
      .modifier(LedgerPressFeedback(isPressed: configuration.isPressed))
      // Further out than on the quiet buttons: the ring has the colour of this fill.
      .modifier(LedgerFocusRing(radius: large ? 9 : LedgerTheme.Radius.control, outset: 4))
  }
}

/// A quiet secondary action: field fill, ink label.
public struct LedgerSecondaryButtonStyle: ButtonStyle {
  public init() {}

  public func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(.callout, weight: .medium))
      .padding(.horizontal, 11)
      .frame(height: 26)
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.control)
      .modifier(
        LedgerButtonColours(
          label: LedgerTheme.ink,
          fill: configuration.isPressed ? LedgerTheme.fieldFillPressed : LedgerTheme.fieldFill,
          radius: LedgerTheme.Radius.control)
      )
      .modifier(LedgerPressFeedback(isPressed: configuration.isPressed))
      .modifier(LedgerFocusRing(radius: LedgerTheme.Radius.control))
      .contentShape(.rect)
  }
}

/// A destructive action (Reset): a quiet button with its label in the negative colour.
/// `role: .destructive` alone doesn't colour a bordered button on macOS.
public struct LedgerDestructiveButtonStyle: ButtonStyle {
  public init() {}

  public func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(.callout, weight: .medium))
      .padding(.horizontal, 11)
      .frame(height: 26)
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.control)
      .modifier(
        LedgerButtonColours(
          label: LedgerTheme.negative,
          fill: configuration.isPressed ? LedgerTheme.fieldFillPressed : LedgerTheme.fieldFill,
          radius: LedgerTheme.Radius.control)
      )
      .modifier(LedgerPressFeedback(isPressed: configuration.isPressed))
      .modifier(LedgerFocusRing(radius: LedgerTheme.Radius.control))
      .contentShape(.rect)
  }
}

/// A visible keyboard-focus ring for custom button styles, which lose the system one.
struct LedgerFocusRing: ViewModifier {
  var radius: CGFloat
  /// How far outside the control the ring reaches. It is 2 pt wide, so 3 leaves a 1 pt gap.
  var outset: CGFloat = 3
  @Environment(\.isFocused) private var isFocused

  func body(content: Content) -> some View {
    content.overlay {
      if isFocused {
        RoundedRectangle(cornerRadius: radius + outset)
          .strokeBorder(LedgerTheme.accent, lineWidth: 2)
          .padding(-outset)
          .allowsHitTesting(false)
      }
    }
  }
}

/// An inline text link in the accent colour. The system `.link` style is always system blue,
/// a second accent next to the teal.
public struct LedgerLinkButtonStyle: ButtonStyle {
  public init() {}

  public func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(configuration.isPressed ? LedgerTheme.accentPressed : LedgerTheme.accent)
      // An underline so the link does not rely on colour alone inside body text.
      .underline()
      .modifier(LedgerFocusRing(radius: 3))
      .contentShape(.rect)
  }
}

/// A filter chip ("October 2026", "All accounts").
public struct LedgerChip: View {
  let title: String
  let systemImage: String?

  public init(_ title: String, systemImage: String? = nil) {
    self.title = title
    self.systemImage = systemImage
  }

  public var body: some View {
    HStack(spacing: 6) {
      if let systemImage {
        Image(systemName: systemImage).font(.system(.caption, weight: .semibold)).foregroundStyle(LedgerTheme.inkTertiary)
      }
      Text(title).font(.system(.callout, weight: .medium))
    }
    .foregroundStyle(LedgerTheme.ink)
    .padding(.horizontal, 10)
    .frame(height: 26)
    .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.control))
  }
}

/// A card header: title on the left, a quiet detail or action on the right.
public struct LedgerCardHeader<Trailing: View>: View {
  let title: String
  let trailing: Trailing

  public init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
    self.title = title
    self.trailing = trailing()
  }

  public var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(title).font(LedgerTheme.Typeface.cardTitle).foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 8)
      trailing.font(LedgerTheme.Typeface.secondary).foregroundStyle(LedgerTheme.inkTertiary)
    }
  }
}

extension LedgerCardHeader where Trailing == EmptyView {
  public init(_ title: String) { self.init(title) { EmptyView() } }
}

/// A small square colour key for categories and accounts.
public struct LedgerColorKey: View {
  let color: Color
  public init(_ color: Color) { self.color = color }
  public var body: some View {
    RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
  }
}

/// A rounded tile with a symbol or initials, used for payees and categories in rows.
public struct LedgerIconTile: View {
  public enum Content {
    case symbol(String)
    case initials(String)
  }

  let content: Content
  let swatch: LedgerTheme.Swatch
  let size: CGFloat
  @Environment(\.backgroundProminence) private var prominence

  public init(_ content: Content, swatch: LedgerTheme.Swatch, size: CGFloat = LedgerTheme.Metrics.iconTile) {
    self.content = content
    self.swatch = swatch
    self.size = size
  }

  public var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.29, style: .continuous)
        .fill(prominence == .increased ? LedgerTheme.fieldFill : swatch.soft)
      switch content {
      case .symbol(let name):
        Image(systemName: name).font(.system(.callout, weight: .semibold)).ledgerRowInk(swatch.color)
      case .initials(let text):
        Text(text).font(.system(.caption, weight: .bold)).ledgerRowInk(swatch.color)
      }
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

/// A progress ring for the one budget a card leads with. Over 100% the ring is full and red,
/// like `LedgerProgressTrack`. Decoration: the figures beside it say the same in words.
public struct LedgerProgressRing: View {
  let fraction: Double
  let tint: Color
  let diameter: CGFloat
  let lineWidth: CGFloat
  @Environment(\.ledgerReduceMotion) private var reduceMotion

  public init(fraction: Double, tint: Color = LedgerTheme.ink, diameter: CGFloat = 52, lineWidth: CGFloat = 6) {
    self.fraction = fraction
    self.tint = tint
    self.diameter = diameter
    self.lineWidth = lineWidth
  }

  public var body: some View {
    ZStack {
      Circle().stroke(LedgerTheme.track, lineWidth: lineWidth)
      Circle()
        .trim(from: 0, to: min(max(fraction, 0), 1))
        .stroke(
          fraction > 1 ? LedgerTheme.negative : tint,
          style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
        )
        .rotationEffect(.degrees(-90))
    }
    .animation(MotionPolicy.valueAnimation(reduceMotion: reduceMotion), value: fraction)
    .padding(lineWidth / 2)
    .frame(width: diameter, height: diameter)
    .accessibilityHidden(true)
  }
}

/// A thin progress track (budgets, category share). Over 100% turns red and marks the limit.
public struct LedgerProgressTrack: View {
  let fraction: Double
  let tint: Color
  let height: CGFloat
  @Environment(\.ledgerReduceMotion) private var reduceMotion

  public init(fraction: Double, tint: Color = LedgerTheme.ink, height: CGFloat = 6) {
    self.fraction = fraction
    self.tint = tint
    self.height = height
  }

  public var body: some View {
    GeometryReader { proxy in
      let over = fraction > 1
      ZStack(alignment: .leading) {
        Capsule().fill(LedgerTheme.track)
        Capsule().fill(over ? LedgerTheme.negative : tint)
          .frame(width: proxy.size.width * min(max(fraction, 0), 1))
        if over {
          Rectangle().fill(LedgerTheme.card).frame(width: 1.5)
            .offset(x: proxy.size.width / fraction)
        }
      }
    }
    .animation(MotionPolicy.valueAnimation(reduceMotion: reduceMotion), value: fraction)
    .frame(height: height)
    .accessibilityHidden(true)
  }
}
