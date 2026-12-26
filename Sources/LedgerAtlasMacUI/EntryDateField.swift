import Foundation
import LedgerCore
import LedgerStore
import SwiftUI

/// The day an entry happened, for the entry forms (#188). A calendar day, not an instant: the
/// picker's `Date` is only how the system control holds it.
struct EntryDateField: View {
  let title: String
  @Binding var day: SourceLocalDate

  init(_ title: String = "Date", day: Binding<SourceLocalDate>) {
    self.title = title
    _day = day
  }

  var body: some View {
    DatePicker(
      title,
      selection: Binding(
        get: { Self.pickerDate(for: day) },
        set: { day = LedgerPeriodRule.today(in: .current, now: $0) }),
      displayedComponents: .date)
  }

  static func today() -> SourceLocalDate { LedgerPeriodRule.today(in: .current) }

  /// Noon, so a day whose midnight the clocks skip still shows as itself.
  static func pickerDate(for day: SourceLocalDate, in timeZone: TimeZone = .current) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar.date(
      from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)) ?? Date()
  }
}

/// Moves one recorded entry to another day.
struct ChangeDateForm: View {
  /// What moves with the entry, or nil when it moves alone.
  let companion: String?
  let onSave: (SourceLocalDate) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var day: SourceLocalDate
  private let original: SourceLocalDate

  init(
    entry: LedgerTransactionSnapshot, transactions: [LedgerTransactionSnapshot],
    onSave: @escaping (SourceLocalDate) -> Void
  ) {
    original = entry.currentRevision.draft.occurredAt.localDay
    companion = Self.companion(of: entry, in: transactions)
    self.onSave = onSave
    _day = State(initialValue: original)
  }

  static func companion(
    of entry: LedgerTransactionSnapshot, in transactions: [LedgerTransactionSnapshot]
  ) -> String? {
    guard !LedgerApplication.movingAlong(with: entry, in: transactions).isEmpty else { return nil }
    return entry.currentRevision.draft.kind == .transfer
      ? "The transfer's fee moves to this date too."
      : "The split's other lines move to this date too."
  }

  var body: some View {
    Form {
      Text("Change date").font(LedgerTheme.Typeface.cardTitle).foregroundStyle(LedgerTheme.ink)
      EntryDateField(day: $day)
      if let companion {
        Text(companion)
          .font(LedgerTheme.Typeface.caption)
          .foregroundStyle(LedgerTheme.inkSecondary)
      }
      HStack {
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button("Save") {
          onSave(day)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(day == original)
      }
    }
    .padding(20)
    .frame(width: 360)
    .accessibilityElement(children: .contain)
  }
}
