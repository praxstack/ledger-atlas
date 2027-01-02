import LedgerCore
import LedgerStore
import SwiftUI

/// What a sidebar row selects: a screen, or one account, whose entries Transactions shows.
enum SidebarItem: Hashable {
  case screen(AppDestination)
  case account(String)
}

/// One account in the sidebar, with its balance.
struct LedgerSidebarAccount: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let groupName: String?
  let balance: CurrencyAmount?
  /// A negative balance on an asset account is a problem; on a card or loan it is normal.
  let isAsset: Bool

  /// The open, visible accounts in the order the person arranged them: by group, then by the
  /// account's own order. Balances come from one balance sheet as of `today`, computed once per
  /// snapshot and day.
  static func list(
    accounts: [LedgerAccount], groups: [LedgerAccountGroup],
    transactions: [LedgerTransactionSnapshot], today: SourceLocalDate? = nil
  ) -> [LedgerSidebarAccount] {
    let sheet = try? LedgerAccountBalanceSheet(
      accounts: accounts, transactions: transactions, through: today)
    let groupsByID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    func groupOrder(_ account: LedgerAccount) -> Int {
      account.groupID.flatMap { groupsByID[$0]?.displayOrder } ?? Int.max
    }
    return
      accounts
      .filter { $0.lifecycle == .active && !$0.hidden }
      .sorted {
        (groupOrder($0), $0.displayOrder, $0.name) < (groupOrder($1), $1.displayOrder, $1.name)
      }
      .map { account in
        LedgerSidebarAccount(
          id: account.id, name: account.name,
          groupName: account.groupID.flatMap { groupsByID[$0]?.name },
          balance: sheet?.balances[account.id], isAsset: account.accountClass == .asset)
      }
  }
}

/// The floating sidebar: search, the six places of daily use, the accounts with live balances,
/// then two folders for the tools that organise and keep the ledger, with Settings pinned at
/// the bottom and the maker's credit, which opens About, under it. The
/// Money Manager import card sits above Settings until a ledger is open, so importing is obvious
/// from the first launch.
struct LedgerSidebar: View {
  @Binding var selection: AppDestination
  @Binding var focusedAccountID: String?
  let accounts: [LedgerSidebarAccount]
  let showsImportCard: Bool
  let importDisabled: Bool
  let importBackup: () -> Void
  /// How many entries wait in To Review (#238); shown as the row's badge.
  var reviewCount = 0

  /// Whether the person opened each folder. A folder is also open while one of its screens
  /// is showing, so the selected row is never hidden.
  @AppStorage("LedgerAtlas.sidebar.organiseOpen") private var organiseOpen = false
  @AppStorage("LedgerAtlas.sidebar.ledgerOpen") private var ledgerOpen = false
  /// The system's fill for the selected row is off, so the sidebar draws its own.
  @State private var hasQuietSelection = false
  /// The arrow keys move the selection.
  @FocusState private var hasFocus: Bool

  private var listSelection: Binding<SidebarItem?> {
    Binding(
      get: {
        if selection == .ledger, let focusedAccountID,
          accounts.contains(where: { $0.id == focusedAccountID })
        {
          return .account(focusedAccountID)
        }
        return .screen(selection)
      },
      set: { item in
        switch item {
        case .screen(let destination)?:
          focusedAccountID = nil
          selection = destination
        case .account(let id)?:
          focusedAccountID = id
          selection = .ledger
        case nil:
          break
        }
      })
  }

  /// The pinned rows sit above and below the list, not in its safe area: on macOS 26 a sidebar
  /// list draws nothing behind an inset, so its rows scrolled through Settings and the credit.
  var body: some View {
    VStack(spacing: 0) {
      LedgerSidebarPinnedRow(
        destination: .search, shortcut: "⌘K", isSelected: selection == .search,
        looksLikeField: true
      ) { select(.search) }
      .padding(.horizontal, LedgerTheme.Space.m)
      .padding(.bottom, LedgerTheme.Space.s)
      places
      Divider().overlay(LedgerTheme.hairline)
      VStack(spacing: LedgerTheme.Space.s) {
        if showsImportCard {
          LedgerImportCard(disabled: importDisabled, importBackup: importBackup)
        }
        LedgerSidebarPinnedRow(
          destination: .settings, shortcut: "⌘,", isSelected: selection == .settings,
          looksLikeField: false
        ) { select(.settings) }
        LedgerSidebarCredit(isSelected: selection == .about) { select(.about) }
      }
      .padding(.horizontal, LedgerTheme.Space.m)
      .padding(.vertical, LedgerTheme.Space.m)
    }
  }

