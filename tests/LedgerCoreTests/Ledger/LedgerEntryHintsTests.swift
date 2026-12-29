import Foundation
import Testing

@testable import LedgerCore

@Suite("Entry hints")
struct LedgerEntryHintsTests {
  private static let origin = try! LedgerOrigin(id: String(repeating: "1", count: 64), label: "local")
  private static let cash = String(repeating: "a", count: 64)
  private static let bank = String(repeating: "b", count: 64)
  private let food = try! category("2", .expense)
  private let travel = try! category("3", .expense)
  private let hidden = try! category("4", .expense, hidden: true)

  private static func category(
    _ digit: Character, _ kind: LedgerCategoryKind, hidden: Bool = false
  ) throws -> LedgerCategory {
    try LedgerCategory(
      id: StableLedgerID.category(origin: origin, localKey: String(repeating: digit, count: 64)),
      name: "Category \(digit)", kind: kind, origin: origin, hidden: hidden)
  }

  private func entry(
    _ n: Int, _ note: String?, in category: LedgerCategory? = nil, day: Int = 1, hour: Int = 9,
    minute: Int = 0, onlyDay: Bool = false, kind: LedgerTransactionKind = .expense,
    amount: String = "20", account: String = cash, lifecycle: LedgerLifecycleState = .active,
    literals: [LedgerSourceLiteral] = []
  ) throws -> LedgerTransactionSnapshot {
    let id = try StableLedgerID.transaction(
      origin: Self.origin, localKey: String(format: "%064x", n))
    let when = try SourceTemporal(
      resolving: SourceLocalDateTime(
        date: SourceLocalDate(year: 2026, month: 1, day: day), hour: onlyDay ? 0 : hour,
        minute: onlyDay ? 0 : minute),
      in: SourceTimeZone(fixedOffsetSeconds: 0), precision: onlyDay ? .day : .minute)
    return try LedgerTransactionSnapshot(
      id: id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: id, revision: 1), transactionID: id,
        revision: 1, predecessorID: nil,
        draft: LedgerTransactionDraft(
          effects: [
            LedgerTransactionEffect(
              accountID: account, direction: kind == .income ? .increase : .decrease,
              amount: CurrencyAmount(unitCode: "INR", amount: ExactDecimal(amount)))
          ], categoryID: category?.id, kind: kind, occurredAt: when, note: note,
          sourceLiterals: literals, origin: Self.origin),
        lifecycle: lifecycle, createdAt: UTCInstant(epochMilliseconds: Int64(n))))
  }

  /// The entry after a correction, which is a second revision written later.
  private func corrected(
    _ entry: LedgerTransactionSnapshot, at time: Int64
  ) throws -> LedgerTransactionSnapshot {
    let first = entry.currentRevision
    return try LedgerTransactionSnapshot(
      id: entry.id,
      currentRevision: LedgerTransactionRevision(
        id: StableLedgerID.revision(transactionID: entry.id, revision: 2), transactionID: entry.id,
        revision: 2, predecessorID: first.id, draft: first.draft,
        createdAt: UTCInstant(epochMilliseconds: time)))
  }

  private func hints(
    _ entries: [LedgerTransactionSnapshot], history: [LedgerTransactionRevision]? = nil,
    dismissed: Set<String> = []
  ) -> LedgerEntryHints {
    LedgerEntryHints(
      transactions: entries, history: history ?? entries.map(\.currentRevision),
      categories: [food, travel, hidden], dismissed: dismissed)
  }

  @Test("an unfiled entry is offered the category its name is filed under")
  func suggestsFromTheSameName() throws {
    let filed = try [
      entry(1, "Blue Tokai", in: food, day: 1), entry(2, "blue  tokai <Coffee>\nOat milk", in: food, day: 2),
    ]
    let new = try entry(3, "Blue Tokai", day: 3)
    #expect(hints(filed + [new]).categories == [new.id: .init(categoryID: food.id, count: 2)])
    // Once could be a slip, and a name that isn't there says nothing.
    #expect(hints([filed[0], new]).categories.isEmpty)
    #expect(try hints(filed + [entry(4, nil, day: 4), entry(5, "Other", day: 4)]).categories.isEmpty)
    // Money in with the same name is something else.
    #expect(try hints(filed + [entry(6, "Blue Tokai", day: 5, kind: .income)]).categories.isEmpty)
  }

  @Test("a name filed under several categories needs four in five to agree")
  func needsAgreement() throws {
    var entries = try (1...3).map { try entry($0, "UPI", in: food, day: $0) }
    entries.append(try entry(4, "UPI", in: travel, day: 4))
    let new = try entry(9, "UPI", day: 9)
    #expect(hints(entries + [new]).categories.isEmpty)
    entries.append(try entry(5, "UPI", in: food, day: 5))
    #expect(hints(entries + [new]).categories[new.id]?.count == 4)
  }

  @Test("a hidden category and deleted entries are left out")
  func leavesOutWhatCannotBeChosen() throws {
    let toHidden = try (1...3).map { try entry($0, "Gym", in: hidden, day: $0) }
    #expect(try hints(toHidden + [entry(9, "Gym", day: 9)]).categories.isEmpty)
    let deleted = try (1...3).map {
      try entry($0, "Gym", in: food, day: $0, lifecycle: .tombstoned)
    }
    #expect(try hints(deleted + [entry(9, "Gym", day: 9)]).categories.isEmpty)
  }

  @Test("the same payment written twice points at the first one")
  func findsRepeats() throws {
    let first = try entry(1, "Chai", in: food)
    let again = try entry(2, "chai", minute: 8)
    #expect(hints([again, first]).repeats == [again.id: first.id])
    // Said to be two payments: not asked again, in either order.
    let key = LedgerEntryHints.pairKey(again.id, first.id)
    #expect(hints([first, again], dismissed: [key]).repeats.isEmpty)
    // Without a name or a time of day it could still be the same.
    let dayOnly = try entry(3, nil, onlyDay: true)
    #expect(hints([first, dayOnly]).repeats == [dayOnly.id: first.id])
  }

  @Test("without two names, two categories mean two payments")
  func categoriesTellUnnamedPaymentsApart() throws {
    let named = try entry(1, "Chai", in: food, onlyDay: true)
    let unnamed = try entry(2, nil, in: food, onlyDay: true)
    let other = try entry(3, nil, in: travel, onlyDay: true)
    #expect(hints([named, other]).repeats.isEmpty)
    #expect(hints([unnamed, other]).repeats.isEmpty)
    #expect(hints([named, unnamed]).repeats == [unnamed.id: named.id])
    // The same name twice may be one payment, filed wrongly once.
    let misfiled = try entry(4, "Chai", in: travel, onlyDay: true)
    #expect(hints([named, misfiled]).repeats == [misfiled.id: named.id])
  }

  @Test("correcting the first entry doesn't make it the repeat")
  func theFirstWrittenStaysFirst() throws {
    let first = try entry(1, "Chai", in: food)
    let again = try entry(2, "Chai", in: food)
    let edited = try corrected(first, at: 100)
    let history = [first.currentRevision, edited.currentRevision, again.currentRevision]
    #expect(hints([edited, again], history: history).repeats == [again.id: first.id])
  }

  @Test("each payment is asked about once")
  func oneAnswerPerPayment() throws {
    let payments = try (1...6).map { try entry($0, "Metro", onlyDay: true) }
    var dismissed: Set<String> = []
    var questions = 0
    while let (later, earlier) = hints(payments, dismissed: dismissed).repeats.first {
      dismissed.insert(LedgerEntryHints.pairKey(later, earlier))
      questions += 1
      try #require(questions <= payments.count)
    }
    #expect(questions == 5)
    // One more is a new question.
    let new = try entry(7, "Metro", onlyDay: true)
    #expect(hints(payments + [new], dismissed: dismissed).repeats.keys.elementsEqual([new.id]))
  }

  @Test("payments that only resemble each other are not repeats")
  func leavesRealPaymentsAlone() throws {
    let first = try entry(1, "Chai", in: food)
    let others = try [
      entry(2, "Chai", hour: 16), entry(3, "Chai", day: 2), entry(4, "Samosa"),
      entry(5, "Chai", amount: "21"), entry(6, "Chai", account: Self.bank),
      entry(7, "Chai", kind: .income), entry(8, "Chai", lifecycle: .tombstoned),
      entry(
        9, "Chai",
        literals: [LedgerSourceLiteral(field: "split.purchaseID", literal: Self.bank)]),
    ]
    for other in others {
      #expect(hints([first, other]).repeats.isEmpty, "\(other.currentRevision.draft)")
    }
  }
}
