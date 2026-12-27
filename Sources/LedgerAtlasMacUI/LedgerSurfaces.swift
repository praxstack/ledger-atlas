import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
internal import MMImport
import SwiftUI
import UniformTypeIdentifiers

/// One Search result: a transaction, or a split purchase shown whole with its total, as on
/// Transactions.
enum SearchResult: Identifiable {
  case entry(LedgerBrowseEntry)
  case split(LedgerSplitPurchase)

  var id: String {
    switch self {
    case .entry(let entry): "entry-\(entry.id)"
    case .split(let purchase): "split-\(purchase.id)"
    }
  }

  var occurredAt: SourceLocalDateTime {
    switch self {
    case .entry(let entry): entry.occurredAt
    case .split(let purchase): purchase.occurredAt.localDateTime
    }
  }

  /// Matches as Transactions entries, newest first, so a result reads like its row there. Lines
  /// of a split purchase show as the whole purchase. Nothing asked finds nothing, so Search
  /// opens on what it can do instead of listing the whole ledger (#288).
  static func matching(
    _ query: LedgerSearchQuery, in snapshot: LedgerStore.LedgerReadSnapshot
  ) -> [SearchResult] {
    guard query != LedgerSearchQuery() else { return [] }
    let found = LedgerApplication.searchGroupingSplitPurchases(query, in: snapshot)
    func names(_ pairs: [(String, String)]) -> [String: String] {
      Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
    let entries = LedgerBrowser(
      transactions: found.transactions,
      accountNames: names(snapshot.accounts.map { ($0.id, $0.name) }),
      categoryNames: names(snapshot.categories.map { ($0.id, $0.name) }),
      revisionTags: snapshot.revisionTags, tagNames: names(snapshot.tags.map { ($0.id, $0.name) })
    ).entries.map(SearchResult.entry)
    guard !found.splitPurchases.isEmpty else { return entries }
    return (entries + found.splitPurchases.map(SearchResult.split)).sorted {
      $0.occurredAt != $1.occurredAt ? $0.occurredAt > $1.occurredAt : $0.id < $1.id
    }
  }
}

struct SearchSurface: View {
  /// Matching results, newest first. Entries are built by `LedgerBrowser` so a result reads
  /// exactly like the same entry on Transactions.
  let results: [SearchResult]
  let accountNames: [String: String]
  let categoryNames: [String: String]
  let tagNames: [String: String]
  let query: String
  let emptyMessage: String
  /// Answers typed questions; nil until a ledger is open.
  let asker: LedgerAsker?
  /// Changes with the ledger, so an answer on screen is worked out again after an edit.
  let ledgerGeneration: Int
  let onQuery: (String) -> Void
  let open: () -> Void
  @State private var draft = ""
  @State private var asked = LedgerAsked.search
  /// The person asked to see text matches for this wording instead of an answer.
  @State private var textOnly: String?
  /// `results` as it is now, for the task that asks: it outlives the view value it started from.
  @State private var hasTextMatches = false
  @FocusState private var fieldIsFocused: Bool
  @Environment(\.ledgerFormatter) private var formatter

  private struct Day: Identifiable {
    let date: SourceLocalDate
    var entries: [SearchResult]
    var id: SourceLocalDate { date }
  }

  /// Results grouped by day, newest day first; `results` is already sorted.
  private var days: [Day] {
    var grouped: [Day] = []
    for entry in results {
      if let last = grouped.last, last.date == entry.occurredAt.date {
        grouped[grouped.count - 1].entries.append(entry)
      } else {
        grouped.append(Day(date: entry.occurredAt.date, entries: [entry]))
      }
    }
    return grouped
  }