  private var places: some View {
    ScrollViewReader { proxy in
      List(selection: listSelection) {
        Section {
          ForEach(AppDestination.SidebarSection.money.destinations) { row($0) }
        }
        Section {
          row(.accounts, title: accounts.isEmpty ? "Accounts" : "All Accounts")
          let swatches = LedgerTheme.accountSwatches(for: accounts.map(\.name))
          ForEach(accounts) { account in
            LedgerSidebarAccountRow(
              account: account,
              key: swatches[account.name]?.color ?? LedgerTheme.paletteColor(for: account.name))
              .modifier(quietSelection(.account(account.id)))
              .tag(SidebarItem.account(account.id))
          }
        } header: {
          // The system's own heading grey is too faint to read against the sidebar.
          Text("Accounts").foregroundStyle(LedgerTheme.inkSecondary)
        }
        folder(.organise, isOpen: $organiseOpen)
        folder(.ledger, isOpen: $ledgerOpen)
      }
      .listStyle(.sidebar)
      .focused($hasFocus)
      // A screen opened from the menu, or by a link, can have its row below the fold, in a
      // folder that opens with it. The accounts come once the ledger is open, and push down the
      // row of a screen the app starts on.
      .task(id: Shown(destination: selection, hasAccounts: !accounts.isEmpty)) {
        // The folder's rows join the list a moment after it opens.
        guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        proxy.scrollTo(selection.id)
      }
    }
  }

  /// What decides where the row of the screen on show is in the list.
  private struct Shown: Hashable {
    let destination: AppDestination
    let hasAccounts: Bool
  }

  private func select(_ destination: AppDestination) {
    focusedAccountID = nil
    selection = destination
  }

  private func quietSelection(_ item: SidebarItem) -> LedgerSidebarSelection {
    LedgerSidebarSelection(
      isSelected: listSelection.wrappedValue == item, hasFocus: hasFocus,
      hasQuietSelection: $hasQuietSelection)
  }

  private func row(_ destination: AppDestination, title: String? = nil) -> some View {
    Label(title ?? destination.sidebarTitle, systemImage: destination.systemImageName)
      .badge(destination == .toReview ? reviewCount : 0)
      .modifier(quietSelection(.screen(destination)))
      .tag(SidebarItem.screen(destination))
      .accessibilityLabel(
        destination == .toReview && reviewCount > 0
          ? "\(destination.accessibilityLabel), \(reviewCount) waiting"
          : destination.accessibilityLabel)
      .accessibilityHint(destination.accessibilityHint)
  }

  private func folder(_ section: AppDestination.SidebarSection, isOpen: Binding<Bool>) -> some View {
    let holdsSelection = section.destinations.contains(selection)
    let expanded = Binding(
      get: { isOpen.wrappedValue || holdsSelection },
      set: { isOpen.wrappedValue = $0 })
    return Section {
      if expanded.wrappedValue {
        ForEach(section.destinations) { row($0) }
      }
    } header: {
      LedgerSidebarFolderHeader(title: section.rawValue, isOpen: expanded, locked: holdsSelection)
    }
  }
}

/// The sidebar's selected row: the same faint accent fill and bar as in Transactions, in place of
/// the system's fill, which is the colour chosen in System Settings at full strength and so a
/// second accent next to the app's own.
private struct LedgerSidebarSelection: ViewModifier {
  let isSelected: Bool
  let hasFocus: Bool
  @Binding var hasQuietSelection: Bool

  func body(content: Content) -> some View {
    content
      .modifier(QuietRowInks(isQuiet: hasQuietSelection))
      .background { QuietTableSelection { hasQuietSelection = true } }
      .listRowBackground(
        LedgerSelectedRowBackground(
          isSelected: isSelected && hasQuietSelection, hasFocus: hasFocus,
          barInset: LedgerTheme.Space.xs
        )
        .padding(.horizontal, LedgerTheme.Space.s))
  }
}

/// A folder's heading in the sidebar: the whole line opens and closes it, and its chevron always
/// shows. The system's own collapsible section shows one only under the pointer, so a closed
/// folder read as a heading with nothing in it.
private struct LedgerSidebarFolderHeader: View {
  let title: String
  @Binding var isOpen: Bool
  /// One of its screens is showing, so it stays open. The heading is then plain text without a
  /// chevron: a disabled button dims its words too far to read, just where the person is.
  let locked: Bool

