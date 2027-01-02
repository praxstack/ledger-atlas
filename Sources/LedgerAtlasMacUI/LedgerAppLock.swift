import CommonCrypto
import Foundation
import LedgerStore
import LocalAuthentication
import Observation
import Security

@MainActor
@Observable
public final class LedgerAppLock {
  public enum Error: Swift.Error, Equatable, Sendable {
    case invalidPasscode
    case incorrectPasscode
    case storageFailure
    case authenticationRequired
  }

  public typealias Reader = @MainActor (String) throws -> Data?
  public typealias Writer = @MainActor (String, Data?) throws -> Void

  private struct PersistedState: Codable {
    var failedAttempts = 0
    var lockedUntil: Date?
    var locked = false
    /// Missing in state saved by an earlier version.
    var wait: Wait?
  }

  /// The wait after wrong passcodes, on the Mac's running time instead of its clock: setting the
  /// clock can neither end the wait early nor stretch it.
  private struct Wait: Codable {
    let seconds: TimeInterval
    /// The running time when the wait began.
    let startedAt: TimeInterval
    /// Which start of the Mac that running time belongs to. Missing in state saved by an earlier
    /// version, or when the system won't say.
    var startup: String?

    func isFromEarlierStart(at uptime: TimeInterval, startup: String?) -> Bool {
      if uptime < startedAt { return true }
      guard let startup, let mine = self.startup else { return false }
      return startup != mine
    }

    func remaining(at uptime: TimeInterval, startup: String?) -> TimeInterval {
      // Running time restarts with the Mac; then at least `uptime` seconds have passed. This never
      // counts more time than really passed, so a restart can only make the wait longer.
      seconds - (isFromEarlierStart(at: uptime, startup: startup) ? uptime : uptime - startedAt)
    }
  }

  /// Default PBKDF2-HMAC-SHA256 work factor (OWASP 2023 guidance for SHA-256).
  nonisolated public static let defaultKDFIterations: UInt32 = 600_000

  // The account name predates the salted format; existing Keychain items keep working.
  private static let digestAccount = "passcode-digest"
  private static let stateAccount = "lock-state"
  private static var service: String { LedgerKeychain.lockService }

  private let now: @MainActor () -> Date
  private let uptime: @MainActor () -> TimeInterval
  private let startup: String?
  private let authenticate: @MainActor () async -> Bool
  private let write: Writer
  private let kdfIterations: UInt32
  private var digest: Data?
  public private(set) var failedAttempts = 0
  public private(set) var lockedUntil: Date?
  private var wait: Wait?
  public private(set) var isLocked = false
  public private(set) var storageUnavailable = false
  /// A passcode is being checked or derived off the main thread. One at a time, so quick tries
  /// can't get ahead of the lockout count.
  public private(set) var isCheckingPasscode = false

  public init(
    reader: Reader? = nil,
    writer: Writer? = nil,
    now: @escaping @MainActor () -> Date = { .now },
    uptime: @escaping @MainActor () -> TimeInterval = LedgerAppLock.secondsSinceStartup,
    startup: String? = LedgerAppLock.startupIdentifier(),
    authenticate: (@MainActor () async -> Bool)? = nil,
    kdfIterations: UInt32 = LedgerAppLock.defaultKDFIterations
  ) {
    let reader = reader ?? { try Storage().read($0) }
    write = writer ?? { try Storage().write($0, $1) }
    self.now = now
    self.uptime = uptime
    self.startup = startup
    self.kdfIterations = max(1, kdfIterations)
    self.authenticate = authenticate ?? Self.authenticateWithBiometrics
    do {
      digest = try reader(Self.digestAccount)
      isLocked = digest != nil
      if let digest, PasscodeCredential(storage: digest) == nil { throw Error.storageFailure }
      if let data = try reader(Self.stateAccount),
        let state = try? JSONDecoder().decode(PersistedState.self, from: data)
      {
        failedAttempts = min(10, max(0, state.failedAttempts))
        lockedUntil = state.lockedUntil
        wait = state.wait
        settleWaitAfterRestart()
      }
    } catch {
      isLocked = true
      storageUnavailable = true
    }
  }

  public var hasPasscode: Bool { digest != nil }

  /// Sets the first passcode. Replacing or removing one needs the current passcode.
  public func setPasscode(_ passcode: String) throws { try setPasscode(passcode, derived: nil) }

