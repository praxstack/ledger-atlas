import AppKit
import SwiftUI

extension EnvironmentValues {
  /// The app's own ledger storage, for the list on the Backup screen and on the screens shown
  /// while no ledger is open. Nil hides the list: the app is locked, the storage is empty, or the
  /// open ledger isn't in it.
  @Entry var ledgerFiles: LedgerFilesAccess?
}

/// Equal for the same files, so the list is read again only when something changed.
struct LedgerFilesAccess: Equatable {
  let directory: URL
  let openLedger: URL?
  /// The ledger the app opens when it starts. While none is open it is the one the person was
  /// using, so it can't go to the Trash either.
  let lastLedger: URL?
  /// The open ledger opened as it was saved, without an upgrade, so the copy an earlier upgrade
  /// kept has done its work.
  let canRemoveRecoveryCopy: Bool
  let open: @MainActor (URL) -> Void

  /// The ledger that stays: the open one, or the one the app opens next.
  var keptLedger: URL? { openLedger ?? lastLedger }

  static func == (one: Self, other: Self) -> Bool {
    one.directory == other.directory && one.openLedger == other.openLedger
      && one.lastLedger == other.lastLedger
      && one.canRemoveRecoveryCopy == other.canRemoveRecoveryCopy
  }
}

/// Every ledger in the app's storage, with a way to open it, see it in Finder and be rid of it
/// (#196). Restore, merge, reset and import each make a new ledger file and keep the old one.
struct LedgerFilesCard: View {
  let access: LedgerFilesAccess
  /// How many to show before "Show all", so the list doesn't push the rest of Welcome away.
  let shortCount: Int
  @State private var showsAll = false
  @State private var ledgers: [LedgerFile] = []
  @State private var failure: String?
  @State private var status: String?
  @State private var isSelecting: Bool
  @State private var selected: Set<LedgerFile.ID>