  var body: some View {
    if locked {
      heading
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("Open")
        .accessibilityHint("Stays open while one of its screens is showing.")
        .accessibilityAddTraits(.isHeader)
    } else {
      Button {
        isOpen.toggle()
      } label: {
        heading.contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(isOpen ? "Hide the \(title) screens" : "Show the \(title) screens")
      .accessibilityLabel(title)
      .accessibilityValue(isOpen ? "Open" : "Closed")
      .accessibilityHint(isOpen ? "Closes this group of screens." : "Opens this group of screens.")
    }
  }

  private var heading: some View {
    HStack(spacing: LedgerTheme.Space.xs) {
      Text(title).foregroundStyle(LedgerTheme.inkSecondary)
      Spacer(minLength: LedgerTheme.Space.xs)
      if !locked {
        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
          .font(LedgerTheme.Typeface.badgeSymbol)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, minHeight: LedgerTheme.Metrics.compactRow, alignment: .leading)
  }
}

/// A screen pinned outside the sidebar's list: Search at the top, drawn like a field, and
/// Settings at the bottom, drawn like a row. Each shows its keyboard shortcut.
private struct LedgerSidebarPinnedRow: View {
  let destination: AppDestination
  let shortcut: String
  let isSelected: Bool
  let looksLikeField: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: LedgerTheme.Space.s) {
        Image(systemName: destination.systemImageName)
          .foregroundStyle(isSelected ? LedgerTheme.accent : LedgerTheme.inkSecondary)
          .accessibilityHidden(true)
        Text(destination.sidebarTitle)
          .foregroundStyle(looksLikeField && !isSelected ? LedgerTheme.inkSecondary : LedgerTheme.ink)
        Spacer(minLength: LedgerTheme.Space.xs)
        Text(shortcut)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkTertiary)
          .accessibilityHidden(true)
      }
      .font(LedgerTheme.Typeface.body)
      .padding(.horizontal, LedgerTheme.Space.s)
      .frame(maxWidth: .infinity, minHeight: LedgerTheme.Metrics.sidebarRow, alignment: .leading)
      .contentShape(.rect(cornerRadius: LedgerTheme.Radius.row))
    }
    .buttonStyle(.plain)
    .ledgerHoverHighlight(radius: LedgerTheme.Radius.row)
    .background {
      LedgerSelectedRowBackground(isSelected: isSelected, barInset: LedgerTheme.Space.xs)
    }
    .background(
      looksLikeField && !isSelected ? LedgerTheme.fieldFill : .clear,
      in: .rect(cornerRadius: LedgerTheme.Radius.row)
    )
    .accessibilityLabel(destination.accessibilityLabel)
    .accessibilityHint(destination.accessibilityHint)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .help("\(destination.sidebarTitle) (\(shortcut))")
  }
}

/// "Made with ♥ by Prax" at the foot of the sidebar. It opens the About screen.
private struct LedgerSidebarCredit: View {
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      LedgerMakerCredit()
        .font(LedgerTheme.Typeface.caption)
        .foregroundStyle(isSelected ? LedgerTheme.ink : LedgerTheme.inkSecondary)
        .frame(maxWidth: .infinity, minHeight: LedgerTheme.Metrics.compactRow)
        .contentShape(.rect(cornerRadius: LedgerTheme.Radius.row))
    }
    .buttonStyle(.plain)
    .ledgerHoverHighlight(radius: LedgerTheme.Radius.row)
    .background {
      LedgerSelectedRowBackground(isSelected: isSelected, barInset: LedgerTheme.Space.xs)
    }
    // "About" first, so VoiceOver and Voice Control name the screen it opens.
    .accessibilityLabel("\(AppDestination.about.accessibilityLabel). \(LedgerMakerCredit.spoken)")
    .accessibilityHint(AppDestination.about.accessibilityHint)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .help("About Ledger Atlas")
  }
}

/// An account row: name on the left, balance on the right in tabular figures.
struct LedgerSidebarAccountRow: View {
  let account: LedgerSidebarAccount
  /// The account's own colour, the same one its Accounts tile uses.
  let key: Color
  @Environment(\.ledgerFormatter) private var formatter

  var body: some View {
    HStack(spacing: LedgerTheme.Space.s) {
      LedgerColorKey(key)
      Text(account.name).lineLimit(1).truncationMode(.tail)
      Spacer(minLength: LedgerTheme.Space.xs)
      if let balance = account.balance {
        // Whole units only: the paise took the room the name needs. The tooltip, VoiceOver and
        // the Accounts screen have the exact balance.
        MoneyText(
          balance, size: .small, tone: .automatic, negativeIsAlert: account.isAsset,
          showsFraction: false)
      }
    }
    .help(spokenLabel)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(spokenLabel)
    .accessibilityHint("Shows this account's entries on the Transactions screen.")
  }

  private var spokenLabel: String {
    guard let balance = account.balance else { return account.name }
    return "\(account.name), \(formatter.parts(balance).text)"
  }
}

/// The pinned import card: one clear way to bring a Money Manager history over.
struct LedgerImportCard: View {
  let disabled: Bool
  let importBackup: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      HStack(spacing: LedgerTheme.Space.s) {
        LedgerIconTile(
          .symbol("square.and.arrow.down"),
          swatch: LedgerTheme.Swatch(color: LedgerTheme.accent, soft: LedgerTheme.accentSoft))
        VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
          Text("Import from Money Manager")
            .font(LedgerTheme.Typeface.captionEmphasis)
            .foregroundStyle(LedgerTheme.ink)
          Text("You review everything first. The backup is never changed.")
            .font(LedgerTheme.Typeface.caption)
            // No `fixedSize`: the sidebar doesn't scroll, and macOS measures it at almost no width,
            // where this sentence was some 40 lines tall and made the window's content 937 pt high.
            .foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
      Button("Choose Backup…", action: importBackup)
        .buttonStyle(LedgerPrimaryButtonStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(disabled)
        .accessibilityLabel("Choose Money Manager backup to import")
        .accessibilityHint("Opens a file panel. The backup is read, never changed.")
        .help("Import a Money Manager backup (⇧⌘I)")
    }
    .padding(LedgerTheme.Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    // Solid, not glass: the sidebar itself is the glass layer.
    .ledgerGroupBox()
  }
}
