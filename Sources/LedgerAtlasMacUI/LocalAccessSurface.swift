import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import LedgerWeb
import SwiftUI

/// The Phone & iPad screen: starts and stops the read-only web view of the open ledger
/// (ADR 0013) and shows the pairing address and its QR code.
struct LocalAccessSurface: View {
  let ledgerURL: URL?
  let portal: LedgerPortalController
  let pages: LedgerWebPageSource
  @State private var scope: LedgerWebPortalScope = .homeNetwork
  @State private var message: String?
  @State private var isStarting = false

  var body: some View {
    LedgerCardColumn(maxWidth: 640) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        // The window title already names the screen; no second large title in the content.
        LedgerCardHeader("Read-only view") { statusLabel }
        Text(Self.explanation)
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .frame(maxWidth: 560, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        if let portalURL = portal.url {
          running(portalURL)
        } else {
          stopped
        }
        if let message { LedgerStatusLine(status: message) }
      }
      .ledgerCard()
    }
    .navigationTitle(AppDestination.localAccess.sidebarTitle)
  }

  static let explanation =
    "See your balances, entries and insights on your phone or iPad. Your Mac serves the page itself over your home Wi-Fi; nothing goes to the internet, and nothing can be changed from it. It stops when Ledger Atlas locks, the Mac sleeps or changes network, another ledger opens, or after 15 minutes with no visits."

  static let homeNetworkCaution =
    "Use this on your own home Wi-Fi, not on public or office Wi-Fi. The page is not encrypted on the network, and anyone who gets the pairing link can read your ledger while the view is on."

  private var stopped: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      // The label is drawn here, as on every other screen; the picker only speaks it (#256).
      HStack(spacing: LedgerTheme.Space.s) {
        Text("Who can open it")
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
          .accessibilityHidden(true)
        Picker("Who can open it", selection: $scope) {
          ForEach(LedgerWebPortalScope.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel("Who can open it")
      }
      if scope == .homeNetwork {
        // Not a `Label`: a list lines its labels' icons up across rows, which a wrapped one fights.
        HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
          Image(systemName: "wifi.exclamationmark").accessibilityHidden(true)
          Text(Self.homeNetworkCaution).fixedSize(horizontal: false, vertical: true)
        }
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
      }
      // The card's header already says Stopped; this line is only for a stop nobody asked for.
      if let reason = portal.lastStopReason, reason != .requested {
        LedgerStatusLine(status: Self.stoppedText(reason))
      }
      Button(isStarting ? "Starting…" : Self.startTitle) { start() }
        .buttonStyle(LedgerPrimaryButtonStyle())
        .disabled(isStarting || ledgerURL == nil)
      if ledgerURL == nil {
        Text("Open a ledger first.")
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
      }
    }
  }

  static let startTitle = "Start phone & iPad view"

  private func running(_ portalURL: URL) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      HStack(alignment: .top, spacing: LedgerTheme.Space.l) {
        if let code = Self.qrImage(for: portalURL) {
          Image(nsImage: code)
            .interpolation(.none)
            .resizable()
            .frame(width: 168, height: 168)
            .padding(LedgerTheme.Space.s)
            .background(Color.white, in: .rect(cornerRadius: LedgerTheme.Radius.row))
            .accessibilityLabel("QR code of the pairing link")
        }
        VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
          HStack(spacing: LedgerTheme.Space.s) {
            LedgerIconTile(
              .symbol("iphone"), swatch: LedgerTheme.Swatch(color: LedgerTheme.positive, soft: LedgerTheme.fieldFill))
            Text("View running").font(LedgerTheme.Typeface.cardTitle).foregroundStyle(LedgerTheme.ink)
            LedgerBadge("Read-only", systemImage: "eye", tint: LedgerTheme.positive)
          }
          .accessibilityElement(children: .combine)
          Text(portal.scope == .thisMac
            ? "Open this link in a browser on this Mac."
            : "Scan the code with your phone or iPad camera, or send it the link. The device must be on the same Wi-Fi as this Mac. Each code pairs one device, then a new one appears for the next.")
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Text(portalURL.absoluteString)
        .font(LedgerTheme.Typeface.mono)
        .foregroundStyle(LedgerTheme.ink)
        .textSelection(.enabled)
        .padding(.horizontal, LedgerTheme.Space.m)
        .padding(.vertical, LedgerTheme.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.row))
        .accessibilityLabel("Pairing link")
      HStack(spacing: LedgerTheme.Space.s) {
        Button("Copy link") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(portalURL.absoluteString, forType: .string)
          message = "Link copied."
        }
        .buttonStyle(LedgerPrimaryButtonStyle())
        Button("Stop view", role: .destructive) {
          portal.stop()
          message = "View stopped. Paired devices can no longer open it."
        }
        .buttonStyle(LedgerSecondaryButtonStyle())
      }
    }
  }

  /// A dot and one word, so the state reads at a glance and never by colour alone.
  private var statusLabel: some View {
    let running = portal.url != nil
    return HStack(spacing: LedgerTheme.Space.xs) {
      Image(systemName: "circle.fill")
        .font(LedgerTheme.Typeface.caption)
        .imageScale(.small)
        .foregroundStyle(running ? LedgerTheme.positive : LedgerTheme.inkTertiary)
        .accessibilityHidden(true)
      Text(running ? "Running" : "Stopped")
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(running ? "View running" : "View stopped")
  }

  private func start() {
    isStarting = true
    message = nil
    let chosen = scope
    Task {
      do {
        _ = try await portal.start(scope: chosen, ledger: ledgerURL, pages: pages)
      } catch LedgerWebPortal.Error.noHomeNetwork {
        message = "This Mac isn't on a home Wi-Fi or Ethernet network. Join one, or choose This Mac only."
      } catch LedgerPortalController.Error.locked {
        message = "Unlock Ledger Atlas to start the view."
      } catch LedgerPortalController.Error.ledgerChanged {
        message = "A different ledger opened while the view was starting. Start it again."
      } catch {
        message = "The view could not start."
      }
      isStarting = false
    }
  }

  static func stoppedText(_ reason: LedgerPortalController.StopReason?) -> String {
    switch reason {
    case .locked: "View stopped because Ledger Atlas locked."
    case .ledgerChanged: "View stopped because a different ledger opened."
    case .stoppedByPortal: "View stopped after sleep, a network change, or 15 minutes with no visits."
    case .requested, nil: "View is stopped."
    }
  }

  /// The pairing link as a QR code a phone camera can read, drawn with square pixels.
  static func qrImage(for url: URL) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(url.absoluteString.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
      return nil
    }
    let representation = NSCIImageRep(ciImage: output)
    let image = NSImage(size: representation.size)
    image.addRepresentation(representation)
    return image
  }
}
