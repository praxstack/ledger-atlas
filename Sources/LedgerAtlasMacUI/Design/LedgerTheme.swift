import AppKit
import LedgerCore
import SwiftUI

/// The design tokens for the Ledger Atlas look. See DESIGN.md for the rules behind them.
///
/// This is the only file allowed to define colours (the accessibility guard in
/// LedgerAccessibilityTests exempts it). Every colour here is dynamic and has its own
/// Increase Contrast value, so it follows that setting the way system colours do, and views
/// never branch on the colour scheme or fade a colour themselves.
public enum LedgerTheme {
  // MARK: Colour

  /// Window content background behind every screen. Numbers live on this solid surface,
  /// never on glass. Light is a shade off white so white cards stand out from it.
  public static let canvas = dynamic(
    light: 0xF5F5F4, dark: 0x121315, highContrastLight: 0xFBFBFA, highContrastDark: 0x121315)
  /// Recessed surfaces: inspector, drop zones. Below the canvas in both looks
  /// (darker than it in dark mode too), so they read as set in, never raised.
  public static let recessed = dynamic(
    light: 0xF0F0EE, dark: 0x0D0E10, highContrastLight: 0xF4F4F2, highContrastDark: 0x0B0C0E)
  /// Raised cards on the canvas: lighter than the canvas in both looks.
  public static let card = dynamic(light: 0xFFFFFF, dark: 0x1C1E21, highContrastLight: 0xFFFFFF, highContrastDark: 0x1A1C1F)

  public static let ink = dynamic(light: 0x1D1D1F, dark: 0xF5F5F7, highContrastLight: 0x000000, highContrastDark: 0xFFFFFF)
  public static let inkSecondary = dynamic(light: 0x515154, dark: 0xC7C7CC, highContrastLight: 0x2C2C2E, highContrastDark: 0xE5E5EA)
  public static let inkTertiary = dynamic(light: 0x69696D, dark: 0x9E9EA3, highContrastLight: 0x515154, highContrastDark: 0xC7C7CC)

