import CryptoKit
import Darwin
import Foundation
import LedgerCore
import LedgerStore

// One invocation per panel, with no grants left over from previous operations.
func checkBackup(_ action: String, file: URL) throws {
  let folder = file.deletingLastPathComponent()
  guard open(folder.path, O_RDONLY | O_DIRECTORY) == -1, errno == EPERM,
    open(file.path + ".sibling", O_WRONLY | O_CREAT | O_EXCL, 0o600) == -1, errno == EPERM
  else { throw Failure(description: "expected a single file grant") }

  let support = try FileManager.default.url(
    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
  let directory = support.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: directory) }
  let local = directory.appendingPathComponent("ledger.sqlite")
  let origin = try LedgerOrigin.macNative()
  let account = try LedgerAccount(
    id: StableLedgerID.account(origin: origin, localKey: String(repeating: "a", count: 64)),
    name: "Test wallet", currencyUnit: "USD", origin: origin)

  if action == "restore" {
    // LedgerJourney checks the picked file, reopens it to copy, then opens the local ledger.
    guard try LedgerStore.openReadOnly(at: file).readSnapshot().accounts == [account] else {
      throw Failure(description: "wrong preview")
    }
    try LedgerStore.openReadOnly(at: file).backupCanonicalDatabase(to: local)
    guard try LedgerStoreLifecycle.open(at: local).store.readSnapshot().accounts == [account] else {
      throw Failure(description: "wrong restored ledger")
    }
    return
  }

  let store = try LedgerStoreLifecycle.create(at: local).store
  try store.createAccount(account)
  switch action {
  case "save":
    let digest = try store.backupCanonicalDatabase(to: file)
    var info = stat()
    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o7777 == 0o600
    else { throw Failure(description: "wrong backup permissions") }
    let bytes = try Data(contentsOf: file)
    let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    guard actual == digest,
      try LedgerStore.openReadOnly(at: file).semanticChecksum() == store.semanticChecksum()
    else { throw Failure(description: "wrong backup contents") }
  case "existing", "symlink":
    do {
      try store.backupCanonicalDatabase(to: file)
    } catch LedgerStore.Error.backupDestinationExists {
      return
    } catch LedgerStore.Error.incompatibleCanonicalStore where action == "symlink" {
      // The sandbox can refuse a link before openat reports EEXIST.
      return
    }
    throw Failure(description: "accepted an occupied name")
  default:
    throw Failure(description: "unknown check")
  }
}