  private func setPasscode(_ passcode: String, derived: Derived?) throws {
    guard !isLocked else { throw Error.authenticationRequired }
    guard digest == nil else { throw Error.authenticationRequired }
    try storeCredential(for: passcode, derived: derived)
  }

  public func changePasscode(current: String, to replacement: String) throws {
    try changePasscode(current: current, to: replacement, derived: nil)
  }

  private func changePasscode(current: String, to replacement: String, derived: Derived?) throws {
    guard !isLocked else { throw Error.authenticationRequired }
    guard Self.validPasscode(replacement) else { throw Error.invalidPasscode }
    try confirmCurrentPasscode(current, derived: derived)
    try storeCredential(for: replacement, derived: derived)
  }

  public func removePasscode(current: String) throws {
    try removePasscode(current: current, derived: nil)
  }

  // MARK: Off the main thread (#189)

  /// The slow part of a check or a change: deriving a key takes a good fraction of a second by
  /// design. Worked out off the main thread and then used by the same steps as the calls above.
  private struct Derived: Sendable {
    /// Whether the current passcode was right. False when there is none to check against.
    let currentMatches: Bool
    let replacement: PasscodeCredential?
  }

  package enum PasscodeChange: Sendable {
    case set(String)
    case change(current: String, to: String)
    case remove(current: String)
  }

  /// Sets, changes or removes the passcode without holding up the window.
  package func applyInBackground(_ change: PasscodeChange) async throws {
    let current: String?
    let replacement: String?
    switch change {
    case .set(let passcode): (current, replacement) = (nil, passcode)
    case .change(let old, let new): (current, replacement) = (old, new)
    case .remove(let old): (current, replacement) = (old, nil)
    }
    guard let derived = await derive(current: current, replacement: replacement) else {
      throw Error.authenticationRequired
    }
    switch change {
    case .set(let passcode): try setPasscode(passcode, derived: derived)
    case .change(let old, let new): try changePasscode(current: old, to: new, derived: derived)
    case .remove(let old): try removePasscode(current: old, derived: derived)
    }
  }

  /// `unlock(with:)` without holding up the window.
  package func unlockInBackground(with passcode: String) async -> Bool {
    guard digest != nil, !storageUnavailable, !isLockoutActive,
      let derived = await derive(current: passcode, replacement: nil)
    else { return false }
    return unlock(with: passcode, derived: derived)
  }

  /// Nil while another passcode is being checked, or when the stored one changed meanwhile.
  private func derive(current: String?, replacement: String?) async -> Derived? {
    guard !isCheckingPasscode else { return nil }
    isCheckingPasscode = true
    defer { isCheckingPasscode = false }
    let stored = digest
    let iterations = kdfIterations
    let derived = await Task.detached(priority: .userInitiated) {
      let credential = stored.flatMap { PasscodeCredential(storage: $0) }
      return Derived(
        currentMatches: current.map { credential?.matches($0) == true } ?? false,
        replacement: replacement.map {
          PasscodeCredential.make(passcode: $0, iterations: iterations)
        })
    }.value
    return digest == stored ? derived : nil
  }

  private func removePasscode(current: String, derived: Derived?) throws {
    guard !isLocked else { throw Error.authenticationRequired }
    try confirmCurrentPasscode(current, derived: derived)
    do {
      // If deletion stops halfway, the retained credential still locks on restart.
      try write(Self.stateAccount, nil)
      try write(Self.digestAccount, nil)
      digest = nil
      apply(PersistedState())
    } catch {
      isLocked = true
      storageUnavailable = true
      throw Error.storageFailure
    }
  }

  private func storeCredential(for passcode: String, derived: Derived?) throws {
    guard Self.validPasscode(passcode) else { throw Error.invalidPasscode }
    let credential =
      derived?.replacement ?? PasscodeCredential.make(passcode: passcode, iterations: kdfIterations)
    do {
      // Publish the credential last: an interrupted change retains the old passcode.
      try write(Self.stateAccount, JSONEncoder().encode(PersistedState()))
      try write(Self.digestAccount, credential.storage)
      digest = credential.storage
      apply(PersistedState())
    } catch {
      isLocked = true
      storageUnavailable = true
      throw Error.storageFailure
    }
  }

