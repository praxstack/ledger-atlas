import LedgerCore
import LedgerStore
import SwiftUI

struct LockedSurface: View {
  let lock: LedgerAppLock
  let unlock: (String) async -> Bool
  let biometricUnlock: () async -> Bool
  @State private var passcode = ""
  @State private var invalidAttempt = false
  @State private var biometricAttempted = false
  @FocusState private var passcodeIsFocused: Bool

  var body: some View {
    VStack(spacing: LedgerTheme.Space.l) {
      ZStack {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.tile, style: .continuous).fill(LedgerTheme.accentSoft)
        Image(systemName: "lock.shield")
          .font(LedgerTheme.Typeface.figureLarge)
          .foregroundStyle(LedgerTheme.accent)
      }
      .frame(width: 56, height: 56)
      .accessibilityHidden(true)
      VStack(spacing: LedgerTheme.Space.xs) {
        Text("Ledger Atlas is locked")
          .font(LedgerTheme.Typeface.screenTitle)
          .foregroundStyle(LedgerTheme.ink)
          .accessibilityAddTraits(.isHeader)
        Text("Enter your passcode to see your ledger. The widget hides its figures until you unlock.")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.inkSecondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
      SecureField("Passcode", text: $passcode)
        // A plain field on the field fill: the system rounded border vanished on the dark card.
        .textFieldStyle(.plain)
        .font(LedgerTheme.Typeface.body)
        .padding(.horizontal, LedgerTheme.Space.m)
        .frame(height: 32)
        .background(LedgerTheme.fieldFill, in: .rect(cornerRadius: LedgerTheme.Radius.row))
        .overlay {
          RoundedRectangle(cornerRadius: LedgerTheme.Radius.row)
            .strokeBorder(passcodeIsFocused ? LedgerTheme.accent : LedgerTheme.hairline, lineWidth: 1)
        }
        .focused($passcodeIsFocused)
        .onAppear { passcodeIsFocused = true }
        // No password content type: it opened the Passwords AutoFill bubble over Unlock, and
        // this passcode is never stored in a password manager.
        .accessibilityLabel("Ledger Atlas passcode")
      if lock.storageUnavailable {
        LedgerStatusLine(failure: "Credential storage is unavailable. Restore access and reopen Ledger Atlas.")
      } else if let message = lock.lockoutMessage {
        LedgerStatusLine(failure: message)
      } else if invalidAttempt {
        LedgerStatusLine(failure: "That passcode was not accepted.")
      }
      HStack(spacing: LedgerTheme.Space.s) {
        Button("Unlock") {
          Task {
            invalidAttempt = !(await unlock(passcode))
            if !invalidAttempt { passcode = "" }
          }
        }
        .disabled(lock.isCheckingPasscode)
        .buttonStyle(LedgerPrimaryButtonStyle(large: true))
        .keyboardShortcut(.defaultAction)
        if !biometricAttempted {
          Button {
            biometricAttempted = true
            Task {
              _ = await biometricUnlock()
              biometricAttempted = false
            }
          } label: {
            Label("Use Touch ID", systemImage: "touchid")
          }
          .buttonStyle(LedgerSecondaryButtonStyle())
        }
      }
    }
    .ledgerCard(padding: LedgerTheme.Space.xxxl)
    // A fixed width: the wrapped message below the title must never be measured narrow, or the
    // window's minimum height grows past the screen.
    .frame(width: 400)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ledgerCanvas()
    .accessibilityElement(children: .contain)
  }
}

struct SettingsSurface: View {
  let lock: LedgerAppLock
  @Binding var settings: LedgerProductSettings
  let lockNow: () -> Void
  let reducedMotion: Bool
  let exportDiagnostics: () -> Void
  /// A fixed "today" for the example and the current-month line, so screen captures in tests
  /// don't change with the calendar. Nil in the app: today in the chosen time zone.
  var today: SourceLocalDate? = nil
  var exchangeRates: ExchangeRateUpdater? = nil
  @AppStorage(LedgerQuickEntry.shownKey) private var showsQuickEntry = false
  @State private var passcodeForm: PasscodeForm.Mode?
  @State private var message: String?
  @State private var secretStorage = LedgerSecretStorage.current
  @State private var pendingStorage: LedgerSecretStorage?
  @State private var draft = LedgerProductSettings()
  @State private var invalid: (field: LedgerProductSettings.Field, message: String)?
  @FocusState private var focusedField: LedgerProductSettings.Field?