  private var subtitle: String {
    if query.isEmpty || showsAnswer { return "" }
    return results.count == 1 ? "1 result" : "\(results.count) results"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      field
        .padding(.horizontal, LedgerTheme.Space.l)
        .padding(.top, LedgerTheme.Space.m)
        .padding(.bottom, LedgerTheme.Space.m)
      Divider().overlay(LedgerTheme.hairline)
      if showsAnswer {
        switch asked {
        case .answer(let answer, let reworded):
          List {
            LedgerAnswerView(
              answer: answer, reworded: reworded, categoryNames: categoryNames,
              showTextMatches: { textOnly = draft }
            )
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            ForEach(answered) { entry in
              SearchResultRow(
                entry: entry, accountNames: accountNames, categoryNames: categoryNames,
                tagNames: tagNames)
            }
          }
          .listStyle(.plain)
          .scrollContentBackground(.hidden)
        case .unclear(let isRewording, let unknown):
          LedgerQuestionHelp(isRewording: isRewording, unknown: unknown) { draft = $0 }
        case .tooLarge, .search:
          LedgerEmptyState(
            "This is too large to add up", systemImage: "sum",
            message: "The entries are fine. Ask about a shorter time to see an exact figure."
          ) {
            Button("Show text matches") { textOnly = draft }.buttonStyle(LedgerSecondaryButtonStyle())
          }
        }
      } else if results.isEmpty {
        LedgerEmptyState(
          query.isEmpty ? (asker == nil ? "Search the ledger" : "Search, or ask a question")
            : "No matching transactions",
          systemImage: "magnifyingglass",
          message: query.isEmpty
            ? (asker == nil ? emptyMessage : "Type a word to find entries, or ask in your own words.")
            : "Nothing matches “\(query)”. Try a word from its note, its account, category, tag or amount."
        ) {
          if query.isEmpty {
            if asker == nil {
              Button("Open…", action: open).buttonStyle(LedgerSecondaryButtonStyle())
            } else {
              LedgerQuestionExamples { draft = $0 }
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(query.isEmpty ? emptyMessage : "No matching transactions")
      } else {
        List {
          ForEach(days) { day in
            Section {
              ForEach(day.entries) { result in
                switch result {
                case .entry(let entry):
                  SearchResultRow(
                    entry: entry, accountNames: accountNames, categoryNames: categoryNames,
                    tagNames: tagNames)
                case .split(let purchase):
                  SearchSplitResultRow(
                    purchase: purchase, accountNames: accountNames, categoryNames: categoryNames)
                }
              }
            } header: {
              Text(formatter.date(day.date, style: .full))
                .font(LedgerTheme.Typeface.caption.weight(.semibold))
                .foregroundStyle(LedgerTheme.inkSecondary)
                .accessibilityAddTraits(.isHeader)
                .ledgerPinnedHeader()
            }
          }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
      }
    }
    .ledgerCanvas()
    .navigationTitle("Search")
    .navigationSubtitle(subtitle)
    .onAppear {
      draft = query
    }
    // After the first layout, not during it: the field's outline reads the focus, so taking the
    // focus while the screen was still being put together made it depend on itself (#256).
    .task { fieldIsFocused = true }
    .onChange(of: results.isEmpty, initial: true) { _, isEmpty in hasTextMatches = !isEmpty }
    // Runs again for a new wording or a changed ledger, and stops the one before.
    .task(id: Asking(text: draft, generation: ledgerGeneration)) { await ask() }
  }

  private struct Asking: Equatable {
    let text: String
    let generation: Int
  }

  private var showsAnswer: Bool {
    textOnly != draft && asked.isShown(whenTextMatches: !results.isEmpty)
  }

  /// The entries behind the answer, newest first.
  private var answered: [LedgerBrowseEntry] {
    guard case .answer(let answer, _) = asked, let asker else { return [] }
    let ids = Set(answer.transactionIDs)
    return LedgerBrowser(
      transactions: asker.transactions.filter { ids.contains($0.id) }, accountNames: accountNames,
      categoryNames: categoryNames, revisionTags: asker.revisionTags, tagNames: tagNames
    ).entries
  }

  private func ask() async {
    guard let asker else {
      asked = .search
      return
    }
    let text = draft
    // Adding up a large ledger takes longer than a key press, so it waits for a pause in the
    // typing and runs off the main actor.
    try? await Task.sleep(for: .milliseconds(150))
    guard !Task.isCancelled else { return }
    let first = await Self.answer(text, reworded: nil, by: asker)
    guard !Task.isCancelled else { return }
    guard case .unclear(let isRewording, let unknown) = first else {
      asked = first
      return
    }
    // Half a question isn't a question yet: wait for the typing to stop.
    try? await Task.sleep(for: .milliseconds(550))
    guard !Task.isCancelled else { return }
    // With text matches on screen a rewording would not be shown.
    let rewords = isRewording && !hasTextMatches
    asked = .unclear(isRewording: rewords, unknown: unknown)
    guard rewords else { return }
    let reworded = await LedgerQuestionModel.reword(text, names: asker.knownNames)
    guard !Task.isCancelled else { return }
    var second = LedgerAsked.unclear(isRewording: false, unknown: unknown)
    if let reworded, case .answer(let answer, _) = await Self.answer(text, reworded: reworded, by: asker) {
      second = .answer(answer, reworded: reworded)
    }
    guard !Task.isCancelled else { return }
    asked = second
  }

  /// Off the main actor, and stopped with the task that asks.
  private nonisolated static func answer(_ text: String, reworded: String?, by asker: LedgerAsker) async
    -> LedgerAsked
  {
    asker.ask(text, reworded: reworded)
  }

  private var field: some View {
    HStack(spacing: LedgerTheme.Space.s) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(LedgerTheme.inkTertiary)
        .accessibilityHidden(true)
      TextField("Search, or ask “How much did I spend on food last month?”", text: $draft)
        .textFieldStyle(.plain)
        .font(LedgerTheme.Typeface.body)
        .focused($fieldIsFocused)
        .onChange(of: draft) { _, value in onQuery(value) }
        .accessibilityLabel("Search ledger")
        .accessibilityHint(
          "Finds entries by note, account, category, tag or amount, or answers a question about them.")
      if !draft.isEmpty {
        Button {
          draft = ""
          fieldIsFocused = true
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(LedgerTheme.inkTertiary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
        .help("Clear search")
      }
    }
    .padding(.horizontal, LedgerTheme.Space.m)
    .frame(height: 32)
    .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.row))
    .overlay {
      RoundedRectangle(cornerRadius: LedgerTheme.Radius.row)
        .strokeBorder(fieldIsFocused ? LedgerTheme.accent : LedgerTheme.hairline, lineWidth: 1)
    }
  }
}

/// One search result, laid out like a Transactions row: category tile, what it was for, where
/// the money moved, and the signed amount through `MoneyText`.
struct SearchResultRow: View {
  let entry: LedgerBrowseEntry
  let accountNames: [String: String]
  let categoryNames: [String: String]
  let tagNames: [String: String]
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    let category = entry.categoryID.flatMap { categoryNames[$0] }
    let account = entry.accountIDs.compactMap { accountNames[$0] }.joined(separator: " → ")
    let title = category ?? entry.kindName.capitalized
    let signed = LedgerBrowseList.signedAmount(entry)
    let tags = entry.tagIDs.compactMap { tagNames[$0] }.sorted {
      $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }.map { "#\($0)" }
    let detail = ([account.isEmpty ? nil : account, entry.note] + tags).compactMap { $0 }
      .joined(separator: " · ")
    let kind = category == nil ? nil : entry.kindName.capitalized
    // A cross-currency transfer also shows what arrived and at what rate, like Transactions,
    // unless amounts are hidden.
    let conversion = formatter.conversion(of: entry)
    let spoken = [
      title, kind, detail.isEmpty ? nil : detail,
      formatter.hidesAmounts
        ? LedgerDisplayFormatter.hiddenAmountLabel : formatter.parts(signed.amount, sign: signed.sign).text,
      conversion,
      entry.lifecycle == .tombstoned ? "deleted" : nil,
    ].compactMap { $0 }.joined(separator: ", ")

    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(
        .symbol(LedgerCategorySymbol.name(for: category, kind: entry.kind)),
        swatch: LedgerTheme.swatch(for: title))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(title)
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
          .strikethrough(entry.lifecycle == .tombstoned)
          .lineLimit(1)
        if !detail.isEmpty {
          Text(detail)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .layoutPriority(1)
      Spacer(minLength: LedgerTheme.Space.s)
      VStack(alignment: .trailing, spacing: LedgerTheme.Space.xxs) {
        MoneyText(signed.amount, size: .row, sign: signed.sign)
        if let conversion {
          Text(conversion)
            .font(LedgerTheme.Typeface.caption)
            .monospacedDigit()
            .foregroundStyle(LedgerTheme.inkTertiary)
            .lineLimit(1)
        }
      }
      .fixedSize()
    }
    .frame(minHeight: LedgerTheme.Metrics.tableRow - 4)
    .padding(.vertical, LedgerTheme.Space.xxs)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(spoken)
  }
}

/// A split purchase in Search: one row with the purchase total and its categories, so a search
/// that matches one line doesn't show a partial amount as if it were the whole expense.
struct SearchSplitResultRow: View {
  let purchase: LedgerSplitPurchase
  let accountNames: [String: String]
  let categoryNames: [String: String]
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    var seenCategories = Set<String>()
    let categoryIDs = purchase.lines.map(\.categoryID).filter { seenCategories.insert($0).inserted }
    let categories = categoryIDs.compactMap { categoryNames[$0] }
    let categoryCount = categoryIDs.count == 1 ? "1 category" : "\(categoryIDs.count) categories"
    let detail = ([accountNames[purchase.accountID], purchase.note] + [categories.joined(separator: ", ")])
      .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    let total = Self.negated(purchase.parentAmount)
    let spoken = [
      "Split purchase", categoryCount, detail.isEmpty ? nil : detail,
      formatter.hidesAmounts
        ? LedgerDisplayFormatter.hiddenAmountLabel : formatter.parts(total, sign: .always).text,
    ].compactMap { $0 }.joined(separator: ", ")