  /// Wrong answers count toward the same persistent lockout as the lock screen.
  private func confirmCurrentPasscode(_ passcode: String, derived: Derived?) throws {
    guard let digest, !storageUnavailable else { throw Error.authenticationRequired }
    guard !isLockoutActive else { throw Error.authenticationRequired }
    let matches =
      derived?.currentMatches ?? (PasscodeCredential(storage: digest)?.matches(passcode) == true)
    guard matches else {
      recordFailure(lockApp: false)
      throw Error.incorrectPasscode
    }
  }

  public func lock() {
    guard digest != nil else { return }
    isLocked = true
    guard !storageUnavailable else { return }
    _ = save(PersistedState(
      failedAttempts: failedAttempts, lockedUntil: lockedUntil, locked: true, wait: wait))
  }

  public func unlock(with passcode: String) -> Bool { unlock(with: passcode, derived: nil) }

  private func unlock(with passcode: String, derived: Derived?) -> Bool {
    guard let digest, !storageUnavailable, !isLockoutActive,
      let credential = PasscodeCredential(storage: digest)
    else { return false }
    guard derived?.currentMatches ?? credential.matches(passcode) else {
      recordFailure(lockApp: true)
      return false
    }
    guard save(PersistedState()) else { return false }
    if credential.isLegacy { upgradeLegacyCredential(passcode) }
    return true
  }

  /// Rewrites an unsalted v1 digest as a salted credential after a successful unlock.
  /// A failed rewrite keeps the old credential; it still unlocks next time.
  private func upgradeLegacyCredential(_ passcode: String) {
    let upgraded = PasscodeCredential.make(passcode: passcode, iterations: kdfIterations)
    guard (try? write(Self.digestAccount, upgraded.storage)) != nil else { return }
    digest = upgraded.storage
  }

  private func recordFailure(lockApp: Bool) {
    failedAttempts = min(10, failedAttempts + 1)
    if failedAttempts >= 5 {
      let seconds: TimeInterval = failedAttempts >= 10 ? 15 * 60 : 60
      lockedUntil = now().addingTimeInterval(seconds)
      wait = Wait(seconds: seconds, startedAt: uptime(), startup: startup)
    }
    if lockApp { isLocked = true }
    _ = save(PersistedState(
      failedAttempts: failedAttempts, lockedUntil: lockedUntil, locked: isLocked, wait: wait))
  }

  public func unlockWithBiometrics() async -> Bool {
    guard digest != nil, !storageUnavailable, !isLockoutActive else { return false }
    guard await authenticate(), digest != nil, !storageUnavailable, !isLockoutActive else { return false }
    return save(PersistedState())
  }

  public var lockoutMessage: String? {
    let remaining = Int(lockoutRemaining.rounded(.up))
    guard remaining > 0 else { return nil }
    return "Too many attempts. Try again in \(remaining) seconds."
  }

  /// A wait saved before the Mac restarted counts on from this start. Left as saved, it would
  /// come back once the Mac has run for as long as it had when the wait began.
  private func settleWaitAfterRestart() {
    let uptime = uptime()
    guard let saved = wait, saved.isFromEarlierStart(at: uptime, startup: startup) else { return }
    let remaining = saved.remaining(at: uptime, startup: startup)
    wait = remaining > 0 ? Wait(seconds: remaining, startedAt: uptime, startup: startup) : nil
    if wait == nil { lockedUntil = nil }
    let state = PersistedState(
      failedAttempts: failedAttempts, lockedUntil: lockedUntil, locked: isLocked, wait: wait)
    // If this can't be saved now, the next start settles it again.
    if let data = try? JSONEncoder().encode(state) { try? write(Self.stateAccount, data) }
  }

  private var isLockoutActive: Bool { lockoutRemaining > 0 }

  private var lockoutRemaining: TimeInterval {
    wait?.remaining(at: uptime(), startup: startup) ?? lockedUntil?.timeIntervalSince(now()) ?? 0
  }

  /// Seconds since the Mac started, sleep included. Nobody can set this clock.
  nonisolated public static func secondsSinceStartup() -> TimeInterval {
    TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
  }

