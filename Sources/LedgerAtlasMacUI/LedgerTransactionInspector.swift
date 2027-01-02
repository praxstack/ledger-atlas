import LedgerCore
import SwiftUI
import UniformTypeIdentifiers

/// Details of the selected transaction, beside the list: the amount, what and where, when,
/// notes and tags, and where the entry came from.
struct LedgerTransactionInspector: View {
  @Environment(\.ledgerCategoryColours) private var colours
  let entry: LedgerBrowseEntry?
  /// The selected split purchase, shown whole with its lines when no entry is selected.
  var purchase: LedgerSplitPurchase? = nil
  let accountNames: [String: String]
  let categoryNames: [String: String]
  let tagNames: [String: String]
  /// Opens the entry's edit form; nil while the ledger is read-only.
  var edit: ((String) -> Void)? = nil
  var editSplit: ((LedgerSplitPurchase) -> Void)? = nil
  /// The refunds of the entry or split purchase, or the purchase the entry refunds.
  var related: [LedgerBrowseEntry] = []
  /// Shows a related entry in the list.
  var show: ((String) -> Void)? = nil
  var suggestion: Suggestion? = nil
  var twin: Twin? = nil

  /// A category for an entry without one, from the person's own entries.
  struct Suggestion {
    let category: String
    /// How many entries with this name are filed there.
    let count: Int
    /// Nil while the ledger is read-only.
    let accept: (() -> Void)?
  }