  /// Applies a valid draft; an invalid one keeps the last good settings and focuses the field.
  private func commit(_ candidate: LedgerProductSettings) {
    guard candidate != settings else { return }
    let before = settings
    if let field = settings.apply(candidate) {
      invalid = (field, candidate.validationErrors()[field] ?? "This value is not valid.")
      focusedField = field
      return
    }
    invalid = nil
    settings.save()
    if candidate.remindersEnabled != before.remindersEnabled || candidate.reminderHour != before.reminderHour {
      scheduleReminder(enabled: candidate.remindersEnabled, hour: candidate.reminderHour)
    }
  }

  /// Moves the passcode and receipt keys, then records the choice. A failure keeps the old
  /// choice; every secret is still readable, because each is copied before its old copy goes.
  private func moveSecrets(to choice: LedgerSecretStorage) {
    do {
      try LedgerReceiptTrust.moveKeys(to: choice)
      try LedgerAppLock.Storage().move(to: choice)
      LedgerSecretStorage.record(choice)
      secretStorage = choice
      message =
        choice == .deviceKeychain
        ? "The passcode and receipt keys are now in this Mac's Keychain."
        : "The passcode and receipt keys are now in the app's private storage."
    } catch LedgerReceiptTrustError.conflictingKeys {
      message =
        "A different receipt key is already in the other place, so nothing more was moved and the setting is unchanged. Your ledgers still open. Export diagnostics and report it."
    } catch {
      message =
        "The passcode and receipt keys could not be moved, so the setting is unchanged. Everything is still readable; you can try again."
    }
  }

  private func scheduleReminder(enabled: Bool, hour: Int) {
    Task { @MainActor in
      let granted = await LedgerNotificationScheduler.setDailyReminder(enabled: enabled, hour: hour)
      if !granted {
        // Save "off" first so the draft change below is a no-op commit and keeps this message.
        settings.remindersEnabled = false
        settings.save()
        draft.remindersEnabled = false
        message = "macOS did not allow notifications. You can allow them in System Settings > Notifications."
      } else {
        message = enabled ? String(format: "Daily reminder scheduled for %02d:00.", hour) : "Daily reminder off."
      }
    }
  }

