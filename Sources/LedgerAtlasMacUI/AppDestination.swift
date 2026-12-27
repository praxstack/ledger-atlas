public enum AppDestination: String, CaseIterable, Hashable, Identifiable, Sendable {
  case overview
  case onboarding
  case importReview
  case accounts
  case ledger
  case toReview
  case receipts
  case localAccess
  case categories
  case tags
  case transfers
  case recurrence
  case installments
  case budgets
  case insights
  case search
  case backupRestore
  case settings
  case about

  public static let defaultSelection: AppDestination = .overview

  public var id: Self { self }

  public var title: String {
    switch self {
    case .overview:
      "Overview"
    case .onboarding:
      "Onboarding"
    case .importReview:
      "Import Review"
    case .accounts:
      "Accounts"
    case .ledger:
      "Ledger"
    case .toReview:
      "To Review"
    case .receipts:
      "Receipts"
    case .localAccess:
      "Local Access"
    case .categories:
      "Categories"
    case .tags:
      "Tags & Memos"
    case .transfers:
      "Transfers"
    case .recurrence:
      "Recurrence"
    case .installments:
      "Installments"
    case .budgets:
      "Budgets"
    case .insights:
      "Insights"
    case .search:
      "Search"
    case .backupRestore:
      "Backup"
    case .settings:
      "Settings"
    case .about:
      "About"
    }
  }

  public var accessibilityLabel: String { sidebarTitle }

  /// The name in the sidebar and screen headers. `title` stays the stable identity name that
  /// tests and the capture manifest use; the sidebar speaks the way people do.
  public var sidebarTitle: String {
    switch self {
    case .ledger: "Transactions"
    case .recurrence: "Recurring"
    case .onboarding: "Get Started"
    case .backupRestore: "Backup & Restore"
    case .localAccess: "Phone & iPad"
    default: title
    }
  }

  /// The sidebar's sections, in order. The six places of daily use come first and are always
  /// open. Accounts with their balances sit after them (see `LedgerSidebar`). The other two
  /// sections are folders: closed until wanted, so the sidebar is a short list and not a
  /// site map.
  public enum SidebarSection: String, CaseIterable, Sendable {
    case money = "Money"
    case organise = "Organise"
    case ledger = "Import & Backup"

    public var destinations: [AppDestination] {
      switch self {
      case .money: [.overview, .ledger, .toReview, .budgets, .insights, .recurrence]
      case .organise: [.categories, .tags, .transfers, .installments, .receipts]
      case .ledger: [.importReview, .backupRestore, .localAccess, .onboarding]
      }
    }

    /// A folder starts closed and opens on a click, or when one of its screens is showing.
    public var isFolder: Bool { self != .money }
  }

  /// Screens the sidebar reaches outside its sections: Accounts heads the list of accounts,
  /// Search is the field at the top (⌘K), Settings is pinned at the bottom (⌘,) and About is the
  /// credit line under it.
  public static let pinnedInSidebar: [AppDestination] = [.accounts, .search, .settings, .about]

  public var accessibilityHint: String {
    switch self {
    case .overview:
      "Show net worth, cash flow, spending and budgets at a glance."
    case .onboarding:
      "Import a backup, open a ledger or start a new one."
    case .importReview:
      "Check a Money Manager backup before it becomes a ledger."
    case .accounts:
      "Show your accounts and their balances."
    case .ledger:
      "Show every transaction."
    case .toReview:
      "Check the entries the app added for you: recurring dates, installments and imports."
    case .receipts:
      "Import receipt images and review local OCR suggestions without changing financial truth."
    case .localAccess:
      "Read your ledger on a phone or iPad on your home Wi-Fi: balances, entries and insights, read-only."
    case .categories:
      "Show categories and what each one adds up to."
    case .tags:
      "Manage tags, transaction templates and day memos."
    case .transfers:
      "Show linked transfers."
    case .recurrence:
      "Show recurrence rules."
    case .installments:
      "Show installment plans."
    case .budgets:
      "Show budgets."
    case .insights:
      "Show reports and accessible tables."
    case .search:
      "Search your transactions."
    case .backupRestore:
      "Back up or restore a ledger package."
    case .settings:
      "Show Ledger Atlas settings."
    case .about:
      "Show who makes Ledger Atlas, how to get in touch, the version and the licence."
    }
  }

  var systemImageName: String {
    switch self {
    case .overview:
      "square.grid.2x2"
    case .onboarding:
      "hand.wave"
    case .importReview:
      "checklist.checked"
    case .accounts:
      "rectangle.stack"
    case .ledger:
      "list.bullet.rectangle"
    case .toReview:
      "tray"
    case .receipts:
      "doc.text.image"
    case .localAccess:
      "iphone"
    case .categories:
      "tag"
    case .tags:
      "number"
    case .transfers:
      "arrow.left.arrow.right"
    case .recurrence:
      "repeat"
    case .installments:
      "calendar"
    case .budgets:
      "chart.bar"
    case .insights:
      "chart.xyaxis.line"
    case .search:
      "magnifyingglass"
    case .backupRestore:
      "externaldrive"
    case .settings:
      "gearshape"
    case .about:
      "info.circle"
    }
  }

  var emptyStateMessage: String {
    switch self {
    case .overview:
      "Net worth, cash flow and budgets appear here once a ledger is open."
    case .onboarding:
      "Choose a Money Manager backup from Android, or an existing ledger, to begin."
    case .importReview:
      "Choose a Money Manager backup from Android and check it here before it becomes a ledger."
    case .accounts:
      "Accounts appear here once a ledger is open."
    case .ledger:
      "Transactions appear here once a ledger is open."
    case .toReview:
      "Entries the app adds for you wait here after a ledger is open."
    case .receipts:
      "Receipt images stay private. OCR suggestions require explicit review and never write automatically."
    case .localAccess:
      "The view is read-only, opens only with a pairing link, and stops when the Mac locks or sleeps."
    case .categories:
      "Categories appear here once a ledger is open."
    case .tags:
      "Tags, templates and memos are listed from the opened ledger."
    case .transfers:
      "Linked transfers are listed from the opened ledger."
    case .recurrence:
      "Recurrence rules are listed from the opened ledger."
    case .installments:
      "Installment plans are listed from the opened ledger."
    case .budgets:
      "Budgets are listed from the opened ledger."
    case .insights:
      "Reports appear here once a ledger is open, each with a table that adds up to it."
    case .search:
      "Search looks through the ledger that is open."
    case .backupRestore:
      "Save an exact copy of your ledger, or bring one back."
    case .settings:
      "Reduced motion and privacy redaction stay enabled."
    case .about:
      "About needs no ledger."
    }
  }
}