    HStack(alignment: .center, spacing: LedgerTheme.Space.m) {
      LedgerIconTile(.symbol("square.split.2x1"), swatch: LedgerTheme.swatch(for: "Split purchase"))
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text("Split purchase")
          .font(LedgerTheme.Typeface.body)
          .foregroundStyle(LedgerTheme.ink)
          .lineLimit(1)
        if !detail.isEmpty {
          Text(detail)
            .font(LedgerTheme.Typeface.caption)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
      .layoutPriority(1)
      Spacer(minLength: LedgerTheme.Space.s)
      MoneyText(total, size: .row, sign: .always)
        .fixedSize()
    }
    .frame(minHeight: LedgerTheme.Metrics.tableRow - 4)
    .padding(.vertical, LedgerTheme.Space.xxs)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(spoken)
  }

  /// A purchase is money out, shown with a minus like any expense in Search.
  private static func negated(_ amount: CurrencyAmount) -> CurrencyAmount {
    guard let zero = try? ExactDecimal("0"), let negative = try? zero.subtracting(amount.amount),
      let result = try? CurrencyAmount(unitCode: amount.unitCode, amount: negative)
    else { return amount }
    return result
  }
}

struct DataBackedSurface: View {
  let destination: AppDestination
  let rows: [LedgerJourney.SurfaceRow]
  let emptyMessage: String
  let open: () -> Void

