import Foundation
import SwiftUI

/// What the About screen says about the app: its links and its version.
enum LedgerAbout {
  /// One row that opens a web page in the person's browser. The app itself connects to nothing here.
  struct WebLink: Identifiable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let address: String
    /// Index into `LedgerTheme.palette`.
    let colour: Int
  }

  static let repository = "https://github.com/praxstack/ledger-atlas"

  static let contact: [WebLink] = [
    WebLink(
      id: "github", title: "GitHub", detail: "praxstack",
      symbol: "chevron.left.forwardslash.chevron.right", address: "https://github.com/praxstack", colour: 7),
    WebLink(
      id: "x", title: "X", detail: "@0xPraxLannister",
      symbol: "at", address: "https://x.com/0xPraxLannister", colour: 0),
    WebLink(
      id: "linkedin", title: "LinkedIn", detail: "prakharshekhar",
      symbol: "person.crop.square", address: "https://www.linkedin.com/in/prakharshekhar/", colour: 5),
    WebLink(
      id: "website", title: "Website", detail: "prax-portfolio-one.vercel.app",
      symbol: "globe", address: "https://prax-portfolio-one.vercel.app/", colour: 4),
    WebLink(
      id: "report", title: "Report a problem or suggest an idea",
      detail: "Opens a GitHub issue. Issues are public, so leave out amounts and backups.",
      symbol: "exclamationmark.bubble", address: "\(repository)/issues/new", colour: 1),
  ]

  static let app: [WebLink] = [
    WebLink(
      id: "licence", title: "Licence", detail: "GPL-3.0. Free to use, share and change. No warranty.",
      symbol: "doc.text", address: "\(repository)/blob/main/LICENSE", colour: 4),
    WebLink(
      id: "source", title: "Source code", detail: "praxstack/ledger-atlas",
      symbol: "curlybraces", address: repository, colour: 3),
  ]

  /// "Version 1.0.0 (build 7)" from the app's Info.plist. Anything but the packaged app (a test
  /// run, `swift run`) has no version of its own and says so, rather than showing its host's.
  static func versionLine(bundleIdentifier: String?, info: [String: Any]) -> String {
    guard bundleIdentifier == "com.praxstack.ledgeratlas",
      let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty
    else { return "Development build" }
    guard let build = info["CFBundleVersion"] as? String, !build.isEmpty else {
      return "Version \(version)"
    }
    return "Version \(version) (build \(build))"
  }

  static var currentVersionLine: String {
    versionLine(bundleIdentifier: Bundle.main.bundleIdentifier, info: Bundle.main.infoDictionary ?? [:])
  }
}

/// "Made with ♥ by Prax". The heart is a symbol in the palette's rose, so it follows light, dark
/// and Increase Contrast; the text takes its font and colour from where it is used.
struct LedgerMakerCredit: View {
  static let spoken = "Made with love by Prax"

  var body: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      Text("Made with")
      Image(systemName: "heart.fill")
        .imageScale(.small)
        .foregroundStyle(LedgerTheme.palette[LedgerTheme.roseIndex].color)
      Text("by Prax")
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.spoken)
  }
}

/// The About screen: who makes Ledger Atlas, how to get in touch, the version and the licence.
/// It needs no ledger, so it shows in every state except locked.
struct AboutSurface: View {
  /// Why the ledger didn't open or upgrade, when that is why none is open.
  var ledgerFailure: String?

  var body: some View {
    LedgerCardColumn(maxWidth: 640) {
      header
      if let ledgerFailure {
        LedgerStatusLine(failure: ledgerFailure).textSelection(.enabled)
      }
      card("Contact", LedgerAbout.contact)
      card("This app", LedgerAbout.app)
      Text("Links open in your browser. © 2026 Prax.")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
    }
    .navigationTitle(AppDestination.about.sidebarTitle)
  }

  private var header: some View {
    HStack(spacing: LedgerTheme.Space.xl) {
      LedgerAtlasMark(size: 88)
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
        Text("Ledger Atlas")
          .font(LedgerTheme.Typeface.display)
          .foregroundStyle(LedgerTheme.ink)
          .accessibilityAddTraits(.isHeader)
        Text(LedgerAbout.currentVersionLine)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .textSelection(.enabled)
        Text("Your money, on your Mac. Every amount exact, nothing uploaded.")
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, LedgerTheme.Space.xs)
        LedgerMakerCredit()
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
          // Here only: in the sidebar the credit is a button's label.
          .accessibilityAddTraits(.isStaticText)
      }
    }
    .padding(.vertical, LedgerTheme.Space.s)
  }

  private func card(_ title: String, _ links: [LedgerAbout.WebLink]) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      LedgerCardHeader(title)
      VStack(spacing: 0) {
        ForEach(links) { link in
          if link.id != links.first?.id { LedgerRowDivider() }
          AboutLinkRow(link: link)
        }
      }
    }
    .ledgerCard()
  }
}

/// A row that opens one web page: tile, name, detail and an arrow that says it leaves the app.
private struct AboutLinkRow: View {
  let link: LedgerAbout.WebLink
  @Environment(\.openURL) private var openURL

  var body: some View {
    Button {
      if let url = URL(string: link.address) { openURL(url) }
    } label: {
      LedgerRow(link.title, detail: link.detail) {
        LedgerIconTile(.symbol(link.symbol), swatch: LedgerTheme.palette[link.colour])
      } trailing: {
        Image(systemName: "arrow.up.right")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
      .padding(.vertical, LedgerTheme.Space.xs)
    }
    .buttonStyle(.plain)
    .ledgerHoverHighlight(outset: LedgerTheme.Space.s)
    .accessibilityLabel("\(link.title), \(link.detail)")
    .accessibilityHint("Opens in your browser.")
    .help(link.address)
  }
}