  /// Another entry that may be the same payment.
  struct Twin {
    let entry: LedgerBrowseEntry
    let isListed: Bool
    let keepBoth: (() -> Void)?
    /// Deletes the entry on show, not the other. Nil while the ledger is read-only.
    let delete: (() -> Void)?
  }

  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerAttachReceipt) private var attachReceipt

  var body: some View {
    ScrollView {
      if let entry {
        details(entry)
          .padding(LedgerTheme.Space.xl)
      } else if let purchase {
        details(purchase)
          .padding(LedgerTheme.Space.xl)
      } else {
        VStack(spacing: LedgerTheme.Space.s) {
          Image(systemName: "sidebar.trailing")
            .font(LedgerTheme.Typeface.figure)
            .foregroundStyle(LedgerTheme.inkTertiary)
            .accessibilityHidden(true)
          Text("Select a transaction to see its details.")
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkTertiary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, LedgerTheme.Space.xxxl * 2)
        .padding(.horizontal, LedgerTheme.Space.xl)
      }
    }
    .background(LedgerTheme.recessed)
  }

  private func details(_ entry: LedgerBrowseEntry) -> some View {
    let signed = LedgerBrowseList.signedAmount(entry)
    let words = TransactionPresentation(
      entry, accountNames: accountNames, categoryNames: categoryNames, tagNames: tagNames,
      formatter: formatter)
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        // What it was, with the same tile its row has; then the amount, the one figure this
        // panel exists for.
        HStack(spacing: LedgerTheme.Space.m) {
          LedgerIconTile(
            .symbol(LedgerCategorySymbol.name(for: words.category, kind: entry.reportKind)),
            swatch: colours.swatch(for: words.colourKey), size: 36)
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
            Text(words.name)
              .font(LedgerTheme.Typeface.cardTitle)
              .foregroundStyle(LedgerTheme.ink)
              .strikethrough(entry.lifecycle == .tombstoned)
              .lineLimit(2)
            Text(
              [words.kind, words.category == words.name ? nil : words.category]
                .compactMap { $0 }.joined(separator: " · "))
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
          }
        }
        ViewThatFits(in: .horizontal) {
          MoneyText(signed.amount, size: .hero, sign: signed.sign)
          MoneyText(signed.amount, size: .large, sign: signed.sign)
        }
        if entry.lifecycle == .tombstoned {
          Label("Deleted. Kept in history, left out of totals. Restore brings it back.", systemImage: "xmark.circle")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.negative)
        }
      }
      .accessibilityElement(children: .combine)

      if let twin { repeatQuestion(twin) }
      if let suggestion { categoryQuestion(suggestion) }

      VStack(spacing: 0) {
        row("Date", formatter.date(entry.occurredAt.date, style: .full))
        Divider().overlay(LedgerTheme.hairlineSoft)
        row(
          "Time", words.time)
        Divider().overlay(LedgerTheme.hairlineSoft)
        row(entry.accountIDs.count > 1 ? "Accounts" : "Account", words.account)
        if let category = words.category {
          Divider().overlay(LedgerTheme.hairlineSoft)
          row("Category", category)
        }
        if !words.tags.isEmpty {
          Divider().overlay(LedgerTheme.hairlineSoft)
          row("Tags", words.tags.joined(separator: " "))
        }
        if !words.labels.isEmpty {
          Divider().overlay(LedgerTheme.hairlineSoft)
          row("Labels", words.labels.joined(separator: ", "))
        }
        if let conversion = formatter.conversion(of: entry) {
          Divider().overlay(LedgerTheme.hairlineSoft)
          row("Conversion", conversion)
        }
      }
      .ledgerGroupBox()

      if !related.isEmpty { relatedEntries(entry.isRefund ? "Refund of" : "Refunded") }

      if let edit, entry.lifecycle == .active {
        Button("Edit…") { edit(entry.id) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityLabel("Edit this transaction")
      }

      if let note = entry.note, !note.isEmpty { noteText(formatter.figure(note)) }

      if let attachReceipt, entry.lifecycle == .active {
        InspectorReceiptDrop { attachReceipt($0, entry.id) }
          // A fresh zone per entry, so one entry's result never shows under another.
          .id(entry.id)
      }

      Label(provenance(entry), systemImage: entry.revision > 1 ? "pencil" : "checkmark.seal")
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
        .padding(LedgerTheme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LedgerTheme.accentSoft, in: .rect(cornerRadius: LedgerTheme.Radius.group))
    }
  }

  private func repeatQuestion(_ twin: Twin) -> some View {
    question("Entered twice?", "The same amount, account and day as this entry:") {
      relatedRow(twin.entry, opens: twin.isListed)
        .ledgerGroupBox()
      HStack(spacing: LedgerTheme.Space.s) {
        if let keepBoth = twin.keepBoth {
          Button("Keep Both", action: keepBoth)
            .help("They are two payments. You won't be asked again.")
        }
        if let delete = twin.delete { Button("Delete This One", action: delete) }
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
    }
  }

  private func categoryQuestion(_ suggestion: Suggestion) -> some View {
    question(
      "\(suggestion.category)?",
      "You filed \(suggestion.count) others with this name there."
    ) {
      if let accept = suggestion.accept {
        Button("File under \(suggestion.category)", action: accept)
          .buttonStyle(LedgerSecondaryButtonStyle())
      }
    }
  }

  /// Something the app noticed and only the person can answer.
  private func question(
    _ title: String, _ text: String, @ViewBuilder answers: () -> some View
  ) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      Text(title)
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Text(text)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
      answers()
    }
    .padding(LedgerTheme.Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(LedgerTheme.accentSoft, in: .rect(cornerRadius: LedgerTheme.Radius.group))
  }

  /// A purchase and its refunds, each a press away from the other.
  private func relatedEntries(_ title: String) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
      Text(title)
        .font(LedgerTheme.Typeface.captionEmphasis)
        .foregroundStyle(LedgerTheme.inkSecondary)
        .accessibilityAddTraits(.isHeader)
      VStack(spacing: 0) {
        ForEach(related) { other in
          if other.id != related.first?.id { Divider().overlay(LedgerTheme.hairlineSoft) }
          relatedRow(other)
        }
      }
      .ledgerGroupBox()
    }
  }

  /// - Parameter opens: false for an entry the list doesn't have, which can only be read.
  @ViewBuilder private func relatedRow(_ other: LedgerBrowseEntry, opens: Bool = true) -> some View {
    if opens {
      Button {
        show?(other.id)
      } label: {
        relatedLabel(other, opens: true)
      }
      .buttonStyle(.plain)
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.group)
      .accessibilityHint("Shows it in the list.")
    } else {
      relatedLabel(other, opens: false)
        .accessibilityElement(children: .combine)
    }
  }

  private func relatedLabel(_ other: LedgerBrowseEntry, opens: Bool) -> some View {
    let signed = LedgerBrowseList.signedAmount(other)
    let name = TransactionPresentation(
      other, accountNames: accountNames, categoryNames: categoryNames, tagNames: tagNames,
      formatter: formatter
    ).name
    return HStack(spacing: LedgerTheme.Space.s) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(name)
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.ink)
        Text(formatter.date(other.occurredAt.date))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      .lineLimit(1)
      Spacer(minLength: LedgerTheme.Space.s)
      MoneyText(signed.amount, size: .small, sign: signed.sign)
      if opens {
        Image(systemName: "chevron.right")
          .font(LedgerTheme.Typeface.captionEmphasis)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .accessibilityHidden(true)
      }
    }
    .padding(.horizontal, LedgerTheme.Space.m)
    .padding(.vertical, LedgerTheme.Space.s)
    .contentShape(.rect)
  }

  /// How a split payment divides over its categories: one bar, a stretch of colour per part. The
  /// parts under it say the same in words and figures.
  private func splitBar(_ purchase: LedgerSplitPurchase) -> some View {
    let shares = purchase.lines.map { max(0, OverviewModel.double($0.amount.amount)) }
    return GeometryReader { proxy in
      let widths = TransactionPresentation.barWidths(
        shares, in: proxy.size.width, gap: LedgerTheme.Space.xxs)
      HStack(spacing: LedgerTheme.Space.xxs) {
        ForEach(Array(purchase.lines.enumerated()), id: \.element.id) { index, line in
          colours.color(for: categoryNames[line.categoryID] ?? "Category")
            .frame(width: CGFloat(widths[index]))
        }
      }
      .clipShape(.capsule)
    }
    .frame(height: 8)
    .accessibilityHidden(true)
  }

  private func details(_ purchase: LedgerSplitPurchase) -> some View {
    let spent = SplitPurchaseRow.spent(purchase)
    let when = purchase.occurredAt.localDateTime
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        HStack(spacing: LedgerTheme.Space.m) {
          LedgerIconTile(
            .symbol(SplitPurchaseRow.symbol), swatch: LedgerTheme.swatch(for: SplitPurchaseRow.kindName),
            size: 36)
          VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
            Text(SplitPurchaseRow.title(purchase, formatter: formatter))
              .font(LedgerTheme.Typeface.cardTitle)
              .foregroundStyle(LedgerTheme.ink)
              .lineLimit(2)
            Text("\(SplitPurchaseRow.kindName), \(ledgerCount(purchase.lines.count, "part", "parts"))")
              .font(LedgerTheme.Typeface.caption)
              .foregroundStyle(LedgerTheme.inkSecondary)
          }
        }
        ViewThatFits(in: .horizontal) {
          MoneyText(spent, size: .hero, sign: .always)
          MoneyText(spent, size: .large, sign: .always)
        }
      }
      .accessibilityElement(children: .combine)

      splitBar(purchase)
      VStack(spacing: 0) {
        ForEach(purchase.lines, id: \.id) { line in
          if line.id != purchase.lines.first?.id { Divider().overlay(LedgerTheme.hairlineSoft) }
          SplitLineRow(line: line, categoryNames: categoryNames, isStacked: true)
            .padding(.horizontal, LedgerTheme.Space.m)
            .padding(.vertical, LedgerTheme.Space.s)
        }
      }
      .ledgerGroupBox()

      VStack(spacing: 0) {
        row("Date", formatter.date(when.date, style: .full))
        Divider().overlay(LedgerTheme.hairlineSoft)
        row("Time", String(format: "%02d:%02d", when.hour, when.minute))
        Divider().overlay(LedgerTheme.hairlineSoft)
        row("Account", accountNames[purchase.accountID] ?? "")
      }
      .ledgerGroupBox()

      if !related.isEmpty { relatedEntries("Refunded") }

      if let editSplit {
        Button("Edit split…") { editSplit(purchase) }
          .buttonStyle(LedgerSecondaryButtonStyle())
      }

      if let note = purchase.note, !note.isEmpty { noteText(formatter.figure(note)) }
    }
  }

  private func noteText(_ note: String) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.xs) {
      Text("Note").font(LedgerTheme.Typeface.captionEmphasis).foregroundStyle(LedgerTheme.inkSecondary)
      Text(note)
        .font(LedgerTheme.Typeface.body)
        .foregroundStyle(LedgerTheme.ink)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func row(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.m) {
      Text(label)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
        .frame(width: 76, alignment: .leading)
      Text(value.isEmpty ? "None" : value)
        .font(LedgerTheme.Typeface.secondary)
        .foregroundStyle(LedgerTheme.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
    .padding(.horizontal, LedgerTheme.Space.m)
    .padding(.vertical, LedgerTheme.Space.s)
    .accessibilityElement(children: .combine)
  }

  private func provenance(_ entry: LedgerBrowseEntry) -> String {
    entry.revision > 1
      ? "Edited. This is revision \(entry.revision); earlier versions stay in the history."
      : "Unchanged since it was recorded or imported."
  }
}

extension EnvironmentValues {
  /// Keeps a file as a receipt linked to a transaction and says what happened. Nil while the
  /// ledger is read-only, which hides the inspector's drop zone.
  @Entry var ledgerAttachReceipt: LedgerReceiptAttacher?
}

/// A value rather than a closure, so views that read it update only when it really changes.
struct LedgerReceiptAttacher: Equatable {
  let journey: LedgerJourney
  let formatter: LedgerDisplayFormatter

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.journey === rhs.journey && lhs.formatter.hidesAmounts == rhs.formatter.hidesAmounts
      && lhs.formatter.locale == rhs.formatter.locale
  }

  @MainActor func callAsFunction(_ source: URL, _ transactionID: String) -> String {
    ReceiptSurface.add(
      source, linkedTo: transactionID, journey: journey, formatter: formatter
    ).message
  }
}

