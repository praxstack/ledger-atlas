import LedgerCore
import SwiftUI

/// What updating the open ledger from a newer phone backup will change, before anything is
/// replaced (#174).
struct LedgerUpdateReviewView: View {
  let update: LedgerUpdate
  @Environment(\.ledgerFormatter) private var formatter

  static let approvalText =
    "The update takes the ledger's place, and the ledger as it is now stays on this Mac as a copy. The backup file is only read."

  var body: some View {
    header
    changesCard
    balancesCard
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.s) {
      Text("Update “\(update.ledgerName)”")
        .font(LedgerTheme.Typeface.screenTitle)
        .foregroundStyle(LedgerTheme.ink)
        .accessibilityAddTraits(.isHeader)
      Text(
        LedgerUpdateWording.bringsNothing(update.summary)
          ? "The backup has nothing new for this ledger. Updating changes nothing you would notice."
          : "This is what the newer phone backup changes. Nothing has been replaced yet."
      )
      .font(LedgerTheme.Typeface.secondary)
      .foregroundStyle(LedgerTheme.inkSecondary)
      .fixedSize(horizontal: false, vertical: true)
      if let warning = LedgerUpdateWording.warning(update.summary, ledger: update.ledgerName) {
        Label(warning.text, systemImage: "exclamationmark.triangle")
          .font(LedgerTheme.Typeface.secondary)
          .foregroundStyle(LedgerTheme.warning)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder private var changesCard: some View {
    let rows = LedgerUpdateWording.rows(update.summary, receipt: update.receipt)
    if !rows.isEmpty {
      VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
        LedgerCardHeader("What changes")
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(rows.enumerated()), id: \.offset) { offset, row in
            VStack(alignment: .leading, spacing: 0) {
              LedgerKeyValue(row.label, row.value)
              if let detail = row.detail {
                Text(detail)
                  .font(LedgerTheme.Typeface.caption)
                  .foregroundStyle(LedgerTheme.inkSecondary)
                  .fixedSize(horizontal: false, vertical: true)
                  .padding(.bottom, LedgerTheme.Space.s)
              }
            }
            .accessibilityElement(children: .combine)
            if offset < rows.count - 1 { LedgerRowDivider() }
          }
        }
        .padding(.horizontal, LedgerTheme.Space.m)
        .ledgerGroupBox()
      }
      .ledgerCard()
    }
  }

  private var balancesCard: some View {
    VStack(alignment: .leading, spacing: LedgerTheme.Space.m) {
      LedgerCardHeader("Balances") {
        Text(unchangedText)
      }
      if !update.changedBalances.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(update.changedBalances) { balance in
            LedgerKeyValue(balance.name, text(of: balance))
              .accessibilityElement(children: .ignore)
              .accessibilityLabel("\(balance.name): \(spokenText(of: balance))")
            if balance.id != update.changedBalances.last?.id { LedgerRowDivider() }
          }
        }
        .padding(.horizontal, LedgerTheme.Space.m)
        .ledgerGroupBox()
      }
    }
    .ledgerCard()
  }

  private var unchangedText: String {
    let count = update.unchangedAccountCount
    if update.changedBalances.isEmpty { return "No balance changes" }
    if count == 0 { return "" }
    return "\(count) \(count == 1 ? "account" : "accounts") unchanged"
  }

  private func text(of balance: LedgerUpdate.Balance) -> String {
    switch (balance.before, balance.after) {
    case (let before?, let after?): "\(figure(before)) → \(figure(after))"
    case (nil, let after?): "New, \(figure(after))"
    case (let before?, nil): "Goes, was \(figure(before))"
    case (nil, nil): ""
    }
  }

  private func spokenText(of balance: LedgerUpdate.Balance) -> String {
    guard let before = balance.before, let after = balance.after else { return text(of: balance) }
    return "from \(figure(before)) to \(figure(after))"
  }

  /// With the app's own minus sign, like every other balance.
  private func figure(_ amount: CurrencyAmount) -> String { formatter.parts(amount).text }
}
