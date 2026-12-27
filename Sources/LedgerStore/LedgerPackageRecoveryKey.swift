import Foundation
import LedgerCore

/// Bringing a recovery key to a Mac together with a portable package (#225). Unlike a backup, a
/// package isn't a ledger file yet, so its key is checked against the receipts in its import
/// graph.
extension LedgerReceiptTrust {
  /// Checks a recovery key file against the imported history in a package's payload, then stores
  /// it on this Mac. Throws `invalidKey`, storing nothing, when the file was made for another
  /// ledger or didn't sign every receipt in the package, and `conflictingKeys` when this Mac
  /// already has a different key for the ledger. The import checks everything else afterwards.
  package static func installRecoveryKey(_ file: Data, forPackage payload: Data) throws {
    let receipts = try packageReceipts(in: payload)
    guard let identity = receipts.first?.id, CanonicalIdentifier.isValid(identity) else {
      throw LedgerReceiptTrustError.invalidKey
    }
    let candidate = try recoveryKey(from: file, identity: identity)
    guard
      receipts.allSatisfy({
        verifies(
          key: candidate.key, signature: $0.signature, receiptID: $0.id,
          integrityHash: $0.integrityHash)
      })
    else { throw LedgerReceiptTrustError.invalidKey }
    // No ledger is at this path, so the key is looked up by the package's own identity. A key
    // already on this Mac, wherever it is kept, is never replaced or shadowed.
    let nowhere = URL(fileURLWithPath: "/dev/null")
    if let existing = try key(for: nowhere, create: false, stableIdentity: identity) {
      guard existing == candidate.key else { throw LedgerReceiptTrustError.conflictingKeys }
      return
    }
    try installRecoveryKey(candidate.key, account: candidate.account)
  }

  private struct PackageReceipt {
    let id: String
    let integrityHash: String
    let signature: String
  }

  /// The receipts in the payload's import graph with their signatures, in the graph's order, so
  /// the first one names the key as it does in the ledger.
  private static func packageReceipts(in payload: Data) throws -> [PackageReceipt] {
    guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
      let graph = object["importGraph"] as? [String: Any],
      let tables = graph["tables"] as? [[String: Any]]
    else { throw LedgerReceiptTrustError.invalidKey }
    var signatures: [String: String] = [:]
    for row in try textRows(
      of: "ledger_receipt_trust_anchor", ["idempotency_key", "algorithm", "signature"], in: tables)
    {
      guard row[1] == algorithm, signatures.updateValue(row[2], forKey: row[0]) == nil else {
        throw LedgerReceiptTrustError.invalidKey
      }
    }
    return try textRows(
      of: "import_receipt", ["idempotency_key", "reconciliation_hash"], in: tables
    ).map { row in
      guard let signature = signatures[row[0]] else { throw LedgerReceiptTrustError.invalidKey }
      return PackageReceipt(id: row[0], integrityHash: row[1], signature: signature)
    }
  }

  /// The named text columns of a graph table. Cells are written as `["t", "text"]`.
  private static func textRows(
    of name: String, _ columns: [String], in tables: [[String: Any]]
  ) throws -> [[String]] {
    guard let table = tables.first(where: { $0["name"] as? String == name }),
      let names = table["columns"] as? [String], let rows = table["rows"] as? [[[String]]]
    else { throw LedgerReceiptTrustError.invalidKey }
    let indexes = columns.compactMap { names.firstIndex(of: $0) }
    guard indexes.count == columns.count else { throw LedgerReceiptTrustError.invalidKey }
    return try rows.map { row in
      try indexes.map { index in
        guard index < row.count, row[index].count == 2, row[index][0] == "t" else {
          throw LedgerReceiptTrustError.invalidKey
        }
        return row[index][1]
      }
    }
  }
}