  /// Names this start of the Mac; the next restart has another name.
  nonisolated public static func startupIdentifier() -> String? {
    var text = [UInt8](repeating: 0, count: 64)
    var length = text.count
    guard sysctlbyname("kern.bootsessionuuid", &text, &length, nil, 0) == 0 else { return nil }
    let name = text.prefix(length).prefix { $0 != 0 }
    return name.isEmpty ? nil : String(decoding: name, as: UTF8.self)
  }

  private func save(_ state: PersistedState) -> Bool {
    do {
      try write(Self.stateAccount, JSONEncoder().encode(state))
      apply(state)
      return true
    } catch {
      isLocked = true
      storageUnavailable = true
      return false
    }
  }

  private func apply(_ state: PersistedState) {
    isLocked = state.locked
    failedAttempts = state.failedAttempts
    lockedUntil = state.lockedUntil
    wait = state.wait
    storageUnavailable = false
  }

  private static func authenticateWithBiometrics() async -> Bool {
    let context = LAContext()
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
      return false
    }
    do {
      try await context.evaluatePolicy(
        .deviceOwnerAuthenticationWithBiometrics, localizedReason: "Unlock Ledger Atlas")
      return true
    } catch {
      return false
    }
  }

  private static func validPasscode(_ passcode: String) -> Bool {
    let count = passcode.unicodeScalars.count
    return (4...128).contains(count) && passcode.unicodeScalars.allSatisfy(\.isASCII)
  }

  /// Where the passcode verifier and lock state are kept: the place chosen in Settings
  /// (`LedgerSecretStorage`). Every part can be replaced in tests.
  @MainActor struct Storage {
    var choice: @MainActor () -> LedgerSecretStorage = { LedgerSecretStorage.current }
    var readKeychain: @MainActor (String) throws -> Data? = LedgerAppLock.readKeychain
    var writeKeychain: @MainActor (String, Data?) throws -> Void = LedgerAppLock.writeKeychain
    var directory: @MainActor () throws -> URL = {
      if let root = LedgerKeychain.testDirectory { return root.appendingPathComponent("AppLock") }
      return try LedgerPrivateFile.directory(named: "AppLock")
    }

    func read(_ account: String) throws -> Data? {
      switch choice() {
      case .deviceKeychain:
        return try readKeychain(account)
      case .appFiles:
        if let data = try readFile(account) { return data }
        // A passcode set by an earlier version is in the Keychain. It moves to a file the first
        // time it is read; macOS may ask for the Mac password that one time.
        guard let legacy = try readKeychain(account) else { return nil }
        try writeFile(account, legacy)
        try writeKeychain(account, nil)
        return legacy
      }
    }

    func write(_ account: String, _ data: Data?) throws {
      guard let data else {
        // Removal clears both places, the unchosen one first. If that fails, the chosen place
        // still holds the item, so a removed passcode can never come back from a leftover copy.
        switch choice() {
        case .appFiles:
          try writeKeychain(account, nil)
          try writeFile(account, nil)
        case .deviceKeychain:
          try writeFile(account, nil)
          try writeKeychain(account, nil)
        }
        return
      }
      switch choice() {
      case .deviceKeychain: try writeKeychain(account, data)
      case .appFiles: try writeFile(account, data)
      }
    }

    /// Copies the lock state and passcode to `destination`, then removes the old copies, so a
    /// failure part way still leaves the passcode in place. The destination ends up exactly
    /// like the source, including having no passcode.
    func move(to destination: LedgerSecretStorage) throws {
      let accounts = [LedgerAppLock.stateAccount, LedgerAppLock.digestAccount]
      switch destination {
      case .appFiles:
        let values = try accounts.map { ($0, try readKeychain($0)) }
        for (account, value) in values { try writeFile(account, value) }
        for (account, _) in values { try writeKeychain(account, nil) }
      case .deviceKeychain:
        let values = try accounts.map { ($0, try readFile($0)) }
        for (account, value) in values { try writeKeychain(account, value) }
        for (account, _) in values { try writeFile(account, nil) }
      }
    }

    private func readFile(_ account: String) throws -> Data? {
      do { return try LedgerPrivateFile.read(account, in: directory()) } catch {
        throw Error.storageFailure
      }
    }

    private func writeFile(_ account: String, _ data: Data?) throws {
      do { try LedgerPrivateFile.write(data, to: account, in: directory()) } catch {
        throw Error.storageFailure
      }
    }
  }

  private static func readKeychain(_ account: String) throws -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = LedgerKeychain.copyMatching(query, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { throw Error.storageFailure }
    return data
  }

  private static func writeKeychain(_ account: String, _ data: Data?) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    if let data {
      let attributes: [String: Any] = query.merging([
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      ]) { _, new in new }
      if account == stateAccount {
        // Written at every lock and unlock. Losing it only forgets wrong tries; the passcode is
        // the other item, and that one is never deleted to change it.
        guard LedgerKeychain.replace(attributes) == errSecSuccess else { throw Error.storageFailure }
        return
      }
      let status = LedgerKeychain.add(attributes)
      if status == errSecDuplicateItem {
        guard LedgerKeychain.update(query, data: data) == errSecSuccess else {
          throw Error.storageFailure
        }
      } else if status != errSecSuccess {
        throw Error.storageFailure
      }
    } else {
      let status = LedgerKeychain.delete(query)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw Error.storageFailure }
    }
  }
}