  /// `selecting` starts the list with these ledgers ticked.
  init(
    access: LedgerFilesAccess, shortCount: Int = .max, selecting: Set<LedgerFile.ID>? = nil
  ) {
    self.access = access
    self.shortCount = shortCount
    _isSelecting = State(initialValue: selecting != nil)
    _selected = State(initialValue: selecting ?? [])
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Ledgers on this Mac") { Text("Kept in the app's storage") }
      VStack(alignment: .leading, spacing: 0) {
        let shown = showsAll || isSelecting ? ledgers : Array(ledgers.prefix(shortCount))
        ForEach(shown) { ledger in
          row(ledger)
          if ledger.id != shown.last?.id { LedgerRowDivider() }
        }
        if shown.count < ledgers.count {
          LedgerRowDivider()
          Button("Show all \(ledgers.count)") { showsAll = true }
            .buttonStyle(LedgerLinkButtonStyle())
            .accessibilityLabel("Show all \(ledgers.count) ledgers")
            .padding(.vertical, LedgerTheme.Space.s)
        }
      }
      .padding(.horizontal, LedgerTheme.Space.m)
      .ledgerGroupBox()
      if isSelecting || removable.count > 1 { selectionBar }
      if failure != nil || status != nil {
        LedgerStatusLine(failure: failure, status: status)
      }
    }
    .ledgerCard()
    .task(id: access) { await reload() }
  }

  private var removable: [LedgerFile] {
    ledgers.filter { !LedgerLocations.isSameFile($0.url, access.keptLedger) }
  }

  private var selectionBar: some View {
    HStack(spacing: LedgerTheme.Space.s) {
      if isSelecting {
        let chosen = removable.filter { selected.contains($0.id) }
        Text(chosen.isEmpty ? "Tick the ledgers to move." : Self.total(chosen))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
        Spacer(minLength: LedgerTheme.Space.s)
        Button("Cancel") { stopSelecting() }
          .buttonStyle(LedgerSecondaryButtonStyle())
        Button("Move Selected to Trash…") { trash(chosen) }
          .buttonStyle(LedgerDestructiveButtonStyle())
          .disabled(chosen.isEmpty)
      } else {
        Spacer(minLength: LedgerTheme.Space.s)
        Button("Select Several…") { isSelecting = true }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityHint("Lets you move more than one ledger to the Trash at once.")
      }
    }
  }

  private func stopSelecting() {
    isSelecting = false
    selected = []
  }

  private func row(_ ledger: LedgerFile) -> some View {
    let isOpen = LedgerLocations.isSameFile(ledger.url, access.openLedger)
    let isKept = LedgerLocations.isSameFile(ledger.url, access.keptLedger)
    return HStack(spacing: LedgerTheme.Space.s) {
      if isSelecting, !isKept {
        Toggle(
          ledger.name,
          isOn: Binding(
            get: { selected.contains(ledger.id) },
            set: { if $0 { selected.insert(ledger.id) } else { selected.remove(ledger.id) } })
        )
        .labelsHidden()
        .toggleStyle(.checkbox)
        .accessibilityLabel("Select \(ledger.name)")
      }
      VStack(alignment: .leading, spacing: LedgerTheme.Space.xxs) {
        Text(ledger.name)
          .font(LedgerTheme.Typeface.bodyEmphasis)
          .foregroundStyle(LedgerTheme.ink)
        Text(Self.detail(ledger, isOpen: isOpen, isLast: isKept && !isOpen))
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: LedgerTheme.Space.s)
      if !isSelecting { actions(for: ledger, isOpen: isOpen, isKept: isKept) }
    }
    .padding(.vertical, LedgerTheme.Space.s)
  }

  @ViewBuilder
  private func actions(for ledger: LedgerFile, isOpen: Bool, isKept: Bool) -> some View {
    Group {
      if isOpen, ledger.recoveryBytes != nil, access.canRemoveRecoveryCopy {
        Button("Delete recovery copy…") { trashRecoveryCopy(of: ledger) }
          .buttonStyle(LedgerSecondaryButtonStyle())
      }
      if !isOpen, ledger.isLedger != false {
        Button("Open") { access.open(ledger.url) }
          .buttonStyle(LedgerSecondaryButtonStyle())
          .accessibilityLabel("Open \(ledger.name)")
          .accessibilityHint("Opens this ledger where it is. Nothing is copied.")
      }
      Button {
        NSWorkspace.shared.activateFileViewerSelecting([ledger.url])
      } label: {
        Image(systemName: "folder")
      }
      .buttonStyle(LedgerSecondaryButtonStyle())
      .help("Show in Finder")
      .accessibilityLabel("Show \(ledger.name) in Finder")
      if !isKept {
        Button("Move to Trash…") { trash(ledger) }
          .buttonStyle(LedgerDestructiveButtonStyle())
          .accessibilityLabel("Move \(ledger.name) to the Trash")
      }
    }
  }

  /// "Open now · Made by a restore · 12 MB · changed 3 Mar 2026"
  static func detail(_ ledger: LedgerFile, isOpen: Bool, isLast: Bool = false) -> String {
    [
      isOpen ? "Open now" : nil,
      isLast ? "Your last ledger" : nil,
      ledger.origin?.label,
      ledger.isLedger == false ? "Not a Ledger Atlas ledger" : nil,
      ledger.isLedger == nil ? "Couldn't be read" : nil,
      ByteCountFormatter.string(fromByteCount: ledger.bytes, countStyle: .file),
      changed(ledger),
      ledger.recoveryBytes.map {
        "includes a \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) recovery copy from an upgrade"
      },
    ].compactMap { $0 }.joined(separator: " · ")
  }

  private static func changed(_ ledger: LedgerFile) -> String? {
    ledger.changed.map { "changed \($0.formatted(date: .abbreviated, time: .omitted))" }
  }

  private func reload() async {
    let directory = access.directory
    ledgers = await Task.detached(priority: .userInitiated) {
      LedgerLocations.ledgers(in: directory)
    }.value
  }

  private func trash(_ ledger: LedgerFile) {
    guard
      Self.confirm(
        "Move “\(ledger.name)” to the Trash?",
        Self.trashExplanation(of: ledger, among: ledgers))
    else { return }
    show(Self.moveToTrash([ledger], in: access.directory, keeping: access.keptLedger))
  }

  private func trash(_ chosen: [LedgerFile]) {
    if chosen.count == 1 { return trash(chosen[0]) }
    guard
      Self.confirm(
        "Move \(chosen.count) ledgers to the Trash?",
        Self.trashExplanation(of: chosen, among: ledgers), listing: chosen)
    else { return }
    show(Self.moveToTrash(chosen, in: access.directory, keeping: access.keptLedger))
  }

  private func show(_ result: (status: String?, failure: String?)) {
    (status, failure) = result
    stopSelecting()
    Task { await reload() }
  }

  /// Moves each ledger, with everything kept beside it, and says how that went. Stops at the first
  /// that can't go; `kept` never does.
  static func moveToTrash(
    _ chosen: [LedgerFile], in directory: URL, keeping kept: URL?,
    trash: (URL) throws -> Void = LedgerLocations.trashItem
  ) -> (status: String?, failure: String?) {
    // An import, restore or open may be using any of these files.
    if LedgerQuitGuard.shared.runningWork > 0 { return (nil, busyMessage) }
    var moved: [LedgerFile] = []
    var leftBehind: [URL] = []
    defer {
      // The File menu lists the same ledgers.
      if !moved.isEmpty { SavedLedgers.shared.refresh(locked: false, directory: directory) }
    }
    func status() -> String? {
      switch moved.count {
      case 0: nil
      case 1: "“\(moved[0].name)” is in the Trash."
      default: "\(moved.count) ledgers are in the Trash."
      }
    }
    func leftovers() -> String? {
      leftBehind.isEmpty
        ? nil
        : "These files kept beside a moved ledger could not follow it: \(leftBehind.map(\.lastPathComponent).joined(separator: ", ")). Press the folder button to see them in Finder, and move them from there."
    }
    for ledger in chosen {
      do {
        leftBehind += try LedgerLocations.moveToTrash(ledger.url, in: directory, openLedger: kept, trash: trash)
        moved.append(ledger)
      } catch {
        let refused =
          "“\(ledger.name)” could not be moved to the Trash. Press the folder button to see it in Finder, and move it from there."
        return (status(), [refused, leftovers()].compactMap { $0 }.joined(separator: " "))
      }
    }
    return (status(), leftovers())
  }

  private static let busyMessage =
    "Ledger Atlas is writing a ledger. Wait until it finishes, then try again."

  /// "3 ledgers, 2.8 GB"
  static func total(_ ledgers: [LedgerFile]) -> String {
    let size = ByteCountFormatter.string(
      fromByteCount: ledgers.reduce(0) { $0 + $1.bytes }, countStyle: .file)
    return "\(ledgers.count) \(ledgers.count == 1 ? "ledger" : "ledgers"), \(size)"
  }

  /// More names than this go in a list that scrolls, so the buttons stay on the screen.
  private static let namesInText = 12

  private static func names(_ ledgers: [LedgerFile]) -> String {
    ledgers.count > namesInText ? "All \(ledgers.count) are in the list below." : lines(ledgers)
  }

  /// What the scrolling list of a question about `ledgers` says; nil when the text names them all.
  static func longList(_ ledgers: [LedgerFile]) -> String? {
    ledgers.count > namesInText ? lines(ledgers) : nil
  }

  /// One line for each ledger, with its size and last change.
  private static func lines(_ ledgers: [LedgerFile]) -> String {
    ledgers.map { ledger in
      let size = ByteCountFormatter.string(fromByteCount: ledger.bytes, countStyle: .file)
      return "• \(ledger.name) (\([size, changed(ledger)].compactMap { $0 }.joined(separator: ", ")))"
    }.joined(separator: "\n")
  }

  static func trashExplanation(of chosen: [LedgerFile], among ledgers: [LedgerFile]) -> String {
    let ids = Set(chosen.map(\.id))
    let leavesNone = !ledgers.contains { !ids.contains($0.id) && $0.isLedger != false }
    return names(chosen) + "\n\n"
      + (leavesNone ? "No ledger would stay in Ledger Atlas. " : "")
      + "\(total(chosen)) in all, with everything the app keeps beside them. You can put them back from the Trash until you empty it."
  }

  static func olderCopiesExplanation(_ older: [LedgerFile]) -> String {
    "The update worked. Each update keeps the ledger from before it. The copy it just made stays. These are from earlier updates, and nobody has changed them since the day in their name:\n\n"
      + names(older)
      + "\n\nYou can put them back from the Trash until you empty it. To decide later, use File > Manage Ledgers."
  }

  static func trashExplanation(of ledger: LedgerFile, among ledgers: [LedgerFile]) -> String {
    let isOnly =
      ledger.isLedger != false && !ledgers.contains { $0.id != ledger.id && $0.isLedger != false }
    return (isOnly ? "This is the only ledger in Ledger Atlas. " : "")
      + "The whole ledger goes, with everything the app keeps beside it. You can put it back from the Trash until you empty it."
  }

  private func trashRecoveryCopy(of ledger: LedgerFile) {
    guard
      Self.confirm(
        "Delete the recovery copy of “\(ledger.name)”?",
        "It is the ledger as it was before the last upgrade. The upgraded ledger has opened since, so you no longer need it. It goes to the Trash; the ledger itself isn't touched.")
    else { return }
    change("The recovery copy is in the Trash.") {
      try LedgerLocations.moveRecoveryImageToTrash(of: ledger.url, in: access.directory)
    }
  }

  private func change(_ done: String, _ action: () throws -> Void) {
    failure = nil
    status = nil
    // An import, restore or open may be using any of these files.
    if LedgerQuitGuard.shared.runningWork > 0 {
      failure = Self.busyMessage
      return
    }
    do {
      try action()
      status = done
      // The File menu lists the same ledgers.
      SavedLedgers.shared.refresh(locked: false, directory: access.directory)
    } catch {
      failure = "It could not be moved to the Trash. Press the folder button to see it in Finder, and move it from there."
    }
    Task { await reload() }
  }

  static func scrollingList(_ list: String) -> NSScrollView {
    let scroll = NSTextView.scrollableTextView()
    scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 200)
    if let text = scroll.documentView as? NSTextView {
      text.string = list
      text.isEditable = false
      text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
      text.textColor = .labelColor
      text.setAccessibilityLabel("Ledgers to move to the Trash")
    }
    return scroll
  }

  static func confirm(
    _ title: String, _ explanation: String, listing ledgers: [LedgerFile] = []
  ) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = explanation
    if let list = longList(ledgers) { alert.accessoryView = scrollingList(list) }
    // Cancel comes first, so Return never deletes anything (#202).
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
    return alert.runModal() == .alertSecondButtonReturn
  }
}
