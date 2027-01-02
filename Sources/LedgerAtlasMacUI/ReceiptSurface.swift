import AppKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

/// Receipts kept inside the open ledger. Text recognition runs on this Mac and only fills in
/// suggestions; a transaction is recorded only when the person confirms the expense form.
struct ReceiptSurface: View {
  let journey: LedgerJourney
  @Environment(\.ledgerFormatter) private var formatter

  @State private var receipts: [LedgerReceiptAttachment] = []
  @State private var selectedID: String?
  @State private var draft: ReceiptOCRDraft?
  @State private var linkTarget: String?
  @State private var linkSearch = ""
  /// Built once per ledger change, so a large ledger isn't re-listed on every redraw. Nil until
  /// it is built the first time.
  @State private var entries: ReceiptEntries?
  @State private var amount = ""
  @State private var accountID = ""
  @State private var categoryID: String?
  @State private var note = ""
  /// The day on the receipt; today until the person changes it (#286).
  @State private var day = EntryDateField.today()
  @State private var submissionID = UUID().uuidString
  @State private var status: String?
  @State private var isWorking = false
  @State private var receiptToRemove: LedgerReceiptAttachment?
  @State private var isDropTarget = false
  /// Receipts an earlier version removed but left in the file.
  @State private var leftover: (count: Int, byteCount: Int) = (0, 0)
  @State private var asksToErase = false

