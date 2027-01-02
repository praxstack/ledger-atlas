// Reads a COPY of a ledger with one version's own code, without the app, a window or the Keychain.
//   CopyTest dump LEDGER OUT.json      everything the ledger shows. Private, stays on this Mac.
//   CopyTest upgrade LEDGER OUT.json   the same, after the upgrade the app would make
// Keys are read from $COPY_TEST_KEYS. Prints no name and no amount.
import CryptoKit
import Foundation
import LedgerCore
import LedgerStore

func text(_ when: SourceTemporal) -> String {
  let day = when.localDay
  return String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
}

/// How many there are, and one digest of all their fields, whatever order they come in.
func digest<T>(_ items: [T]) -> [String: Any] {
  let each = items.map { Data(SHA256.hash(data: Data(String(describing: $0).utf8))) }
    .sorted { $0.lexicographicallyPrecedes($1) }
  var all = SHA256()
  each.forEach { all.update(data: $0) }
  return ["count": items.count, "digest": Data(all.finalize()).base64EncodedString()]
}

func write(_ snapshot: LedgerStore.LedgerReadSnapshot, to path: String) throws {
  let sheet = try LedgerAccountBalanceSheet(
    accounts: snapshot.accounts, transactions: snapshot.transactions)
  var entries: [[String: Any]] = []
  for entry in snapshot.transactions {
    let current = entry.currentRevision
    let draft = current.draft
    var row: [String: Any] = [:]
    row["id"] = entry.id
    row["active"] = current.lifecycle == .active
    row["kind"] = draft.kind.rawValue
    row["day"] = text(draft.occurredAt)
    row["category"] = draft.reportCategoryID ?? ""
    row["note"] = draft.note ?? ""
    row["effects"] = draft.effects.map {
      [$0.accountID, $0.direction.rawValue, $0.amount.amount.description, $0.amount.unitCode]
    }
    row["tags"] = snapshot.tags(forRevision: current.id).tagIDs
    row["whole draft"] = digest([draft])["digest"]
    row["links"] = entry.links.map { $0.kind.rawValue }.sorted()
    row["literals"] = draft.sourceLiterals.map { "\($0.field)=\($0.literal)" }.sorted()
    entries.append(row)
  }
  var categories: [[String: Any]] = []
  for item in snapshot.categories {
    var row: [String: Any] = ["id": item.id, "name": item.name, "kind": item.kind.rawValue]
    row["parent"] = item.parentID ?? ""
    row["active"] = item.lifecycle == .active
    row["hidden"] = item.hidden
    row["order"] = item.displayOrder
    categories.append(row)
  }
  var accounts: [[String: Any]] = []
  for item in snapshot.accounts {
    var row: [String: Any] = ["id": item.id, "name": item.name, "group": item.groupID ?? ""]
    row["active"] = item.lifecycle == .active
    row["hidden"] = item.hidden
    row["counts"] = item.includeInTotals
    row["order"] = item.displayOrder
    row["balance"] = sheet.balances[item.id]?.amount.description ?? "0"
    accounts.append(row)
  }
  var out: [String: Any] = [:]
  out["entries"] = entries
  out["categories"] = categories
  out["accounts"] = accounts
  out["totals"] = sheet.summaries.map {
    [$0.unitCode, $0.assets.description, $0.liabilities.description, $0.net.description]
  }
  out["groups"] = digest(snapshot.accountGroups)
  out["history"] = digest(
    snapshot.revisionHistory.map { "\($0.id) \($0.lifecycle) \($0.draft)" })
  out["tag names"] = digest(snapshot.tags)
  out["recurring rules"] = digest(snapshot.recurrenceRules)
  out["budgets"] = digest(
    snapshot.budgets.map {
      "\($0.id) \($0.name) \($0.categoryID) \($0.amount) \($0.period) \($0.rollover) \($0.start) \($0.lifecycle)"
    })
  out["instalments"] = digest(snapshot.installmentPlans)
  out["templates"] = digest(snapshot.transactionTemplates)
  out["memos"] = digest(snapshot.memos)
  out["kept phone records"] = digest(snapshot.preservedSource)
  out["entries of unknown kinds"] = snapshot.undisplayedImportedEventCount
  try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    .write(to: URL(fileURLWithPath: path), options: .atomic)
}

let arguments = CommandLine.arguments
guard arguments.count == 4 else { exit(2) }
useKeys(URL(fileURLWithPath: ProcessInfo.processInfo.environment["COPY_TEST_KEYS"]!))
let ledger = URL(fileURLWithPath: arguments[2])
print("scratch copies go to \(ProcessInfo.processInfo.environment["COPY_TEST_SCRATCH"]!)")
let started = Date()
do {
  let store: LedgerStore
  if arguments[1] == "upgrade" {
    let result = try LedgerStoreLifecycle.open(at: ledger)
    print("upgrade answered: \(result.disposition)")
    store = result.store
  } else {
    store = try LedgerStore.openReadOnly(at: ledger)
  }
  print("opened and checked after \(Int(-started.timeIntervalSinceNow)) s")
  try write(store.readSnapshot(), to: arguments[3])
  print("read after \(Int(-started.timeIntervalSinceNow)) s")
} catch {
  print("FAIL \(arguments[1]): \(error)")
  exit(1)
}
