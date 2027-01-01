import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
internal import MMImport
import SwiftUI
import os
import UniformTypeIdentifiers

public struct LedgerAtlasRootView: View {
  /// The window's size on first launch: wide enough for every button of Transactions' toolbar
  /// beside the sidebar. At 980 pt the inspector's button went into the overflow menu.
  public static let defaultWindowSize = CGSize(width: 1120, height: 740)
  package static let createLedgerActionLabel = "Create Ledger"
  package static let openLedgerActionLabel = "Open Ledger"
  package static let createLedgerPanelMessage =
    "Name the new ledger. Ledger Atlas keeps it in its own storage; use Backup to save copies anywhere."
  package static let openLedgerPanelMessage =
    "Choose a Ledger Atlas ledger. A ledger from elsewhere is copied into Ledger Atlas; the original is not changed."

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var selection: AppDestination
  /// Which columns show. The sidebar's own toggle and ⌃⌘S change it; tests start with the
  /// detail alone to capture the table and inspector at a small display's width.
  @State private var columnVisibility: NavigationSplitViewVisibility
  @State private var session: LedgerSession
  @State private var appLock: LedgerAppLock
  @State private var exchangeRates = ExchangeRateUpdater { try await ExchangeRateFeed.download() }
  @State private var journey = LedgerJourney()
  @State private var portal = LedgerPortalController()
  @State private var productSettings: LedgerProductSettings
  /// The day balances are as of (#264), in the time zone Settings names. It moves at midnight
  /// with `dayChanges`, so an entry dated tomorrow counts tomorrow without a restart.
  private var balanceDay: SourceLocalDate {
    _ = dayChanges
    return todayOverride?() ?? LedgerPeriodRule.today(in: productSettings.timeZone)
  }
  @State private var dayChanges = 0
  private struct SidebarKey: Equatable {
    let generation: Int
    let day: SourceLocalDate
  }
  /// Keeps a dropped file as a receipt of a transaction; nil while the ledger is read-only.
  private var attachReceipt: LedgerReceiptAttacher? {
    journey.isEditing
      ? LedgerReceiptAttacher(journey: journey, hidesAmounts: productSettings.hidesAmounts) : nil
  }
  /// macOS Reduce Motion, or always on when Settings says so.
  private var effectiveReduceMotion: Bool {
    productSettings.reduceMotion(systemReduceMotion: reduceMotion)
  }
  @State private var pendingIntent: LedgerIntentRequest?
  @State private var upcomingCache = LastValue<UpcomingKey, LedgerUpcoming>()
  @State private var searchCache = LastValue<SearchKey, [SearchResult]>()
  @State private var isChoosingImportSource = false
  /// True from an approved import until the person moves on from its balance receipt.
  @State private var justImported = false
  @State private var lifecycleMessage: String?
  @State private var lifecycleRetryOperation: LedgerLifecycleOperation?
  /// The open ledger opened as it was saved, so an earlier upgrade's recovery copy can go (#196).
  @State private var openedWithoutUpgrade = false
  /// The ledger that couldn't be opened because its receipt key isn't on this Mac (#225).
  @State private var ledgerAwaitingKey: AwaitingKey?
  /// The ledger the app opens when it starts, for the list shown while none is open.
  @State private var lastLedger: URL?
  @State private var lifecycleGeneration = 0
  @State private var lifecycleTask: Task<Void, Never>?
  /// The ledger picked last, until its opening ends: also while the upgrade question is checked.
  @State private var requestedLedger: URL?
  /// An upgrade that was running when the app was locked. It goes on, and the next opening waits
  /// for it: stopping it would throw minutes of work away.
  @State private var upgradeWhileLocked: Task<Void, Never>?
  /// Starts as this Mac's zone, which is where a phone backup was usually made; the import
  /// screen shows it and it can be changed before the backup is read.
  @State private var sourceTimeZoneIdentifier = TimeZone.current.identifier
  /// The account picked in the sidebar or in the Filter menu: Transactions shows its entries.
  @State private var focusedAccountID: String?
  /// Sidebar accounts with balances, rebuilt once per snapshot rather than on every render.
  @State private var sidebarAccounts: [LedgerSidebarAccount] = []
  private let bookmarkStore: SecurityScopedBookmarkStore
  private let intentConsumer: () -> LedgerIntentRequest?
  private let widgetProjectionPublisher: RedactedWidgetProjectionPublisher?
  private let importReviewSummary: ImportReviewSummary
  /// Security-scope access for a ledger URL. Tests pass `{ _ in true }` to open a temporary
  /// ledger outside app storage.
  private let scopeStarter: (URL) -> Bool
  private let scopeStopper: (URL) -> Void
  /// The calendar day Upcoming is made for. Tests fix it so captures read the same every day.
  private let todayOverride: (() -> SourceLocalDate)?
  /// When each ledger was last backed up (#289). Tests don't write it to this Mac's settings.
  @State private var backups: LedgerBackupLog
  private let keepsBackupLog: Bool

  public init(
    initialSelection: AppDestination = .defaultSelection,
    importReviewSummary: ImportReviewSummary? = nil
  ) {
    self.init(
      initialSelection: initialSelection, importReviewSummary: importReviewSummary,
      appLock: LedgerAppLock(), productSettings: .load(),
      bookmarkStore: SecurityScopedBookmarkStore(),
      widgetProjectionPublisher: LedgerWidgetAvailability.publisherForThisBuild(),
      intentConsumer: { LedgerIntentBridge.consume() }, backups: .load())
  }

  package init(
    initialSelection: AppDestination = .defaultSelection,
    importReviewSummary: ImportReviewSummary? = nil,
    appLock: LedgerAppLock,
    productSettings: LedgerProductSettings,
    bookmarkStore: SecurityScopedBookmarkStore,
    widgetProjectionPublisher: RedactedWidgetProjectionPublisher? = nil,
    intentConsumer: @escaping () -> LedgerIntentRequest? = { nil },
    scopeStarter: @escaping (URL) -> Bool = { LedgerLocations.startAccess($0) },
    scopeStopper: @escaping (URL) -> Void = { LedgerLocations.stopAccess($0) },
    initialColumnVisibility: NavigationSplitViewVisibility = .automatic,
    today: (() -> SourceLocalDate)? = nil,
    backups: LedgerBackupLog? = nil
  ) {
    _backups = State(initialValue: backups ?? LedgerBackupLog())
    keepsBackupLog = backups != nil
    _selection = State(initialValue: initialSelection)
    _columnVisibility = State(initialValue: initialColumnVisibility)
    _session = State(
      initialValue: LedgerSession(testingScopeStarter: scopeStarter, testingScopeStopper: scopeStopper))
    _appLock = State(initialValue: appLock)
    _productSettings = State(initialValue: productSettings)
    self.importReviewSummary = importReviewSummary ?? .awaitingSyntheticMetadata
    self.bookmarkStore = bookmarkStore
    self.widgetProjectionPublisher = widgetProjectionPublisher
    self.intentConsumer = intentConsumer
    self.scopeStarter = scopeStarter
    self.scopeStopper = scopeStopper
    self.todayOverride = today
  }

  /// The window with its commands and life cycle. Kept apart from `window`: as one chain of
  /// modifiers, the compiler could not type-check it in reasonable time.
  public var body: some View {
    window
      .task(id: SidebarKey(generation: journey.snapshotGeneration, day: balanceDay)) {
        // The balance sheet walks every entry, so it is built off the main thread; a newer
        // snapshot cancels this task and its result is dropped.
        let snapshot = journey.snapshot
        let day = balanceDay
        if snapshot != nil { noteBackup { $0.watch($1, on: day) } }
        let listed = await Task.detached(priority: .userInitiated) {
          snapshot.map {
            LedgerSidebarAccount.list(
              accounts: $0.accounts, groups: $0.accountGroups, transactions: $0.transactions,
              today: day)
          } ?? []
        }.value
        guard !Task.isCancelled else { return }
        sidebarAccounts = listed
        // A hidden or closed account isn't in the sidebar, but its entries can still be on show.
        if let focused = focusedAccountID,
          snapshot?.accounts.contains(where: { $0.id == focused }) != true
        {
          focusedAccountID = nil
        }
      }
      .toolbar {
        // New and Open Ledger live in the File menu (⇧⌘N, ⌘O); the toolbar keeps the screen's
        // own controls. Locked, there is nothing to act on, so the toolbar is empty. Transactions
        // goes without Import (File menu, ⇧⌘I): its views, Edit and the inspector fill the
        // toolbar at the default window size, and the inspector went into the overflow menu.
        if !appLock.isLocked, session.screen == .loaded, selection != .ledger {
          ToolbarItem {
            Button(action: chooseImportSource) {
              Label("Import", systemImage: "square.and.arrow.down")
            }
            .accessibilityLabel(Self.importBackupActionTitle)
            .accessibilityHint("Updates this ledger or makes a new one from a Money Manager backup. The backup is not changed.")
            .help("Import a Money Manager backup (⇧⌘I)")
            .disabled(journey.backgroundWork != nil)
          }
        }
      }
      .fileImporter(
        isPresented: $isChoosingImportSource, allowedContentTypes: Self.importTypes,
        allowsMultipleSelection: false
      ) { result in
        guard case .success(let urls) = result, let url = urls.first else { return }
        importBackup(from: url)
      }
      .modifier(LedgerUndoRegistration(journey: journey))
      .modifier(
        LedgerQuickEntryDesk(
          journey: journey, isLocked: appLock.isLocked, settings: productSettings))
      .modifier(
        BankImportFlow(
          journey: journey, isLocked: appLock.isLocked, focusedAccountID: focusedAccountID,
          finished: { message in
            lifecycleMessage = message
            selection = .toReview
          }))
      .task {
        if LedgerDemoTour.isRequested {
          await runDemoTour()
          return
        }
        portal.lockDidChange(isLocked: appLock.isLocked)
        if appLock.isLocked { closeLockedLedger() } else { startSavedLedgerReopen() }
      }
      .onReceive(NotificationCenter.default.publisher(for: Self.importBackupRequested)) { _ in
        chooseImportSource()
      }
      .onReceive(NotificationCenter.default.publisher(for: Self.showScreenRequested)) { note in
        guard !appLock.isLocked, let name = note.object as? String,
          let destination = AppDestination(rawValue: name)
        else { return }
        focusedAccountID = nil
        selection = destination
      }
      .onReceive(NotificationCenter.default.publisher(for: Self.createLedgerRequested)) { _ in
        guard !appLock.isLocked else { return }
        createLedger()
      }
      .onReceive(NotificationCenter.default.publisher(for: Self.openLedgerRequested)) { _ in
        guard !appLock.isLocked else { return }
        openLedger()
      }
      .onReceive(NotificationCenter.default.publisher(for: LedgerIntentBridge.didEnqueueNotification)) { _ in
        consumePendingIntentIfUnlocked()
      }
      .onReceive(NotificationCenter.default.publisher(for: LedgerReminderResponder.didOpenReminder)) { _ in
        openReminderIfReady()
      }
      .onChange(of: journey.ledgerURL) { _, ledger in
        portal.ledgerDidChange(to: ledger)
      }
      .onChange(of: selection) { _, destination in
        if destination != .importReview { justImported = false }
      }
      .onChange(of: appLock.isLocked) { _, locked in
        portal.lockDidChange(isLocked: locked)
        if locked {
          closeLockedLedger()
        } else {
          startSavedLedgerReopen()
          consumePendingIntentIfUnlocked()
        }
      }
      .onChange(of: journey.snapshotGeneration) { _, _ in
        // Keep the widget's counts current after every edit.
        guard !appLock.isLocked, journey.snapshot != nil else { return }
        Self.publishWidget(.ready, publisher: widgetProjectionPublisher, journey: journey)
      }
      .onDisappear { lifecycleTask?.cancel() }
      // Fills the window from its top edge: a screen that asks for more height than the window has
      // must lose its foot, not slide its first rows and its title under the toolbar.
      .frame(
        minWidth: 900, maxWidth: .infinity, minHeight: 560, maxHeight: .infinity, alignment: .top)
      .modifier(MeasuresWindowWidth())
  }

  /// The split view and the settings every screen under it reads.
  private var window: some View {
    NavigationSplitView(columnVisibility: $columnVisibility) {
      LedgerSidebar(
        selection: $selection, focusedAccountID: $focusedAccountID,
        accounts: appLock.isLocked ? [] : sidebarAccounts,
        // Every other screen without a ledger offers the import itself, as its main action.
        showsImportCard: !appLock.isLocked && session.screen != .loaded
          && (selection == .settings || selection == .about),
        importDisabled: journey.backgroundWork != nil,
        importBackup: chooseImportSource,
        reviewCount: appLock.isLocked ? 0 : journey.waitingReviewIDs.count)
      .navigationTitle("Ledger Atlas")
      .navigationSplitViewColumnWidth(min: 240, ideal: 250, max: 300)
      .toolbar {
        // Hide amounts (⇧⌘H) sits in the sidebar's part of the toolbar, which has room to
        // spare; in the screen's part it pushed New into the overflow menu at the default size.
        if !appLock.isLocked, session.screen == .loaded {
          ToolbarItem {
            Button {
              productSettings.hidesAmounts.toggle()
            } label: {
              Label(
                productSettings.hidesAmounts ? "Show Amounts" : "Hide Amounts",
                systemImage: productSettings.hidesAmounts ? "eye.slash" : "eye")
            }
            .accessibilityLabel(productSettings.hidesAmounts ? "Show amounts" : "Hide amounts")
            .help(productSettings.hidesAmounts ? "Show amounts (⇧⌘H)" : "Hide amounts (⇧⌘H)")
          }
        }
      }
    } detail: {
      Group {
        if appLock.isLocked {
          LockedSurface(
            lock: appLock,
            unlock: { await appLock.unlockInBackground(with: $0) },
            biometricUnlock: { await appLock.unlockWithBiometrics() })
            .navigationTitle("Ledger Atlas")
            .navigationSubtitle("Locked")
        } else {
          destinationPreview
            .animation(
              MotionPolicy.navigationAnimation(reduceMotion: effectiveReduceMotion),
              value: selection
            )
            // A backup, package or workbook being read or written: the ledger can't change
            // until it ends (#189). The import screen shows its own progress.
            .disabled(isWorkingOnFile)
            .overlay(alignment: .bottom) {
              if isWorkingOnFile, selection != .importReview, let work = journey.backgroundWork {
                ImportProgressView(work: work)
                  .ledgerCard()
                  .padding(LedgerTheme.Space.l)
              }
            }
        }
      }
      // Every screen sits on the same canvas: lists and forms drop their own white or grey
      // scroll background, so the base never changes shade from one screen to the next.
      .scrollContentBackground(.hidden)
      // No opaque white band where a screen's scroll view meets the toolbar (macOS 26). What
      // scrolls under the toolbar fades out there (`toolbarOverBackdrop`), so its title and
      // items stay readable.
      .softScrollEdgeEffect(.top)
      // Fill the whole column, including the strip under the toolbar and, on macOS 26, the part
      // behind the floating sidebar; otherwise the system window colour shows there in light.
      // The backdrop is the canvas plus its colour field, which is what the glass refracts.
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .toolbarOverBackdrop()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)
    ) { _ in dayChanges += 1 }
    // The system speaks of its own midnight; the zone in Settings can have another.
    .task(id: productSettings.timeZone) {
      while !Task.isCancelled {
        let wait = LedgerPeriodRule.secondsUntilTomorrow(in: productSettings.timeZone)
        guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
        dayChanges += 1
      }
    }
    .modifier(
      SavedLedgerUpdates(
        openLedger: journey.ledgerURL, isLocked: appLock.isLocked, open: openSavedLedger))
    // The window's own background is the canvas too: on macOS 26 the toolbar's scroll edge
    // effect is painted in the window colour, which left a white band above most screens.
    .containerBackground(LedgerTheme.canvas, for: .window)
    // The whole app follows the Appearance setting, not just this window (see LedgerAppearance).
    .onChange(of: productSettings.appearance, initial: true) { _, appearance in
      LedgerAppearance.apply(appearance)
    }
    .onReceive(
      NSWorkspace.shared.notificationCenter.publisher(
        for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
    ) { _ in
      // Increase Contrast turned on or off: a forced Light or Dark look must follow it.
      LedgerAppearance.apply(productSettings.appearance)
    }
    .environment(\.ledgerFormatter, LedgerDisplayFormatter(settings: productSettings))
    .environment(\.ledgerCategoryColours, journey.categoryColours)
    .modifier(
      LedgerEntriesRouting(
        selection: $selection, focusedAccountID: $focusedAccountID,
        canAdd: !appLock.isLocked && session.screen == .loaded))
    .environment(\.ledgerToday, balanceDay)
    .environment(\.ledgerFirstWeekday, productSettings.periodRule.firstWeekday)
    .environment(\.ledgerMonthStartDay, productSettings.periodRule.monthStartDay)
    .environment(\.ledgerReduceMotion, effectiveReduceMotion)
    .environment(\.ledgerAttachReceipt, attachReceipt)
    .environment(\.ledgerFiles, ledgerFiles)
    .environment(\.ledgerAddRecoveryKey, addRecoveryKeyAction)
    .environment(\.ledgerAmountColors, productSettings.amountColors)
    .focusedSceneValue(\.ledgerHidesAmounts, $productSettings.hidesAmounts)
    .onChange(of: productSettings.hidesAmounts) { productSettings.save() }
    .onChange(of: productSettings, initial: true) { _, settings in portal.pageSettings = settings }
    // Off, the default: this returns at once and the app connects to nothing (#295).
    .task(id: ExchangeRateSchedule(frequency: productSettings.exchangeRates, isLocked: appLock.isLocked)) {
      await exchangeRates.follow(
        productSettings.exchangeRates, paused: appLock.isLocked || LedgerDemoTour.isRequested)
    }
    .tint(LedgerTheme.accent)
  }

