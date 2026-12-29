import Foundation
import Security
#if DEBUG || LEDGER_KEYCHAIN_TESTS
  import Synchronization
#endif

/// The only path to Security for receipt keys and the app lock.
package enum LedgerKeychain {
  private final class BundleMarker: NSObject {}

  // SwiftPM loads the test bundle in swiftpm-testing-helper. Xcode can host it in an app.
  private static let inTests: Bool = {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if CommandLine.arguments.contains("--test-bundle-path")
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
        || Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" })
      { return true }
    #endif
    // A wrong guess would stop the released app, so it checks only these two, which can't be true there.
    return Bundle(for: BundleMarker.self).bundleURL.pathExtension == "xctest"
      || ProcessInfo.processInfo.processName == "swiftpm-testing-helper"
  }()

  private static let appReceipts = "com.praxstack.ledger-atlas.receipt-integrity.v1"
  private static let appLock = "com.praxstack.ledgeratlas.app-lock.v1"

  package static var receiptService: String {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if inTests { return integrationService ?? "tests.receipts" }
    #endif
    return appReceipts
  }

  package static var lockService: String {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if inTests { return "tests.lock" }
    #endif
    return appLock
  }

  #if DEBUG || LEDGER_KEYCHAIN_TESTS
    private static let testRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("ledger-secrets-\(UUID().uuidString)", isDirectory: true)
    @TaskLocal private static var integrationService: String?

    package static var usesMemory: Bool { inTests && integrationService == nil }
    package static var testDirectory: URL? { inTests ? testRoot : nil }

    #if DEBUG
      package static func withTestService(_ body: () throws -> Void) rethrows {
        precondition(inTests && ProcessInfo.processInfo.environment["LEDGER_ATLAS_TEST_KEYCHAIN"] == "1")
        let service = "com.praxstack.ledger-atlas.tests.\(UUID().uuidString)"
        try $integrationService.withValue(service, operation: body)
      }
    #endif

    private static func useMemory(for query: [String: Any]) -> Bool {
      guard inTests else { return false }
      let service = query[kSecAttrService as String] as? String
      precondition(service != appReceipts && service != appLock, "App Keychain service in a test")
      return usesMemory
    }

    private struct Item: Hashable, Sendable {
      let service: String
      let account: String
      var sync: Bool

      init(_ query: [String: Any]) {
        service = query[kSecAttrService as String] as! String
        account = query[kSecAttrAccount as String] as! String
        sync = query[kSecAttrSynchronizable as String] as? Bool ?? false
      }

      static func matchesAnySync(_ query: [String: Any]) -> Bool {
        (query[kSecAttrSynchronizable as String] as? String) == (kSecAttrSynchronizableAny as String)
      }
    }

    private static let items = Mutex<[Item: Data]>([:])
  #else
    package static let usesMemory = false
    package static let testDirectory: URL? = nil
  #endif

  // A test may reach Security only with its own fresh service. Fail before the system call
  // even if a release test was built without the test flag.
  private static func checked(_ query: [String: Any]) -> CFDictionary {
    if inTests {
      #if DEBUG
        guard let integrationService, query[kSecAttrService as String] as? String == integrationService
        else { preconditionFailure("Unexpected Keychain service in a test") }
      #else
        preconditionFailure("Build release tests with -Xswiftc -DLEDGER_KEYCHAIN_TESTS")
      #endif
    }
    return query as CFDictionary
  }

  package static func add(_ attributes: [String: Any]) -> OSStatus {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if useMemory(for: attributes) {
        let item = Item(attributes)
        // The release import job exercises the ad-hoc app's file fallback.
        if item.sync && ProcessInfo.processInfo.environment["LEDGER_ATLAS_TEST_NO_ICLOUD"] == "1" {
          return errSecMissingEntitlement
        }
        guard let data = attributes[kSecValueData as String] as? Data else { return errSecParam }
        return items.withLock { values in
          guard values[item] == nil else { return errSecDuplicateItem }
          values[item] = data
          return errSecSuccess
        }
      }
    #endif
    return SecItemAdd(checked(attributes), nil)
  }

  package static func copyMatching(_ query: [String: Any], _ result: inout CFTypeRef?) -> OSStatus {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if useMemory(for: query) {
        if query[kSecReturnAttributes as String] as? Bool == true {
          let service = query[kSecAttrService as String] as? String
          let accounts = items.withLock { values in
            values.keys.filter { $0.service == service && !$0.sync }.map(\.account)
          }
          result = accounts.map { [kSecAttrAccount as String: $0] } as NSArray
          return accounts.isEmpty ? errSecItemNotFound : errSecSuccess
        }
        let item = Item(query)
        let matchBoth = Item.matchesAnySync(query)
        let value = items.withLock { values in
          if !matchBoth { return values[item] }
          var synced = item
          synced.sync = true
          return values[synced] ?? values[item]
        }
        guard let value else { return errSecItemNotFound }
        result = value as NSData
        return errSecSuccess
      }
    #endif
    return SecItemCopyMatching(checked(query), &result)
  }

  package static func update(_ query: [String: Any], data: Data) -> OSStatus {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if useMemory(for: query) {
        let item = Item(query)
        return items.withLock { values in
          guard values[item] != nil else { return errSecItemNotFound }
          values[item] = data
          return errSecSuccess
        }
      }
    #endif
    return SecItemUpdate(checked(query), [kSecValueData as String: data] as CFDictionary)
  }

  package static func delete(_ query: [String: Any]) -> OSStatus {
    #if DEBUG || LEDGER_KEYCHAIN_TESTS
      if useMemory(for: query) {
        let item = Item(query)
        let matchBoth = Item.matchesAnySync(query)
        return items.withLock { values in
          let removed = values.removeValue(forKey: item)
          if matchBoth {
            var synced = item
            synced.sync = true
            if values.removeValue(forKey: synced) != nil { return errSecSuccess }
          }
          return removed == nil ? errSecItemNotFound : errSecSuccess
        }
      }
    #endif
    return SecItemDelete(checked(query))
  }
}
