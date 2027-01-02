// Keychain probe. Built optimized (no DEBUG) and ad-hoc signed with the app's sandbox and
// app-group entitlements, like the shipped DMG. It reports what the Keychain allows for the
// receipt trust key (synchronizable first, as LedgerReceiptTrust does) and the app-lock item.
// The first build adds the items and removes them after the second build reads them.
import Foundation
import Security

guard ProcessInfo.processInfo.environment["LEDGER_ATLAS_TEST_KEYCHAIN"] == "1",
  CommandLine.arguments.count == 4, let runID = UUID(uuidString: CommandLine.arguments[3])
else { exit(1) }

let mode = CommandLine.arguments[1]
// Each signing family gets its own items, so one family's items never answer the other's reads.
let family = CommandLine.arguments[2]
let service = "com.praxstack.ledger-atlas.keychain-probe.\(family).\(runID.uuidString)"
var rows: [String] = []

func name(_ status: OSStatus) -> String {
  let text = SecCopyErrorMessageString(status, nil) as String? ?? ""
  return "\(status) \(text)"
}

func add(_ account: String, synchronizable: Bool?, dataProtection: Bool = false) -> OSStatus {
  var attributes: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
    kSecValueData as String: Data(repeating: 7, count: 32),
  ]
  if let synchronizable { attributes[kSecAttrSynchronizable as String] = synchronizable }
  if dataProtection { attributes[kSecUseDataProtectionKeychain as String] = true }
  return SecItemAdd(attributes as CFDictionary, nil)
}

func read(_ account: String, synchronizable: Any?) -> OSStatus {
  var query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
    kSecReturnData as String: true,
    kSecMatchLimit as String: kSecMatchLimitOne,
  ]
  if let synchronizable { query[kSecAttrSynchronizable as String] = synchronizable }
  var item: CFTypeRef?
  return SecItemCopyMatching(query as CFDictionary, &item)
}

func row(_ step: String, _ status: OSStatus) {
  rows.append("| \(family) \(mode) | \(step) | \(name(status)) |")
  // Flush each row at once: a later call can block on a Keychain prompt.
  print(rows.last!)
  fflush(stdout)
}

if mode == "write" {
  row("add synchronizable (receipt key, as shipped)", add("sync", synchronizable: true))
  row("read synchronizable", read("sync", synchronizable: true))
  row("add device-only (app lock style)", add("local", synchronizable: nil))
  row("read device-only", read("local", synchronizable: nil))
  row("read device-only, synchronizable any", read("local", synchronizable: kSecAttrSynchronizableAny))
  row("add a second device-only item", add("state", synchronizable: nil))
  row("add device-only, data protection keychain", add("dp", synchronizable: nil, dataProtection: true))
} else if mode == "remove" {
  for account in ["sync", "local", "state", "dp"] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    if account == "sync" { query[kSecAttrSynchronizable as String] = true }
    if account == "dp" { query[kSecUseDataProtectionKeychain as String] = true }
    row("remove \(account)", SecItemDelete(query as CFDictionary))
  }
} else if mode == "replace" {
  // What LedgerKeychain.replace does with the app-lock state after an update (#354): deleting an
  // item that another build made, and adding it again, must not ask for the password.
  let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: "state",
  ]
  row("delete device-only (other build)", SecItemDelete(query as CFDictionary))
  row("add it again", add("state", synchronizable: nil))
  row("read it back", read("state", synchronizable: nil))
} else {
  row("read synchronizable (other build)", read("sync", synchronizable: true))
  row("read device-only (other build)", read("local", synchronizable: nil))
}