  private var addRecoveryKeyAction: LedgerAddRecoveryKeyAction? {
    guard let ledgerAwaitingKey else { return nil }
    return LedgerAddRecoveryKeyAction(ledger: ledgerAwaitingKey.url) {
      Task { await addRecoveryKey() }
    }
  }

  private var isWorkingOnFile: Bool {
    if case .workingOnFile = journey.backgroundWork { true } else { false }
  }

  /// The app's ledger storage, for the Backup screen's list when the open ledger is in it, and for
  /// Welcome and "Ledger unavailable" while none is open.
  private var ledgerFiles: LedgerFilesAccess? {
    guard !appLock.isLocked, SavedLedgers.shared.hasFiles else { return nil }
    switch session.screen {
    case .loading: return nil
    case .loaded: guard selection == .backupRestore, journey.ledgerURL != nil else { return nil }
    case .noLedger, .unavailable: break
    }
    guard let directory = try? LedgerLocations.ledgersDirectory() else { return nil }
    if let open = journey.ledgerURL, !LedgerLocations.isInside(open, directory) { return nil }
    return LedgerFilesAccess(
      directory: directory, openLedger: journey.ledgerURL, lastLedger: lastLedger,
      canRemoveRecoveryCopy: openedWithoutUpgrade, open: openSavedLedger)
  }

  private func noteLastLedger() {
    switch bookmarkStore.reopen(.canonicalLedger) {
    case .resolved(let url), .stale(let url): lastLedger = url
    case .missing, .corrupt: lastLedger = nil
    }
  }

  private static var importTypes: [UTType] {
    var types: [UTType] = [.database, .data]
    if let sqlite = UTType(filenameExtension: "sqlite") { types.insert(sqlite, at: 0) }
    types.insert(Self.moneyManagerBackupType, at: 0)
    return types
  }

  /// Declared in the app's Info.plist, so the import panel names and offers .mmbak files.
  package static let moneyManagerBackupType =
    UTType("com.praxstack.ledgeratlas.money-manager-backup")
    ?? UTType(filenameExtension: "mmbak", conformingTo: .data) ?? .data

  private static var ledgerTypes: [UTType] {
    if let sqlite = UTType(filenameExtension: "sqlite") { return [sqlite, .database] }
    return [.database]
  }

  private static var packageTypes: [UTType] {
    if let package = UTType(filenameExtension: "ledgerpackage") { return [package, .data] }
    return [.data]
  }

  package static let importBackupActionTitle = "Import Money Manager Backup…"
  /// Posted by the File menu's import command.
  public static let importBackupRequested = Notification.Name("LedgerAtlas.importBackupRequested")
  /// File > New Ledger… and File > Open Ledger… (the app's menu commands post these).
  public static let createLedgerRequested = Notification.Name("LedgerAtlas.createLedgerRequested")
  /// Posted by File > New Transaction….
  static let newTransactionRequested = Notification.Name("LedgerAtlas.newTransactionRequested")
  /// Posted with the URL of a ledger in app storage.
  public static let openSavedLedgerRequested = Notification.Name(
    "LedgerAtlas.openSavedLedgerRequested")
  public static let openLedgerRequested = Notification.Name("LedgerAtlas.openLedgerRequested")
  /// Posted by the Go menu and Settings… (`LedgerGoCommands`) with the screen's raw name as the
  /// object; the window shows that screen.
  public static let showScreenRequested = Notification.Name("LedgerAtlas.showScreenRequested")

  /// Shows the import screen and its file panel.
  private func chooseImportSource() {
    guard !appLock.isLocked, journey.backgroundWork == nil, canImportNow() else { return }
    selection = .importReview
    isChoosingImportSource = true
  }

  /// A ledger that finishes opening replaces whatever is on screen, so an import started before
  /// that would be thrown away.
  private func canImportNow() -> Bool {
    guard case .loading = session.state else { return true }
    let alert = NSAlert()
    alert.messageText = "A ledger is still opening"
    alert.informativeText = LedgerUpgradeWording.importMustWait
    alert.addButton(withTitle: "OK")
    alert.runModal()
    return false
  }

  /// Starts importing a Money Manager backup, from Import Backup or from Open Ledger when the
  /// picked file turns out to be a backup.
  ///
  /// With a ledger from an earlier backup open, it first asks whether this one updates it.
  private func importBackup(from url: URL, asNewLedger: Bool = false) {
    guard !appLock.isLocked, canImportNow() else { return }
    var update: (ledger: URL, timeZone: SourceTimeZone)?
    if !asNewLedger, let ledger = journey.updatableLedger {
      switch Self.chooseImportTarget(ledger: ledger.ledger.deletingPathExtension().lastPathComponent)
      {
      case .cancel: return
      case .newLedger: break
      case .update: update = ledger
      }
    }
    guard url.startAccessingSecurityScopedResource() else {
      recordFlowFailure("Ledger access was not granted.", publishingWidget: .permissionDenied)
      return
    }
    // The backup is read in the background, so access ends when that work does, not here.
    var handedOff = false
    defer { if !handedOff { url.stopAccessingSecurityScopedResource() } }
    // An update must read the backup's times the way the first import did, or every entry would
    // look changed.
    guard
      let sourceTimeZone = update?.timeZone
        ?? (try? SourceTimeZone(ianaIdentifier: sourceTimeZoneIdentifier))
    else {
      journey.recordFailure("Choose the backup's source time zone before import.")
      return
    }
    do {
      try bookmarkStore.save(url, for: .importSource)
    } catch {
      recordFlowFailure("Import access could not be retained.", publishingWidget: .reopenRequired)
      return
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    guard
      (try? FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true)) != nil
    else {
      journey.recordFailure(
        "The import could not be prepared on this Mac. Free some space, then import again.")
      return
    }
    // The staging copy is scratch; the approved ledger goes to app storage so it survives.
    guard let ledgers = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let canonical =
      update?.ledger ?? LedgerLocations.availableURL(named: "Money Manager import", in: ledgers)
    let updating = update != nil
    handedOff = true
    Task {
      defer { url.stopAccessingSecurityScopedResource() }
      let entries = await Task.detached { ImportMemory.entryCount(of: url) }.value ?? 0
      if let bytes = ImportMemory.bytesNeeded(entries: entries),
        !Self.confirmLargeImport(entries: entries, bytes: bytes)
      {
        try? FileManager.default.removeItem(at: directory)
        return
      }
      // The app may have been locked, or an import started, while the question was open.
      guard !appLock.isLocked else {
        try? FileManager.default.removeItem(at: directory)
        return
      }
      await journey.selectSourceInBackground(
        url, stagingDatabaseURL: directory.appendingPathComponent("stage.sqlite"),
        canonicalDatabaseURL: canonical, sourceTimeZone: sourceTimeZone, updating: updating)
      if let better = journey.betterTimeZones, let zone = sourceTimeZone.ianaIdentifier,
        !appLock.isLocked, Self.confirmKeepingTimeZone(zone, better: better),
        !appLock.isLocked
      {
        await journey.selectSourceInBackground(
          url, stagingDatabaseURL: directory.appendingPathComponent("stage-kept-zone.sqlite"),
          canonicalDatabaseURL: canonical, sourceTimeZone: sourceTimeZone, keepingTimeZone: true)
      }
      explainStoppedUpdate(backup: url)
    }
  }

