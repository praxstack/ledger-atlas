import AppKit
import ImageIO
import PDFKit
import SwiftUI

/// The receipt itself: the photo, or the first page of the PDF. It is scaled down off the main
/// thread, because a phone photo can be 25 MB. While amounts are hidden the picture isn't read or
/// drawn at all: its total and prices can't be masked.
struct ReceiptPreview: View {
  let receiptID: String
  let isPDF: Bool
  let load: () -> Data?
  @Environment(\.ledgerFormatter) private var formatter
  @State private var picture: Picture = .loading

  /// What decides the picture: another receipt, or amounts being hidden or shown.
  private struct Request: Hashable {
    let receiptID: String
    let isHidden: Bool
  }

  private enum Picture {
    case loading
    case ready(NSImage, pages: Int)
    case unreadable
    case hidden
  }

  static let hiddenText = "The receipt is hidden while amounts are hidden."

  /// Large enough to read a till receipt at the card's width on a Retina screen.
  nonisolated static let maximumPixels = 1_600

  var body: some View {
    Group {
      switch formatter.hidesAmounts ? Picture.hidden : picture {
      case .hidden:
        LedgerStatusLine(status: Self.hiddenText)
      case .loading:
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
      case .ready(let image, let pages):
        VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
          Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: 360)
            .accessibilityLabel(isPDF ? "First page of the receipt" : "Photo of the receipt")
          if pages > 1 {
            LedgerFormNote("Page 1 of \(pages)")
          }
        }
      case .unreadable:
        LedgerStatusLine(status: "This file can't be shown here. It is still kept in the ledger.")
      }
    }
    .padding(LedgerTheme.Space.s)
    .background(LedgerTheme.recessed, in: .rect(cornerRadius: LedgerTheme.Radius.group))
    .task(id: Request(receiptID: receiptID, isHidden: formatter.hidesAmounts)) {
      guard !formatter.hidesAmounts else {
        picture = .hidden
        return
      }
      picture = .loading
      guard let data = load() else {
        picture = .unreadable
        return
      }
      let isPDF = isPDF
      let drawn = await Task.detached(priority: .userInitiated) {
        Self.draw(data, isPDF: isPDF)
      }.value
      guard !Task.isCancelled else { return }
      if let drawn {
        picture = .ready(NSImage(cgImage: drawn.image, size: .zero), pages: drawn.pages)
      } else {
        picture = .unreadable
      }
    }
  }

  struct Drawn: @unchecked Sendable {
    let image: CGImage
    let pages: Int
  }

  /// The picture at a size worth keeping in memory, turned the way it was taken.
  nonisolated static func draw(_ data: Data, isPDF: Bool) -> Drawn? {
    if isPDF {
      guard let document = PDFDocument(data: data), let page = document.page(at: 0) else { return nil }
      let bounds = page.bounds(for: .cropBox)
      guard bounds.width > 0, bounds.height > 0 else { return nil }
      let scale = CGFloat(maximumPixels) / max(bounds.width, bounds.height)
      let picture = page.thumbnail(
        of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .cropBox)
      guard let image = picture.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        return nil
      }
      return Drawn(image: image, pages: document.pageCount)
    }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
        ] as CFDictionary)
    else { return nil }
    return Drawn(image: image, pages: 1)
  }
}