/// Drop a receipt on the entry it belongs to. The button does the same for the keyboard and
/// VoiceOver.
private struct InspectorReceiptDrop: View {
  let attach: @MainActor (URL) -> String
  @State private var isTargeted = false
  @State private var isChoosing = false
  @State private var message: String?

  var body: some View {
    VStack(spacing: LedgerTheme.Space.xs) {
      Button {
        isChoosing = true
      } label: {
        VStack(spacing: LedgerTheme.Space.xs) {
          Image(systemName: "receipt").font(LedgerTheme.Typeface.cardTitle)
          Text("Drop a receipt here, or choose a file")
            .font(LedgerTheme.Typeface.caption)
            .multilineTextAlignment(.center)
        }
        .foregroundStyle(isTargeted ? LedgerTheme.accent : LedgerTheme.inkSecondary)
        .frame(maxWidth: .infinity, minHeight: 72)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .ledgerHoverHighlight(radius: LedgerTheme.Radius.group)
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.group)
          .strokeBorder(
            isTargeted ? LedgerTheme.accent : LedgerTheme.hairline,
            style: StrokeStyle(lineWidth: isTargeted ? 2 : 1, dash: [5, 4]))
          .allowsHitTesting(false)
      }
      .accessibilityLabel("Attach a receipt")
      .accessibilityHint("Chooses a photo or PDF and links it to this transaction.")
      if let message { LedgerStatusLine(status: message) }
    }
    .dropDestination(for: URL.self) { files, _ in
      guard let file = files.first else { return false }
      message = attach(file)
      return true
    } isTargeted: {
      isTargeted = $0
    }
    .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.jpeg, .png, .heic, .pdf]) { result in
      if case .success(let file) = result { message = attach(file) }
    }
  }
}
