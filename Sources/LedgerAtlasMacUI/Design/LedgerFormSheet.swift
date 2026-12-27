import LedgerCore
import SwiftUI

/// The frame every small form sheet shares: a title that says what it makes, the fields, and
/// Cancel and the main button together at the bottom right. Escape cancels and Return saves. When
/// a save is refused, `problem` says why above the buttons and the form stays open.
struct LedgerFormSheet<Fields: View>: View {
  let title: String
  let confirm: String
  /// Nil in a panel that closes by clicking away.
  let cancel: String?
  let canConfirm: Bool
  let width: CGFloat
  let problem: String?
  let save: () -> Void
  let fields: Fields
  @Environment(\.dismiss) private var dismiss

  init(
    _ title: String, confirm: String = "Save", cancel: String? = "Cancel",
    canConfirm: Bool = true, width: CGFloat = 420, problem: String? = nil,
    save: @escaping () -> Void, @ViewBuilder fields: () -> Fields
  ) {
    self.title = title
    self.confirm = confirm
    self.cancel = cancel
    self.canConfirm = canConfirm
    self.width = width
    self.problem = problem
    self.save = save
    self.fields = fields()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.l) {
      Text(title)
        .font(LedgerTheme.Typeface.screenTitle)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Form { fields }
      if let problem { LedgerFormNote(problem, isProblem: true) }
      HStack(spacing: LedgerTheme.Space.s) {
        Spacer()
        if let cancel {
          Button(cancel, role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(LedgerSecondaryButtonStyle())
        }
        Button(confirm, action: save)
          .keyboardShortcut(.defaultAction)
          .buttonStyle(LedgerPrimaryButtonStyle())
          .disabled(!canConfirm)
      }
    }
    .padding(LedgerTheme.Space.xl)
    .frame(width: width)
  }
}

/// A line under a form's fields: what a value means, or why the form can't be saved yet.
struct LedgerFormNote: View {
  let text: String
  let isProblem: Bool

  init(_ text: String, isProblem: Bool = false) {
    self.text = text
    self.isProblem = isProblem
  }

  var body: some View {
    Text(text)
      .font(LedgerTheme.Typeface.caption)
      .foregroundStyle(isProblem ? LedgerTheme.negative : LedgerTheme.inkSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// Tags to tick on or off. A long list scrolls inside the sheet, so the sheet's own buttons
/// never end up below the screen.
struct LedgerTagToggles: View {
  let tags: [LedgerTag]
  @Binding var selected: Set<String>

  private static let scrollsAbove = 8

  var body: some View {
    if tags.count > Self.scrollsAbove {
      ScrollView { toggles.padding(.trailing, LedgerTheme.Space.m) }
        .frame(height: 200)
    } else {
      toggles
    }
  }

  private var toggles: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      ForEach(tags, id: \.id) { tag in
        Toggle(
          tag.lifecycle == .active ? tag.name : "\(tag.name) (retired)",
          isOn: Binding(
            get: { selected.contains(tag.id) },
            set: { if $0 { selected.insert(tag.id) } else { selected.remove(tag.id) } }))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension View {
  /// The one way into editing, in the same place on every screen that can change something: an
  /// Edit button in the toolbar while the ledger is read-only. `subject` ("accounts") names it
  /// for VoiceOver.
  func ledgerEditToolbar(_ subject: String, isShown: Bool, begin: @escaping () -> Void) -> some View {
    toolbar {
      if isShown {
        ToolbarItem {
          Button(action: begin) {
            Label(LedgerView.beginEditingTitle, systemImage: "pencil")
          }
          .labelStyle(.titleAndIcon)
          .accessibilityLabel("Edit \(subject)")
          .help("Edit \(subject). The ledger is read-only until you do.")
        }
      }
    }
  }

  /// Opens a form that was asked for while the ledger was read-only, once editing has begun. If
  /// editing can't begin (ledger busy or locked) the request is dropped, so a later Edit never
  /// pops the form up unasked.
  func ledgerOpensForm(_ requested: Binding<Bool>, isEditing: Bool, open: @escaping () -> Void)
    -> some View
  {
    onChange(of: isEditing) { _, editing in
      guard editing, requested.wrappedValue else { return }
      requested.wrappedValue = false
      open()
    }
    .task(id: requested.wrappedValue) {
      guard requested.wrappedValue else { return }
      try? await Task.sleep(for: .seconds(3))
      if !Task.isCancelled { requested.wrappedValue = false }
    }
  }
}