  private static func confirmLargeImport(entries: Int, bytes: UInt64) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Import a very large backup?"
    alert.informativeText = ImportReviewWording.largeImport(
      entries: entries, bytes: bytes, physicalMemory: ProcessInfo.processInfo.physicalMemory)
    alert.addButton(withTitle: "Import Anyway")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// True to import with `zone` anyway. Otherwise the message on the import screen says which time
  /// zones fit more, next to where one is chosen.
  private static func confirmKeepingTimeZone(
    _ zone: String, better: MoneyManagerV19AdapterError.BetterTimeZones
  ) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Was the phone mostly in \(zone)?"
    alert.informativeText = ImportReviewWording.keepTimeZoneQuestion(zone, better: better)
    alert.addButton(withTitle: "Choose Another Time Zone")
    alert.addButton(withTitle: "Keep \(zone)")
    return alert.runModal() == .alertSecondButtonReturn
  }

  private enum ImportTarget { case update, newLedger, cancel }

  private static func chooseImportTarget(ledger: String) -> ImportTarget {
    let alert = NSAlert()
    alert.messageText = "Update “\(ledger)” with this backup?"
    alert.informativeText = LedgerUpdateWording.offerMessage
    alert.addButton(withTitle: "Update This Ledger")
    alert.addButton(withTitle: "Import as New Ledger")
    alert.addButton(withTitle: "Cancel")
    switch alert.runModal() {
    case .alertFirstButtonReturn: return .update
    case .alertSecondButtonReturn: return .newLedger
    default: return .cancel
    }
  }

  /// When an update stopped, says why and goes back to the ledger, which is as it was.
  private func explainStoppedUpdate(backup: URL?) {
    guard let error = journey.updateFailure, let message = journey.lastFailure else { return }
    let alert = NSAlert()
    alert.messageText = LedgerUpdateWording.failureTitle(error)
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    let offersNewLedger = backup != nil && LedgerUpdateWording.suggestsNewLedger(error)
    if offersNewLedger { alert.addButton(withTitle: "Import as New Ledger") }
    if alert.runModal() == .alertSecondButtonReturn, let backup {
      importBackup(from: backup, asNewLedger: true)
    } else {
      leaveImport()
    }
  }

  /// Cancel on the review, while there is one. Kept out of the screen's own body, where the compiler
  /// could not work out the type.
  private var cancelReview: (() -> Void)? {
    guard journey.phase == .reviewing || journey.phase == .blocked else { return nil }
    return { leaveImport() }
  }

  /// Drops the import under review and goes back to the ledger that was open before it.
  private func leaveImport() {
    journey.closeLedger()
    startSavedLedgerReopen()
    selection = productSettings.startScreen
  }

  /// New ledgers live in app storage (see `LedgerLocations`), so creating one only asks for a
  /// name.
  private func createLedger() {
    guard !appLock.isLocked, !isWorkingOnFile else { return }
    let alert = NSAlert()
    alert.messageText = Self.createLedgerActionLabel
    alert.informativeText = Self.createLedgerPanelMessage
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = "My Ledger"
    alert.accessoryView = field
    alert.addButton(withTitle: "Create")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    performLedgerSelection(
      .create, url: LedgerLocations.availableURL(named: field.stringValue, in: directory))
  }

  /// Makes the made-up demo household in app storage and opens it, so a new person can look
  /// around before importing. It is an ordinary ledger they can delete.
  private func openSampleLedger() {
    guard !appLock.isLocked, !isWorkingOnFile else { return }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let url = LedgerLocations.availableURL(named: "Sample Household", in: directory)
    do {
      try LedgerDemoTour.makeDemoLedger(at: url, withBalanceReceipt: false, today: balanceDay)
    } catch {
      journey.recordFailure("The sample ledger could not be made.")
      return
    }
    performLedgerSelection(.open, url: url)
  }

  /// Opens a ledger from the list of ones already in app storage, where it is.
  private func openSavedLedger(_ url: URL) {
    guard !appLock.isLocked, url != journey.ledgerURL else { return }
    performLedgerSelection(.open, url: url)
  }

  /// A ledger already in app storage opens in place. One from anywhere else is copied in first,
  /// because the sandbox will not let SQLite write its journal next to a picked file.
  private func openLedger() {
    guard !appLock.isLocked, journey.backgroundWork == nil else { return }
    let directory = try? LedgerLocations.ledgersDirectory()
    let panel = NSOpenPanel()
    panel.title = Self.openLedgerActionLabel
    panel.prompt = "Open"
    panel.message = Self.openLedgerPanelMessage
    panel.allowedContentTypes = Self.ledgerTypes
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.directoryURL = directory
    guard panel.runModal() == .OK, let picked = panel.url, let directory else { return }
    if LedgerLocations.isInside(picked, directory) {
      performLedgerSelection(.open, url: picked)
      return
    }
    guard picked.startAccessingSecurityScopedResource() else {
      journey.recordFailure("Ledger access was not granted. Choose Open Ledger to retry.")
      return
    }
    // The file is read and copied off the main thread, so access ends when that work does.
    Task {
      defer { picked.stopAccessingSecurityScopedResource() }
      // A Money Manager backup is easy to pick here by mistake. Offer to import it instead of
      // copying it in and failing to open it.
      guard
        let isBackup = try? await journey.workOnFile(
          "Checking the file…", { LedgerJourney.isMoneyManagerBackup(picked) })
      else {
        // Something else finished or was still running, such as a ledger that opened.
        reportNotOpened(LedgerUpgradeWording.pickAgain(picked))
        return
      }
      if isBackup {
        if Self.confirmImportInsteadOfOpen(picked) {
          selection = .importReview
          importBackup(from: picked)
        }
        return
      }
      do {
        let copy = try await journey.workOnFile("Copying the ledger…") {
          try LedgerLocations.importCopy(of: picked, into: directory)
        }
        // Locked or closed meanwhile: the copy stays in app storage, where Open Ledger finds it.
        guard let copy else { return }
        // A copy that turns out not to be a ledger is removed again.
        performLedgerSelection(.open, url: copy, removingCopyIfRefused: true)
      } catch is LedgerLocations.UnfinishedSave {
        reportNotOpened(LedgerUpgradeWording.unfinishedSave(picked))
      } catch {
        reportNotOpened(
          "The ledger could not be copied into Ledger Atlas. The original is unchanged.")
      }
    }
  }

  /// Says why a picked file was not opened. With a ledger open, the screen shown may have no place
  /// for it (Overview has none), so an alert says it (#312). Nothing is said on the lock screen.
  private func reportNotOpened(_ message: String) {
    guard !appLock.isLocked else { return }
    guard session.screen == .loaded else {
      journey.recordFailure(message)
      return
    }
    let alert = NSAlert()
    alert.messageText = "The file was not opened"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.runModal()
  }

  private static func confirmImportInsteadOfOpen(_ url: URL) -> Bool {
    let alert = NSAlert()
    alert.messageText = "This is a Money Manager backup"
    alert.informativeText = importInsteadOfOpenExplanation(url.lastPathComponent)
    alert.addButton(withTitle: "Import Backup")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }

  package static func importInsteadOfOpenExplanation(_ name: String) -> String {
    "“\(name)” is a Money Manager backup, not a Ledger Atlas ledger. Import it to make a new ledger from it. You review everything before it is saved, and the backup itself is never changed."
  }

  /// Waits for the upgrade the lock left running, showing that it still is.
  private func finishUpgradeWhileLocked(generation: Int) async {
    guard let running = upgradeWhileLocked else { return }
    session.beginOpening(nil, upgrading: true)
    await running.value
    guard lifecycleGeneration == generation else { return }
    upgradeWhileLocked = nil
    session.close()
  }

  private func performLedgerSelection(
    _ operation: LedgerLifecycleOperation, url: URL?, removingCopyIfRefused: Bool = false,
    upgradeAgreed: Bool = false, saying done: String? = nil
  ) {
    guard !appLock.isLocked, let url else { return }
    // Asked again for the ledger already being opened: the opening under way is the answer.
    if operation == .open,
      LedgerLocations.isSameFile(url, session.openingLedger)
        || LedgerLocations.isSameFile(url, requestedLedger)
    {
      return
    }
    lifecycleTask?.cancel()
    lifecycleGeneration &+= 1
    requestedLedger = operation == .open ? url : nil
    let generation = lifecycleGeneration
    lifecycleTask = Task {
      await finishUpgradeWhileLocked(generation: generation)
      let outcome = await Self.performLedgerSelection(
        operation, url: url, bookmarkStore: bookmarkStore,
        widgetPublisher: widgetProjectionPublisher, journey: journey, session: session,
        scopeStarter: scopeStarter, scopeStopper: scopeStopper,
        confirmUpgrade: { upgradeAgreed ? true : Self.confirmUpgrade(of: $0, size: $1) },
        isCurrent: { !appLock.isLocked && lifecycleGeneration == generation })
      if removingCopyIfRefused, Self.shouldRemoveRefusedCopy(outcome) {
        LedgerLocations.removeLedgerFiles(at: url)
        SavedLedgers.shared.refresh(locked: appLock.isLocked)
      }
      guard lifecycleGeneration == generation else {
        recordSupersededPublication(outcome)
        return
      }
      requestedLedger = nil
      lifecycleMessage = Self.messageAfterOpening(outcome, saying: done)
      lifecycleRetryOperation = outcome.retryOperation
      openedWithoutUpgrade = outcome.kind == .opened
      ledgerAwaitingKey = nil
      noteLastLedger()
      if [.created, .opened, .upgraded].contains(outcome.kind) {
        // Overview has no place for a message, so the screen that was used says what was done.
        selection = done == nil ? productSettings.startScreen : .backupRestore
      } else if outcome.needsRecoveryKey {
        ledgerAwaitingKey = AwaitingKey(url: url, upgradeAgreed: upgradeAgreed, done: done)
        await addRecoveryKey(removingCopyIfRefused: removingCopyIfRefused)
      } else if outcome.failure == .recoveryImageExists, clearOldRecoveryCopy(of: url) {
        performLedgerSelection(.open, url: url, saying: done)
      }
    }
  }

  /// What was done with a file, once the ledger it made is open. Anything else says how the
  /// opening went.
  package static func messageAfterOpening(
    _ outcome: LedgerLifecycleOutcome, saying done: String?
  ) -> String? {
    guard let done, [.opened, .upgraded].contains(outcome.kind) else { return outcome.message }
    return done
  }

  /// A ledger that needs its recovery key, and what was already agreed and is to be said when it
  /// opens, also when the key is only chosen later.
  private struct AwaitingKey {
    let url: URL
    var upgradeAgreed = false
    var done: String?
  }

  /// Asks for the recovery key of the ledger that couldn't be opened without it, and opens that
  /// ledger once the key is added. Cancelling keeps the ledger; the closed screen offers this
  /// again, also when the saved ledger couldn't reopen at launch (#225).
  private func addRecoveryKey(removingCopyIfRefused: Bool = false) async {
    guard !appLock.isLocked, let awaiting = ledgerAwaitingKey else { return }
    let url = awaiting.url
    let mismatch = lifecycleMessage == Self.receiptKeyMismatchExplanation
    guard let key = chooseRecoveryKey(replacingStoredKey: mismatch) else { return }
    let generation = lifecycleGeneration
    let scoped = scopeStarter(url)
    // Checking the key replays the ledger's import graph, so it runs off the main actor.
    defer { if scoped { scopeStopper(url) } }
    var installed = await Self.installRecoveryKey(key, for: url, replacing: false)
    guard lifecycleGeneration == generation else { return }
    if case .failure(LedgerReceiptTrustError.storedKeyIsWrong) = installed {
      guard Self.confirmReplacingStoredKey() else { return }
      installed = await Self.installRecoveryKey(key, for: url, replacing: true)
      guard lifecycleGeneration == generation else { return }
    }
    guard recoveryKeyInstalled(installed) else { return }
    performLedgerSelection(
      .open, url: url, removingCopyIfRefused: removingCopyIfRefused,
      upgradeAgreed: awaiting.upgradeAgreed, saying: awaiting.done)
  }

  /// Other ledgers in app storage may have been made from the same backup and then share the
  /// stored key, so they are checked before it is replaced (#226).
  private static func installRecoveryKey(
    _ key: Data, for url: URL, replacing: Bool
  ) async -> Result<Void, any Error> {
    await Task.detached(priority: .userInitiated) {
      Result {
        let others = LedgerLocations.ledgers(in: try LedgerLocations.ledgersDirectory()).map(\.url)
        try LedgerStore.installRecoveryKey(
          key, for: url, replacing: replacing, keepingKeyFor: others)
      }
    }.value
  }

  private static func confirmReplacingStoredKey() -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Replace the receipt key stored on this Mac?"
    alert.informativeText = replaceStoredKeyExplanation
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Replace Stored Key")
    return alert.runModal() == .alertSecondButtonReturn
  }

  /// A recovery copy from an earlier upgrade stops the next one (#196). Offers to move it to the
  /// Trash; true when it is gone and the ledger can be opened again.
  private func clearOldRecoveryCopy(of url: URL) -> Bool {
    guard let directory = try? LedgerLocations.ledgersDirectory(),
      LedgerFilesCard.confirm(
        "An old recovery copy is in the way",
        "This ledger needs an upgrade, and the copy kept by an earlier upgrade is still beside it. Move that old copy to the Trash and open the ledger again? The ledger itself isn't touched, and the upgrade keeps a new copy.")
    else { return false }
    do {
      try LedgerLocations.moveRecoveryImageToTrash(of: url, in: directory)
      return true
    } catch {
      lifecycleMessage = nil
      journey.recordFailure("The old recovery copy could not be moved to the Trash. Nothing was changed.")
      return false
    }
  }

  /// A ledger with imported history needs its receipt key, which stays on the Mac that made it.
  /// Asks for the recovery key file saved there and returns its contents, or nil when the person
  /// cancels or the file can't be read (#182). The caller checks it against the ledger.
  private func chooseRecoveryKey(replacingStoredKey: Bool = false) -> Data? {
    let alert = NSAlert()
    alert.messageText =
      replacingStoredKey
      ? "The receipt key on this Mac doesn't match this ledger"
      : "This ledger's receipt key isn't on this Mac"
    alert.informativeText =
      replacingStoredKey ? Self.receiptKeyMismatchExplanation : Self.receiptKeyMissingExplanation
    alert.addButton(withTitle: "Choose Recovery Key…")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let panel = NSOpenPanel()
    panel.title = "Choose the ledger's recovery key"
    panel.prompt = "Use Key"
    panel.allowedContentTypes = Self.recoveryKeyTypes
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let file = panel.url else { return nil }
    let scoped = file.startAccessingSecurityScopedResource()
    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
    do {
      // A recovery key file is under 200 bytes; reading a little more is enough to refuse a
      // large file without loading it.
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      return try handle.read(upToCount: 2_048) ?? Data()
    } catch {
      lifecycleMessage = nil
      journey.recordFailure(Self.recoveryKeyFailureMessage(for: error))
      return nil
    }
  }

  /// Reports the result of checking and storing a recovery key. True when it was stored.
  private func recoveryKeyInstalled(_ result: Result<Void, any Error>) -> Bool {
    switch result {
    case .success:
      lifecycleMessage = Self.recoveryKeyInstalledMessage
      return true
    case .failure(let error):
      // The missing-key explanation would otherwise stay on screen over this error.
      lifecycleMessage = nil
      journey.recordFailure(Self.recoveryKeyFailureMessage(for: error))
      return false
    }
  }

  /// Saves the open ledger's recovery key, to keep with its backups.
  private func saveRecoveryKey() {
    guard let ledger = journey.ledgerURL else { return }
    let file: Data
    do {
      guard let made = try LedgerReceiptTrust.recoveryKeyFile(for: ledger) else {
        if LedgerReceiptTrust.hasImportedHistory(at: ledger) {
          lifecycleMessage = nil
          journey.recordFailure(Self.recoveryKeyUnavailableMessage)
        } else {
          lifecycleMessage = Self.recoveryKeyNotNeededMessage
        }
        return
      }
      file = made
    } catch {
      journey.recordFailure("The recovery key could not be read from this Mac.")
      return
    }
    let panel = NSSavePanel()
    panel.title = "Save recovery key"
    panel.message = Self.recoveryKeySavePanelMessage
    panel.allowedContentTypes = Self.recoveryKeyTypes
    panel.nameFieldStringValue =
      "\(ledger.deletingPathExtension().lastPathComponent) recovery key.ledgerkey"
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    do {
      // Owner-only (0600) from the start, never following a link or replacing a file. The
      // sandbox lets the app write the picked file but nothing beside it.
      try LedgerPortablePackageFile.publish(file, to: destination)
      lifecycleMessage = Self.recoveryKeySavedMessage
    } catch LedgerPortablePackageFile.Error.destinationExists {
      journey.recordFailure(Self.destinationExistsMessage)
    } catch {
      journey.recordFailure("The recovery key could not be saved there. Choose another place.")
    }
  }

  /// Open Ledger copies an outside file into app storage first. When the store says the copy is
  /// not a ledger it could ever open, the copy is only clutter, so it goes. The original stays.
  package static func shouldRemoveRefusedCopy(_ outcome: LedgerLifecycleOutcome) -> Bool {
    outcome.upgradeDeclined
      || outcome.kind == .failed
        && [.invalidStore, .unsupportedStore].contains(outcome.failure)
  }

  private func startSavedLedgerReopen() {
    guard !appLock.isLocked else { return }
    lifecycleTask?.cancel()
    lifecycleGeneration &+= 1
    requestedLedger = nil
    let generation = lifecycleGeneration
    lifecycleTask = Task {
      await finishUpgradeWhileLocked(generation: generation)
      let outcome = await Self.reopenSavedLedger(
        bookmarkStore: bookmarkStore, widgetPublisher: widgetProjectionPublisher,
        journey: journey, session: session,
        scopeStarter: scopeStarter, scopeStopper: scopeStopper,
        confirmUpgrade: { Self.confirmUpgrade(of: $0, size: $1) },
        isCurrent: { !appLock.isLocked && lifecycleGeneration == generation })
      guard lifecycleGeneration == generation else {
        recordSupersededPublication(outcome)
        return
      }
      lifecycleMessage = outcome.message
      lifecycleRetryOperation = outcome.retryOperation
      openedWithoutUpgrade = outcome.kind == .opened
      ledgerAwaitingKey = nil
      noteLastLedger()
      if outcome.needsRecoveryKey {
        switch bookmarkStore.reopen(.canonicalLedger) {
        case .resolved(let url), .stale(let url): ledgerAwaitingKey = AwaitingKey(url: url)
        case .missing, .corrupt: break
        }
      }
      // Reopening at launch or after unlock lands on the start screen chosen in Settings.
      if [.opened, .upgraded].contains(outcome.kind) { selection = productSettings.startScreen }
      // A Shortcuts request that launched the app was queued before this view listened, so it
      // is taken here, once the ledger is back. Its screen wins over the start screen.
      if let pendingIntent { route(pendingIntent) }
      consumePendingIntentIfUnlocked()
      openReminderIfReady()
    }
  }

  /// See `LedgerDemoTour`. Creates the synthetic demo ledger, opens it like Open Ledger does,
  /// saves one PNG per screen, writes `tour.txt` and quits. Prints where the files are.
  private func runDemoTour() async {
    func log(_ line: String) {
      FileHandle.standardOutput.write(Data("[demo-tour] \(line)\n".utf8))
    }
    do {
      let output = try LedgerDemoTour.outputDirectory()
      log("output \(output.path)")
      guard !appLock.isLocked else {
        log("refused: App Lock is on")
        NSApplication.shared.terminate(nil)
        return
      }
      if LedgerDemoTour.isUpgradeCheck {
        let started = Date()
        let outcome = await Self.reopenSavedLedger(
          bookmarkStore: bookmarkStore, widgetPublisher: widgetProjectionPublisher,
          journey: journey, session: session, scopeStarter: scopeStarter,
          scopeStopper: scopeStopper)
        log(
          "upgrade check: \(outcome.kind) failure=\(outcome.failure.map { "\($0)" } ?? "none"), \(journey.snapshot?.transactions.count ?? -1) transactions after \(Int(Date().timeIntervalSince(started)))s \(outcome.message ?? "")"
        )
        NSApplication.shared.terminate(nil)
        return
      }
      guard let url = try LedgerDemoTour.demoLedgerURL(in: LedgerLocations.ledgersDirectory())
      else {
        log("refused: this Mac already has ledgers; the tour only runs on a fresh install")
        NSApplication.shared.terminate(nil)
        return
      }
      // A second CI launch imports a full-size made-up backup that the script put in this
      // app's temporary folder, instead of touring the screens again.
      if let name = LedgerDemoTour.fullSizeBackupName {
        await runImportCheck(
          log, backup: FileManager.default.temporaryDirectory.appendingPathComponent(name))
        log("done")
        NSApplication.shared.terminate(nil)
        return
      }
      defer {
        session.close()
        journey.closeLedger()
        bookmarkStore.clear()
        LedgerDemoTour.removeDemoLedger(at: url)
      }
      let options = NSWorkspace.shared
      log("reduce transparency \(options.accessibilityDisplayShouldReduceTransparency)")
      log("reduce motion \(options.accessibilityDisplayShouldReduceMotion)")
      // The first-launch screen as a new person sees it, once the window has settled.
      try await Task.sleep(for: .milliseconds(1_500))
      log("showing 00-welcome.png")
      try await Task.sleep(for: .milliseconds(2_500))
      for line in LedgerDemoTour.layoutReport("Welcome") { log(line) }
      try LedgerDemoTour.makeDemoLedger(at: url, today: balanceDay, withBinaryNoise: true)
      log("demo ledger created")
      performLedgerSelection(.open, url: url)
      for _ in 0..<100 where journey.snapshot == nil {
        try await Task.sleep(for: .milliseconds(200))
      }
      log(journey.snapshot == nil ? "ledger did not open: \(journey.lastFailure ?? lifecycleMessage ?? "-")" : "ledger opened")
      var lines: [String] = []
      for (index, destination) in LedgerDemoTour.destinations.enumerated() {
        selection = destination
        let name = String(format: "%02d-%@.png", index + 1, destination.rawValue)
        // The CI script photographs the real screen when it reads this line.
        log("showing \(name)")
        try await Task.sleep(for: .milliseconds(2_500))
        let saved = LedgerDemoTour.capture(to: output.appendingPathComponent(name))
        for line in LedgerDemoTour.layoutReport(destination.title) { log(line) }
        // CI's screen is 1024 pt wide, so this is the toolbar in a narrow window.
        if destination == .ledger { log(LedgerDemoTour.toolbarReport()) }
        lines.append("\(name)\t\(destination.title)\t\(saved ? "ok" : "failed")")
        log("\(destination.title): \(saved ? "saved" : "capture failed")")
      }
      // Screen photographs only: the app's own captures can't show content under a soft edge.
      var number = LedgerDemoTour.destinations.count
      for appearance in [LedgerProductSettings.Appearance.light, .dark] {
        LedgerAppearance.apply(appearance)
        if appearance == .dark {
          // Overview from its top in dark too: the net worth and its chart.
          number += 1
          selection = .overview
          try await Task.sleep(for: .milliseconds(1_000))
          log("showing \(number)-overview-dark.png")
          try await Task.sleep(for: .milliseconds(2_500))
        }
        for destination in LedgerDemoTour.scrolled {
          number += 1
          selection = destination
          try await Task.sleep(for: .milliseconds(1_000))
          LedgerDemoTour.scrollToMiddle()
          log("showing \(number)-\(destination.rawValue)-scrolled-\(appearance.rawValue).png")
          try await Task.sleep(for: .milliseconds(2_500))
        }
      }
      LedgerAppearance.apply(productSettings.appearance)
      // Transactions the way a new window shows it: at the default width, opened afresh.
      selection = .overview
      LedgerDemoTour.widenToDefaultWidth()
      try await Task.sleep(for: .milliseconds(1_000))
      selection = .ledger
      try await Task.sleep(for: .milliseconds(1_500))
      log("showing \(number + 1)-ledger-default-width.png")
      try await Task.sleep(for: .milliseconds(2_500))
      log(LedgerDemoTour.toolbarReport())
      // Quick entry from the menu bar, turned on for one photograph.
      UserDefaults.standard.set(true, forKey: LedgerQuickEntry.shownKey)
      LedgerMenuBarItem.shared.update()
      try await Task.sleep(for: .milliseconds(1_000))
      LedgerMenuBarItem.shared.pressed()
      log("showing \(number + 2)-menu-bar-entry.png")
      try await Task.sleep(for: .milliseconds(2_500))
      log("menu bar entry: \(LedgerMenuBarItem.shared.panel?.isVisible == true ? "open" : "not open")")
      LedgerMenuBarItem.shared.pressed()
      // Closing it must not end the app while the app's one window is minimised.
      let main = NSApplication.shared.windows.first { $0.canBecomeMain }
      main?.miniaturize(nil)
      try await Task.sleep(for: .milliseconds(1_500))
      LedgerMenuBarItem.shared.pressed()
      try await Task.sleep(for: .milliseconds(500))
      LedgerMenuBarItem.shared.pressed()
      try await Task.sleep(for: .milliseconds(1_000))
      log("menu bar entry: closed with the window minimised (\(main?.isMiniaturized == true)), still running")
      main?.deminiaturize(nil)
      UserDefaults.standard.removeObject(forKey: LedgerQuickEntry.shownKey)
      LedgerMenuBarItem.shared.update()
      try lines.joined(separator: "\n").write(
        to: output.appendingPathComponent("tour.txt"), atomically: true, encoding: .utf8)
      await runBackupCheck(log)
      await runImportCheck(log)
      log("done")
    } catch {
      log("failed: \(error)")
    }
    NSApplication.shared.terminate(nil)
  }

  /// Save 1:1 backup through the real save window, which gives the sandboxed app just the file
  /// named in it (v1.2.0 failed there). scripts/ci/demo-tour.sh presses Continue, picks a folder
  /// and presses Save when it reads "asking", then compares the file with the checksum in the
  /// message.
  private func runBackupCheck(_ log: (String) -> Void) async {
    selection = .backupRestore
    lifecycleMessage = nil
    NSApplication.shared.activate()
    try? await Task.sleep(for: .milliseconds(1_000))
    log("backup check: asking")
    // Nobody pressed: close the question and the save window rather than wait for ever.
    let giveUp = Timer(timeInterval: 45, repeats: true) { _ in
      MainActor.assumeIsolated {
        if NSApplication.shared.modalWindow != nil { NSApplication.shared.abortModal() }
      }
    }
    RunLoop.main.add(giveUp, forMode: .common)
    // From the run loop, as a button press is: called from this task it would hold the main queue
    // while the save window, another process, needs it.
    await withCheckedContinuation { done in
      RunLoop.main.perform {
        MainActor.assumeIsolated { saveBackup() }
        done.resume()
      }
    }
    giveUp.invalidate()
    for _ in 0..<100 where lifecycleMessage == nil && journey.lastFailure == nil {
      try? await Task.sleep(for: .milliseconds(200))
    }
    log("backup check: \(journey.lastFailure ?? lifecycleMessage ?? "nothing was saved")")
    // Long enough to photograph what the screen says.
    try? await Task.sleep(for: .milliseconds(5_000))
  }

  /// The shipped app's import path, end to end, on a made-up Money Manager backup: Open Ledger
  /// must recognise the backup, the import must finish, the imported ledger must reopen the way it
  /// does at the next launch, and an entry and a transfer from the backup, never edited, must
  /// delete (v1.0.1 called the ledger damaged). CI reads the "import check:" lines (scripts/ci/demo-tour.sh).
  private func runImportCheck(_ log: (String) -> Void, backup given: URL? = nil) async {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "LedgerAtlasImportCheck-\(UUID().uuidString)", isDirectory: true)
    var imported: URL?
    defer {
      session.close()
      journey.closeLedger()
      // Safe: the tour only runs on a Mac with no ledgers (`demoLedgerURL`), so this bookmark
      // can only be the check's own.
      bookmarkStore.clear()
      if let imported { LedgerLocations.removeLedgerFiles(at: imported) }
      try? FileManager.default.removeItem(at: folder)
    }
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let backup = given ?? folder.appendingPathComponent("MM(demo).mmbak")
      if given == nil { try LedgerDemoTour.writeMoneyManagerBackup(to: backup) }
      let started = Date()
      func seconds() -> String { String(format: "%.1fs", Date().timeIntervalSince(started)) }
      log("import check: backup recognised \(LedgerJourney.isMoneyManagerBackup(backup))")
      session.close()
      journey.closeLedger()
      let canonical = LedgerLocations.availableURL(
        named: "Money Manager import", in: try LedgerLocations.ledgersDirectory())
      if given != nil {
        // Long enough to photograph while it is still being read.
        selection = .importReview
        log("showing 91-import-reading.png")
      }
      await journey.selectSourceInBackground(
        backup, stagingDatabaseURL: folder.appendingPathComponent("stage.sqlite"),
        canonicalDatabaseURL: canonical,
        // The made-up full-size backup is dated like a phone in India (+05:30).
        sourceTimeZone: try SourceTimeZone(fixedOffsetSeconds: given == nil ? 0 : 19_800))
      log("import check: review \(journey.phase) after \(seconds()) \(journey.lastFailure ?? "")")
      if given == nil {
        selection = .importReview
        log("showing 89-import-review.png")
        try await Task.sleep(for: .milliseconds(2_500))
      }
      await approveImport()
      // Clean up only what this check published: publication picks another name if the
      // requested one was taken meanwhile, and a failed import publishes nothing.
      imported = journey.ledgerURL
      log(
        "import check: approve \(journey.phase), \(journey.snapshot?.transactions.count ?? -1) transactions after \(seconds()) \(journey.lastFailure ?? "")"
      )
      // What the next launch does: the ledger closes, then reopens from its bookmark.
      session.close()
      journey.closeLedger()
      let outcome = await Self.reopenSavedLedger(
        bookmarkStore: bookmarkStore, widgetPublisher: widgetProjectionPublisher,
        journey: journey, session: session, scopeStarter: scopeStarter, scopeStopper: scopeStopper)
      log(
        "import check: reopen \(outcome.kind) failure=\(outcome.failure.map { "\($0)" } ?? "none") after \(seconds()) \(outcome.message ?? "")"
      )
      // Every launch after the first: nothing changed, so the checks already done are not
      // repeated (#123). A file written moments ago is never remembered as checked.
      try await Task.sleep(for: .seconds(3))
      for _ in 1...2 {
        session.close()
        journey.closeLedger()
        let began = Date()
        let again = await Self.reopenSavedLedger(
          bookmarkStore: bookmarkStore, widgetPublisher: widgetProjectionPublisher,
          journey: journey, session: session, scopeStarter: scopeStarter,
          scopeStopper: scopeStopper)
        let took = String(format: "%.1fs", Date().timeIntervalSince(began))
        log("import check: unchanged \(again.kind) in \(took)")
      }
      if given == nil, let imported { try await runUpdateCheck(log, ledger: imported, in: folder) }
      try journey.performBeginEditing()
      let entries = journey.snapshot?.transactions.filter { $0.currentRevision.revision == 1 } ?? []
      let picked = [
        entries.first { $0.currentRevision.draft.kind != .transfer },
        entries.first { $0.currentRevision.draft.kind == .transfer },
      ].compactMap { $0?.id }
      for id in picked {
        try journey.tombstoneTransaction(
          transactionID: id,
          createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
      }
      let deleted = journey.snapshot?.transactions.filter {
        picked.contains($0.id) && $0.currentRevision.lifecycle == .tombstoned
      }
      log("import check: deleted \(deleted?.count ?? 0) of \(picked.count) imported after \(seconds())")
      log("import check: widget \(widgetProjectionPublisher == nil ? "off in this build" : "on")")
    } catch {
      log("import check: failed \(error)")
    }
  }

  /// Updates the ledger the import check made from a newer backup of the same phone (#174).
  private func runUpdateCheck(_ log: (String) -> Void, ledger: URL, in folder: URL) async throws {
    guard let target = journey.updatableLedger else {
      return log("import check: update failed: the imported ledger can't be updated")
    }
    let backup = folder.appendingPathComponent("MM(newer).mmbak")
    try LedgerDemoTour.writeMoneyManagerBackup(to: backup, newer: true)
    selection = .importReview
    await journey.selectSourceInBackground(
      backup, stagingDatabaseURL: folder.appendingPathComponent("newer-stage.sqlite"), canonicalDatabaseURL: target.ledger,
      sourceTimeZone: target.timeZone, updating: true)
    log("showing 90-update-review.png")
    try await Task.sleep(for: .milliseconds(2_500))
    await approveImport()
    log(
      "import check: update \(journey.phase), \(journey.snapshot?.transactions.count ?? -1) transactions, same name \(journey.ledgerURL == ledger) \(journey.lastFailure ?? "")"
    )
    // The ledger as it was before the update is kept beside it; this check made both.
    let stem = ledger.deletingPathExtension().lastPathComponent
    for kept in LedgerLocations.ledgers(in: ledger.deletingLastPathComponent())
    where kept.name.hasPrefix("\(stem) before ") {
      LedgerLocations.removeLedgerFiles(at: kept.url)
    }
  }

  private func retryLedger(_ operation: LedgerLifecycleOperation) {
    switch operation {
    case .create: createLedger()
    case .open: openLedger()
    }
  }

  private func exportPDFStatement() {
    guard let snapshot = journey.snapshot else {
      journey.recordFailure("Open a ledger before exporting a statement.")
      return
    }
    guard let statement = try? LedgerStatement(snapshot: snapshot) else {
      journey.recordFailure("The report could not be generated.")
      return
    }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType.pdf]
    panel.nameFieldStringValue = "ledger-atlas-statement.pdf"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try LedgerPDFStatementExporter.export(statement, to: url)
    } catch {
      journey.recordFailure("The PDF statement could not be saved.")
    }
  }

  private func exportPeriodStatement(_ report: InsightsReport, title: String, hidingNames: Bool) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType.pdf]
    panel.nameFieldStringValue = "ledger-atlas-statement-\(LedgerPeriodStatistics.isoText(report.period.start)).pdf"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try LedgerPDFStatementExporter.export(
        lines: report.statementLines(redactingNames: hidingNames, title: title), to: url)
    } catch {
      journey.recordFailure("The PDF statement could not be saved.")
    }
  }

  private static let xlsxType = UTType(filenameExtension: "xlsx") ?? .data

  private func exportXLSXWorkbook() {
    guard journey.snapshot != nil else {
      journey.recordFailure("Open a ledger before exporting a workbook.")
      return
    }
    guard Self.confirmPlaintextExport() else { return }
    let panel = NSSavePanel()
    panel.title = "Export XLSX workbook"
    panel.prompt = "Export"
    panel.allowedContentTypes = [Self.xlsxType]
    panel.nameFieldStringValue = "ledger-atlas.xlsx"
    panel.message = "Receipt images aren't included in the workbook. Save 1:1 backup keeps them."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      do {
        if try await journey.exportXLSXInBackground(to: url) {
          lifecycleMessage = "Workbook exported."
        }
      } catch {
        journey.recordFailure("The workbook could not be saved.")
      }
    }
  }

  private func importXLSXWorkbook() {
    guard journey.snapshot != nil else {
      journey.recordFailure("Open a ledger before importing a workbook.")
      return
    }
    let openPanel = NSOpenPanel()
    openPanel.title = "Choose an XLSX workbook"
    openPanel.allowedContentTypes = [Self.xlsxType]
    openPanel.allowsMultipleSelection = false
    openPanel.canChooseDirectories = false
    guard openPanel.runModal() == .OK, let source = openPanel.url else { return }
    Task { await importXLSXWorkbook(from: source) }
  }

  private func importXLSXWorkbook(from source: URL) async {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }

    let plan: LedgerXLSXImportPlan
    do {
      guard let read = try await journey.planXLSXImportInBackground(from: source) else { return }
      plan = read
    } catch LedgerXLSXExchange.Error.invalid(let issues) {
      let alert = NSAlert()
      alert.messageText = "This workbook can't be imported"
      alert.informativeText =
        (issues.prefix(8).map { "• \($0.description)" }
        + (issues.count > 8 ? ["…and \(issues.count - 8) more."] : []))
        .joined(separator: "\n")
      alert.runModal()
      return
    } catch {
      journey.recordFailure("The workbook could not be read. Choose an XLSX file exported from a spreadsheet app.")
      return
    }

    let alert = NSAlert()
    alert.informativeText = LedgerJourney.xlsxImportPreview(plan)
    guard plan.canApply, !plan.isEmpty else {
      alert.messageText = plan.canApply ? "Nothing to import" : "This workbook can't be imported"
      alert.runModal()
      return
    }
    alert.messageText = "Import this workbook into the open ledger?"
    alert.addButton(withTitle: "Import")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    // Editing starts only once the person has confirmed, so cancelling leaves the ledger as it
    // was. The plan is checked again inside the write, so reopening for editing is safe.
    if !journey.isEditing {
      do {
        try journey.performBeginEditing()
      } catch {
        journey.recordFailure("This ledger can't be edited, so the workbook wasn't imported.")
        return
      }
    }
    do {
      try await journey.applyXLSXImportInBackground(
        plan, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
      guard journey.snapshot != nil else { return }
      lifecycleMessage = "Workbook imported. Nothing that was already in the ledger changed."
    } catch {
      journey.recordFailure(
        "The workbook was not imported and the ledger is unchanged. If the ledger changed while you were choosing, try again.")
    }
  }

  /// Saves an exact copy of the open ledger where the person chooses.
  private func saveBackup() {
    guard Self.confirmPlaintextExport() else { return }
    let panel = NSSavePanel()
    // The general types alone made the save window add the extension again: "….sqlite.sqlite".
    panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .database, .data]
    panel.nameFieldStringValue = "ledger-atlas-backup.sqlite"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      do {
        // Read before copying starts, so an entry saved meanwhile counts as not backed up.
        let writtenAt = journey.ledgerURL.flatMap(LedgerBackupLog.writtenAt)
        guard let digest = try await journey.backUpInBackground(to: url) else { return }
        noteBackup { $0.saved($1, on: balanceDay, writtenAt: writtenAt) }
        // A backup with imported history opens on another Mac only with its recovery key.
        let needsKey = journey.ledgerURL.map {
          (try? LedgerReceiptTrust.recoveryKeyFile(for: $0)) != nil
        } ?? false
        lifecycleMessage = Self.backupSavedMessage(sha256: digest, needsRecoveryKey: needsKey)
      } catch {
        lifecycleMessage = nil
        journey.recordFailure(Self.backupFailureMessage(for: error))
      }
    }
  }

  private func restoreBackup() {
    let openPanel = NSOpenPanel()
    openPanel.title = "Choose a Ledger Atlas backup"
    openPanel.allowedContentTypes = [.database, .data]
    openPanel.allowsMultipleSelection = false
    openPanel.canChooseDirectories = false
    guard openPanel.runModal() == .OK, let source = openPanel.url else { return }
    guard source.startAccessingSecurityScopedResource() else {
      journey.recordFailure("Backup access was not granted.")
      return
    }
    // Checking and copying a large backup takes a while, so both run off the main thread and
    // access ends when they do (#224).
    Task {
      defer { source.stopAccessingSecurityScopedResource() }
      await restoreBackup(from: source)
    }
  }

  private func restoreBackup(from picked: URL) async {
    let name = picked.deletingPathExtension().lastPathComponent + " restored"
    var folder: URL?
    // Also when the app is locked while the copy is being made.
    defer { if let folder { try? FileManager.default.removeItem(at: folder) } }
    let source: URL
    do {
      let made = try LedgerLocations.makePrivateBackupFolder()
      folder = made
      let readable = try await journey.workOnFile("Checking the backup…") {
        try LedgerLocations.readableBackup(picked, copyingInto: made)
      }
      // Locked or closed meanwhile.
      guard let readable else { return }
      source = readable
    } catch is LedgerLocations.UnfinishedSave {
      journey.recordFailure(LedgerUpgradeWording.unfinishedSave(picked))
      return
    } catch {
      journey.recordFailure(LedgerUpgradeWording.backupNotRead(error))
      return
    }
    var contents: LedgerJourney.BackupContents?
    do {
      do {
        contents = try await journey.checkBackupInBackground(source)
      } catch LedgerStore.Error.receiptKeyMissing {
        guard let key = chooseRecoveryKey() else { return }
        let installed = try await journey.workOnFile("Checking the recovery key…") {
          Result { try LedgerStore.installRecoveryKey(key, for: source) }
        }
        guard let installed, recoveryKeyInstalled(installed) else { return }
        contents = try await journey.checkBackupInBackground(source)
      }
    } catch LedgerStore.Error.schemaMismatch {
      do {
        let size = try await journey.workOnFile("Checking the backup…") {
          guard let size = LedgerStoreLifecycle.sizeIfUpgradeNeeded(at: source) else {
            throw LedgerStore.Error.schemaMismatch
          }
          return size
        }
        // Locked or closed meanwhile: nothing is asked on a locked screen.
        guard let size else { return }
        await restoreOlderBackup(from: source, size: size, name: name)
      } catch {
        journey.recordFailure(Self.backupPreviewFailureMessage(for: error))
      }
      return
    } catch {
      journey.recordFailure(Self.backupPreviewFailureMessage(for: error))
      return
    }
    // Locked or closed meanwhile.
    guard let contents else { return }
    let summary =
      "The backup contains \(ledgerCount(contents.accounts, "account", "accounts")), \(ledgerCount(contents.transactions, "transaction", "transactions")), and \(ledgerCount(contents.categories, "category", "categories")). The original backup stays unchanged."
    switch chooseRestoreMode(title: "Restore this backup?", contents: summary) {
    case .cancel: return
    case .merge:
      await mergeBackup(from: source)
      return
    case .replace: break
    }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let destination = LedgerLocations.availableURL(named: name, in: directory)
    do {
      guard try await journey.restoreBackupInBackground(from: source, to: destination) else {
        return
      }
      performLedgerSelection(
        .open, url: destination,
        saying: Self.backupRestoredMessage)
    } catch {
      journey.recordFailure("The backup could not be restored without replacing existing data.")
    }
  }

  /// A backup from an earlier version is copied into app storage, and the copy is upgraded as it
  /// opens, the way Open Ledger does it. The question here covers that upgrade, so it isn't asked
  /// again.
  private func restoreOlderBackup(from source: URL, size: UInt64, name: String) async {
    switch chooseRestoreMode(
      title: "Restore this backup?", contents: LedgerUpgradeWording.olderBackup(size: size))
    {
    case .cancel: return
    case .merge:
      await mergeBackup(from: source)
      return
    case .replace: break
    }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    // Checked before the copy, so the open ledger stays open when there is no room.
    if let missing = LedgerStoreLifecycle.missingSpace(toCopyAndUpgrade: size, in: directory) {
      journey.recordFailure(LedgerUpgradeWording.noRoomToRestore(missing: missing))
      return
    }
    do {
      let copy = try await journey.workOnFile("Copying the backup…") {
        try LedgerLocations.importCopy(of: source, into: directory, named: name)
      }
      // Locked or closed meanwhile: the copy stays in app storage, where Open Ledger finds it.
      guard let copy else { return }
      performLedgerSelection(
        .open, url: copy, removingCopyIfRefused: true, upgradeAgreed: true,
        saying: Self.backupRestoredMessage)
    } catch is LedgerLocations.UnfinishedSave {
      journey.recordFailure(LedgerUpgradeWording.unfinishedSave(source))
    } catch {
      journey.recordFailure(
        "The backup could not be copied into Ledger Atlas. The original is unchanged.")
    }
  }

  private func exportPortablePackage() {
    guard Self.confirmPlaintextExport() else { return }
    let panel = NSSavePanel()
    panel.title = "Export portable package"
    panel.prompt = "Export"
    panel.allowedContentTypes = Self.packageTypes
    panel.nameFieldStringValue = "ledger-atlas.ledgerpackage"
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    Task {
      do {
        guard let includesImportHistory = try await journey.exportPackageInBackground(
          to: destination)
        else { return }
        lifecycleMessage = LedgerJourney.packageExportSuccessMessage(
          includesImportHistory: includesImportHistory)
      } catch {
        journey.recordFailure(LedgerJourney.packageExportFailureMessage(for: error))
      }
    }
  }

  private func restorePortablePackage() {
    let openPanel = NSOpenPanel()
    openPanel.title = "Choose a portable package"
    openPanel.allowedContentTypes = Self.packageTypes
    openPanel.allowsMultipleSelection = false
    openPanel.canChooseDirectories = false
    guard openPanel.runModal() == .OK, let source = openPanel.url else { return }
    guard source.startAccessingSecurityScopedResource() else {
      journey.recordFailure("Package access was not granted.")
      return
    }
    Task {
      defer { source.stopAccessingSecurityScopedResource() }
      await restorePortablePackage(from: source)
    }
  }

  private func restorePortablePackage(from source: URL) async {
    do {
      let read: Void? = try await journey.workOnFile("Checking the package…") {
        _ = try LedgerPortablePackageFile.decode(
          try Data(contentsOf: source, options: .mappedIfSafe))
      }
      guard read != nil else { return }
    } catch {
      journey.recordFailure("The selected portable package is invalid or incomplete.")
      return
    }
    switch chooseRestoreMode(
      title: "Import this portable package?",
      contents:
        "The package is limited to representable Ledger Atlas data. The source stays unchanged.")
    {
    case .cancel: return
    case .merge:
      await mergeBackup(from: source)
      return
    case .replace: break
    }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let destination = LedgerLocations.availableURL(
      named: source.deletingPathExtension().lastPathComponent, in: directory)
    do {
      let restored: Bool
      do {
        restored = try await journey.restorePackageInBackground(from: source, to: destination)
      } catch LedgerApplication.Error.packageReceiptKeyMissing {
        // The history was signed on another Mac. With that Mac's recovery key it imports here.
        guard let key = chooseRecoveryKey(),
          let installed = try await journey.installRecoveryKeyInBackground(
            key, forPackageAt: source),
          recoveryKeyInstalled(installed)
        else { return }
        restored = try await journey.restorePackageInBackground(from: source, to: destination)
      }
      guard restored else { return }
      performLedgerSelection(
        .open, url: destination,
        saying: "Portable package imported as a new ledger.")
    } catch {
      journey.recordFailure(LedgerJourney.packageRestoreFailureMessage(for: error))
    }
  }

  private enum RestoreMode { case replace, merge, cancel }

  /// Asks how to use a backup. With a ledger open, the person picks replace or merge; both
  /// build a new ledger file and keep the current one, so either can be undone by reopening it.
  private func chooseRestoreMode(title: String, contents: String) -> RestoreMode {
    let alert = NSAlert()
    alert.messageText = title
    guard journey.snapshot != nil else {
      alert.informativeText = contents
      alert.addButton(withTitle: "Restore")
      alert.addButton(withTitle: "Cancel")
      return alert.runModal() == .alertFirstButtonReturn ? .replace : .cancel
    }
    alert.informativeText = contents + " " + Self.restoreModesExplanation
    // Cancel comes first, so Return never replaces anything (#202).
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Merge into open ledger…")
    alert.addButton(withTitle: "Replace open ledger").hasDestructiveAction = true
    switch alert.runModal() {
    case .alertSecondButtonReturn: return .merge
    case .alertThirdButtonReturn: return .replace
    default: return .cancel
    }
  }

  package static let backupRestoredMessage = "Backup restored as a new ledger."

  package static let restoreModesExplanation =
    "Replace switches to the backup. Merge adds what the backup has and the open ledger lacks. Either way your current ledger file is kept, so you can reopen it from Open Ledger."

  /// Previews a merge from counts only, then builds the merged ledger as a new file.
  private func mergeBackup(from source: URL) async {
    let preview: LedgerJourney.MergePreview
    do {
      guard let made = try await journey.previewMergeInBackground(from: source) else { return }
      preview = made
    } catch {
      journey.recordFailure(LedgerJourney.mergeFailureMessage(for: error))
      return
    }
    let summary = preview.summary
    guard !summary.isEmpty else {
      lifecycleMessage = LedgerJourney.mergePreviewMessage(summary)
      return
    }
    let alert = NSAlert()
    alert.messageText = "Merge this backup into the open ledger?"
    alert.informativeText = LedgerJourney.mergePreviewMessage(summary)
    alert.addButton(withTitle: "Merge")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let destination = LedgerLocations.availableURL(
      named: Self.currentLedgerName(journey) + " merged", in: directory)
    do {
      guard try await journey.mergeInBackground(preview, at: destination) else { return }
      performLedgerSelection(
        .open, url: destination,
        saying: "Backup merged. The ledger from before the merge is kept in Open Ledger.")
    } catch {
      journey.recordFailure(LedgerJourney.mergeFailureMessage(for: error))
    }
  }

  /// Contents-only or complete reset. Builds a replacement ledger and switches to it only
  /// once it is complete, so an interrupted reset leaves the current ledger in use.
  private func resetLedger() {
    guard journey.snapshot != nil else {
      journey.recordFailure("Open a ledger before resetting it.")
      return
    }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Reset this ledger?"
    alert.informativeText = Self.resetExplanation
    // Cancel comes first, so Return never erases anything (#202).
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Erase transactions only").hasDestructiveAction = true
    alert.addButton(withTitle: "Erase everything").hasDestructiveAction = true
    let scope: LedgerResetScope
    switch alert.runModal() {
    case .alertSecondButtonReturn: scope = .contentsOnly
    case .alertThirdButtonReturn: scope = .complete
    default: return
    }
    guard let directory = try? LedgerLocations.ledgersDirectory() else {
      journey.recordFailure("Ledger Atlas could not prepare its ledger storage.")
      return
    }
    let destination = LedgerLocations.availableURL(
      named: Self.currentLedgerName(journey) + " reset", in: directory)
    Task {
      do {
        guard try await journey.resetInBackground(scope, at: destination) else { return }
        performLedgerSelection(
          .open, url: destination,
          saying: "Ledger reset. The ledger from before the reset is kept in Open Ledger.")
      } catch {
        journey.recordFailure("The ledger could not be reset. Nothing was changed.")
      }
    }
  }

  package static let resetExplanation =
    "Erase transactions only keeps your accounts, categories, tags and templates, and removes transactions, budgets, goals, recurring rules, installment plans, memos and receipts. Erase everything starts an empty ledger. Your current ledger file is kept, so you can reopen it from Open Ledger."

  package static func currentLedgerName(_ journey: LedgerJourney) -> String {
    journey.ledgerURL?.deletingPathExtension().lastPathComponent ?? "Ledger"
  }

  private func recordSupersededPublication(_ outcome: LedgerLifecycleOutcome) {
    guard let message = Self.supersededPublicationMessage(for: outcome) else { return }
    lifecycleMessage = message
    lifecycleRetryOperation = .open
    journey.recordFailure(message)
  }

  private func publishWidget(_ state: RedactedWidgetProjection.State) {
    Self.publishWidget(state, publisher: widgetProjectionPublisher, journey: journey)
  }

  /// Tells the widget what to show. The widget is a convenience: a build without one (the
  /// ad-hoc DMG, see `LedgerWidgetAvailability`) skips this, and a failed write is only
  /// logged. Neither closes the ledger or changes what the app says.
  @discardableResult
  static func publishWidget(
    _ state: RedactedWidgetProjection.State, publisher: RedactedWidgetProjectionPublisher?,
    journey: LedgerJourney
  ) -> Bool {
    guard let publisher else { return false }
    do {
      try publisher.publish(projection: widgetProjection(for: state, journey: journey))
      return true
    } catch {
      LedgerWidgetAvailability.log.error(
        "widget status \(state.rawValue, privacy: .public) not written: \(String(describing: error), privacy: .private)")
      // The widget must not keep showing an open ledger's summary after the ledger closed or
      // locked, so a failed non-ready status removes the old one. The widget then shows
      // "Open Ledger Atlas to continue."
      if state != .ready { publisher.clear() }
      return false
    }
  }

  /// A ready state carries the open ledger's redacted summary; every other state is bare.
  static func widgetProjection(
    for state: RedactedWidgetProjection.State, journey: LedgerJourney, now: Date = Date()
  ) -> RedactedWidgetProjection {
    guard state == .ready, let snapshot = journey.snapshot else { return .init(state: state) }
    return .ready(
      snapshot: snapshot, today: LedgerPeriodRule.today(in: .current, now: now))
  }

  private func recordFlowFailure(
    _ message: String, publishingWidget state: RedactedWidgetProjection.State
  ) {
    publishWidget(state)
    journey.recordFailure(message)
  }

  package static func supersededPublicationMessage(
    for outcome: LedgerLifecycleOutcome
  ) -> String? {
    switch outcome.kind {
    case .created:
      "An earlier Create Ledger request finished and created a ledger. Choose Open Ledger to select the ledger you want to use."
    case .upgraded:
      "An earlier Open Ledger request finished and upgraded its ledger. A validated recovery image is available. Choose Open Ledger to select the ledger you want to use."
    case .failed where outcome.retryOperation == .open:
      outcome.message.map { "An earlier ledger request finished: \($0)" }
    default:
      nil
    }
  }

  /// Asks before a plaintext copy of the ledger is written (LA-004).
  private static func confirmPlaintextExport() -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = LedgerJourney.plaintextExportWarning.title
    alert.informativeText = LedgerJourney.plaintextExportWarning.message
    alert.addButton(withTitle: "Continue")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }

  package static func backupSavedMessage(sha256: String, needsRecoveryKey: Bool = false)
    -> String
  {
    "Backup saved. SHA-256: \(sha256)"
      + (needsRecoveryKey
        ? " To open it on another Mac you'll also need its recovery key: choose Save recovery key… once and keep the key separate from your backups (a password manager is ideal)."
        : "")
  }

  /// A recovery key file. `.ledgerkey` is plain text, so it opens anywhere.
  package static let recoveryKeyTypes: [UTType] = {
    if let key = UTType(filenameExtension: "ledgerkey", conformingTo: .plainText) {
      return [key, .plainText]
    }
    return [.plainText]
  }()

  package static let receiptKeyMismatchExplanation =
    "This ledger wasn't opened, and nothing was changed. The receipt key kept on this Mac doesn't match the ledger's import record. Usually that means the key belongs to another copy of the ledger. Choose the recovery key you saved for this ledger to check it. If that key doesn't open it either, the import record was changed or damaged: open a backup instead."
  package static let replaceStoredKeyExplanation =
    "The recovery key you chose opens this ledger, and the key stored on this Mac doesn't. No other ledger in Ledger Atlas uses the stored key. It is kept as a “Replaced…” file in the Keys folder in Ledger Atlas's app storage, in case you need it for another copy."
  package static let receiptKeyMissingExplanation =
    "Nothing is damaged. This ledger holds imported Money Manager history, which Ledger Atlas checks with a receipt key kept on the Mac that imported it. To open it here, choose the recovery key saved on that Mac (Backup > Save recovery key…)."
  package static let recoveryKeyInstalledMessage =
    "Recovery key added to this Mac. The ledger opens normally from now on."
  package static let recoveryKeySavedMessage =
    "Recovery key saved. Keep it separate from your backups, somewhere private (a password manager is ideal). Anyone with both a backup and its key could change the imported history without it showing."
  package static let recoveryKeyUnavailableMessage =
    "This ledger's receipt key isn't on this Mac any more, so there's no recovery key to save. Reopen the ledger and choose the recovery key saved earlier."
  package static let recoveryKeyNotNeededMessage =
    "This ledger has no imported history, so it needs no recovery key. Its backups open on any Mac."
  package static let recoveryKeySavePanelMessage =
    "You need this file to open your backups on another Mac. Keep it apart from them, ideally in a password manager."

  package static func recoveryKeyFailureMessage(for error: any Swift.Error) -> String {
    switch error as? LedgerReceiptTrustError {
    case .invalidKey:
      return "This file isn't the recovery key for this ledger. Nothing was changed. Choose the key saved for this ledger."
    case .conflictingKeys:
      return "This Mac already has a different receipt key for this ledger, so nothing was changed. That key is in the Keys folder in Ledger Atlas's app storage, or in the Keychain when that setting is on. It still opens this ledger, another ledger here made from the same backup, or a ledger that couldn't be checked. If you are sure it is an old copy, move it somewhere safe, then choose the recovery key again."
    case .some:
      return "The recovery key could not be stored on this Mac. Nothing was changed."
    case nil:
      return "This recovery key doesn't open this ledger, so it wasn't added. Nothing was changed."
    }
  }

  private static let destinationExistsMessage =
    "A file with that name is already there, and it wasn't replaced. Choose another name."

  package static func backupFailureMessage(for error: any Swift.Error) -> String {
    if error as? LedgerStore.Error == .backupDestinationExists { return destinationExistsMessage }
    if error as? LedgerStore.Error == .backupPublicationCompleted {
      return
        "Backup was published, but durability or final validation did not finish. Verify the destination before retrying."
    }
    return LedgerJourney.failureMessage(for: error, otherwise: "Backup could not be saved.")
  }

  package static func backupPreviewFailureMessage(for error: any Swift.Error) -> String {
    if error as? LedgerStore.Error == .schemaMismatch {
      return
        "This backup was saved by a version of Ledger Atlas that this one can't read. If it was a newer version, update the app, then restore it again. The backup stays unchanged."
    }
    return LedgerJourney.failureMessage(
      for: error, otherwise: "The selected backup could not be validated.")
  }

  private static let lifecycleLog = Logger(
    subsystem: "com.praxstack.ledgeratlas", category: "lifecycle")

  /// Says why a create or open failed, in words the person can act on. The cases come from
  /// `LedgerStoreLifecycle.Error`; anything else gets the general message.
  package static func lifecycleFailureMessage(
    _ operation: LedgerLifecycleOperation, _ error: any Error
  ) -> String {
    let retry = operation == .create ? "Choose Create Ledger to retry." : "Choose Open Ledger to retry."
    switch error as? LedgerStoreLifecycle.Error {
    case .invalidStore where operation == .open:
      return "This file is not a Ledger Atlas ledger, or it is damaged. To bring in a Money Manager backup, choose Import Money Manager Backup instead."
    case .unsupportedStore:
      return "This version of Ledger Atlas can't open this ledger. If it was saved by a newer version, update the app, then open it again."
    case .busy:
      return "Ledger Atlas is already opening or changing this ledger. Wait a moment, then try again."
    case .destinationExists:
      return "A ledger with that name already exists. Choose Create Ledger and pick another name."
    case .companionPresent:
      return "Temporary files left beside this ledger by an earlier session were not recognised, so it was not opened. \(retry)"
    case .receiptKeyMissing:
      return receiptKeyMissingExplanation
    case .receiptKeyMismatch:
      return receiptKeyMismatchExplanation
    case .recoveryImageExists:
      return "A recovery copy from an earlier upgrade is in the way of this one. Nothing was changed. Choose Open Ledger and pick this ledger to clear the old copy."
    case .insufficientSpace where operation == .open:
      return "There isn't enough free space on this Mac to upgrade this ledger. For a short while the upgrade needs about four times the ledger's size, and 64 MB more. Free some space, then open it again. Nothing was changed."
    case .publicationFailed where operation == .open:
      return "This ledger was not opened, because a file could not be written while it was being upgraded. This can happen when the disk is nearly full. Check that there is enough free space on this Mac: for a short while the upgrade needs about four times the ledger's size, and 64 MB more. Then open the ledger again."
    case .upgradeNotAllowed:
      return "This ledger needs an upgrade before it can open, and you hadn't been asked about it yet. It was not upgraded. Choose Open Ledger and pick it again."
    case .storageFull, .insufficientSpace:
      return "The disk is full. Free some space on this Mac. \(retry)"
    case .ioFailure:
      return "The disk could not be read or written. Check that it is still connected and has free space. \(retry)"
    default:
      return operation == .create
        ? "Ledger could not be created. \(retry)" : "Ledger could not be opened. \(retry)"
    }
  }

  /// Why a create or open failed, for the Mac's log. The app's own errors carry only names and
  /// codes. Anything else can hold a path or a ledger's name, so only its type is written.
  package static func lifecycleFailureReason(_ error: any Error) -> String {
    switch error {
    case let error as LedgerStoreLifecycle.Error: String(describing: error)
    case let error as LedgerLifecycleFlowError: String(describing: error)
    default: String(describing: type(of: error))
    }
  }

  private static func permissionDeniedMessage(for operation: LedgerLifecycleOperation) -> String {
    operation == .create
      ? "Ledger access was not granted to create the ledger. Choose Create Ledger to retry."
      : "Ledger access was not granted to open the ledger. Choose Open Ledger to retry."
  }

  private static func outcome(
    for completion: LedgerLifecycleCompletion
  ) -> LedgerLifecycleOutcome {
    let kind: LedgerLifecycleOutcome.Kind =
      switch completion.disposition {
      case .created: .created
      case .opened: .opened
      case .upgraded: .upgraded
      }
    let recoveryExists = completion.recoveryImageURL != nil
    let messages = [
      completion.rolledBackInterruptedSave ? interruptedSaveRolledBackMessage : nil,
      recoveryExists ? "Ledger upgraded. A validated recovery image is available." : nil,
    ].compactMap { $0 }
    return .init(
      kind: kind, recoveryImageExists: recoveryExists,
      message: messages.isEmpty ? nil : messages.joined(separator: " "))
  }

  package static let interruptedSaveRolledBackMessage =
    "A save was interrupted last time, so the ledger was put back to its last complete save."

  private static func publicationFailureMessage(
    operation: LedgerLifecycleOperation, phase: LedgerStoreLifecycle.PublicationPhase,
    recoveryImageExists: Bool
  ) -> String {
    if operation == .open, phase == .currentPublished, !recoveryImageExists {
      return
        "Ledger upgrade was published, but the recovery image failed validation. The current ledger was not rolled back. Repair or replace the recovery image, then choose Open Ledger to retry."
    }
    let recoveryMessage =
      recoveryImageExists
      ? "A validated recovery image is available."
      : "No recovery image passed validation."
    return switch (operation, phase) {
    case (.create, .currentPublished):
      "Ledger was created, but it could not be reopened. Choose Open Ledger to continue."
    case (_, .recoveryPublished):
      "Ledger upgrade did not finish. \(recoveryMessage) Choose Open Ledger to retry."
    case (_, .currentPublished):
      "Ledger upgrade was published, but opening or cleanup did not finish. \(recoveryMessage) Choose Open Ledger to retry."
    case (_, .reconciledCurrent):
      "Ledger upgrade recovery finished, but the ledger could not be reopened. \(recoveryMessage) Choose Open Ledger to retry."
    }
  }

  @MainActor
  package static func performLedgerSelection(
    _ operation: LedgerLifecycleOperation, url: URL?,
    bookmarkStore: SecurityScopedBookmarkStore,
    widgetPublisher: RedactedWidgetProjectionPublisher?, journey: LedgerJourney,
    session: LedgerSession, scopeStarter: (URL) -> Bool,
    scopeStopper: (URL) -> Void,
    lifecycle: LedgerLifecycleRunner? = nil,
    snapshotReader: @escaping LedgerSnapshotReader = { try $0.readSnapshot() },
    confirmUpgrade: @MainActor (URL, UInt64) -> Bool = { _, _ in true },
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> LedgerLifecycleOutcome {
    guard let url else {
      return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
    }
    return await performLedgerLifecycle(
      operation, at: url, bookmarkStore: bookmarkStore, widgetPublisher: widgetPublisher,
      journey: journey, session: session, scopeStarter: scopeStarter,
      scopeStopper: scopeStopper, lifecycle: lifecycle, snapshotReader: snapshotReader,
      confirmUpgrade: confirmUpgrade, isCurrent: isCurrent)
  }

  /// Opens or makes a ledger and gives it to the journey and the session. While an earlier request
  /// still has the same file, this one waits for it: the store would refuse it as busy.
  @MainActor
  package static func performLedgerLifecycle(
    _ operation: LedgerLifecycleOperation, at url: URL,
    bookmarkStore: SecurityScopedBookmarkStore,
    widgetPublisher: RedactedWidgetProjectionPublisher?, journey: LedgerJourney,
    session: LedgerSession, scopeStarter: (URL) -> Bool,
    scopeStopper: (URL) -> Void,
    lifecycle: LedgerLifecycleRunner? = nil,
    snapshotReader: @escaping LedgerSnapshotReader = { try $0.readSnapshot() },
    confirmUpgrade: @MainActor (URL, UInt64) -> Bool = { _, _ in true },
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> LedgerLifecycleOutcome {
    guard isCurrent() else {
      return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
    }
    // An open ledger stays until the new one's turn comes, so saying no to an upgrade keeps it. If
    // the new one has to wait, or nothing is open, its name is shown from the start.
    if journey.ledgerURL == nil || session.isBeingOpened(url) {
      journey.closeLedger()
      session.beginOpening(url)
    }
    let turn = await session.waitForTurn(toOpen: url)
    // The earlier request's store is gone once its call has returned.
    defer { session.endTurn(turn) }
    return await runLedgerLifecycleInTurn(
      operation, at: url, bookmarkStore: bookmarkStore, widgetPublisher: widgetPublisher,
      journey: journey, session: session, scopeStarter: scopeStarter,
      scopeStopper: scopeStopper, lifecycle: lifecycle, snapshotReader: snapshotReader,
      confirmUpgrade: confirmUpgrade, isCurrent: isCurrent)
  }

  @MainActor
  private static func runLedgerLifecycleInTurn(
    _ operation: LedgerLifecycleOperation, at url: URL,
    bookmarkStore: SecurityScopedBookmarkStore,
    widgetPublisher: RedactedWidgetProjectionPublisher?, journey: LedgerJourney,
    session: LedgerSession, scopeStarter: (URL) -> Bool,
    scopeStopper: (URL) -> Void,
    lifecycle: LedgerLifecycleRunner?,
    snapshotReader: @escaping LedgerSnapshotReader,
    confirmUpgrade: @MainActor (URL, UInt64) -> Bool,
    isCurrent: @escaping @MainActor () -> Bool
  ) async -> LedgerLifecycleOutcome {
    guard isCurrent() else {
      return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
    }
    guard scopeStarter(url) else {
      session.close()
      journey.closeLedger()
      publishWidget(.permissionDenied, publisher: widgetPublisher, journey: journey)
      let message = permissionDeniedMessage(for: operation)
      journey.recordFailure(message)
      return .init(
        kind: .failed, recoveryImageExists: false, message: message, retryOperation: operation)
    }
    defer { scopeStopper(url) }
    var upgrading = false
    if operation == .open,
      let size = await Task.detached(operation: {
        LedgerStoreLifecycle.sizeIfUpgradeNeeded(at: url)
      }).value
    {
      guard isCurrent() else {
        return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
      }
      // Asked before the open ledger closes, so saying no leaves everything as it was.
      guard confirmUpgrade(url, size) else {
        // The app may have been locked while the question was open; the lock closed everything.
        if isCurrent() {
          if session.openingLedger == url { session.close() }
          if journey.ledgerURL == nil {
            publishWidget(.reopenRequired, publisher: widgetPublisher, journey: journey)
          }
        }
        var declined = LedgerLifecycleOutcome(
          kind: .cancelled, recoveryImageExists: false,
          message: LedgerUpgradeWording.declined(name: LedgerUpgradeWording.name(of: url)),
          retryOperation: .open)
        declined.upgradeDeclined = true
        return declined
      }
      upgrading = true
    }
    guard isCurrent() else {
      return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
    }
    journey.closeLedger()
    session.beginOpening(url, upgrading: upgrading)
    var completedLifecycle: LedgerLifecycleCompletion?
    do {
      // Opening can upgrade or swap the ledger file, so Quit waits for it (#178).
      let work = LedgerQuitGuard.shared.begin("Opening a ledger")
      defer { work.end() }
      // Upgrades only what the person agreed to upgrade above.
      let allowingUpgrade = upgrading
      let run =
        lifecycle ?? {
          try await runLedgerLifecycle($0, at: $1, allowingUpgrade: allowingUpgrade)
        }
      let lifecycleTask = Task.detached {
        let result = try await run(operation, url)
        return LedgerLifecyclePreparation(result, snapshotReader: snapshotReader)
      }
      let preparation = try await withTaskCancellationHandler {
        try await lifecycleTask.value
      } onCancel: {
        lifecycleTask.cancel()
      }
      completedLifecycle = preparation.completion
      // Once the core crosses its publication/reconciliation point of no return, report that
      // completed truth even if this UI request was superseded. The generation guard owned by
      // the view prevents the stale result from replacing the newer active session.
      guard !Task.isCancelled, isCurrent() else {
        if isCurrent() { session.close() }
        return outcome(for: preparation.completion)
      }
      guard let snapshot = preparation.snapshot, !preparation.snapshotReadFailed else {
        throw LedgerLifecycleFlowError.snapshotValidationFailed
      }
      journey.adoptValidatedLedger(preparation.completion.store, snapshot: snapshot, at: url)
      guard session.openValidated(url, snapshot: snapshot, requiresSecurityScope: true) else {
        throw LedgerLifecycleFlowError.permissionDenied
      }
      try bookmarkStore.save(url, for: .canonicalLedger)
      publishWidget(.ready, publisher: widgetPublisher, journey: journey)
      return outcome(for: preparation.completion)
    } catch {
      let publication: (phase: LedgerStoreLifecycle.PublicationPhase, recovery: Bool)?
      if case .publicationCompleted(let phase, let recovery) =
        error as? LedgerStoreLifecycle.Error
      {
        publication = (phase, recovery)
      } else {
        publication = nil
      }
      if Task.isCancelled, publication == nil {
        if isCurrent() { session.close() }
        return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
      }
      guard isCurrent() else {
        if let publication {
          return .init(
            kind: .failed, recoveryImageExists: publication.recovery,
            message: publicationFailureMessage(
              operation: operation, phase: publication.phase,
              recoveryImageExists: publication.recovery),
            retryOperation: .open)
        }
        return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
      }
      session.close()
      journey.closeLedger()
      let flowError = error as? LedgerLifecycleFlowError
      let permissionDenied = flowError == .permissionDenied
      let message: String
      let retryOperation: LedgerLifecycleOperation
      if let publication {
        retryOperation = .open
        message = publicationFailureMessage(
          operation: operation, phase: publication.phase,
          recoveryImageExists: publication.recovery)
      } else if let completedLifecycle {
        retryOperation = .open
        if flowError == .snapshotValidationFailed {
          message =
            switch completedLifecycle.disposition {
            case .created:
              "Ledger was created, but its contents could not be validated. Choose Open Ledger to inspect or retry."
            case .opened:
              "Ledger was opened, but its contents could not be validated. Choose Open Ledger to retry."
            case .upgraded:
              "Ledger was upgraded, but its contents could not be validated. A validated recovery image is available. Choose Open Ledger to retry."
            }
        } else {
          message =
            switch completedLifecycle.disposition {
            case .created:
              "Ledger was created, but access could not be retained. Choose Open Ledger to continue."
            case .opened:
              "Ledger was opened, but access could not be retained. Choose Open Ledger to retry."
            case .upgraded:
              "Ledger was upgraded, but access could not be retained. A validated recovery image is available. Choose Open Ledger to retry."
            }
        }
      } else {
        retryOperation = operation
        message =
          permissionDenied
          ? permissionDeniedMessage(for: operation)
          : lifecycleFailureMessage(operation, error)
      }
      lifecycleLog.error(
        "\(operation == .create ? "create" : "open", privacy: .public) failed: \(lifecycleFailureReason(error), privacy: .public)")
      publishWidget(
        permissionDenied ? .permissionDenied : .reopenRequired, publisher: widgetPublisher,
        journey: journey)
      journey.recordFailure(message)
      return .init(
        kind: .failed,
        recoveryImageExists: publication?.recovery ?? (completedLifecycle?.recoveryImageURL != nil),
        message: message, retryOperation: retryOperation,
        failure: error as? LedgerStoreLifecycle.Error)
    }
  }

  @MainActor
  package static func reopenSavedLedger(
    bookmarkStore: SecurityScopedBookmarkStore,
    widgetPublisher: RedactedWidgetProjectionPublisher?, journey: LedgerJourney,
    session: LedgerSession, scopeStarter: (URL) -> Bool,
    scopeStopper: (URL) -> Void,
    lifecycle: LedgerLifecycleRunner? = nil,
    confirmUpgrade: @MainActor (URL, UInt64) -> Bool = { _, _ in true },
    isCurrent: @escaping @MainActor () -> Bool = { true }
  ) async -> LedgerLifecycleOutcome {
    guard isCurrent() else {
      return .init(kind: .cancelled, recoveryImageExists: false, message: nil)
    }
    switch bookmarkStore.reopen(.canonicalLedger) {
    case .missing:
      publishWidget(.empty, publisher: widgetPublisher, journey: journey)
      return .init(kind: .missingBookmark, recoveryImageExists: false, message: nil)
    case .resolved(let url), .stale(let url):
      // A stale bookmark is renewed by the successful open below, which saves it again.
      return await performLedgerLifecycle(
        .open, at: url, bookmarkStore: bookmarkStore, widgetPublisher: widgetPublisher,
        journey: journey, session: session, scopeStarter: scopeStarter,
        scopeStopper: scopeStopper, lifecycle: lifecycle, confirmUpgrade: confirmUpgrade,
        isCurrent: isCurrent)
    case .corrupt:
      session.close()
      journey.closeLedger()
      publishWidget(.reopenRequired, publisher: widgetPublisher, journey: journey)
      let message = "Ledger access needs to be selected again. Choose Open Ledger to retry."
      journey.recordFailure(message)
      return .init(
        kind: .failed, recoveryImageExists: false, message: message, retryOperation: .open)
    }
  }

  /// Commits the reviewed import in the background, then keeps the new ledger's access and
  /// shows it.
  /// Returns whether everything worked: the ledger is written, open and remembered.
  @discardableResult
  private func approveImport() async -> Bool {
    if let update = journey.pendingUpdate,
      let warning = LedgerUpdateWording.warning(update.summary, ledger: update.ledgerName),
      !Self.confirmUpdate(warning.title, warning.text)
    {
      return false
    }
    guard await journey.approveInBackground(into: session) else {
      explainStoppedUpdate(backup: nil)
      return false
    }
    if let url = journey.ledgerURL {
      do {
        try bookmarkStore.save(url, for: .canonicalLedger)
        publishWidget(.ready)
      } catch {
        recordFlowFailure(
          "Ledger access could not be retained.", publishingWidget: .reopenRequired)
        return false
      }
    }
    // #172: show the balance-match receipt first when the import produced one.
    if journey.balanceReceipt != nil {
      justImported = true
      selection = .importReview
    } else {
      selection = productSettings.startScreen
    }
    return true
  }

  /// After an update that worked, offers to clear the copies earlier updates kept.
  private func approveReviewedImport() async {
    guard await approveImport(), let kept = journey.keptByUpdate, let updated = journey.ledgerURL
    else { return }
    let directory = updated.deletingLastPathComponent()
    let older = await Task.detached(priority: .userInitiated) {
      LedgerLocations.olderUpdateCopies(
        of: updated, keeping: kept, among: LedgerLocations.ledgers(in: directory))
    }.value
    // Locked or changed meanwhile.
    guard !older.isEmpty, !appLock.isLocked,
      LedgerLocations.isSameFile(updated, journey.ledgerURL),
      LedgerFilesCard.confirm(
        older.count == 1
          ? "Move an older copy to the Trash?" : "Move \(older.count) older copies to the Trash?",
        LedgerFilesCard.olderCopiesExplanation(older), listing: older)
    else { return }
    let result = LedgerFilesCard.moveToTrash(older, in: directory, keeping: updated)
    guard let failure = result.failure else { return }
    let alert = NSAlert()
    alert.messageText = "Not everything could be moved to the Trash"
    alert.informativeText =
      "The update itself worked. "
      + [result.status, failure].compactMap { $0 }.joined(separator: " ")
      + " The folder button is in File > Manage Ledgers."
    alert.addButton(withTitle: "OK")
    alert.runModal()
  }

  private static func confirmUpgrade(of url: URL, size: UInt64) -> Bool {
    let alert = NSAlert()
    alert.messageText = LedgerUpgradeWording.title(name: LedgerUpgradeWording.name(of: url))
    alert.informativeText = LedgerUpgradeWording.explanation(size: size)
    alert.addButton(withTitle: "Upgrade Ledger")
    alert.addButton(withTitle: "Not Now")
    return alert.runModal() == .alertFirstButtonReturn
  }

  private static func confirmUpdate(_ title: String, _ text: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = text
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Update Anyway")
    return alert.runModal() == .alertSecondButtonReturn
  }

  /// The open ledger's receipt, unless a new backup is being reviewed: that review is about
  /// another file, and the receipt belongs to the ledger already open.
  private var shownBalanceReceipt: ImportBalanceReceipt? {
    switch journey.phase {
    case .reviewing, .blocked: nil
    default: journey.balanceReceipt
    }
  }

  private func exportBalanceReceipt() {
    guard let receipt = journey.balanceReceipt else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType.pdf]
    panel.nameFieldStringValue = "ledger-atlas-balance-receipt.pdf"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try LedgerPDFStatementExporter.export(lines: receipt.statementLines(), to: url)
    } catch {
      journey.recordFailure("The balance receipt could not be saved.")
    }
  }

  /// Why no ledger is open, for the screens that show themselves whatever the ledger's state is.
  private var ledgerFailure: String? {
    guard session.screen == .noLedger || session.screen == .unavailable else { return nil }
    return lifecycleMessage ?? journey.lastFailure
  }

  @ViewBuilder
  private var destinationPreview: some View {
    // About is the app's own page: it shows whatever state the ledger is in.
    if selection == .about {
      AboutSurface(ledgerFailure: ledgerFailure)
    } else if selection != .importReview, session.screen == .loading {
      OpeningLedgerView(
        name: session.openingLedger?.deletingPathExtension().lastPathComponent,
        upgrading: session.isUpgrading)
    } else if selection != .importReview, selection != .onboarding,
      session.screen == .noLedger, lifecycleMessage != nil || journey.lastFailure != nil
    {
      LedgerLifecycleClosedSessionView(
        title: "Ledger unavailable", guidance: .noLedger,
        failure: lifecycleMessage ?? journey.lastFailure,
        retryOperation: lifecycleRetryOperation ?? .open, retry: retryLedger,
        importBackup: chooseImportSource)
    } else if selection != .importReview, selection != .onboarding, session.screen == .unavailable {
      LedgerLifecycleClosedSessionView(
        title: "Ledger unavailable", guidance: .unavailable,
        failure: lifecycleMessage ?? journey.lastFailure,
        retryOperation: lifecycleRetryOperation ?? .open, retry: retryLedger,
        importBackup: chooseImportSource)
    } else if selection != .importReview, selection != .onboarding, selection != .settings,
      session.screen == .noLedger
    {
      LedgerWelcomeView(
        sourceTimeZoneIdentifier: $sourceTimeZoneIdentifier, failure: nil,
        importDisabled: journey.backgroundWork != nil,
        importBackup: chooseImportSource, createLedger: createLedger, openLedger: openLedger,
        trySampleData: openSampleLedger,
        waitingScreen: selection == .overview ? nil : selection.sidebarTitle)
        // Back to the top for each screen picked, where the reason is.
        .id(selection)
    } else if selection == .onboarding {
      LedgerGetStartedView(
        hasLedger: session.screen == .loaded,
        historyImported: session.screen == .loaded && journey.hasImportedHistory,
        progress: .init(
          hasAccounts: journey.snapshot?.accounts.isEmpty == false,
          hasEntries: journey.snapshot?.transactions.isEmpty == false,
          hasBudget: journey.snapshot?.budgets.isEmpty == false,
          hasPasscode: appLock.hasPasscode),
        ledgerFailure: ledgerFailure,
        importDisabled: journey.backgroundWork != nil,
        importBackup: chooseImportSource,
        show: { selection = $0 })
    } else if selection == .importReview {
      ImportReviewSurface(
        summary: journey.phase == .idle ? importReviewSummary : journey.summary,
        failure: journey.lastFailure,
        sourceTimeZoneIdentifier: $sourceTimeZoneIdentifier,
        timeZoneLocked: journey.isSourceTimeZoneSelectionLocked || journey.backgroundWork != nil,
        backgroundWork: journey.backgroundWork, importStep: journey.importStep,
        canApprove: journey.phase == .reviewing,
        chooseBackup: chooseImportSource,
        approve: { Task { await approveReviewedImport() } },
        balanceReceipt: shownBalanceReceipt, saveReceipt: exportBalanceReceipt,
        continueTitle: justImported ? "Continue to \(productSettings.startScreen.sidebarTitle)" : nil,
        continueAfterReceipt: {
          justImported = false
          selection = productSettings.startScreen
        },
        update: journey.pendingUpdate, newImport: journey.pendingImport,
        cancel: cancelReview
      )
      .id(selection)
    } else if selection == .overview {
      OverviewSurface(
        snapshot: journey.snapshot, generation: journey.snapshotGeneration,
        settings: productSettings, today: balanceDay, rates: exchangeRates.rates,
        show: { selection = $0 },
        backupDue: backupDue, backupLater: { noteBackup { $0.later($1, on: balanceDay) } })
    } else if selection == .ledger || selection == .toReview {
      let listing = splitListing
      LedgerView(
        state: session.state, isEditing: journey.isEditing,
        accounts: journey.snapshot?.accounts ?? [], categories: journey.snapshot?.categories ?? [],
        transactions: journey.snapshot?.transactions ?? [],
        splitPurchases: listing?.purchases ?? [],
        splitTransactionIDs: splitTransactionIDs(listing),
        splitNotice: listing?.unreadableNotice,
        intentRequest: pendingIntent,
        consumeIntent: { pendingIntent = nil },
        open: openLedger,
        importBackup: chooseImportSource,
        lifecycleMessage: lifecycleMessage,
        lastFailure: journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        saveAmount: { transactionID, amountLiteral in
          journey.performCorrectAmount(
            transactionID: transactionID, amountLiteral: amountLiteral,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        saveDate: { transactionID, day in
          journey.performCorrectDate(
            transactionID: transactionID, day: day,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        tombstone: { transactionID in
          Task {
            do {
              try await journey.deleteTransaction(
                transactionID,
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch { journey.recordFailure(LedgerJourney.bulkEditMessage(for: error)) }
          }
        },
        reopen: { transactionIDs in
          Task {
            do {
              try await journey.reopenTransactions(
                transactionIDs,
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch {
              journey.recordFailure(LedgerJourney.restoreMessage(for: error))
            }
          }
        },
        saveEdit: { transactionID, revisionID, edit in
          journey.saveEdit(
            edit, transactionID: transactionID, expectedRevisionID: revisionID,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
            hidesAmounts: productSettings.hidesAmounts)
        },
        saveRefund: { request in
          journey.saveRefund(
            request,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
            hidesAmounts: productSettings.hidesAmounts)
        },
        saveSplit: { entry, draft in
          journey.saveSplit(
            of: entry, as: draft,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        copy: { transactionID in
          do {
            _ = try journey.copyTransaction(
              transactionID: transactionID,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch { journey.recordFailure("Transaction could not be copied.", for: error) }
        },
        addMacTransaction: { amountLiteral in
          journey.performCreateMacTransaction(
            amountLiteral: amountLiteral,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        createTransaction: { submissionID, amount, kind, accountID, categoryID, note, day, tags in
          journey.saveNativeEntry(
            amountLiteral: amount, kind: kind == .refund ? .expense : kind.kind,
            accountID: accountID, categoryID: categoryID, note: note, day: day,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
            submissionID: submissionID, tags: tags, isRefund: kind == .refund)
        },
        createSplit: { draft in
          journey.saveNew(
            draft, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        tags: journey.snapshot?.tags ?? [],
        revisionTags: journey.snapshot?.revisionTags ?? [:],
        saveTags: { transactionID, tags in
          do {
            try journey.setTags(
              tags, onTransaction: transactionID,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch {
            journey.recordFailure(
              LedgerJourney.editFailureMessage(for: error, otherwise: "Tags could not be saved."))
          }
        },
        saveAsTemplate: { transactionID, name in
          do { try journey.saveTemplate(fromTransaction: transactionID, name: name) }
          catch {
            journey.recordFailure("This transaction can't be saved as a template.")
          }
        },
        editSplit: { draft in
          journey.saveChanged(
            draft, createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        closeSplit: { purchaseID in
          Task {
            do {
              try await journey.deleteSplit(
                purchaseID: purchaseID,
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch { journey.recordFailure(LedgerJourney.bulkEditMessage(for: error)) }
          }
        },
        upcoming: pendingIntent?.showsUpcoming == true ? upcoming() : nil,
        planBulkEdit: { change, ids in
          do { return .confirm(try journey.planBulkEdit(change, transactionIDs: ids)) }
          catch { return .refused(LedgerJourney.bulkEditMessage(for: error)) }
        },
        applyBulkEdit: { plan in
          Task {
            do {
              try await journey.applyBulkEdit(
                plan,
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch { journey.recordFailure(LedgerJourney.bulkEditMessage(for: error)) }
          }
        },
        lastBulkEdit: journey.lastBulkEdit,
        revertBulkEdit: {
          Task {
            do {
              try await journey.revertLastBulkEdit(
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch { journey.recordFailure(LedgerJourney.bulkEditMessage(for: error)) }
          }
        },
        forgetBulkEdit: { journey.forgetLastBulkEdit() },
        bulkWork: journey.backgroundWork.flatMap(BulkEditWording.working),
        waitingIDs: selection == .ledger ? journey.waitingReviewIDs : [],
        markReviewed: { journey.markReviewed($0) },
        revisionHistory: journey.snapshot?.revisionHistory ?? [],
        distinctPairs: journey.distinctEntries.pairs,
        keepBoth: { journey.keepBoth($0, $1) },
        review: selection == .toReview
          ? LedgerReviewMode(
            waitingIDs: journey.waitingReviewIDs,
            markReviewed: { journey.markReviewed($0) },
            markAllReviewed: { journey.markAllReviewed() })
          : nil
      )
      .id(selection)
    } else if selection == .receipts {
      ReceiptSurface(journey: journey)
        .id(selection)
    } else if selection == .localAccess {
      LocalAccessSurface(
        ledgerURL: journey.ledgerURL, portal: portal,
        pages: LedgerWebPages.source(journey: journey, portal: portal))
        .id(selection)
    } else if selection == .backupRestore {
      BackupSurface(
        rows: journey.rows(for: .backupRestore, hidesAmounts: productSettings.hidesAmounts),
        emptyMessage: selection.emptyStateMessage,
        lastFailure: journey.lastFailure,
        status: lifecycleMessage,
        open: openLedger,
        saveBackup: saveBackup,
        restoreBackup: restoreBackup,
        exportPackage: exportPortablePackage,
        restorePackage: restorePortablePackage,
        reset: journey.snapshot.map { _ in resetLedger },
        saveRecoveryKey: journey.snapshot.map { _ in saveRecoveryKey },
        exportXLSX: journey.snapshot.map { _ in exportXLSXWorkbook },
        importXLSX: journey.snapshot.map { _ in importXLSXWorkbook },
        importBankFile: journey.snapshot.map { _ in
          { NotificationCenter.default.post(name: Self.importBankFileRequested, object: nil) }
        },
        lastBackup: journey.snapshot == nil ? nil : lastBackup
      )
      .id(selection)
    } else if selection == .transfers {
      TransferSurface(
        rows: journey.rows(for: .transfers, hidesAmounts: productSettings.hidesAmounts),
        transfers: (journey.snapshot?.transactions ?? [])
          .filter { $0.currentRevision.draft.kind == .transfer && $0.currentRevision.lifecycle == .active }
          .sorted { $0.currentRevision.draft.occurredAt.instant > $1.currentRevision.draft.occurredAt.instant },
        accounts: journey.snapshot?.accounts ?? [],
        categories: journey.snapshot?.categories ?? [], intentRequest: pendingIntent,
        consumeIntent: { pendingIntent = nil }, isEditing: journey.isEditing,
        lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        createTransfer: { transfer in
          journey.saveNew(
            transfer,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        }
      )
      .id(selection)
      } else if selection == .accounts {
      AccountsView(
        state: session.state, rows: journey.rows(for: .accounts, hidesAmounts: productSettings.hidesAmounts),
        accounts: journey.snapshot?.accounts ?? [], groups: journey.snapshot?.accountGroups ?? [],
        transactions: journey.snapshot?.transactions ?? [], today: balanceDay,
        isEditing: journey.isEditing, lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        saveAccount: { account in
          do { try journey.updateAccount(account) }
          catch { journey.recordFailure("Account could not be saved.", for: error) }
        },
        setBalance: { account, balance in
          do {
            try journey.setBalance(
              accountID: account.id, to: balance, on: balanceDay,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch { journey.recordFailure("Balance could not be saved. Nothing was changed.", for: error) }
        },
        saveGroup: { group in
          do { try journey.updateAccountGroup(group) }
          catch { journey.recordFailure("Account group could not be saved.", for: error) }
        },
        createAccount: { account, opening in
          do {
            guard let opening else { return try journey.createAccount(account) }
            try journey.createAccount(
              account, openingBalance: opening.amount, on: opening.day,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch { journey.recordFailure("Account could not be created.", for: error) }
        },
        createGroup: { group in
          do { try journey.createAccountGroup(group) }
          catch { journey.recordFailure("Account group could not be created.", for: error) }
        },
        cards: cardStatements,
        open: openLedger)
      .id(selection)
    } else if selection == .categories {
      CategoriesView(
        state: session.state, rows: journey.rows(for: .categories, hidesAmounts: productSettings.hidesAmounts),
        categories: journey.snapshot?.categories ?? [],
        transactions: journey.snapshot?.transactions ?? [],
        snapshot: journey.snapshot, generation: journey.snapshotGeneration, settings: productSettings,
        isEditing: journey.isEditing,
        lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        saveCategory: { category in
          do { try journey.updateCategory(category) }
          catch { journey.recordFailure("Category could not be saved.", for: error) }
        },
        createCategory: { category in
          do { try journey.createCategory(category) }
          catch { journey.recordFailure("Category could not be created.", for: error) }
        },
        mergeCategory: { plan in
          Task {
            do {
              try await journey.mergeCategory(
                plan,
                createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
            } catch { journey.recordFailure(CategoryMerging.message(for: error)) }
          }
        },
        open: openLedger)
      .id(selection)
    } else if selection == .tags {
      TagsView(
        state: session.state, tags: journey.snapshot?.tags ?? [],
        templates: journey.snapshot?.transactionTemplates ?? [],
        memos: journey.snapshot?.memos ?? [],
        transactions: journey.snapshot?.transactions ?? [],
        revisionTags: journey.snapshot?.revisionTags ?? [:],
        accounts: journey.snapshot?.accounts ?? [], categories: journey.snapshot?.categories ?? [],
        isEditing: journey.isEditing, lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        createTag: { tag in
          do { try journey.createTag(tag) } catch {
            journey.recordFailure(
              LedgerJourney.annotationFailureMessage(for: error, otherwise: "Tag could not be created."))
          }
        },
        updateTag: { tag in
          do { try journey.updateTag(tag) } catch {
            journey.recordFailure(
              LedgerJourney.annotationFailureMessage(for: error, otherwise: "Tag could not be saved."))
          }
        },
        saveTemplate: { template in
          do { try journey.saveTransactionTemplate(template) }
          catch { journey.recordFailure("Template could not be saved.", for: error) }
        },
        useTemplate: { templateID, submissionID in
          do {
            _ = try journey.createTransaction(
              fromTemplate: templateID,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()),
              submissionID: submissionID)
          } catch { journey.recordFailure("Transaction could not be recorded from the template.", for: error) }
        },
        saveMemo: { memo in
          do { try journey.saveMemo(memo) }
          catch { journey.recordFailure("Memo could not be saved.", for: error) }
        },
        open: openLedger)
      .id(selection)
    } else if selection == .recurrence {
      RecurrenceView(
        state: session.state, rules: journey.snapshot?.recurrenceRules ?? [],
        accounts: journey.snapshot?.accounts ?? [], categories: journey.snapshot?.categories ?? [],
        isEditing: journey.isEditing, lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        onCreate: { rule in journey.saveNew(rule) },
        onUpdate: { rule in journey.saveChanged(rule) },
        onGenerate: { ruleID, day in
          journey.addDueEntries(
            for: ruleID, through: day,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        open: openLedger, timeZone: productSettings.timeZone, upcoming: upcoming(),
        entered: LedgerUpcoming.enteredDates(in: journey.snapshot?.transactions ?? []))
      .id(selection)
    } else if selection == .installments {
      InstallmentsView(
        state: session.state,
        plans: journey.snapshot?.installmentPlans ?? [], accounts: journey.snapshot?.accounts ?? [],
        categories: journey.snapshot?.categories ?? [],
        transactions: journey.snapshot?.transactions ?? [], today: balanceDay,
        isEditing: journey.isEditing,
        lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        onCreate: { plan, occurredAt in
          journey.saveNew(
            plan, firstPayment: occurredAt,
            createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
        },
        onRestorePlan: { plan in
          do {
            try journey.restoreInstallmentPlan(
              id: plan.id,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch {
            journey.recordFailure("Installment plan could not be restored. Nothing was changed.", for: error)
          }
        },
        onCancelPlan: { plan, day in
          do {
            try journey.cancelInstallmentPlan(
              id: plan.id, after: day,
              createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
          } catch {
            journey.recordFailure("Installment plan could not be cancelled. Nothing was changed.", for: error)
          }
        },
        open: openLedger)
      .id(selection)
    } else if selection == .budgets {
      BudgetsView(
        state: session.state, budgets: journey.snapshot?.budgets ?? [],
        categories: journey.snapshot?.categories ?? [], accounts: journey.snapshot?.accounts ?? [],
        transactions: journey.snapshot?.transactions ?? [],
        today: balanceDay, periodRule: productSettings.periodRule,
        isEditing: journey.isEditing, lastFailure: lifecycleMessage ?? journey.lastFailure,
        beginEditing: { try? journey.performBeginEditing() },
        onCreate: { budget in journey.saveNew(budget) },
        onUpdate: { budget in journey.saveChanged(budget) },
        goals: journey.snapshot?.goals ?? [],
        onCreateGoal: { goal in journey.saveNew(goal) },
        onUpdateGoals: { goals in journey.saveChanged(goals) },
        open: openLedger)
      .id(selection)
    } else if selection == .settings {
      SettingsSurface(
        lock: appLock, settings: $productSettings,
        lockNow: lockApp,
        reducedMotion: reduceMotion,
        exportDiagnostics: exportDiagnostics,
        today: todayOverride?(), exchangeRates: exchangeRates)
      .id(selection)
    } else if selection == .search {
      SearchSurface(
        results: searchResults,
        accountNames: Dictionary(
          (journey.snapshot?.accounts ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
        categoryNames: Dictionary(
          (journey.snapshot?.categories ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
        tagNames: Dictionary(
          (journey.snapshot?.tags ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
        query: journey.searchQuery.textContains ?? journey.searchQuery.noteContains ?? "",
        emptyMessage: selection.emptyStateMessage, asker: asker,
        ledgerGeneration: journey.snapshotGeneration
      ) { text in
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        journey.setSearch(LedgerSearchQuery(textContains: trimmed.isEmpty ? nil : trimmed))
      } open: {
        openLedger()
      }
      .id(selection)
    } else if selection == .insights {
      InsightsSurface(
        rows: journey.rows(for: .insights, hidesAmounts: productSettings.hidesAmounts),
        table: journey.insightTable,
        emptyMessage: selection.emptyStateMessage,
        snapshot: journey.snapshot,
        settings: productSettings
      ) { openLedger() } exportPDF: {
        exportPDFStatement()
      } exportPeriodPDF: { report, title, hideNames in
        exportPeriodStatement(report, title: title, hidingNames: hideNames)
      }
      .id(selection)
    } else {
      DataBackedSurface(
        destination: selection, rows: journey.rows(for: selection, hidesAmounts: productSettings.hidesAmounts),
        emptyMessage: selection.emptyStateMessage
      ) { openLedger() }
      .id(selection)
    }
  }

  /// Changes the backup log for the open ledger, and keeps it for the next launch.
  private func noteBackup(_ change: (inout LedgerBackupLog, URL) -> Void) {
    guard let ledger = journey.ledgerURL else { return }
    var changed = backups
    change(&changed, ledger)
    guard changed != backups else { return }
    backups = changed
    if keepsBackupLog { changed.save() }
  }

  /// What Overview says when a month has passed without a backup; nil while there is no need.
  private var backupDue: String? {
    guard let snapshot = journey.snapshot, let ledger = journey.ledgerURL,
      backups.isDue(
        ledger, on: balanceDay, hasEntries: !snapshot.transactions.isEmpty,
        writtenAt: LedgerBackupLog.writtenAt(ledger))
    else { return nil }
    return lastBackup
  }

  private var lastBackup: String {
    LedgerBackupLog.sentence(
      journey.ledgerURL.flatMap { backups.lastBackup(of: $0) },
      LedgerDisplayFormatter(settings: productSettings))
  }

  /// Answers questions typed into Search, from the ledger that is open.
  private var asker: LedgerAsker? {
    guard let snapshot = journey.snapshot else { return nil }
    let today = balanceDay
    return LedgerAsker(
      accounts: snapshot.accounts, categories: snapshot.categories, tags: snapshot.tags,
      transactions: snapshot.transactions, revisionTags: snapshot.revisionTags, today: today,
      rule: productSettings.periodRule)
  }

  /// What Search shows, worked out once per snapshot and query, not on every render.
  private var searchResults: [SearchResult] {
    let query = journey.searchQuery
    guard let snapshot = journey.snapshot else { return [] }
    let key = SearchKey(generation: journey.snapshotGeneration, query: query)
    return searchCache.value(for: key) { SearchResult.matching(query, in: snapshot) }
  }

  private var splitListing: LedgerSplitPurchaseListing? {
    journey.snapshot.map(LedgerApplication.splitPurchaseListing(from:))
  }

  /// Members of split groups that were read; members of unreadable groups stay in the main list.
  private func splitTransactionIDs(_ listing: LedgerSplitPurchaseListing?) -> Set<String> {
    guard let snapshot = journey.snapshot else { return [] }
    return Set(
      snapshot.transactions.filter(LedgerEntryEdit.isSplitLine).map(\.id)
    ).subtracting(listing?.unreadableTransactionIDs ?? [])
      .subtracting(listing?.closedTransactionIDs ?? [])
  }

  private func lockApp() {
    guard appLock.hasPasscode else { return }
    appLock.lock()
    closeLockedLedger()
  }

  private func closeLockedLedger() {
    if session.isUpgrading { upgradeWhileLocked = lifecycleTask } else { lifecycleTask?.cancel() }
    lifecycleTask = nil
    lifecycleGeneration &+= 1
    requestedLedger = nil
    session.close()
    journey.closeLedger()
    publishWidget(.locked)
  }

  private func consumePendingIntentIfUnlocked() {
    // A request the ledger never showed (no ledger open, for example) expires instead of
    // blocking the next one.
    if let pendingIntent,
      pendingIntent.isExpired(atMilliseconds: LedgerIntentBridge.nowMilliseconds())
    {
      self.pendingIntent = nil
    }
    guard !appLock.isLocked, pendingIntent == nil,
      let request = intentConsumer()
    else { return }
    route(request)
  }

  /// The daily reminder was opened: the entry form opens with Upcoming beside it (#171). It
  /// waits while the app is locked or the ledger is still opening, and gives way to a request
  /// already being shown.
  private func openReminderIfReady() {
    guard LedgerReminderResponder.isWaiting, !appLock.isLocked, journey.snapshot != nil,
      pendingIntent == nil
    else { return }
    guard LedgerReminderResponder.take() else { return }
    route(LedgerIntentRequest(kind: .addExpense, showsUpcoming: true))
  }

  private var cardStatements: CardStatementActions {
    CardStatementActions(
      statements: journey.snapshot?.accountStatements ?? [],
      categories: journey.snapshot?.categories ?? [], today: balanceDay,
      save: { statement, accountID in journey.save(statement, for: accountID) },
      pay: { payment in
        journey.saveNew(
          payment,
          createdAt: UTCInstant(epochMilliseconds: UTCInstant.currentEpochMilliseconds()))
      })
  }

  /// What is due soon in the open ledger (#171), for the person's calendar day.
  /// Worked out once per snapshot and day, not on every render.
  private func upcoming() -> LedgerUpcoming? {
    guard let snapshot = journey.snapshot else { return nil }
    let today = todayOverride?() ?? LedgerPeriodRule.today(in: productSettings.timeZone)
    return upcomingCache.value(for: UpcomingKey(generation: journey.snapshotGeneration, today: today)) {
      LedgerUpcoming(
        rules: snapshot.recurrenceRules, installmentPlans: snapshot.installmentPlans,
        transactions: snapshot.transactions,
        statements: snapshot.accountStatements.compactMap { statement in
          guard let account = snapshot.accounts.first(where: { $0.id == statement.accountID })
          else { return nil }
          return try? statement.status(
            on: today, account: account, transactions: snapshot.transactions)
        }, today: today)
    }
  }

  private func route(_ request: LedgerIntentRequest) {
    switch request.kind {
    case .addExpense, .addIncome:
      pendingIntent = request
      selection = .ledger
    case .addTransfer:
      pendingIntent = request
      selection = .transfers
    case .createBackup:
      lifecycleMessage = "Backup request received. Choose a destination to create it."
      selection = .backupRestore
    case .openBudgets:
      selection = .budgets
    }
  }

  private func exportDiagnostics() {
    guard let snapshot = journey.snapshot else {
      journey.recordFailure("Open a ledger before exporting diagnostics.")
      return
    }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "ledger-atlas-diagnostics.json"
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    do {
      try LedgerDiagnosticsWriter.write(.init(snapshot: snapshot), to: destination)
      lifecycleMessage = "Diagnostics exported without financial values or paths."
    } catch {
      journey.recordFailure("Diagnostics could not be exported.")
    }
  }
}

/// What Upcoming was worked out for.
struct UpcomingKey: Equatable {
  let generation: Int
  let today: SourceLocalDate
}

/// What Search was worked out for.
struct SearchKey: Equatable {
  let generation: Int
  let query: LedgerSearchQuery
}

/// The last value worked out, kept while its key stays the same. A class, so filling it while
/// the view renders doesn't trigger another render.
@MainActor final class LastValue<Key: Equatable, Value> {
  private var key: Key?
  private var cached: Value?

  func value(for key: Key, make: () -> Value) -> Value {
    if key == self.key, let cached { return cached }
    let value = make()
    self.key = key
    cached = value
    return value
  }
}