/// Stored passcode verifier. The lock is a UI gate over the open ledger: it does not
/// encrypt ledger files on disk. The verifier only has to resist offline guessing.
///
/// v2 layout (56 bytes): "LAK2" | iterations (UInt32, big-endian) | salt (16) | PBKDF2-HMAC-SHA256 key (32).
/// v1 layout (32 bytes): unsalted SHA-256, read only so existing installs can unlock and upgrade.
struct PasscodeCredential: Equatable {
  static let magic = Data("LAK2".utf8)
  static let saltLength = 16
  static let keyLength = 32
  static let maximumIterations: UInt32 = 10_000_000

  let iterations: UInt32
  let salt: Data
  let key: Data
  let isLegacy: Bool

  init?(storage: Data) {
    let bytes = Data(storage)
    if bytes.count == Self.keyLength {
      iterations = 0
      salt = Data()
      key = bytes
      isLegacy = true
      return
    }
    guard bytes.count == Self.magic.count + 4 + Self.saltLength + Self.keyLength,
      bytes.prefix(Self.magic.count) == Self.magic
    else { return nil }
    let count = bytes.dropFirst(Self.magic.count).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    guard (1...Self.maximumIterations).contains(count) else { return nil }
    iterations = count
    salt = Data(bytes.dropFirst(Self.magic.count + 4).prefix(Self.saltLength))
    key = Data(bytes.suffix(Self.keyLength))
    isLegacy = false
  }

  private init(iterations: UInt32, salt: Data, key: Data) {
    self.iterations = iterations
    self.salt = salt
    self.key = key
    isLegacy = false
  }

  static func make(passcode: String, iterations: UInt32) -> PasscodeCredential {
    var generator = SystemRandomNumberGenerator()
    let salt = Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    return PasscodeCredential(
      iterations: iterations, salt: salt,
      key: deriveKey(passcode: passcode, salt: salt, iterations: iterations))
  }

  var storage: Data {
    if isLegacy { return key }
    var data = Self.magic
    withUnsafeBytes(of: iterations.bigEndian) { data.append(contentsOf: $0) }
    return data + salt + key
  }

  func matches(_ passcode: String) -> Bool {
    let candidate =
      isLegacy
      ? Self.legacyDigest(passcode)
      : Self.deriveKey(passcode: passcode, salt: salt, iterations: iterations)
    return Self.constantTimeEqual(candidate, key)
  }

  static func deriveKey(passcode: String, salt: Data, iterations: UInt32) -> Data {
    let password = Array(passcode.utf8)
    var derived = [UInt8](repeating: 0, count: keyLength)
    let status = password.withUnsafeBufferPointer { passwordBytes in
      salt.withUnsafeBytes { saltBytes in
        CCKeyDerivationPBKDF(
          CCPBKDFAlgorithm(kCCPBKDF2),
          passwordBytes.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) },
          passwordBytes.count,
          saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count,
          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
          &derived, derived.count)
      }
    }
    // A KDF failure must never yield a key that matches a stored one.
    guard status == Int32(kCCSuccess) else { return Data() }
    return Data(derived)
  }

  static func legacyDigest(_ passcode: String) -> Data {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    let bytes = Array(passcode.utf8)
    bytes.withUnsafeBufferPointer { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &digest) }
    return Data(digest)
  }

  static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
    return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}