  var body: some View {
    if rows.isEmpty {
      LedgerEmptyState(destination.sidebarTitle, systemImage: "tray", message: emptyMessage) {
        Button("Open…", action: open).buttonStyle(LedgerPrimaryButtonStyle())
      }
      .ledgerCanvas()
      .navigationTitle(destination.sidebarTitle)
    } else {
      LedgerSurfaceRowList(rows: rows)
        .navigationTitle(destination.sidebarTitle)
    }
  }
}

struct BackupSurface: View {
  @Environment(\.ledgerFormatter) private var formatter
  @Environment(\.ledgerFiles) private var ledgerFiles

  static func exportStatusSymbol(for rowID: String) -> (symbol: String, tint: Color)? {
    switch rowID {
    case "manifest": ("checkmark.seal.fill", LedgerTheme.positive)
    case "manifest-limit": ("info.circle.fill", LedgerTheme.inkSecondary)
    default: nil
    }
  }
  let rows: [LedgerJourney.SurfaceRow]
  let emptyMessage: String
  let lastFailure: String?
  var status: String? = nil
  let open: () -> Void
  let saveBackup: () -> Void
  let restoreBackup: () -> Void
  let exportPackage: () -> Void
  let restorePackage: () -> Void
  /// Contents-only or complete reset. Nil hides the button.
  var reset: (() -> Void)? = nil
  /// Saves the open ledger's receipt key for another Mac (#182). Nil hides the button.
  var saveRecoveryKey: (() -> Void)? = nil
  /// Spreadsheet exchange, wired by the XLSX work. Nil hides the buttons.
  var exportXLSX: (() -> Void)? = nil
  var importXLSX: (() -> Void)? = nil
  /// Adds a downloaded bank statement to one account (#174). Nil hides the card.
  var importBankFile: (() -> Void)? = nil
  /// When this ledger was last backed up, in words. Nil without a ledger.
  var lastBackup: String? = nil

