import AppKit
import CryptoKit
import LedgerCore
import LedgerStore
import SwiftUI
import UniformTypeIdentifiers

struct LedgerLifecycleGuidanceView: View {
  let guidance: LedgerLifecycleGuidance
  let failure: String?
  let retryOperation: LedgerLifecycleOperation?

  init(
    guidance: LedgerLifecycleGuidance, failure: String?,
    retryOperation: LedgerLifecycleOperation? = nil
  ) {
    self.guidance = guidance
    self.failure = failure
    self.retryOperation = retryOperation
  }

  var body: some View {
    VStack(spacing: LedgerTheme.Space.xs) {
      Text(guidance.text(retrying: retryOperation))
        .font(LedgerTheme.Typeface.secondary)
        .foregroundStyle(LedgerTheme.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
      if let failure {
        Text(failure)
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.negative)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      [guidance.text(retrying: retryOperation), failure].compactMap { $0 }.joined(separator: " ")
    )
    .accessibilityHint("Use the available action to select or retry a ledger.")
  }
}

extension EnvironmentValues {
  /// Asks for the recovery key of the ledger that couldn't be opened without it, and opens it
  /// (#225). Nil when no ledger is waiting for its key.
  @Entry var ledgerAddRecoveryKey: LedgerAddRecoveryKeyAction?
}

/// Equal for the same ledger, so views that read it update only when it really changes.
struct LedgerAddRecoveryKeyAction: Equatable {
  let ledger: URL
  let perform: @MainActor () -> Void

  static func == (one: Self, other: Self) -> Bool { one.ledger == other.ledger }
}

struct LedgerLifecycleClosedSessionView: View {
  @Environment(\.ledgerAddRecoveryKey) private var addRecoveryKey
  @Environment(\.ledgerFiles) private var ledgerFiles
  let title: String
  let guidance: LedgerLifecycleGuidance
  let failure: String?
  let retryOperation: LedgerLifecycleOperation
  let retry: (LedgerLifecycleOperation) -> Void
  var importBackup: (() -> Void)? = nil

  var body: some View {
    Group {
      if let ledgerFiles {
        // The other ledgers are the way on when this one doesn't open.
        ScrollView {
          VStack(spacing: LedgerTheme.Space.xxl) {
            notice
            LedgerFilesCard(access: ledgerFiles).frame(maxWidth: 560)
          }
          .frame(maxWidth: .infinity)
          .padding(LedgerTheme.Space.xxxl)
        }
      } else {
        notice
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(LedgerTheme.Space.xxxl)
      }
    }
    .ledgerCanvas()
    .accessibilityElement(children: .contain)
  }

  private var notice: some View {
    VStack(spacing: LedgerTheme.Space.m) {
      ZStack {
        RoundedRectangle(cornerRadius: LedgerTheme.Radius.tile, style: .continuous).fill(LedgerTheme.fieldFill)
        Image(systemName: "exclamationmark.triangle")
          .font(LedgerTheme.Typeface.figure)
          .foregroundStyle(LedgerTheme.warning)
      }
      .frame(width: 44, height: 44)
      .accessibilityHidden(true)
      Text(title)
        .font(LedgerTheme.Typeface.screenTitle)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      LedgerLifecycleGuidanceView(
        guidance: guidance, failure: failure, retryOperation: retryOperation)
        .multilineTextAlignment(.center)
      if let addRecoveryKey {
        Button("Choose Recovery Key…", action: addRecoveryKey.perform)
          .buttonStyle(LedgerPrimaryButtonStyle())
          .accessibilityHint("Opens “\(addRecoveryKey.ledger.deletingPathExtension().lastPathComponent)” with the key saved on the Mac that imported it.")
          .padding(.top, LedgerTheme.Space.xs)
      }
      HStack(spacing: LedgerTheme.Space.s) {
        Button(retryOperation.retryButtonTitle) { retry(retryOperation) }
          .buttonStyle(LedgerPrimaryButtonStyle())
          .accessibilityLabel(retryOperation.retryAccessibilityLabel)
        if let importBackup {
          Button(LedgerAtlasRootView.importBackupActionTitle, action: importBackup)
            .buttonStyle(LedgerSecondaryButtonStyle())
        }
      }
      .padding(.top, LedgerTheme.Space.xs)
    }
    .frame(maxWidth: 420)
  }
}

/// Shown while an import step runs off the main thread. A real backup takes minutes, so it
/// says so and counts the time.
struct ImportProgressView: View {
  let work: LedgerJourney.BackgroundWork
  var step: LedgerJourney.ImportStep?
  @State private var started = Date()

  private var title: String {
    if let step { return ImportReviewWording.title(step) }
    return switch work {
    case .preparingImport: "Reading the backup and building the new ledger…"
    case .importing: "Opening the new ledger…"
    case .preparingUpdate: "Reading the backup and comparing it with your ledger…"
    case .updating: "Updating your ledger…"
    case .bulkEditing, .revertingBulkEdit, .deleting, .restoring: BulkEditWording.working(work) ?? ""
    case .workingOnFile(let title): title
    }
  }

  private var note: String {
    if case .workingOnFile = work { return "A large ledger can take a minute or more." }
    return ImportReviewWording.waitingNote
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        ProgressView().controlSize(.small)
        VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
          Text(title).font(LedgerTheme.Typeface.bodyEmphasis).foregroundStyle(LedgerTheme.ink)
          Text(
            "\(LedgerElapsedTime.text(since: started, now: context.date)). \(note)"
          )
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(title)
    .accessibilityIdentifier("import.progress")
  }
}

/// Shown while a ledger opens. The first open of a large ledger, and the first after an update of
/// the app, checks every record and can take a minute or more; later opens take seconds.
struct OpeningLedgerView: View {
  var name: String?
  var upgrading = false
  @State private var started = Date()

  private var title: String {
    "\(upgrading ? "Upgrading" : "Opening") \(name.map { "“\($0)”" } ?? "ledger")…"
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let seconds = context.date.timeIntervalSince(started)
      VStack(spacing: 8) {
        ProgressView(title)
        if upgrading || seconds >= 3 {
          Text(
            upgrading
              ? LedgerUpgradeWording.working(
                time: LedgerElapsedTime.text(since: started, now: context.date))
              : "Checking every record (\(LedgerElapsedTime.text(since: started, now: context.date))). The first open of a large ledger, and the first after an app update, can take a minute or more. Later opens are quick."
          )
          .font(LedgerTheme.Typeface.caption).foregroundStyle(LedgerTheme.inkSecondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 360)
        }
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(upgrading ? "Upgrading ledger" : "Opening ledger")
  }
}

enum LedgerElapsedTime {
  /// "12 s" under a minute, then "1 min 05 s".
  static func text(since start: Date, now: Date) -> String {
    let total = max(0, Int(now.timeIntervalSince(start)))
    guard total >= 60 else { return "\(total) s" }
    return String(format: "%d min %02d s", total / 60, total % 60)
  }
}