  private var selected: LedgerReceiptAttachment? {
    receipts.first { $0.id == selectedID }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if receipts.isEmpty {
        emptyState
      } else {
        // The window title already names the screen; no second large title in the content.
        HStack(spacing: LedgerTheme.Space.m) {
          Text(ledgerCount(receipts.count, "receipt", "receipts"))
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkTertiary)
          Spacer(minLength: LedgerTheme.Space.s)
          progress
          if journey.isEditing {
            Button("Add receipt…", action: chooseReceipt)
              .buttonStyle(LedgerPrimaryButtonStyle())
              .disabled(isWorking)
              .accessibilityLabel("Add receipt")
          }
        }
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.vertical, LedgerTheme.Space.m)
        HStack(alignment: .top, spacing: LedgerTheme.Space.l) {
          receiptList.frame(minWidth: 220, maxWidth: 300)
          if let selected {
            ScrollView {
              detail(for: selected).ledgerCard()
            }
          } else {
            LedgerEmptyState(
              "Choose a receipt", systemImage: "doc.text.viewfinder",
              message: "Pick one from the list to see it and the transaction it belongs to.")
          }
        }
        .padding(.horizontal, LedgerTheme.Space.l)
      }
      if let status {
        LedgerActionBar { LedgerStatusLine(status: status) }
          .padding(.top, LedgerTheme.Space.l)
      }
      if leftover.count > 0 {
        HStack(spacing: LedgerTheme.Space.s) {
          Text(Self.leftoverText(leftover))
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
          Button("Erase…") {
            if !journey.isEditing { try? journey.performBeginEditing() }
            asksToErase = journey.isEditing
          }
          .buttonStyle(LedgerLinkButtonStyle())
          .accessibilityLabel("Erase removed receipts")
        }
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.top, LedgerTheme.Space.m)
      }
      // Privacy notes sit quietly at the foot, after the thing people came to do.
      Text(Self.privacyNote)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkTertiary)
        // No fixedSize here: this screen doesn't scroll, and a fixed-height paragraph asked for
        // its size at a narrow width made the window taller than the screen.
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.vertical, LedgerTheme.Space.m)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    // The whole screen takes a dropped file, with or without receipts in it already.
    .dropDestination(for: URL.self) { files, _ in
      guard journey.isEditing, let file = files.first else { return false }
      add(file)
      return true
    } isTargeted: {
      isDropTarget = $0 && journey.isEditing
    }
    .ledgerCanvas()
    .ledgerEditToolbar(
      "receipts", isShown: !journey.isEditing && journey.snapshot != nil && !receipts.isEmpty,
      begin: { try? journey.performBeginEditing() })
    .navigationTitle("Receipts")
    // Removing a receipt can't be undone, so it asks first (#202).
    .confirmationDialog(
      "Remove this receipt?",
      isPresented: Binding(
        get: { receiptToRemove != nil }, set: { if !$0 { receiptToRemove = nil } }),
      presenting: receiptToRemove
    ) { receipt in
      Button("Remove receipt", role: .destructive) { remove(receipt) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text(
        "The file is erased from this ledger. Entries already made from it stay, and earlier backups still have it."
      )
    }
    .confirmationDialog("Erase removed receipts?", isPresented: $asksToErase) {
      Button("Erase", role: .destructive, action: eraseLeftover)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "\(Self.leftoverText(leftover)) They were removed before, but their files stayed in this ledger. Earlier backups still have them."
      )
    }
    .task(id: journey.snapshotGeneration) { reload() }
    .task(
      id: EntriesKey(
        generation: journey.snapshotGeneration, hidesAmounts: formatter.hidesAmounts,
        locale: formatter.locale)
    ) { await loadEntries() }
  }

  static let privacyNote =
    "Receipts live inside the open ledger, so backups carry them. Where a photo was taken is removed when you add it. Text recognition runs on this Mac and only suggests values; nothing is saved until you confirm."

  /// "2 removed receipts still take up 3.1 MB."
  static func leftoverText(_ leftover: (count: Int, byteCount: Int)) -> String {
    let size = ByteCountFormatter.string(
      fromByteCount: Int64(leftover.byteCount), countStyle: .file)
    return leftover.count == 1
      ? "1 removed receipt still takes up \(size)."
      : "\(leftover.count) removed receipts still take up \(size)."
  }

  private func eraseLeftover() {
    do {
      try journey.eraseRemovedReceipts()
      status = "The removed receipts are erased."
    } catch {
      status = LedgerJourney.failureMessage(
        for: error, otherwise: "The removed receipts could not be erased. Nothing was changed.")
    }
    reload()
  }

  @ViewBuilder private var progress: some View {
    if isWorking {
      ProgressView("Processing receipt…")
        .controlSize(.small)
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(LedgerTheme.inkSecondary)
    }
  }

  /// A drop-zone style empty state inside a List, so the screen still reads as rows to
  /// VoiceOver and the accessibility checks.
  private var emptyState: some View {
    List {
      LedgerEmptyState(
        "No receipts yet", systemImage: "receipt",
        message: journey.isEditing
          ? "Drop a photo or PDF here, then link it to a transaction or record an expense from it."
          : "Keep the photo or PDF beside the expense it belongs to."
      ) {
        if journey.isEditing {
          Button("Add receipt…", action: chooseReceipt)
            .buttonStyle(LedgerPrimaryButtonStyle())
            .disabled(isWorking)
            .accessibilityLabel("Add receipt")
        } else if journey.snapshot != nil {
          Button("Add receipt…") {
            try? journey.performBeginEditing()
            if journey.isEditing { chooseReceipt() }
          }
          .buttonStyle(LedgerPrimaryButtonStyle())
          .accessibilityLabel("Add receipt")
        }
        progress
      }
      .background(LedgerTheme.recessed, in: .rect(cornerRadius: LedgerTheme.Radius.card))
      .overlay {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.card)
          .strokeBorder(
            isDropTarget ? LedgerTheme.accent : LedgerTheme.hairline,
            style: StrokeStyle(lineWidth: isDropTarget ? 2 : 1, dash: [5, 4]))
      }
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
      .listRowInsets(EdgeInsets())
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .contentMargins(LedgerTheme.Space.l, for: .scrollContent)
  }

  /// A plain list of buttons rather than a selection list: Tab into a SwiftUI selection
  /// `List` on macOS 26 crashed AppKit (`viewAtColumn:` with no column) under Full Keyboard
  /// Access. Each receipt is a button that VoiceOver reads as selected when it is shown.
  private var receiptList: some View {
    List {
      ForEach(receipts, id: \.id) { receipt in
        let isSelected = receipt.id == selectedID
        Button {
          selectedID = receipt.id
        } label: {
          HStack(spacing: LedgerTheme.Space.m) {
            LedgerIconTile(
              .symbol(receipt.mediaType == .pdf ? "doc.richtext" : "photo"),
              swatch: LedgerTheme.swatch(for: receipt.id))
            VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
              Text(Self.title(for: receipt))
                .font(LedgerTheme.Typeface.bodyEmphasis)
                .foregroundStyle(receipt.lifecycle == .active ? LedgerTheme.ink : LedgerTheme.inkTertiary)
              Text(linkText(for: receipt))
                .font(LedgerTheme.Typeface.caption)
                .foregroundStyle(LedgerTheme.inkTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
          }
          .padding(.vertical, LedgerTheme.Space.xs)
          .padding(.horizontal, LedgerTheme.Space.xs)
          .background(
            isSelected ? LedgerTheme.accentSoft : LedgerTheme.card,
            in: .rect(cornerRadius: LedgerTheme.Radius.row)
          )
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(Self.title(for: receipt)), \(linkText(for: receipt))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Shows this receipt.")
        .listRowSeparator(.hidden)
      }
    }
    .scrollContentBackground(.hidden)
    .ledgerGroupBox()
    .onChange(of: selectedID) { _, _ in resetForm() }
  }

  @ViewBuilder
  private func detail(for receipt: LedgerReceiptAttachment) -> some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader(Self.title(for: receipt)) {
        Text(
          ByteCountFormatter.string(fromByteCount: Int64(receipt.byteCount), countStyle: .file)
        ).monospacedDigit()
      }
      if receipt.lifecycle == .active {
        ReceiptPreview(receiptID: receipt.id, isPDF: receipt.mediaType == .pdf) {
          try? journey.receiptBytes(receipt.id)
        }
      }
      if receipt.lifecycle == .tombstoned {
        LedgerStatusLine(status: "Removed. Add the file again if you need it.")
      } else if journey.isEditing {
        linkChooser
        Button("Save link") { saveLink(receipt) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .disabled(isWorking || linkTarget == receipt.transactionID)

        LedgerRowDivider()
        if receipt.mediaType == .pdf {
          LedgerStatusLine(status: "Text recognition reads images only. Fill in the expense yourself.")
        } else if formatter.hidesAmounts {
          // The text is the receipt again, prices included.
          LedgerStatusLine(status: "Show amounts to read the text on this receipt.")
        } else {
          Button("Read text on this Mac") { recognize(receipt) }
            .buttonStyle(LedgerSecondaryButtonStyle())
            .disabled(isWorking)
        }
        if let draft, draft.attachmentID == receipt.id, !formatter.hidesAmounts { suggestions(draft) }
        expenseForm(for: receipt)

        LedgerRowDivider()
        Button("Remove receipt…", role: .destructive) { receiptToRemove = receipt }
          .buttonStyle(LedgerDestructiveButtonStyle())
          .accessibilityHint("Erases the file from this ledger.")
          .disabled(isWorking)
      } else {
        LedgerKeyValue("Transaction", linkText(for: receipt))
      }
    }
  }

  /// Search instead of one long menu: the real ledger has thousands of transactions.
  private var linkChooser: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      Text("Linked transaction: \(label(for: linkTarget))")
        .font(LedgerTheme.Typeface.body)
        .foregroundStyle(LedgerTheme.ink)
      HStack {
        TextField("Search transactions", text: $linkSearch)
          .accessibilityLabel("Search transactions to link")
        if linkTarget != nil {
          Button("Unlink") { linkTarget = nil }.buttonStyle(LedgerSecondaryButtonStyle())
        }
      }
      if let entries, FormText.trimmed(linkSearch) != nil {
        let matches = entries.matches(linkSearch)
        if matches.isEmpty {
          Text("No matching entry")
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
        ForEach(matches) { entry in linkChoice(entry, entries.words(for: entry)) }
      }
    }
  }

  /// One entry to link to: its name and amount, with the date, category and account below.
  private func linkChoice(_ entry: LedgerBrowseEntry, _ words: ReceiptEntries.Words) -> some View {
    let isChosen = entry.id == linkTarget
    return Button {
      linkTarget = entry.id
    } label: {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        HStack(alignment: .firstTextBaseline, spacing: LedgerTheme.Space.s) {
          Text(words.name).lineLimit(1)
          Spacer(minLength: LedgerTheme.Space.s)
          Text(words.amount).monospacedDigit().fixedSize()
        }
        .font(LedgerTheme.Typeface.body)
        .foregroundStyle(LedgerTheme.ink)
        Text(words.detail)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .lineLimit(1)
      }
      .padding(.vertical, LedgerTheme.Space.xs)
      .padding(.horizontal, LedgerTheme.Space.s)
      .background(
        isChosen ? LedgerTheme.accentSoft : LedgerTheme.fieldFill,
        in: .rect(cornerRadius: LedgerTheme.Radius.row)
      )
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Link to \(words.spoken)")
    .accessibilityAddTraits(isChosen ? .isSelected : [])
  }

  private func label(for transactionID: String?) -> String {
    guard let transactionID else { return "none" }
    return entries?.words(for: transactionID)?.line ?? "a transaction"
  }

  @ViewBuilder
  private func suggestions(_ draft: ReceiptOCRDraft) -> some View {
    if draft.lines.isEmpty {
      LedgerStatusLine(status: "No text was recognized.")
    } else {
      let candidates = draft.amountCandidates
      if !candidates.isEmpty {
        HStack {
          Text("Amounts found (pick the total):")
          ForEach(candidates, id: \.self) { candidate in
            Button(candidate) { amount = candidate }
              .buttonStyle(LedgerSecondaryButtonStyle())
              .accessibilityHint("Uses this as the amount. Nothing is recorded until you confirm.")
          }
        }
      }
      LedgerDisclosure("Recognized text (\(draft.lines.count) lines)") {
        ForEach(Array(draft.lines.enumerated()), id: \.offset) { index, line in
          Text("\(index + 1). \(line.text)")
            .accessibilityLabel("Line \(index + 1): \(line.text)")
        }
      }
    }
  }

  private func expenseForm(for receipt: LedgerReceiptAttachment) -> some View {
    let accounts = EntryAccounts.choices(journey.snapshot?.accounts ?? [])
    return VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      Text("Record as an expense")
        .font(LedgerTheme.Typeface.cardTitle)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Picker("Account", selection: $accountID) {
        Text("Choose account…").tag("")
        ForEach(accounts, id: \.id) { Text(EntryAccounts.label($0)).tag($0.id) }
      }
      EntryCategoryPicker(
        categories: journey.snapshot?.categories ?? [], kind: .expense, selection: $categoryID)
      EntryDateField(day: $day)
      TextField("Amount", text: $amount)
      TextField("Note (optional)", text: $note)
      Button("Confirm and record expense") { recordExpense(from: receipt) }
        .buttonStyle(LedgerPrimaryButtonStyle())
        .disabled(isWorking || accountID.isEmpty || amount.isEmpty)
        .accessibilityHint("Records one expense from these values and links this receipt to it.")
    }
  }

  private func linkText(for receipt: LedgerReceiptAttachment) -> String {
    if receipt.lifecycle == .tombstoned { return "Removed" }
    guard let transactionID = receipt.transactionID else { return "Not linked" }
    return entries?.words(for: transactionID).map { "Linked to \($0.line)" } ?? "Linked"
  }

  private static func title(for receipt: LedgerReceiptAttachment) -> String {
    let kind: String
    switch receipt.mediaType {
    case .jpeg: kind = "JPEG image"
    case .png: kind = "PNG image"
    case .heic: kind = "HEIC image"
    case .pdf: kind = "PDF"
    }
    let date = Date(timeIntervalSince1970: TimeInterval(receipt.createdAt.epochMilliseconds) / 1_000)
    return "\(kind), \(date.formatted(date: .abbreviated, time: .omitted))"
  }

  private func reload() {
    receipts = (try? journey.receiptAttachments()) ?? []
    leftover = (try? journey.removedReceiptsStillStored()) ?? (0, 0)
    if let selectedID, !receipts.contains(where: { $0.id == selectedID }) {
      self.selectedID = nil
    }
    linkTarget = selected?.transactionID
  }

  private struct EntriesKey: Equatable {
    let generation: Int
    let hidesAmounts: Bool
    let locale: Locale
  }

  /// A large ledger is listed off the main thread, like Transactions does. The list before stays
  /// until then, except that hidden amounts never stay on screen.
  private func loadEntries() async {
    let snapshot = journey.snapshot
    let formatter = formatter
    guard (snapshot?.transactions.count ?? 0) > LedgerBrowseList.backgroundIndexThreshold else {
      entries = ReceiptEntries(snapshot, formatter: formatter)
      return
    }
    if entries?.hidesAmounts != formatter.hidesAmounts { entries = nil }
    let built = await Task.detached(priority: .userInitiated) {
      ReceiptEntries(snapshot, formatter: formatter)
    }.value
    if !Task.isCancelled { entries = built }
  }

  private func resetForm() {
    draft = nil
    amount = ""
    categoryID = nil
    note = ""
    day = EntryDateField.today()
    submissionID = UUID().uuidString
    linkSearch = ""
    linkTarget = selected?.transactionID
  }

  private static var now: UTCInstant {
    UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds())
  }

  private func chooseReceipt() {
    let panel = NSOpenPanel()
    panel.title = "Choose a receipt"
    panel.prompt = "Add"
    panel.allowedContentTypes = [.jpeg, .png, .heic, .pdf]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let source = panel.url else { return }
    add(source)
  }

  private func add(_ source: URL) {
    let result = Self.add(
      source, linkedTo: nil, journey: journey, formatter: formatter)
    status = result.message
    if let id = result.receiptID {
      reload()
      selectedID = id
    }
  }

  /// Keeps a picked or dropped file in the ledger, linked to `transactionID` when there is one.
  /// Says what happened either way.
  static func add(
    _ source: URL, linkedTo transactionID: String?, journey: LedgerJourney,
    formatter: LedgerDisplayFormatter
  ) -> (receiptID: String?, message: String) {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    do {
      let receipt = try journey.addReceipt(from: source, linkedTo: transactionID, createdAt: now)
      let added =
        transactionID == nil
        ? "Receipt added to the ledger." : "Receipt added and linked to this transaction."
      let keepsLocation =
        (try? journey.receiptBytes(receipt.id)).map(ReceiptFiles.hasLocation) ?? false
      return (
        receipt.id,
        keepsLocation
          ? added + " It still says where the photo was taken; this kind of file can't be changed."
          : added
      )
    } catch ReceiptAttachmentError.linkedToAnotherTransaction(let other) {
      let entries = ReceiptEntries(
        journey.snapshot, only: [other], formatter: formatter)
      let name = entries.words(for: other)?.line ?? "another transaction"
      return (nil, "This file is already the receipt for \(name). Unlink it in Receipts first.")
    } catch ReceiptAttachmentError.sourceIsTooLarge {
      return (nil, "The receipt is larger than the 25 MB limit.")
    } catch ReceiptAttachmentError.sourceIsNotRegularFile {
      return (nil, "Choose a receipt file, not a folder or alias.")
    } catch LedgerStore.Error.unsupportedReceipt, ReceiptAttachmentError.unsupportedImage {
      return (nil, "That file isn't a JPEG, PNG, HEIC or PDF receipt.")
    } catch {
      return (nil, "The receipt could not be added. Nothing was changed.")
    }
  }

  private func recognize(_ receipt: LedgerReceiptAttachment) {
    let bytes: Data
    do { bytes = try journey.receiptBytes(receipt.id) } catch {
      status = "The receipt could not be read."
      return
    }
    isWorking = true
    status = nil
    let id = receipt.id
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try ReceiptFiles.suggestions(for: bytes, attachmentID: id) }
      }.value
      switch result {
      case .success(let suggestions):
        // The largest number is often cash tendered, not the total, so nothing is pre-filled.
        draft = suggestions
        status = "Suggestions are ready. Pick the total or type it, then confirm to record an expense."
      case .failure(let error as ReceiptAttachmentError) where error == .unsupportedImage:
        status = "This image can't be read for text."
      case .failure:
        status = "Text recognition failed. Nothing was changed."
      }
      isWorking = false
    }
  }

  private func saveLink(_ receipt: LedgerReceiptAttachment) {
    do {
      try journey.linkReceipt(receipt.id, to: linkTarget)
      reload()
      status = linkTarget == nil ? "Receipt unlinked." : "Receipt linked."
    } catch {
      status = "The link could not be saved. Nothing was changed."
    }
  }

  private func recordExpense(from receipt: LedgerReceiptAttachment) {
    guard EntryAmount.value(amount) != nil else {
      status = EntryAmount.problem
      return
    }
    do {
      _ = try journey.createExpense(
        fromReceipt: receipt.id, amountLiteral: amount, accountID: accountID,
        categoryID: categoryID, note: FormText.trimmed(note), day: day, createdAt: Self.now,
        submissionID: submissionID)
      reload()
      resetForm()
      status = "Expense recorded and the receipt linked to it."
    } catch ReceiptAttachmentError.expenseRecordedButNotLinked {
      status =
        "The expense was recorded, but the receipt couldn't be linked to it. Confirm again to retry the link; no second expense is recorded."
    } catch {
      status = LedgerJourney.editFailureMessage(
        for: error, otherwise: "The expense could not be recorded. Nothing was changed.")
    }
  }

  private func remove(_ receipt: LedgerReceiptAttachment) {
    do {
      try journey.removeReceipt(receipt.id)
      reload()
      status = "Receipt removed and its file erased from this ledger. Earlier backups still have it."
    } catch {
      status = "The receipt could not be removed."
    }
  }
}