  @ViewBuilder private func fieldError(_ field: LedgerProductSettings.Field) -> some View {
    if let invalid, invalid.field == field {
      Text(invalid.message).font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.negative)
        .accessibilityLabel(invalid.message)
    }
  }

  private var example: String {
    let formatter = LedgerDisplayFormatter(settings: draft)
    let today = self.today ?? LedgerPeriodRule.today(in: draft.timeZone)
    // The format's own currency, and an amount long enough to show how it groups digits.
    let unit = Locale(identifier: draft.localeIdentifier).currency?.identifier ?? "USD"
    let literal = unit == "JPY" ? "1234567" : "1234567.5"
    guard let amount = try? CurrencyAmount(unitCode: unit, amount: ExactDecimal(literal)) else {
      return formatter.date(today)
    }
    return "\(formatter.amount(amount)) · \(formatter.date(today))"
  }

  private var currentPeriod: String {
    let formatter = LedgerDisplayFormatter(settings: draft)
    let period = draft.periodRule.monthPeriod(
      containing: self.today ?? LedgerPeriodRule.today(in: draft.timeZone))
    let last = LedgerPeriodRule.date(fromDays: LedgerPeriodRule.days(from: period.end) - 1)
    return "\(formatter.date(period.start)) – \(formatter.date(last))"
  }

  private struct LocaleChoice: Identifiable {
    let id: String
    let name: String
  }

  private static let locales: [LocaleChoice] = [
    .init(id: "en_US", name: "English (United States)"), .init(id: "en_GB", name: "English (United Kingdom)"),
    .init(id: "en_IN", name: "English (India)"), .init(id: "hi_IN", name: "Hindi (India)"),
    .init(id: "de_DE", name: "German"), .init(id: "fr_FR", name: "French"),
    .init(id: "es_ES", name: "Spanish"), .init(id: "ja_JP", name: "Japanese"),
  ]

  private static func weekdayName(_ weekday: Int) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US_POSIX")
    return calendar.weekdaySymbols[weekday - 1]
  }

  var body: some View {
    Form {
      Section("Privacy") {
        LabeledContent("App lock", value: lock.hasPasscode ? "On" : "Off")
        Text(
          "Hides everything in the app and its widget until you enter your passcode. It does not encrypt the ledger files on disk."
        )
        .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        if lock.hasPasscode {
          Button("Lock now", action: lockNow)
          Button("Change passcode…") { passcodeForm = .change }
          Button("Remove passcode…", role: .destructive) { passcodeForm = .remove }
        } else {
          Button("Set passcode…") { passcodeForm = .set }
        }
        Picker(
          "Keep passcode and receipt keys in",
          selection: Binding(
            get: { secretStorage }, set: { if $0 != secretStorage { pendingStorage = $0 } })
        ) {
          Text("App's private storage (recommended)").tag(LedgerSecretStorage.appFiles)
          Text("This Mac's Keychain").tag(LedgerSecretStorage.deviceKeychain)
        }
        .accessibilityIdentifier("settings.secretStorage")
        Text(
          secretStorage == .deviceKeychain
            ? "Keychain: macOS asks for your Mac password after each Ledger Atlas update, because each free build is signed differently. Choose Always Allow each time it asks. After Allow, it asks again the next time the app starts."
            : "Private files only your Mac account can read, inside the app's storage. No password prompts after updates."
        )
        .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Section("Look") {
        Picker("Appearance", selection: $draft.appearance) {
          Text("Follow macOS").tag(LedgerProductSettings.Appearance.system)
          Text("Light").tag(LedgerProductSettings.Appearance.light)
          Text("Dark").tag(LedgerProductSettings.Appearance.dark)
        }
        Picker("Amount colours", selection: $draft.amountColors) {
          Text("Income green").tag(LedgerProductSettings.AmountColors.incomeGreen)
          Text("Income green, expense red").tag(LedgerProductSettings.AmountColors.incomeGreenExpenseRed)
          Text("Income blue, expense red").tag(LedgerProductSettings.AmountColors.incomeBlueExpenseRed)
          Text("No colour").tag(LedgerProductSettings.AmountColors.monochrome)
        }
        Picker("Motion", selection: $draft.motion) {
          Text("Follow macOS (\(reducedMotion ? "reduced" : "full"))")
            .tag(LedgerProductSettings.Motion.followSystem)
          Text("Always reduce").tag(LedgerProductSettings.Motion.reduced)
        }
        Picker("Start screen", selection: $draft.startScreen) {
          ForEach(LedgerProductSettings.startScreenChoices) { Text($0.sidebarTitle).tag($0) }
        }
        .focused($focusedField, equals: .startScreen)
        fieldError(.startScreen)
        Toggle("Hide amounts", isOn: $draft.hidesAmounts)
          .accessibilityHint("Shows every amount on screen as bullets. Shift Command H turns it on or off.")
        Text(LedgerProductSettings.hideAmountsScope)
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Section("Dates and numbers") {
        Picker("Format", selection: $draft.localeIdentifier) {
          ForEach(Self.locales) { Text($0.name).tag($0.id) }
        }
        .focused($focusedField, equals: .localeIdentifier)
        fieldError(.localeIdentifier)
        LabeledContent("Example", value: example)
          .accessibilityLabel("Example: \(example)")
        Picker("Time zone", selection: $draft.timeZoneIdentifier) {
          Text("Follow macOS (\(TimeZone.current.identifier))").tag(String?.none)
          ForEach(TimeZoneChoices.identifiers(including: draft.timeZoneIdentifier), id: \.self) {
            Text($0).tag(String?.some($0))
          }
        }
        .focused($focusedField, equals: .timeZoneIdentifier)
        fieldError(.timeZoneIdentifier)
        Text("These change how amounts and dates look. What is stored never changes.")
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        Picker("Update exchange rates", selection: $draft.exchangeRates) {
          ForEach(LedgerProductSettings.ExchangeRates.allCases, id: \.self) {
            Text(ExchangeRateWording.title($0)).tag($0)
          }
        }
        .accessibilityIdentifier("settings.exchangeRates")
        Text(ExchangeRateWording.promise)
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        Text(ExchangeRateWording.use)
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        if settings.exchangeRates != .off, let exchangeRates {
          LabeledContent(
            "Exchange rates",
            value: ExchangeRateWording.status(
              day: exchangeRates.rates.map {
                LedgerDisplayFormatter(settings: draft).date($0.day)
              }, isUpdating: exchangeRates.isUpdating, failed: exchangeRates.failed))
          Button("Update Now") { Task { await exchangeRates.update() } }
            .disabled(exchangeRates.isUpdating)
        }
      }
      Section("Weeks and months") {
        Picker("Week starts on", selection: $draft.firstWeekday) {
          ForEach(1...7, id: \.self) { Text(Self.weekdayName($0)).tag($0) }
        }
        .focused($focusedField, equals: .firstWeekday)
        fieldError(.firstWeekday)
        Stepper(
          "Month starts on day \(draft.periodStartDay)", value: $draft.periodStartDay,
          in: LedgerProductSettings.periodStartDays
        )
        .accessibilityValue(String(draft.periodStartDay))
        .focused($focusedField, equals: .periodStartDay)
        fieldError(.periodStartDay)
        LabeledContent("This month", value: currentPeriod)
        Text(
          "A month shorter than the start day begins on its last day. To carry what is left of a budget into the next period, turn on “Roll unused amount forward” in that budget."
        )
        .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Section("Notifications") {
        Toggle("Daily reminder", isOn: $draft.remindersEnabled)
        Picker("Reminder time", selection: $draft.reminderHour) {
          ForEach(LedgerProductSettings.reminderHours, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
        }
        .disabled(!draft.remindersEnabled)
        .focused($focusedField, equals: .reminderHour)
        fieldError(.reminderHour)
        Text("macOS asks for your permission the first time. Reminders never include amounts or names.")
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Section("Menu bar") {
        Toggle("Quick entry in the menu bar", isOn: $showsQuickEntry)
        Text("Adds income or an expense from any app while Ledger Atlas is open. It is empty while the app is locked.")
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
      Section("Support") {
        Button("Export diagnostics…", action: exportDiagnostics)
        Text("For reporting a problem. The file holds version numbers and counts only: no amounts, names, notes or file paths.")
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
      }
    }
    .formStyle(.grouped)
    // Under the form, not at its end: the end is off screen when a passcode is set at the top.
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if let message { LedgerActionBar { LedgerStatusLine(status: message) } }
    }
    .navigationTitle("Settings")
    .onAppear { draft = settings }
    .onChange(of: settings) { _, value in if draft != value { draft = value } }
    .onChange(of: draft) { _, candidate in commit(candidate) }
    .confirmationDialog(
      "Move the passcode and receipt keys?",
      isPresented: Binding(get: { pendingStorage != nil }, set: { if !$0 { pendingStorage = nil } }),
      presenting: pendingStorage
    ) { choice in
      Button(choice == .deviceKeychain ? "Use Keychain" : "Use private storage") {
        moveSecrets(to: choice)
      }
      Button("Cancel", role: .cancel) {}
    } message: { choice in
      Text(
        choice == .deviceKeychain
          ? "After each update, macOS will ask for your Mac password before Ledger Atlas can read them. Choose Always Allow each time it asks."
          : "macOS may ask for your Mac password once, to move them out of the Keychain."
      )
    }
    .sheet(item: $passcodeForm) { mode in
      PasscodeForm(mode: mode) { current, passcode in
        do {
          switch mode {
          case .set:
            try await lock.applyInBackground(.set(passcode))
            message = "App lock is on."
          case .change:
            try await lock.applyInBackground(.change(current: current, to: passcode))
            message = "Passcode changed."
          case .remove:
            try await lock.applyInBackground(.remove(current: current))
            message = "App lock is off."
          }
          return nil
        } catch LedgerAppLock.Error.invalidPasscode {
          return "Use 4 to 128 plain letters, digits or symbols, without accents or emoji."
        } catch LedgerAppLock.Error.incorrectPasscode {
          return lock.lockoutMessage ?? "The current passcode was not accepted."
        } catch LedgerAppLock.Error.authenticationRequired {
          return lock.lockoutMessage ?? "Unlock Ledger Atlas first."
        } catch {
          return "The passcode could not be saved."
        }
      }
    }
  }
}

struct PasscodeForm: View {
  enum Mode: String, Identifiable {
    case set, change, remove
    var id: String { rawValue }

    var title: String {
      switch self {
      case .set: "Set passcode"
      case .change: "Change passcode"
      case .remove: "Remove passcode"
      }
    }

    var needsCurrent: Bool { self != .set }
    var needsNew: Bool { self != .remove }
  }

  let mode: Mode
  /// Returns an error message, or nil when the change succeeded.
  let save: (_ current: String, _ passcode: String) async -> String?
  @Environment(\.dismiss) private var dismiss
  @State private var current = ""
  @State private var passcode = ""
  @State private var confirmation = ""
  @State private var error: String?
  @State private var isSaving = false

  var body: some View {
    LedgerFormSheet(
      mode.title, confirm: mode.title,
      canConfirm: canSubmit && !isSaving, width: 380, save: submit
    ) {
      if mode.needsCurrent {
        SecureField("Current passcode", text: $current).textContentType(.password)
      }
      if mode.needsNew {
        SecureField("New passcode", text: $passcode).textContentType(.newPassword)
        SecureField("Confirm new passcode", text: $confirmation).textContentType(.newPassword)
      }
      if let error { LedgerStatusLine(failure: error) }
    }
    .accessibilityElement(children: .contain)
  }

  private func submit() {
    guard !mode.needsNew || passcode == confirmation else {
      error = "The two new passcodes are different."
      return
    }
    isSaving = true
    Task {
      if let message = await save(current, passcode) {
        error = message
      } else {
        dismiss()
      }
      isSaving = false
    }
  }

  private var canSubmit: Bool {
    (!mode.needsCurrent || !current.isEmpty)
      && (!mode.needsNew || (!passcode.isEmpty && !confirmation.isEmpty))
  }
}
