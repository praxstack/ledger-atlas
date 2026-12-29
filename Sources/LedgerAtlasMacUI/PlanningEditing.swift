import Foundation
import LedgerCore
import LedgerStore

/// Saves what the planning, split and transfer forms hold. Each answers nil when it is saved,
/// or why it isn't in words, so the form can stay open with what was typed (#273).
extension LedgerJourney {
  func saveNew(_ rule: LedgerRecurrenceRule) -> String? {
    closedReference(accountIDs: [rule.accountID], categoryIDs: [rule.categoryID])
      ?? saving { try createRecurrence(rule) }
  }

  func saveChanged(_ rule: LedgerRecurrenceRule) -> String? {
    closedReference(accountIDs: [rule.accountID], categoryIDs: [rule.categoryID])
      ?? saving { try updateRecurrence(rule, scope: .thisAndFuture) }
  }

  func saveNew(_ budget: LedgerBudget) -> String? { saving { try createBudget(budget) } }
  func saveChanged(_ budget: LedgerBudget) -> String? { saving { try updateBudget(budget) } }

  func saveNew(_ goal: LedgerGoal) -> String? {
    closedReference(accountIDs: [goal.accountID], categoryIDs: [])
      ?? saving { try createGoal(goal) }
  }

  func saveChanged(_ goals: [LedgerGoal]) -> String? {
    goals.isEmpty ? nil : saving { try updateGoals(goals) }
  }

  /// Nil for `statement` takes the account's statement days away.
  func save(_ statement: LedgerAccountStatement?, for accountID: String) -> String? {
    if let statement {
      return closedReference(accountIDs: [accountID, statement.paymentAccountID], categoryIDs: [])
        ?? saving { try saveAccountStatement(statement) }
    }
    return saving { try removeAccountStatement(accountID: accountID) }
  }

  func saveNew(
    _ plan: LedgerInstallmentPlan, firstPayment: SourceTemporal, createdAt: UTCInstant
  ) -> String? {
    closedReference(accountIDs: [plan.accountID], categoryIDs: [plan.categoryID])
      ?? saving(
        otherwise: "Not saved. The amount may be too small to share between that many payments."
      ) { _ = try createInstallmentPlan(plan, occurredAt: firstPayment, createdAt: createdAt) }
  }

  func saveNew(_ split: LedgerSplitDraft, createdAt: UTCInstant) -> String? {
    closedReference(accountIDs: [split.accountID], categoryIDs: split.lines.map(\.categoryID))
      ?? saving { _ = try createSplit(split, createdAt: createdAt) }
  }

  func saveChanged(_ split: LedgerSplitDraft, createdAt: UTCInstant) -> String? {
    closedReference(accountIDs: [split.accountID], categoryIDs: [])
      ?? saving { _ = try editSplit(split, createdAt: createdAt) }
  }

  func saveNew(_ transfer: NativeTransferEntry, createdAt: UTCInstant) -> String? {
    closedReference(
      accountIDs: [
        transfer.sourceAccountID, transfer.destinationAccountID, transfer.fee?.accountID,
      ], categoryIDs: [transfer.fee?.categoryID])
      ?? saving {
        _ = try createNativeTransfer(
          sourceAccountID: transfer.sourceAccountID,
          destinationAccountID: transfer.destinationAccountID,
          sourceAmountLiteral: transfer.sourceAmount,
          destinationAmountLiteral: transfer.destinationAmount, rateLiteral: nil,
          feeAmountLiteral: transfer.fee?.amount, feeAccountID: transfer.fee?.accountID,
          feeCategoryID: transfer.fee?.categoryID, day: transfer.day, createdAt: createdAt,
          submissionID: transfer.submissionID)
      }
  }

  /// What adding due entries did, in words.
  struct DueEntriesResult: Equatable {
    let added: Int
    /// What couldn't be added and why.
    let problems: [String]

    var message: String {
      let count =
        switch added {
        case 0: problems.isEmpty ? "Nothing was due." : "Nothing was added."
        case 1: "Added 1 entry."
        default: "Added \(added) entries."
        }
      return ([count] + problems).joined(separator: " ")
    }
  }

  /// Adds every date due through `day` for the rules given, or for every running rule (#274).
  /// A rule that can't be added is named and doesn't stop the others.
  func addDueEntries(
    for ruleID: String? = nil, through day: SourceLocalDate, createdAt: UTCInstant
  ) -> DueEntriesResult {
    guard let snapshot else {
      return DueEntriesResult(added: 0, problems: ["No ledger is open."])
    }
    let before = snapshot.transactions.count
    let entered = LedgerUpcoming.enteredDates(in: snapshot.transactions)
    var problems: [String] = []
    for rule in snapshot.recurrenceRules
    where rule.lifecycle == .active && !rule.paused && (ruleID == nil || rule.id == ruleID) {
      // A rule with nothing due has nothing to go wrong.
      if let next = rule.nextUnentered(entered[rule.id] ?? []), next > day { continue }
      let name =
        snapshot.categories.first { $0.id == rule.categoryID }?.name
        ?? snapshot.accounts.first { $0.id == rule.accountID }?.name ?? rule.kind.rawValue
      if let closed = closedReference(
        accountIDs: [rule.accountID], categoryIDs: [rule.categoryID])
      {
        problems.append("\(name) wasn't added: \(closed)")
        continue
      }
      do { try generateOccurrences(rule, through: day, createdAt: createdAt) } catch {
        problems.append(Self.failureMessage(for: error, otherwise: "\(name) couldn't be added."))
      }
    }
    return DueEntriesResult(
      added: (self.snapshot?.transactions.count ?? before) - before, problems: problems)
  }

  /// Names the first closed account or category among those given. The store refuses them all
  /// with one error that says nothing.
  func closedReference(accountIDs: [String?], categoryIDs: [String?]) -> String? {
    guard let snapshot else { return nil }
    if let account = snapshot.accounts.first(where: {
      accountIDs.contains($0.id) && $0.lifecycle != .active
    }) {
      return "\(account.name) is closed. Choose an open account, or restore it in Accounts first."
    }
    if let category = snapshot.categories.first(where: {
      categoryIDs.contains($0.id) && $0.lifecycle != .active
    }) {
      return "\(category.name) is closed. Choose another category, or restore it in Categories first."
    }
    return nil
  }

  func saving(otherwise message: String? = nil, _ save: () throws -> Void)
    -> String?
  {
    do {
      try save()
      return nil
    } catch LedgerStore.Error.revisionConflict {
      return "This changed since you opened it. Close this form and edit it again."
    } catch let refusal as FormRefusal {
      return refusal.message
    } catch {
      return message.map { Self.failureMessage(for: error, otherwise: $0) }
        ?? FormText.notSaved(for: error)
    }
  }
}
