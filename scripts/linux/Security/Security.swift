// Linux only. There is no Keychain: debug builds, the tests included, keep their keys in memory
// (LedgerKeychain and CDarwin), and a release build is told that the item can't be stored.
import Foundation
import Glibc

public typealias OSStatus = Int32
public typealias CFTypeRef = AnyObject
public typealias CFDictionary = [String: Any]
public typealias CFString = String

public let errSecSuccess: OSStatus = 0
public let errSecUnimplemented: OSStatus = -4
public let errSecParam: OSStatus = -50
public let errSecDuplicateItem: OSStatus = -25299
public let errSecItemNotFound: OSStatus = -25300
public let errSecMissingEntitlement: OSStatus = -34018

public let kSecAttrAccessible = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly = "cku"
public let kSecAttrAccount = "acct"
public let kSecAttrService = "svce"
public let kSecAttrSynchronizable = "sync"
public let kSecAttrSynchronizableAny = "syna"
public let kSecClass = "class"
public let kSecClassGenericPassword = "genp"
public let kSecMatchLimit = "m_Limit"
public let kSecMatchLimitAll = "m_LimitAll"
public let kSecMatchLimitOne = "m_LimitOne"
public let kSecReturnAttributes = "r_Attributes"
public let kSecReturnData = "r_Data"
public let kSecValueData = "v_Data"
public let kSecRandomDefault = 0

public func SecRandomCopyBytes(_ source: Int, _ count: Int, _ bytes: UnsafeMutableRawPointer) -> OSStatus {
  var random = SystemRandomNumberGenerator()
  for offset in 0..<count {
    bytes.storeBytes(of: UInt8.random(in: .min ... .max, using: &random), toByteOffset: offset, as: UInt8.self)
  }
  return errSecSuccess
}

public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
  errSecUnimplemented
}
public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
  errSecUnimplemented
}
public func SecItemUpdate(_ query: CFDictionary, _ changes: CFDictionary) -> OSStatus { errSecUnimplemented }
public func SecItemDelete(_ query: CFDictionary) -> OSStatus { errSecUnimplemented }