  var body: some View {
    LedgerCardColumn {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        LedgerCardHeader("This ledger")
        if rows.isEmpty {
          Text(emptyMessage)
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
        } else {
          VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
              HStack(spacing: LedgerTheme.Space.s) {
                if let status = Self.exportStatusSymbol(for: row.id) {
                  // Ready or limited at a glance, and never by colour alone: the words say it too.
                  Image(systemName: status.symbol)
                    .foregroundStyle(status.tint)
                    .accessibilityHidden(true)
                }
                LedgerKeyValue(row.title, row.detail)
              }
              .accessibilityElement(children: .combine)
              .accessibilityLabel("\(row.title), \(row.detail)")
              if row.id != rows.last?.id { LedgerRowDivider() }
            }
          }
          .padding(.horizontal, LedgerTheme.Space.m)
          .ledgerGroupBox()
        }
        if lastFailure != nil || status != nil {
          LedgerStatusLine(failure: lastFailure, status: status).textSelection(.enabled)
        }
        Button(rows.isEmpty ? "Open ledger…" : "Open another ledger…", action: open)
          .buttonStyle(LedgerSecondaryButtonStyle())
      }
      .ledgerCard()

      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        LedgerCardHeader("Back up") { Text("An exact copy") }
        Text("A 1:1 backup is your whole ledger in one file, receipts included. Keep it on another disk. Restoring one replaces the open ledger with that copy.")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .fixedSize(horizontal: false, vertical: true)
        if let lastBackup {
          Text(lastBackup)
            .font(LedgerTheme.Typeface.bodyEmphasis)
            .foregroundStyle(LedgerTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
        }
        LedgerButtonRow {
          Button("Save 1:1 backup…", action: saveBackup)
            .buttonStyle(LedgerPrimaryButtonStyle())
            .accessibilityLabel("Save 1:1 backup")
          Button("Restore backup…", action: restoreBackup)
            .buttonStyle(LedgerSecondaryButtonStyle())
            .accessibilityLabel("Restore backup")
        }
        if let saveRecoveryKey {
          LedgerRowDivider()
          Text("Moving to another Mac? A ledger with imported history also needs its recovery key there.")
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
          Button("Save recovery key…", action: saveRecoveryKey)
            .buttonStyle(LedgerSecondaryButtonStyle())
            .accessibilityLabel("Save recovery key")
        }
      }
      .ledgerCard()

      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        LedgerCardHeader("Portable package") { Text("A smaller file, without receipts") }
        Text("Moves a ledger to another Mac, or merges one into this ledger. For a ledger with receipts, or a very large one, use a 1:1 backup.")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .fixedSize(horizontal: false, vertical: true)
        LedgerButtonRow {
          Button("Export portable package…", action: exportPackage)
            .buttonStyle(LedgerSecondaryButtonStyle())
            .accessibilityLabel("Export portable package")
          Button("Import portable package…", action: restorePackage)
            .buttonStyle(LedgerSecondaryButtonStyle())
            .accessibilityLabel("Import portable package")
        }
        Text(VendorExport.notice)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel(VendorExport.notice)
        if formatter.hidesAmounts {
          Text(LedgerProductSettings.hideAmountsExportNotice)
            .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
      .ledgerCard()

      if let importBankFile {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
          LedgerCardHeader("Bank file") { Text("CSV, QIF or OFX") }
          Text("Adds a statement you downloaded from your bank or card to one account. You see every entry first, and entries you already have are left out.")
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
          Button("Import bank file…", action: importBankFile)
            .buttonStyle(LedgerSecondaryButtonStyle())
        }
        .ledgerCard()
      }

      if exportXLSX != nil || importXLSX != nil {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
          LedgerCardHeader("Spreadsheet") { Text("Excel or Numbers") }
          LedgerButtonRow {
            if let exportXLSX {
              Button("Export spreadsheet…", action: exportXLSX).buttonStyle(LedgerSecondaryButtonStyle())
            }
            if let importXLSX {
              Button("Import spreadsheet…", action: importXLSX).buttonStyle(LedgerSecondaryButtonStyle())
            }
          }
        }
        .ledgerCard()
      }

      if let ledgerFiles { LedgerFilesCard(access: ledgerFiles) }

      if let reset {
        VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
          LedgerCardHeader("Reset")
          Text("Resetting removes this ledger's contents. Save a 1:1 backup first if you may want them back.")
            .font(LedgerTheme.Typeface.secondary)
            .foregroundStyle(LedgerTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
          Button("Reset ledger…", role: .destructive, action: reset)
            .buttonStyle(LedgerDestructiveButtonStyle())
            .accessibilityLabel("Reset ledger")
        }
        .ledgerCard()
      }
    }
    .navigationTitle(AppDestination.backupRestore.sidebarTitle)
  }
}