  /// Hairline separators. Increase Contrast doubles their strength.
  public static let hairline = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.09,
    highContrastLightAlpha: 0.22, highContrastDarkAlpha: 0.26)
  public static let hairlineSoft = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.045, darkAlpha: 0.05,
    highContrastLightAlpha: 0.16, highContrastDarkAlpha: 0.2)
  /// A card's soft drop shadow: light mode only (dark cards are lifted by their fill).
  public static let cardShadow = dynamic(
    light: 0x000000, dark: 0x000000, lightAlpha: 0.05, darkAlpha: 0,
    highContrastLightAlpha: 0.09)
  /// Fill for fields, chips and unselected segmented items.
  public static let fieldFill = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.10,
    highContrastLightAlpha: 0.09, highContrastDarkAlpha: 0.14)

  /// The single accent: selection, focus and the one primary action per surface.
  public static let accent = dynamic(light: 0x09747D, dark: 0x4FC3CE, highContrastLight: 0x005A62, highContrastDark: 0x7FDDE6)
  public static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x062024)
  /// Text and symbols on the system's own fill for a selected list row, which is the person's
  /// accent colour in both looks (see `ledgerRowInk`). AppKit's colour, made for that fill.
  public static let onSelection = Color(nsColor: .alternateSelectedControlTextColor)
  public static let accentSoft = dynamic(
    light: 0x09747D, dark: 0x4FC3CE, lightAlpha: 0.11, darkAlpha: 0.16,
    highContrastLightAlpha: 0.2, highContrastDarkAlpha: 0.26)

  /// The fill of a selected Transactions row, fainter than `accentSoft` because every ink of the
  /// row is read on it (`everyInkIsReadableOnASelectedTransaction`). The bar beside it is what
  /// says "selected" without colour.
  public static let selectionFill = dynamic(
    light: 0x09747D, dark: 0x4FC3CE, lightAlpha: 0.07, darkAlpha: 0.15,
    highContrastLightAlpha: 0.04, highContrastDarkAlpha: 0.12)

  /// Money in. Spending stays in `ink`; colour is never the only signal (signs always show).
  public static let positive = dynamic(light: 0x1B774A, dark: 0x4CC985, highContrastLight: 0x0C5F35, highContrastDark: 0x7BE0A8)
  /// Over budget, negative balances, destructive actions and errors.
  public static let negative = dynamic(light: 0xBA3E2B, dark: 0xFF7A66, highContrastLight: 0x992918, highContrastDark: 0xFF9D8D)
  public static let warning = dynamic(light: 0x975B00, dark: 0xF0A83C, highContrastLight: 0x784700, highContrastDark: 0xFFC266)
  /// Blue alternative for money in, for the "income blue" amount-colour setting.
  public static let positiveBlue = dynamic(light: 0x2B67C0, dark: 0x6FA8FF, highContrastLight: 0x225198, highContrastDark: 0x8AB9FF)

  /// The quiet half of a figure (currency symbol, paise). One per amount colour, so the
  /// de-emphasis follows Increase Contrast instead of fading a colour by hand. Each still
  /// reaches 4.5:1 on the canvas, on cards and over the backdrop's colour field (7:1 with
  /// Increase Contrast), checked by `themeTextColoursMeetContrastMinimums` and
  /// `themeTextColoursStayReadableOverTheBackdrop`. In light mode the coloured ones have no
  /// room left to fade, so they match their full colour.
  public static let inkQuiet = dynamic(
    light: 0x1D1D1F, dark: 0xF5F5F7, highContrastLight: 0x000000, highContrastDark: 0xFFFFFF,
    lightAlpha: 0.68, darkAlpha: 0.6, highContrastLightAlpha: 0.68, highContrastDarkAlpha: 0.67)
  public static let positiveQuiet = dynamic(
    light: 0x1B774A, dark: 0x4CC985, highContrastLight: 0x0C5F35, highContrastDark: 0x7BE0A8,
    lightAlpha: 1, darkAlpha: 0.86, highContrastLightAlpha: 1, highContrastDarkAlpha: 0.87)
  public static let positiveBlueQuiet = dynamic(
    light: 0x2B67C0, dark: 0x6FA8FF, highContrastLight: 0x225198, highContrastDark: 0x8AB9FF,
    lightAlpha: 1, darkAlpha: 0.94, highContrastLightAlpha: 1, highContrastDarkAlpha: 0.98)
  public static let negativeQuiet = dynamic(
    light: 0xBA3E2B, dark: 0xFF7A66, highContrastLight: 0x992918, highContrastDark: 0xFF9D8D,
    lightAlpha: 1, darkAlpha: 0.97, highContrastLightAlpha: 1, highContrastDarkAlpha: 0.98)
  public static let inkSecondaryQuiet = dynamic(
    light: 0x515154, dark: 0xC7C7CC, highContrastLight: 0x2C2C2E, highContrastDark: 0xE5E5EA,
    lightAlpha: 0.9, darkAlpha: 0.76, highContrastLightAlpha: 0.82, highContrastDarkAlpha: 0.75)

  /// Fills for past months in the cash-flow chart; the current month uses the full colour.
  public static let positiveSoft = dynamic(
    light: 0x1B774A, dark: 0x4CC985, highContrastLight: 0x0C5F35, highContrastDark: 0x7BE0A8,
    lightAlpha: 0.35, darkAlpha: 0.4, highContrastLightAlpha: 0.55, highContrastDarkAlpha: 0.6)
  public static let inkSoft = dynamic(
    light: 0x1D1D1F, dark: 0xF5F5F7, highContrastLight: 0x000000, highContrastDark: 0xFFFFFF,
    lightAlpha: 0.22, darkAlpha: 0.26, highContrastLightAlpha: 0.4, highContrastDarkAlpha: 0.45)

  /// Pressed states for the two button styles.
  public static let accentPressed = dynamic(light: 0x07636B, dark: 0x3FAAB4, highContrastLight: 0x00474D, highContrastDark: 0x9FE8EE)
  public static let fieldFillPressed = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.11, darkAlpha: 0.16,
    highContrastLightAlpha: 0.16, highContrastDarkAlpha: 0.22)
  /// Track behind progress bars.
  public static let track = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.10, darkAlpha: 0.12,
    highContrastLightAlpha: 0.16, highContrastDarkAlpha: 0.2)

  /// Pointer feedback: the fill under a row or quiet control while the pointer is over it. Text is
  /// read on it (`everyInkIsReadableUnderThePointer`), so with Increase Contrast it is faint and
  /// `hoverEdge` marks the row.
  public static let hoverFill = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.045, darkAlpha: 0.07,
    highContrastLightAlpha: 0.03, highContrastDarkAlpha: 0.05)
  /// The line around `hoverFill`, only with Increase Contrast.
  public static let hoverEdge = dynamic(
    light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0, darkAlpha: 0,
    highContrastLightAlpha: 0.5, highContrastDarkAlpha: 0.5)

  /// The backdrop's colour field (see `LedgerBackdrop`): three soft glows at the top of the
  /// window, so the glass sidebar and toolbar have colour to refract. Decoration only, and gone
  /// under Increase Contrast. Their strength is capped by the text colours: every one of them
  /// still reaches 4.5:1 anywhere on the field (`themeTextColoursStayReadableOverTheBackdrop`).
  public static let washAccent = dynamic(
    light: 0x5FD6DC, dark: 0x1C8FB0, lightAlpha: 0.16, darkAlpha: 0.34,
    highContrastLightAlpha: 0, highContrastDarkAlpha: 0)
  public static let washPositive = dynamic(
    light: 0x7FE3AE, dark: 0x2CAA74, lightAlpha: 0.13, darkAlpha: 0.19,
    highContrastLightAlpha: 0, highContrastDarkAlpha: 0)
  public static let washWarm = dynamic(
    light: 0xFFC08A, dark: 0xC45A30, lightAlpha: 0.145, darkAlpha: 0.24,
    highContrastLightAlpha: 0, highContrastDarkAlpha: 0)
  /// The transparent outer edge of each glow: the same hue at zero strength, so the fade never
  /// passes through grey.
  public static let washAccentEdge = dynamic(light: 0x5FD6DC, dark: 0x1C8FB0, lightAlpha: 0, darkAlpha: 0)
  public static let washPositiveEdge = dynamic(light: 0x7FE3AE, dark: 0x2CAA74, lightAlpha: 0, darkAlpha: 0)
  public static let washWarmEdge = dynamic(light: 0xFFC08A, dark: 0xC45A30, lightAlpha: 0, darkAlpha: 0)

  /// Colours that draw text. Each reaches 4.5:1 on the canvas, on cards and over the backdrop's
  /// colour field, and 7:1 with Increase Contrast (`themeTextColoursMeetContrastMinimums`,
  /// `themeTextColoursStayReadableOverTheBackdrop`).
  static let textTokens: [(name: String, color: Color)] = [
    ("ink", ink), ("inkSecondary", inkSecondary), ("inkTertiary", inkTertiary),
    ("inkQuiet", inkQuiet), ("inkSecondaryQuiet", inkSecondaryQuiet), ("accent", accent),
    ("positive", positive), ("positiveQuiet", positiveQuiet), ("positiveBlue", positiveBlue),
    ("positiveBlueQuiet", positiveBlueQuiet), ("negative", negative), ("negativeQuiet", negativeQuiet),
    ("warning", warning),
  ]

  /// Every token, for the Increase Contrast check (`themeColoursHaveIncreaseContrastValues`).
  static let allTokens: [(name: String, color: Color)] =
    textTokens + [
      ("canvas", canvas), ("recessed", recessed), ("card", card), ("hairline", hairline),
      ("hairlineSoft", hairlineSoft), ("fieldFill", fieldFill), ("fieldFillPressed", fieldFillPressed),
      ("accentSoft", accentSoft), ("selectionFill", selectionFill), ("accentPressed", accentPressed), ("onAccent", onAccent),
      ("track", track), ("positiveSoft", positiveSoft), ("inkSoft", inkSoft),
      ("cardShadow", cardShadow), ("hoverFill", hoverFill), ("hoverEdge", hoverEdge),
      ("washAccent", washAccent),
      ("washPositive", washPositive), ("washWarm", washWarm), ("washAccentEdge", washAccentEdge),
      ("washPositiveEdge", washPositiveEdge), ("washWarmEdge", washWarmEdge),
    ]

  /// Tokens that keep their colour under Increase Contrast, and why. The window surfaces
  /// already sit at the ends of the range, white on the accent is already above 7:1 there,
  /// and the category palette is decorative (keys and bars, never text alone).
  static let increaseContrastExceptions: [String: String] = [
    "canvas": "window background", "recessed": "window background",
    "card": "already white in light mode (dark mode changes)", "onAccent": "label on the accent",
    "cardShadow": "no shadow in dark mode (light mode deepens)",
    "washAccentEdge": "fully transparent edge of a backdrop glow",
    "washPositiveEdge": "fully transparent edge of a backdrop glow",
    "washWarmEdge": "fully transparent edge of a backdrop glow",
  ]

  /// A palette colour with its soft fill (icon tiles, selected chips).
  public struct Swatch: Sendable {
    public let color: Color
    public let soft: Color
  }

  /// Category, account and other key colours: clear, distinct hues, used only as small keys, thin
  /// bars and soft tiles (never as text on their own). Each stands out 3:1 from the canvas, cards
  /// and the backdrop's colour field (`paletteColoursStandOutFromEverySurface`).
  public static let palette: [Swatch] = paletteHex.map { light, dark in
    Swatch(
      color: dynamic(light: light, dark: dark),
      soft: dynamic(
        light: light, dark: dark, lightAlpha: 0.16, darkAlpha: 0.26,
        highContrastLightAlpha: 0.28, highContrastDarkAlpha: 0.38))
  }

  public static var categoryPalette: [Color] { palette.map(\.color) }

  /// A stable swatch for any name that isn't a category's (a tag, a goal, a receipt).
  /// Categories go through `ledgerCategoryColours`.
  public static func swatch(for key: String) -> Swatch { palette[keyHues[hueSlot(for: key)]] }

  /// The palette indices that stand for a category or any other name. Green is left out because it
  /// says money in, rose because it reads as a warning beside red figures, and slate because it
  /// says that an entry has no category.
  static let keyHues = [0, 1, 3, 4, 5, 8, 9]

  /// The place in `keyHues` a name starts at.
  static func hueSlot(for key: String) -> Int { Int(stableHash(key) % UInt64(keyHues.count)) }

  /// Income categories, and money in without one: the green of their amounts.
  static let moneyInSwatch = Swatch(
    color: positive,
    soft: dynamic(
      light: 0x1B774A, dark: 0x4CC985, highContrastLight: 0x0C5F35, highContrastDark: 0x7BE0A8,
      lightAlpha: 0.16, darkAlpha: 0.26, highContrastLightAlpha: 0.28, highContrastDarkAlpha: 0.38))
  /// Transfers, split purchases and entries without a category.
  static let neutralSwatch = palette[slateIndex]
  /// The app's own marks: a finished step.
  static let accentSwatch = Swatch(color: accent, soft: accentSoft)

  public static func paletteColor(for key: String) -> Color { swatch(for: key).color }

  /// Account colours: no two accounts alike while the palette lasts, and never the rose that
  /// sits next to a red negative balance. Each name starts at its stable slot and takes the next
  /// free one, in name order, so an account keeps its colour on every screen that lists the
  /// same accounts (sidebar keys, Accounts tiles).
  public static func accountSwatches(for names: [String]) -> [String: Swatch] {
    accountPaletteIndices(for: names).mapValues { palette[$0] }
  }

  /// The palette index behind each account's colour (see `accountSwatches`).
  static func accountPaletteIndices(for names: [String]) -> [String: Int] {
    let slots = (0..<accountHueCount).filter { $0 != roseIndex }
    var taken = Set<Int>()
    var result: [String: Int] = [:]
    for name in Set(names).sorted() {
      let start = Int(stableHash(name) % UInt64(slots.count))
      let offset = (0..<slots.count).first { !taken.contains((start + $0) % slots.count) } ?? 0
      let slot = (start + offset) % slots.count
      taken.insert(slot)
      // More accounts than colours: start sharing again.
      if taken.count == slots.count { taken.removeAll() }
      result[name] = slots[slot]
    }
    return result
  }

  /// The palette's light and dark values, in order.
  static let paletteHex: [(light: UInt32, dark: UInt32)] = [
    (0x3E73E0, 0x6C9BFF), (0xCC6A12, 0xF59A4C), (0x289458, 0x5DCB8A), (0xA87C00, 0xE6B93F),
    (0x7C5CE0, 0xA98CF5), (0x118E98, 0x39BFC8), (0xD9487A, 0xF06C92), (0x6E7885, 0x95A0AE),
    (0xB04FA8, 0xDD8AD6), (0x8C5A3C, 0xC99A78),
  ]

  /// Accounts choose from the first eight, so a colour added at the end recolours none of them.
  private static let accountHueCount = 8

  /// The palette's slate, which stands for "no category".
  static let slateIndex = paletteHex.firstIndex { $0.light == 0x6E7885 } ?? 7

  /// The palette's rose, kept off account keys because it reads as a warning beside red figures.
  static let roseIndex = paletteHex.firstIndex { $0.light == 0xD9487A } ?? 6

  static func stableHash(_ key: String) -> UInt64 {
    // FNV-1a: stable across launches, unlike `Hasher`.
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for byte in key.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01B3
    }
    return hash
  }

  // MARK: Spacing, shape

  /// The 4-point spacing scale.
  public enum Space {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let xxxl: CGFloat = 32
  }

  public enum Radius {
    /// Chips, fields, small buttons.
    public static let control: CGFloat = 7
    /// Rows and list selection.
    public static let row: CGFloat = 8
    /// Grouped key-value boxes inside cards and the inspector.
    public static let group: CGFloat = 10
    /// Cards on the canvas.
    public static let card: CGFloat = 14
    /// Floating sidebar and sheets (concentric with the window corner).
    public static let panel: CGFloat = 16
    /// The 44 pt icon tile of empty states and the lock screen.
    public static let tile: CGFloat = 12
  }

  /// Standard row heights.
  public enum Metrics {
    public static let tableRow: CGFloat = 40
    public static let compactRow: CGFloat = 28
    public static let sidebarRow: CGFloat = 27
    public static let iconTile: CGFloat = 28
    public static let inspectorWidth: CGFloat = 320
    /// The widest a paragraph of explanation runs (about 80 characters).
    public static let readableWidth: CGFloat = 560
  }

  // MARK: Type

  /// The type scale. Every style is a system text style, so it follows the Mac's text size
  /// and display zoom (the accessibility guard forbids fixed point sizes). Money adds tabular
  /// figures (see `MoneyText`). The one exception is the hero figure: no system text style is
  /// large enough on macOS, so `MoneyText` scales `heroPointSize` with the Large Title style
  /// (`@ScaledMetric`) and builds the font here, the only file allowed a point size.
  public enum Typeface {
    /// The one hero figure on a screen, when nothing scales it (previews, fallbacks).
    public static let hero = Font.system(.largeTitle, weight: .semibold)
    /// The hero figure's size at the default text size.
    public static let heroPointSize: CGFloat = 48
    /// The hero figure's font for a size already scaled with the Mac's text size.
    public static func heroFigure(scaledSize: CGFloat) -> Font {
      Font.system(size: scaledSize, weight: .semibold)
    }
    /// Inspector headline figure.
    public static let figureLarge = Font.system(.title, weight: .semibold)
    /// Key figures in cards.
    public static let figure = Font.system(.title2, weight: .semibold)
    /// Welcome and empty-state titles.
    public static let display = Font.system(.largeTitle, weight: .bold)
    /// Screen titles.
    public static let screenTitle = Font.system(.title3, weight: .bold)
    /// Card and section titles.
    public static let cardTitle = Font.headline
    public static let body = Font.body
    public static let bodyEmphasis = Font.system(.body, weight: .medium)
    public static let secondary = Font.callout
    public static let caption = Font.subheadline
    public static let captionEmphasis = Font.system(.subheadline, weight: .semibold)
    /// Addresses, digests and the accessible table: body size, fixed pitch.
    public static let mono = Font.body.monospaced()
    /// The symbol in a badge.
    public static let badgeSymbol = Font.system(.caption2, weight: .semibold)
  }

  /// Tracking for figures by role: large figures tighten like SF Pro Display.
  static func figureTracking(for size: MoneyText.Size) -> CGFloat {
    switch size {
    case .hero: -1.4
    case .large: -0.5
    case .figure: -0.25
    case .row, .small, .caption: 0
    }
  }

  // MARK: Dynamic colour

  static func dynamic(
    light: UInt32, dark: UInt32, highContrastLight: UInt32? = nil, highContrastDark: UInt32? = nil,
    lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1,
    highContrastLightAlpha: CGFloat? = nil, highContrastDarkAlpha: CGFloat? = nil
  ) -> Color {
    Color(
      nsColor: NSColor(name: nil) { appearance in
        switch variant(of: appearance) {
        case .darkAqua?:
          return rgb(dark, alpha: darkAlpha)
        case .accessibilityHighContrastAqua?:
          return rgb(highContrastLight ?? light, alpha: highContrastLightAlpha ?? lightAlpha)
        case .accessibilityHighContrastDarkAqua?:
          return rgb(highContrastDark ?? dark, alpha: highContrastDarkAlpha ?? darkAlpha)
        default:
          return rgb(light, alpha: lightAlpha)
        }
      })
  }

  /// Tests set this to resolve the Increase Contrast values: AppKit doesn't hand out the
  /// high-contrast appearances by name (`NSAppearance(named:)` answers plain Aqua for them),
  /// only the system applies them when Increase Contrast is on.
  @TaskLocal static var resolvesIncreaseContrast = false

  /// Which of the four looks an appearance asks for.
  static func variant(of appearance: NSAppearance) -> NSAppearance.Name? {
    let match = appearance.bestMatch(from: [
      .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua,
    ])
    let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
    let isHighContrast =
      resolvesIncreaseContrast || match == .accessibilityHighContrastAqua
      || match == .accessibilityHighContrastDarkAqua
    switch (isDark, isHighContrast) {
    case (false, false): return .aqua
    case (true, false): return .darkAqua
    case (false, true): return .accessibilityHighContrastAqua
    case (true, true): return .accessibilityHighContrastDarkAqua
    }
  }

  static func rgb(_ hex: UInt32, alpha: CGFloat) -> NSColor {
    NSColor(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
  }
}

extension LedgerCategoryColours {
  init(categories: [LedgerCategory], splits: Set<Set<String>>) {
    self.init(
      categories: categories, splits: splits, count: LedgerTheme.keyHues.count,
      start: LedgerTheme.hueSlot(for:))
  }

  /// The colour of a category by its name or its full label. Nil is an entry without one: green
  /// for money in, otherwise slate.
  func swatch(for category: String?, isMoneyIn: Bool = false) -> LedgerTheme.Swatch {
    switch role(of: category, isMoneyIn: isMoneyIn) {
    case .spending(let slot): LedgerTheme.palette[LedgerTheme.keyHues[slot]]
    case .moneyIn: LedgerTheme.moneyInSwatch
    case .neutral: LedgerTheme.neutralSwatch
    }
  }

  func color(for name: String) -> Color { swatch(for: name).color }
}

extension EnvironmentValues {
  /// The open ledger's category colours, set by the root view.
  @Entry var ledgerCategoryColours = LedgerCategoryColours()
}
